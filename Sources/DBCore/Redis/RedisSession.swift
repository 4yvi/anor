import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// One connection; replies come back in the order commands were sent.
/// All mutable state is confined to the channel's event loop.
final class RedisSession: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var context: ChannelHandlerContext?
    private var buffer = ByteBuffer()
    private var waiting: [EventLoopPromise<RedisReply>] = []

    static func connect(host: String, port: Int, serverName: String,
                        tls: TLSMode) async throws -> (RedisSession, any Channel) {
        let session = RedisSession()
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

    /// Sends the commands together and waits for all the replies; errors come back as replies.
    func send(_ commands: [[[UInt8]]], on channel: any Channel) async throws -> [RedisReply] {
        if commands.isEmpty { return [] }
        let promises = commands.map { _ in channel.eventLoop.makePromise(of: RedisReply.self) }
        channel.eventLoop.execute {
            guard let context = self.context, context.channel.isActive else {
                for promise in promises { promise.fail(DatabaseError(message: "The connection was closed.")) }
                return
            }
            self.waiting += promises
            var message = ByteBuffer()
            for command in commands { message.writeBytes(RedisReply.command(command)) }
            context.writeAndFlush(self.wrapOutboundOut(message), promise: nil)
        }
        // A server that stops answering must not hang the app for ever.
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(60)) {
            self.fail(DatabaseError(message: "The server did not answer in time."))
        }
        defer { timeout.cancel() }
        var replies: [RedisReply] = []
        var failure: (any Error)?
        for promise in promises {
            do { replies.append(try await promise.futureResult.get()) } catch { failure = error }
        }
        if let failure { throw failure }
        return replies
    }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            while !waiting.isEmpty, let reply = try RedisReply.read(&buffer) {
                waiting.removeFirst().succeed(reply)
            }
            buffer.discardReadBytes()
        } catch {
            fail(error)
        }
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
