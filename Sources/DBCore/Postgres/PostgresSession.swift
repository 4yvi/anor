import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL

struct PostgresLogin: Sendable {
    var host: String
    var port: Int
    /// The name the certificate must carry; differs from `host` behind an SSH tunnel.
    var serverName: String
    var database: String
    var user: String
    var password: String
    var tls: TLSMode
    var readOnly: Bool
}

/// One connection speaking protocol 3.0 with the simple query flow, so that every value arrives as text.
/// All mutable state is confined to the channel's event loop.
final class PostgresSession: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private struct Request {
        let id: UUID
        let sql: String
        let limit: Int
        let promise: EventLoopPromise<ResultSet>
    }

    private let login: PostgresLogin
    private let ready: EventLoopPromise<Void>
    private var context: ChannelHandlerContext?
    private var buffer = ByteBuffer()
    private var awaitingTLSByte: Bool
    private var isReady = false
    private var scram: Scram?
    private var scramVerified = false
    private var isAuthenticated = false
    private var encrypted = false
    private var backendKey: (Int32, Int32)?

    private var queue: [Request] = []
    private var current: Request?
    private var pending = ResultSet(columns: [], rows: [])
    private var last = ResultSet(columns: [], rows: [])
    private var changed = 0
    private var failure: DatabaseError?

    private init(login: PostgresLogin, ready: EventLoopPromise<Void>) {
        self.login = login
        self.ready = ready
        awaitingTLSByte = login.tls != .off
    }

    // MARK: Calls from outside the event loop

    static func connect(_ login: PostgresLogin) async throws -> (PostgresSession, any Channel) {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let ready = loop.makePromise(of: Void.self)
        let session = PostgresSession(login: login, ready: ready)
        let channel: any Channel
        do {
            channel = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(10))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(session)
                    }
                }
                .connect(host: login.host, port: login.port)
                .get()
        } catch {
            ready.fail(error)
            throw DatabaseError(message: "Cannot reach \(login.host):\(login.port). \(error)")
        }
        let timeout = loop.scheduleTask(in: .seconds(20)) {
            session.fail(DatabaseError(message: "The server did not answer in time."))
        }
        defer { timeout.cancel() }
        do {
            try await ready.futureResult.get()
        } catch {
            try? await channel.close()
            throw error
        }
        return (session, channel)
    }

    func query(_ sql: String, limit: Int, id: UUID, on channel: any Channel) async throws -> ResultSet {
        let promise = channel.eventLoop.makePromise(of: ResultSet.self)
        channel.eventLoop.execute {
            guard self.context != nil else {
                promise.fail(DatabaseError(message: "The connection was closed."))
                return
            }
            self.queue.append(Request(id: id, sql: sql, limit: limit, promise: promise))
            self.sendNext()
        }
        return try await promise.futureResult.get()
    }

    /// A queued request is dropped; a running one is interrupted through a second connection.
    func cancel(_ id: UUID, on channel: any Channel) {
        channel.eventLoop.execute {
            if let index = self.queue.firstIndex(where: { $0.id == id }) {
                self.queue.remove(at: index).promise.fail(CancellationError())
                return
            }
            guard self.current?.id == id, let (process, secret) = self.backendKey else { return }
            var message = ByteBuffer()
            message.writeInteger(Int32(16))
            message.writeInteger(Int32(80_877_102))
            message.writeInteger(process)
            message.writeInteger(secret)
            let request = message
            ClientBootstrap(group: channel.eventLoop)
                .connect(host: self.login.host, port: self.login.port)
                .whenSuccess { other in
                    other.writeAndFlush(request).whenComplete { _ in other.close(promise: nil) }
                }
        }
    }

    // MARK: Channel events

    func channelActive(context: ChannelHandlerContext) {
        self.context = context
        if awaitingTLSByte {
            var message = ByteBuffer()
            message.writeInteger(Int32(8))
            message.writeInteger(Int32(80_877_103))
            send(message)
        } else {
            sendStartup()
        }
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            if awaitingTLSByte {
                try startTLS(context)
                return
            }
            while let header = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let length = buffer.getInteger(at: buffer.readerIndex + 1, as: Int32.self) {
                guard length >= 4 else { throw DatabaseError(message: "The server sent a malformed message.") }
                guard buffer.readableBytes >= Int(length) + 1 else { break }
                buffer.moveReaderIndex(forwardBy: 5)
                guard var body = buffer.readSlice(length: Int(length) - 4) else { break }
                try handle(Character(UnicodeScalar(header)), &body)
            }
            buffer.discardReadBytes()
        } catch {
            fail(error)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Servers often close TLS without the closing alert.
        if let error = error as? NIOSSLError, case .uncleanShutdown = error { return }
        fail(DatabaseError(message: login.tls == .verified
            ? "Secure connection failed: \(error)" : "Connection error: \(error)"))
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(DatabaseError(message: "The server closed the connection."))
    }

    private func fail(_ error: any Error) {
        let waiting = (current.map { [$0] } ?? []) + queue
        current = nil
        queue = []
        for request in waiting { request.promise.fail(error) }
        if !isReady {
            isReady = true
            ready.fail(error)
        }
        let context = context
        self.context = nil
        context?.close(promise: nil)
    }

    // MARK: Startup

    private func startTLS(_ context: ChannelHandlerContext) throws {
        guard let answer = buffer.readInteger(as: UInt8.self) else { return }
        // Bytes after the answer would be unencrypted data injected before the handshake.
        guard buffer.readableBytes == 0 else { throw DatabaseError(message: "Unexpected data before encryption.") }
        guard answer == UInt8(ascii: "S") else {
            throw DatabaseError(message: "The server does not offer encryption. Choose TLS “Off” to connect anyway.")
        }
        var configuration = TLSConfiguration.makeClientConfiguration()
        if login.tls == .required { configuration.certificateVerification = .none }
        let isAddress = (try? SocketAddress(ipAddress: login.serverName, port: 0)) != nil
        let handler = try NIOSSLClientHandler(context: NIOSSLContext(configuration: configuration),
                                              serverHostname: isAddress ? nil : login.serverName)
        try context.pipeline.syncOperations.addHandler(handler, position: .first)
        awaitingTLSByte = false
        encrypted = true
        sendStartup()
    }

    private func sendStartup() {
        var parameters = ["user": login.user, "application_name": "DBClient", "client_encoding": "UTF8",
                          "DateStyle": "ISO"]
        if !login.database.isEmpty { parameters["database"] = login.database }
        if login.readOnly { parameters["default_transaction_read_only"] = "on" }
        var body = ByteBuffer()
        body.writeInteger(Int32(196_608))
        for (name, value) in parameters {
            body.writeNullTerminatedString(name)
            body.writeNullTerminatedString(value)
        }
        body.writeInteger(UInt8(0))
        var message = ByteBuffer()
        message.writeInteger(Int32(body.readableBytes + 4))
        message.writeBuffer(&body)
        send(message)
    }

    private func authenticate(_ body: inout ByteBuffer) throws {
        switch body.readInteger(as: Int32.self) {
        case 0:
            // An impostor could skip the server proof and simply say "ok".
            guard scram == nil || scramVerified else {
                throw DatabaseError(message: "The server could not prove its identity.")
            }
            isAuthenticated = true
        case 3:
            let isLocal = ["localhost", "127.0.0.1", "::1"].contains(login.host)
            guard encrypted || isLocal else {
                throw DatabaseError(message: "The server asks for the password in clear text. Turn TLS on.")
            }
            send("p") { $0.writeNullTerminatedString(login.password) }
        case 5:
            guard let salt = body.readBytes(length: 4) else { throw DatabaseError(message: "Invalid challenge.") }
            func md5(_ bytes: [UInt8]) -> String {
                Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            let inner = md5(Array((login.password + login.user).utf8))
            let answer = "md5" + md5(Array(inner.utf8) + salt)
            send("p") { $0.writeNullTerminatedString(answer) }
        case 10:
            var mechanisms: [String] = []
            while let name = body.readNullTerminatedString(), !name.isEmpty { mechanisms.append(name) }
            guard mechanisms.contains("SCRAM-SHA-256") else {
                throw DatabaseError(message: "The server asks for an unsupported sign-in method.")
            }
            let exchange = Scram(password: login.password)
            scram = exchange
            send("p") {
                $0.writeNullTerminatedString("SCRAM-SHA-256")
                $0.writeInteger(Int32(exchange.clientFirst.utf8.count))
                $0.writeString(exchange.clientFirst)
            }
        case 11:
            guard var exchange = scram else { throw DatabaseError(message: "Unexpected challenge.") }
            let answer = try exchange.clientFinal(serverFirst: body.readString(length: body.readableBytes) ?? "")
            scram = exchange
            send("p") { $0.writeString(answer) }
        case 12:
            guard let exchange = scram else { throw DatabaseError(message: "Unexpected challenge.") }
            try exchange.verify(serverFinal: body.readString(length: body.readableBytes) ?? "")
            scramVerified = true
        default:
            throw DatabaseError(message: "The server asks for an unsupported sign-in method.")
        }
    }

    // MARK: Messages

    private func handle(_ type: Character, _ body: inout ByteBuffer) throws {
        switch type {
        case "R":
            try authenticate(&body)
        case "K":
            if let process = body.readInteger(as: Int32.self), let secret = body.readInteger(as: Int32.self) {
                backendKey = (process, secret)
            }
        case "T":
            pending = ResultSet(columns: try columns(&body), rows: [])
        case "D":
            if let request = current, pending.rows.count >= request.limit {
                pending.isTruncated = true
            } else {
                pending.rows.append(try row(&body))
            }
        case "C":
            let words = (body.readNullTerminatedString() ?? "").split(separator: " ")
            if let verb = words.first, ["INSERT", "UPDATE", "DELETE", "MERGE"].contains(verb) {
                changed += words.last.flatMap { Int($0) } ?? 0
            }
            if !pending.columns.isEmpty { last = pending }
            pending = ResultSet(columns: [], rows: [])
        case "E":
            let error = DatabaseError(message: errorText(&body))
            // Before the first ReadyForQuery an error ends the connection.
            guard isReady else { throw error }
            failure = error
        case "G":
            send("f") { $0.writeNullTerminatedString("COPY FROM STDIN is not supported") }
        case "Z":
            // An impostor could also leave out the "ok" and with it the check of its proof.
            guard isAuthenticated else { throw DatabaseError(message: "The server could not prove its identity.") }
            finish()
        default:
            // Parameter status, notices, notifications and COPY output are not shown.
            break
        }
    }

    private func finish() {
        if !isReady {
            isReady = true
            ready.succeed()
        } else if let request = current {
            current = nil
            if let failure {
                request.promise.fail(failure)
            } else {
                last.changedRows = changed
                request.promise.succeed(last)
            }
        }
        sendNext()
    }

    private func sendNext() {
        guard isReady, current == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        current = request
        pending = ResultSet(columns: [], rows: [])
        last = ResultSet(columns: [], rows: [])
        changed = 0
        failure = nil
        send("Q") { $0.writeNullTerminatedString(request.sql) }
    }

    private func columns(_ body: inout ByteBuffer) throws -> [Column] {
        let count = body.readInteger(as: Int16.self) ?? 0
        return try (0..<max(0, Int(count))).map { _ in
            guard let name = body.readNullTerminatedString(), body.readSlice(length: 6) != nil,
                  let type = body.readInteger(as: UInt32.self), body.readSlice(length: 8) != nil
            else { throw DatabaseError(message: "The server sent a malformed row description.") }
            return Column(name, Self.typeNames[type] ?? "")
        }
    }

    private func row(_ body: inout ByteBuffer) throws -> [String?] {
        let count = body.readInteger(as: Int16.self) ?? 0
        return try (0..<max(0, Int(count))).map { _ in
            guard let length = body.readInteger(as: Int32.self) else {
                throw DatabaseError(message: "The server sent a malformed row.")
            }
            if length < 0 { return nil }
            guard let value = body.readString(length: Int(length)) else {
                throw DatabaseError(message: "The server sent a malformed row.")
            }
            return value
        }
    }

    private func errorText(_ body: inout ByteBuffer) -> String {
        var fields: [UInt8: String] = [:]
        while let code = body.readInteger(as: UInt8.self), code != 0 {
            fields[code] = body.readNullTerminatedString() ?? ""
        }
        var text = fields[UInt8(ascii: "M")] ?? "Unknown server error"
        if let detail = fields[UInt8(ascii: "D")] { text += "\n" + detail }
        if let hint = fields[UInt8(ascii: "H")] { text += "\n" + hint }
        return text
    }

    private func send(_ message: ByteBuffer) {
        context?.writeAndFlush(wrapOutboundOut(message), promise: nil)
    }

    private func send(_ type: Character, _ write: (inout ByteBuffer) -> Void) {
        var body = ByteBuffer()
        write(&body)
        var message = ByteBuffer()
        message.writeInteger(type.asciiValue ?? 0)
        message.writeInteger(Int32(body.readableBytes + 4))
        message.writeBuffer(&body)
        send(message)
    }

    private static let typeNames: [UInt32: String] = [
        16: "boolean", 17: "bytea", 20: "bigint", 21: "smallint", 23: "integer", 25: "text", 26: "oid", 114: "json",
        700: "real", 701: "double precision", 1042: "char", 1043: "varchar", 1082: "date", 1083: "time",
        1114: "timestamp", 1184: "timestamptz", 1186: "interval", 1700: "numeric", 2950: "uuid", 3802: "jsonb"
    ]
}
