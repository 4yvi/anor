import Foundation
import NIOCore
import NIOPosix
import NIOSSL

struct MySQLLogin: Sendable {
    var host: String
    var port: Int
    /// The name the certificate must carry; differs from `host` behind an SSH tunnel.
    var serverName: String
    var database: String
    var user: String
    var password: String
    var tls: TLSMode
}

/// One connection speaking the MySQL client protocol with text results. MariaDB speaks the same.
/// All mutable state is confined to the channel's event loop.
final class MySQLSession: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private struct Request {
        let id: UUID
        let sql: String
        let limit: Int
        let promise: EventLoopPromise<ResultSet>
    }

    private struct Field {
        var name: String
        var type: UInt8
        var isBinary: Bool
    }

    private enum State {
        case greeting, authenticating, awaitingKey, idle
        case response, columns(Int), columnsEnd, rows
    }

    private static let largestPacket = 0xFF_FFFF
    private static let moreResults: UInt16 = 0x0008

    private let login: MySQLLogin
    private let ready: EventLoopPromise<Void>
    private var context: ChannelHandlerContext?
    private var buffer = ByteBuffer()
    /// A payload of 16 MB or more arrives in parts.
    private var partial = ByteBuffer()
    private var sequence: UInt8 = 0
    private var state = State.greeting
    private var isReady = false
    private var encrypted = false
    private var seed: [UInt8] = []
    private var plugin = ""
    private(set) var threadID: UInt32 = 0

    private var queue: [Request] = []
    private var current: Request?
    private var fields: [Field] = []
    private var pending = ResultSet(columns: [], rows: [])
    private var last = ResultSet(columns: [], rows: [])
    private var changed = 0

    private init(login: MySQLLogin, ready: EventLoopPromise<Void>) {
        self.login = login
        self.ready = ready
    }

    // MARK: Calls from outside the event loop

    static func connect(_ login: MySQLLogin) async throws -> (MySQLSession, any Channel) {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let ready = loop.makePromise(of: Void.self)
        let session = MySQLSession(login: login, ready: ready)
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

    /// A queued request is dropped; a running one is interrupted with `KILL QUERY` from a second connection.
    func cancel(_ id: UUID, on channel: any Channel) {
        channel.eventLoop.execute {
            if let index = self.queue.firstIndex(where: { $0.id == id }) {
                self.queue.remove(at: index).promise.fail(CancellationError())
                return
            }
            guard self.current?.id == id else { return }
            let login = self.login
            let thread = self.threadID
            Task {
                guard let (other, side) = try? await MySQLSession.connect(login) else { return }
                _ = try? await other.query("KILL QUERY \(thread)", limit: 0, id: UUID(), on: side)
                try? await side.close()
            }
        }
    }

    // MARK: Channel events

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            while let header = buffer.getInteger(at: buffer.readerIndex, endianness: .little, as: UInt32.self) {
                let length = Int(header & 0xFF_FFFF)
                guard buffer.readableBytes >= length + 4 else { break }
                buffer.moveReaderIndex(forwardBy: 4)
                guard var part = buffer.readSlice(length: length) else { break }
                sequence = UInt8(header >> 24)
                partial.writeBuffer(&part)
                if length == Self.largestPacket { continue }
                var packet = partial
                partial = ByteBuffer()
                try handle(&packet)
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

    // MARK: Packets

    private func handle(_ packet: inout ByteBuffer) throws {
        let first = packet.getInteger(at: packet.readerIndex, as: UInt8.self) ?? 0
        switch state {
        case .greeting:
            if first == 0xFF { throw serverError(&packet) }
            try greet(&packet)
        case .authenticating:
            try authenticate(first, &packet)
        case .awaitingKey:
            if first == 0xFF { throw serverError(&packet) }
            guard first == 0x01 else { throw malformed }
            packet.moveReaderIndex(forwardBy: 1)
            let key = packet.readString(length: packet.readableBytes) ?? ""
            state = .authenticating
            send(try MySQLAuth.sealed(password: login.password, seed: seed, publicKey: key), sequence: sequence &+ 1)
        case .response:
            switch first {
            case 0x00:
                packet.moveReaderIndex(forwardBy: 1)
                let affected = try number(&packet)
                _ = try number(&packet)
                changed += affected
                let status = packet.readInteger(endianness: .little, as: UInt16.self) ?? 0
                if status & Self.moreResults == 0 { finish(nil) }
            case 0xFF:
                finish(serverError(&packet))
            case 0xFB:
                throw DatabaseError(message: "Loading a local file is not supported.")
            default:
                fields = []
                state = .columns(try number(&packet))
            }
        case .columns(let total):
            fields.append(try field(&packet))
            state = fields.count == total ? .columnsEnd : .columns(total)
        case .columnsEnd:
            pending = ResultSet(columns: fields.map { Column($0.name, Self.typeName($0)) }, rows: [])
            state = .rows
        case .rows:
            if first == 0xFF {
                finish(serverError(&packet))
            } else if first == 0xFE && packet.readableBytes < 9 {
                let status = packet.getInteger(at: packet.readerIndex + 3, endianness: .little, as: UInt16.self) ?? 0
                last = pending
                if status & Self.moreResults == 0 { finish(nil) } else { state = .response }
            } else if let request = current, pending.rows.count >= request.limit {
                pending.isTruncated = true
            } else {
                pending.rows.append(try row(&packet))
            }
        case .idle:
            if first == 0xFF { throw serverError(&packet) }
        }
    }

    // MARK: Sign in

    private func greet(_ packet: inout ByteBuffer) throws {
        guard packet.readInteger(as: UInt8.self) == 10, packet.readNullTerminatedString() != nil,
              let thread = packet.readInteger(endianness: .little, as: UInt32.self),
              let head = packet.readBytes(length: 8), packet.readSlice(length: 1) != nil,
              let low = packet.readInteger(endianness: .little, as: UInt16.self),
              packet.readSlice(length: 3) != nil,
              let high = packet.readInteger(endianness: .little, as: UInt16.self),
              let seedLength = packet.readInteger(as: UInt8.self), packet.readSlice(length: 10) != nil,
              let tail = packet.readBytes(length: max(13, Int(seedLength) - 8))
        else { throw malformed }
        threadID = thread
        seed = head + tail.prefix { $0 != 0 }
        plugin = packet.readNullTerminatedString() ?? packet.readString(length: packet.readableBytes) ?? ""
        let offered = UInt32(high) << 16 | UInt32(low)
        state = .authenticating

        if login.tls == .off {
            try respond(sequence: sequence &+ 1, offered: offered)
            return
        }
        // Bytes after the greeting would be unencrypted data injected before the handshake.
        guard buffer.readableBytes == 0 else { throw DatabaseError(message: "Unexpected data before encryption.") }
        guard offered & Capability.ssl != 0, let context else {
            throw DatabaseError(message: "The server does not offer encryption. Choose TLS “Off” to connect anyway.")
        }
        var request = greetingHeader(offered: offered)
        send(request.readBytes(length: request.readableBytes) ?? [], sequence: sequence &+ 1)
        var configuration = TLSConfiguration.makeClientConfiguration()
        if login.tls == .required { configuration.certificateVerification = .none }
        let isAddress = (try? SocketAddress(ipAddress: login.serverName, port: 0)) != nil
        let handler = try NIOSSLClientHandler(context: NIOSSLContext(configuration: configuration),
                                              serverHostname: isAddress ? nil : login.serverName)
        try context.pipeline.syncOperations.addHandler(handler, position: .first)
        encrypted = true
        try respond(sequence: sequence &+ 2, offered: offered)
    }

    private enum Capability {
        static let longPassword: UInt32 = 1, foundRows: UInt32 = 2, longFlag: UInt32 = 4, withDatabase: UInt32 = 8
        static let protocol41: UInt32 = 0x200, ssl: UInt32 = 0x800, transactions: UInt32 = 0x2000
        static let secureConnection: UInt32 = 0x8000, multiStatements: UInt32 = 0x1_0000
        static let multiResults: UInt32 = 0x2_0000, pluginAuth: UInt32 = 0x8_0000
    }

    /// Capabilities, the largest packet and the character set; alone it asks for TLS.
    private func greetingHeader(offered: UInt32) -> ByteBuffer {
        // Found rows: an `UPDATE` that writes the same value still counts its row, which the editor relies on.
        var wanted = Capability.longPassword | Capability.foundRows | Capability.longFlag | Capability.protocol41
            | Capability.transactions | Capability.secureConnection | Capability.multiStatements
            | Capability.multiResults | Capability.pluginAuth
        if !login.database.isEmpty { wanted |= Capability.withDatabase }
        if login.tls != .off { wanted |= Capability.ssl }
        var header = ByteBuffer()
        header.writeInteger(wanted & (offered | Capability.foundRows), endianness: .little)
        header.writeInteger(UInt32(Self.largestPacket), endianness: .little)
        header.writeInteger(UInt8(45)) // utf8mb4
        header.writeRepeatingByte(0, count: 23)
        return header
    }

    private func respond(sequence: UInt8, offered: UInt32) throws {
        // An unknown method is answered with the native one; the server then asks to switch.
        let known = ["mysql_native_password", "caching_sha2_password"].contains(plugin)
        if !known { plugin = "mysql_native_password" }
        let answer = try MySQLAuth.answer(plugin: plugin, password: login.password, seed: seed)
        var body = greetingHeader(offered: offered)
        body.writeNullTerminatedString(login.user)
        body.writeInteger(UInt8(answer.count))
        body.writeBytes(answer)
        if !login.database.isEmpty { body.writeNullTerminatedString(login.database) }
        body.writeNullTerminatedString(plugin)
        send(body.readBytes(length: body.readableBytes) ?? [], sequence: sequence)
    }

    private func authenticate(_ first: UInt8, _ packet: inout ByteBuffer) throws {
        switch first {
        case 0x00:
            state = .idle
            isReady = true
            ready.succeed()
            sendNext()
        case 0xFF:
            throw serverError(&packet)
        case 0xFE: // switch to another method
            packet.moveReaderIndex(forwardBy: 1)
            plugin = packet.readNullTerminatedString() ?? ""
            seed = Array((packet.readBytes(length: packet.readableBytes) ?? []).prefix { $0 != 0 })
            let answer = try MySQLAuth.answer(plugin: plugin, password: login.password, seed: seed)
            send(answer, sequence: sequence &+ 1)
        case 0x01 where plugin == "caching_sha2_password":
            packet.moveReaderIndex(forwardBy: 1)
            switch packet.readInteger(as: UInt8.self) {
            case 3: break // the server knew the password already, "ok" follows
            case 4:
                if encrypted {
                    send(Array(login.password.utf8) + [0], sequence: sequence &+ 1)
                } else if ["localhost", "127.0.0.1", "::1"].contains(login.host) {
                    // Also an SSH tunnel. Elsewhere the key itself could be replaced on the way.
                    state = .awaitingKey
                    send([2], sequence: sequence &+ 1)
                } else {
                    throw DatabaseError(message: "The server needs the password itself for this sign-in. Turn TLS on.")
                }
            default: throw malformed
            }
        default:
            throw malformed
        }
    }

    // MARK: Queries

    private func finish(_ error: (any Error)?) {
        state = .idle
        if let request = current {
            current = nil
            if let error {
                request.promise.fail(error)
            } else {
                last.changedRows = changed
                request.promise.succeed(last)
            }
        }
        sendNext()
    }

    private func sendNext() {
        guard isReady, current == nil, case .idle = state, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        current = request
        last = ResultSet(columns: [], rows: [])
        changed = 0
        state = .response
        send([3] + Array(request.sql.utf8), sequence: 0)
    }

    private func send(_ payload: [UInt8], sequence: UInt8) {
        var offset = 0
        var number = sequence
        var message = ByteBuffer()
        repeat {
            let length = min(payload.count - offset, Self.largestPacket)
            message.writeInteger(UInt32(length) | UInt32(number) << 24, endianness: .little)
            message.writeBytes(payload[offset..<offset + length])
            offset += length
            number &+= 1
            // A part of the full size is always followed by another, even an empty one.
            if length < Self.largestPacket { break }
        } while true
        context?.writeAndFlush(wrapOutboundOut(message), promise: nil)
    }

    // MARK: Reading values

    private var malformed: DatabaseError { DatabaseError(message: "The server sent a malformed message.") }

    /// A length-encoded integer.
    private func number(_ packet: inout ByteBuffer) throws -> Int {
        guard let first = packet.readInteger(as: UInt8.self) else { throw malformed }
        let size: Int
        switch first {
        case 0xFC: size = 2
        case 0xFD: size = 3
        case 0xFE: size = 8
        default: return Int(first)
        }
        guard let bytes = packet.readBytes(length: size) else { throw malformed }
        return Int(clamping: bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    private func bytes(_ packet: inout ByteBuffer) throws -> [UInt8] {
        guard let value = packet.readBytes(length: try number(&packet)) else { throw malformed }
        return value
    }

    private func field(_ packet: inout ByteBuffer) throws -> Field {
        for _ in 0..<4 { _ = try bytes(&packet) } // catalog, schema, table, original table
        let name = String(decoding: try bytes(&packet), as: UTF8.self)
        _ = try bytes(&packet)
        _ = try number(&packet)
        guard let charset = packet.readInteger(endianness: .little, as: UInt16.self),
              packet.readSlice(length: 4) != nil, let type = packet.readInteger(as: UInt8.self)
        else { throw malformed }
        return Field(name: name, type: type, isBinary: charset == 63)
    }

    private func row(_ packet: inout ByteBuffer) throws -> [String?] {
        try fields.map { field in
            if packet.getInteger(at: packet.readerIndex, as: UInt8.self) == 0xFB {
                packet.moveReaderIndex(forwardBy: 1)
                return nil
            }
            let value = try bytes(&packet)
            if field.type == 16 { // bit
                return String(value.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            }
            // Binary data that is not readable text is shown by size, and is never written back.
            if field.isBinary, let text = String(bytes: value, encoding: .utf8),
               !text.unicodeScalars.contains(where: { $0.value < 32 && !"\t\n\r".unicodeScalars.contains($0) }) {
                return text
            }
            if field.isBinary { return "<blob \(value.count) bytes>" }
            return String(decoding: value, as: UTF8.self)
        }
    }

    private func serverError(_ packet: inout ByteBuffer) -> DatabaseError {
        packet.moveReaderIndex(forwardBy: min(3, packet.readableBytes))
        if packet.getString(at: packet.readerIndex, length: 1) == "#" {
            packet.moveReaderIndex(forwardBy: min(6, packet.readableBytes))
        }
        return DatabaseError(message: packet.readString(length: packet.readableBytes) ?? "Unknown server error")
    }

    private static func typeName(_ field: Field) -> String {
        switch field.type {
        case 0, 246: "decimal"
        case 1: "tinyint"
        case 2: "smallint"
        case 3: "int"
        case 4: "float"
        case 5: "double"
        case 7: "timestamp"
        case 8: "bigint"
        case 9: "mediumint"
        case 10: "date"
        case 11: "time"
        case 12: "datetime"
        case 13: "year"
        case 16: "bit"
        case 245: "json"
        case 247: "enum"
        case 248: "set"
        case 249...252: field.isBinary ? "blob" : "text"
        case 15, 253: field.isBinary ? "varbinary" : "varchar"
        case 254: field.isBinary ? "binary" : "char"
        case 255: "geometry"
        default: ""
        }
    }
}
