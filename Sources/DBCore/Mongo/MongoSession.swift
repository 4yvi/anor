import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// One connection speaking `OP_MSG`; replies come back in the order commands were sent.
/// All mutable state is confined to the channel's event loop.
final class MongoSession: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private static let opMsg: Int32 = 2013
    private var context: ChannelHandlerContext?
    private var buffer = ByteBuffer()
    private var waiting: [EventLoopPromise<BSONDocument>] = []
    private var requestID: Int32 = 0

    static func connect(host: String, port: Int, serverName: String,
                        tls: TLSMode) async throws -> (MongoSession, any Channel) {
        let session = MongoSession()
        do {
            var configuration = TLSConfiguration.makeClientConfiguration()
            if tls == .required { configuration.certificateVerification = .none }
            let secure = tls == .off ? nil : try NIOSSLContext(configuration: configuration)
            let isAddress = (try? SocketAddress(ipAddress: serverName, port: 0)) != nil
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton.next())
                .connectTimeout(.seconds(10))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        if let secure {
                            try channel.pipeline.syncOperations.addHandler(
                                NIOSSLClientHandler(context: secure, serverHostname: isAddress ? nil : serverName))
                        }
                        try channel.pipeline.syncOperations.addHandler(session)
                    }
                }
                .connect(host: host, port: port)
                .get()
            return (session, channel)
        } catch {
            throw DatabaseError(message: "Cannot reach \(host):\(port). \(error)")
        }
    }

    /// Sends one command and waits for the reply, whatever it says.
    func send(_ command: BSONDocument, on channel: any Channel) async throws -> BSONDocument {
        let body = command.encoded
        let promise = channel.eventLoop.makePromise(of: BSONDocument.self)
        channel.eventLoop.execute {
            guard let context = self.context, context.channel.isActive else {
                promise.fail(DatabaseError(message: "The connection was closed."))
                return
            }
            self.waiting.append(promise)
            self.requestID &+= 1
            var message = ByteBuffer()
            // Header, no flags, then one section holding the command.
            message.writeInteger(Int32(16 + 4 + 1 + body.count), endianness: .little)
            message.writeInteger(self.requestID, endianness: .little)
            message.writeInteger(Int32(0), endianness: .little)
            message.writeInteger(Self.opMsg, endianness: .little)
            message.writeInteger(UInt32(0), endianness: .little)
            message.writeInteger(UInt8(0))
            message.writeBytes(body)
            context.writeAndFlush(self.wrapOutboundOut(message), promise: nil)
        }
        // A server that stops answering must not hang the app for ever.
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(75)) {
            self.fail(DatabaseError(message: "The server did not answer in time."))
        }
        defer { timeout.cancel() }
        return try await promise.futureResult.get()
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            while let message = try nextMessage(), !waiting.isEmpty {
                waiting.removeFirst().succeed(message)
            }
            buffer.discardReadBytes()
        } catch {
            fail(error)
        }
    }

    /// `nil` until a whole message has arrived.
    private func nextMessage() throws -> BSONDocument? {
        let malformed = DatabaseError(message: "The server sent a malformed reply. Is this a MongoDB server?")
        guard let length = buffer.getInteger(at: buffer.readerIndex, endianness: .little, as: Int32.self) else {
            return nil
        }
        guard length >= 26, length <= 64 << 20 else { throw malformed }
        guard var message = buffer.readSlice(length: Int(length)) else { return nil }
        message.moveReaderIndex(forwardBy: 12)
        guard message.readInteger(endianness: .little, as: Int32.self) == Self.opMsg,
              message.readInteger(endianness: .little, as: UInt32.self) != nil,
              message.readInteger(as: UInt8.self) == 0 else { throw malformed }
        return try BSONDocument.read(&message)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if let error = error as? NIOSSLError, case .uncleanShutdown = error { return }
        fail(DatabaseError(message: "Connection error: \(error)"))
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(DatabaseError(message: "The server closed the connection."))
    }

    private func fail(_ error: any Error) {
        let promises = waiting
        waiting = []
        for promise in promises { promise.fail(error) }
        let context = context
        self.context = nil
        context?.close(promise: nil)
    }
}
