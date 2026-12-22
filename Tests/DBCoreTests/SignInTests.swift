import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import DBCore

/// A server that says whatever it likes as soon as someone connects.
private final class Impostor: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let script: [UInt8]

    private init(_ script: [UInt8]) { self.script = script }

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: script)), promise: nil)
    }

    static func start(_ script: [UInt8]) async throws -> any Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Impostor(script))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }
}

@Suite struct SignInTests {
    /// Plain text sent together with the greeting must not pass for something that came over TLS.
    @Test func mysqlRefusesDataInjectedBeforeEncryption() async throws {
        var greeting: [UInt8] = [10] + Array("8.0\0".utf8) + [1, 0, 0, 0] + Array(repeating: 65, count: 8) + [0]
        greeting += [0xFF, 0xFF, 45, 2, 0, 0xFF, 0xFF, 21] + Array(repeating: 0, count: 10)
        greeting += Array(repeating: 66, count: 12) + [0] + Array("mysql_native_password\0".utf8)
        let accepted: [UInt8] = [7, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0]
        let server = try await Impostor.start([UInt8(greeting.count), 0, 0, 0] + greeting + accepted)
        defer { server.close(promise: nil) }
        let login = MySQLLogin(host: "127.0.0.1", port: server.localAddress?.port ?? 0, serverName: "127.0.0.1",
                               database: "shop", user: "a", password: "b", tls: .required)
        await #expect { _ = try await MySQLSession.connect(login) } throws: {
            "\($0.localizedDescription)".contains("before encryption")
        }
    }

    /// A server that starts SCRAM and then skips to "ready" has not proved that it knows the password.
    @Test func postgresRefusesAServerThatSkipsItsProof() async throws {
        let mechanisms = Array("SCRAM-SHA-256\0\0".utf8)
        let ask: [UInt8] = [UInt8(ascii: "R"), 0, 0, 0, UInt8(8 + mechanisms.count), 0, 0, 0, 10] + mechanisms
        let ready: [UInt8] = [UInt8(ascii: "Z"), 0, 0, 0, 5, UInt8(ascii: "I")]
        let server = try await Impostor.start(ask + ready)
        defer { server.close(promise: nil) }
        let login = PostgresLogin(host: "127.0.0.1", port: server.localAddress?.port ?? 0, serverName: "127.0.0.1",
                                  database: "shop", user: "a", password: "b", tls: .off, readOnly: true)
        await #expect { _ = try await PostgresSession.connect(login) } throws: {
            "\($0.localizedDescription)".contains("prove its identity")
        }
    }

    /// The passphrase of a chosen key must never be offered to the server as a password.
    @Test func aKeyFileNeverFallsBackToAPassword() throws {
        let options = SSHOptions(user: "deploy", keyFile: "~/.ssh/id_ed25519")
        let arguments = try SSHLogin(options: options, secret: "phrase").prepare(Process())
        #expect(arguments.contains("PreferredAuthentications=publickey"), "\(arguments)")
        let password = try SSHLogin(options: SSHOptions(user: "deploy"), secret: "word").prepare(Process())
        #expect(!password.contains("PreferredAuthentications=publickey"))
    }
}
