import Foundation
import NIOCore
import Testing
@testable import DBCore

@Suite struct RedisFormatTests {
    @Test func splitsLinesLikeRedisCli() throws {
        #expect(try RedisCommands.arguments(of: #"SET  "a key" 'it "is"' "x\ny" """#) == ["SET", "a key", #"it "is""#, "x\ny", ""])
        #expect(throws: DatabaseError.self) { _ = try RedisCommands.arguments(of: #"GET "open"#) }
    }

    @Test func allowsOnlyReadingWithoutWrites() {
        for command in [["get", "a"], ["HGETALL", "a"], ["config", "get", "maxmemory"], ["SCAN", "0"]] {
            #expect(RedisCommands.obstacle(to: command, writable: false) == nil)
        }
        for command in [["SET", "a", "1"], ["flushall"], ["config", "set", "x", "1"], ["config"],
                        ["eval", "return 1", "0"], ["sort", "a"], ["getdel", "a"], ["select", "1"]] {
            #expect(RedisCommands.obstacle(to: command, writable: false) != nil, "\(command)")
        }
        #expect(RedisCommands.obstacle(to: ["SET", "a", "1"], writable: true) == nil)
        #expect(RedisCommands.obstacle(to: ["subscribe", "x"], writable: true) != nil)
    }

    @Test func refusesAnImpossibleLength() {
        var buffer = ByteBuffer(string: "$9223372036854775807\r\n")
        #expect(throws: DatabaseError.self) { _ = try RedisReply.read(&buffer) }
    }

    @Test func readsRepliesThatArriveInPieces() throws {
        let whole = "*3\r\n$3\r\nfoo\r\n:7\r\n*2\r\n$-1\r\n+OK\r\n"
        var buffer = ByteBuffer()
        for (index, byte) in whole.utf8.enumerated() {
            buffer.writeInteger(byte)
            let reply = try RedisReply.read(&buffer)
            if index < whole.utf8.count - 1 {
                #expect(reply == nil && buffer.readerIndex == 0)
            } else {
                #expect(reply == .array([.bytes(Array("foo".utf8)), .integer(7), .array([.bytes(nil), .status("OK")])]))
            }
        }
    }
}

/// Needs a server started by `scripts/test-redis.sh`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DBCLIENT_REDIS_PORT"] != nil))
struct RedisTests {
    private let environment = ProcessInfo.processInfo.environment

    private func driver(writable: Bool = false, password: String = "secret pass", user: String = "",
                        tls: TLSMode = .off) -> RedisDriver {
        let port = environment[tls == .off ? "DBCLIENT_REDIS_PORT" : "DBCLIENT_REDIS_TLS_PORT"] ?? ""
        let settings = ServerSettings(host: "127.0.0.1", port: Int(port) ?? 0, database: "1", user: user, tls: tls)
        return RedisDriver(settings: settings, password: password, writable: writable)
    }

    private func prepare() async throws {
        _ = try await driver(writable: true).query(#"""
            FLUSHDB
            SET session:1 "{\"user\": 1}" EX 600
            SET session:2 second
            HSET cart:1 book 2 pen 1
            RPUSH queue:jobs a b c
            SADD tags:books new used
            ZADD top:books 5 dune 9 emma
            XADD log:events 1-1 kind view
            SET counter 42
            SET bin:x "\t"
            """#, limit: 10)
    }

    @Test func groupsKeysByPrefix() async throws {
        try await prepare()
        let tables = try await driver().tables()
        #expect(tables.map(\.name) == ["(no prefix)", "bin:*", "cart:*", "log:*", "queue:*", "session:*", "tags:*", "top:*"])
        #expect(tables.first { $0.name == "session:*" }?.rowCount == 2)
    }

    @Test func readsAGroupLikeATable() async throws {
        try await prepare()
        let driver = driver()
        let session = try #require(try await driver.tables().first { $0.name == "session:*" })
        let first = try await driver.rows(of: session, page: Page(limit: 1))
        #expect(first.columns.map(\.name) == ["key", "type", "ttl", "size", "value"])
        #expect(first.rows.first?[0] == "session:1" && first.rows.first?[1] == "string" && first.isTruncated)
        #expect(Int(first.rows.first?[2] ?? "") ?? 0 > 590 && Int(first.rows.first?[3] ?? "") ?? 0 > 0)
        #expect(first.rows.first?[4] == "{\"user\": 1}")
        let last = try await driver.rows(of: session, page: Page(sort: .init(column: "key", ascending: false)))
        #expect(last.rows.map { $0[0] } == ["session:2", "session:1"] && last.rows.first?[2] == nil)
    }

    @Test func showsEveryKindOfValue() async throws {
        try await prepare()
        let driver = driver()
        func rows(_ key: String) async throws -> [[String?]] { try await driver.contents(of: key, limit: 100).rows }
        #expect(try await rows("counter") == [["42"]])
        #expect(try await rows("cart:1").sorted { $0[0]! < $1[0]! } == [["book", "2"], ["pen", "1"]])
        #expect(try await rows("queue:jobs") == [["0", "a"], ["1", "b"], ["2", "c"]])
        #expect(try await rows("tags:books").compactMap { $0[0] }.sorted() == ["new", "used"])
        #expect(try await rows("top:books") == [["dune", "5"], ["emma", "9"]])
        #expect(try await rows("log:events") == [["1-1", "[kind, view]"]])
        await #expect(throws: DatabaseError.self) { _ = try await rows("missing") }
    }

    @Test func runsConsoleLinesAndRefusesWrites() async throws {
        try await prepare()
        let reader = driver()
        let hash = try await reader.query("# comment\nHGETALL cart:1", limit: 10)
        #expect(hash.columns.map(\.name) == ["field", "value"] && hash.rows.count == 2)
        await #expect(throws: DatabaseError.self) { _ = try await reader.query("GET counter\nDEL counter", limit: 10) }
        #expect(try await reader.query("GET counter", limit: 10).rows == [["42"]])
        await #expect(throws: DatabaseError.self) { _ = try await reader.query("HGET counter x", limit: 10) }
        #expect(try await reader.query("PING", limit: 10).rows == [["PONG"]])
    }

    @Test func cancellingABlockingCommandReconnects() async throws {
        let writer = driver(writable: true)
        try await writer.connect()
        let task = Task { try await writer.query("BLPOP nothing 30", limit: 1) }
        try await Task.sleep(for: .milliseconds(400))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try await writer.query("PING", limit: 1).rows == [["PONG"]])
    }

    @Test func checksThePasswordAndTheCertificate() async throws {
        await #expect(throws: DatabaseError.self) { try await self.driver(password: "wrong").connect() }
        try await driver(user: "default").connect()
        if environment["DBCLIENT_REDIS_TLS_PORT"] != nil {
            try await driver(tls: .required).connect()
            // The server's certificate is self-signed.
            await #expect(throws: DatabaseError.self) { try await self.driver(tls: .verified).connect() }
        }
    }
}
