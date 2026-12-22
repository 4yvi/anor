import Foundation
import Testing
@testable import DBCore

private let configFile = ProcessInfo.processInfo.environment["DBCLIENT_SSH_CONFIG"]

@Test func readsHostNamesFromSSHConfig() {
    let text = "# Host commented\nHost bot web\n  HostName 1.2.3.4\nhost=db\nHost *\nHost bot *.lan !x\n"
    #expect(SSHConfig.hosts(in: text) == ["bot", "web", "db"])
}

@Test func parsesQuotedOutput() {
    let result = RemoteSQLiteDriver.parse(
        "'a','a','c'\n1,NULL,'it''s, two\nlines'\n'NULL',x'0aff',unistr('a\\u000ab\\\\c')\n")
    #expect(result.columns.map(\.name) == ["a", "a", "c"])
    #expect(result.rows == [["1", nil, "it's, two\nlines"], ["NULL", "<blob 2 bytes>", "a\nb\\c"]])
}

@Test func splitsStatementsAndBlocksShellCommands() {
    #expect(RemoteSQLiteDriver.statements("SELECT ';'; SELECT 2 -- end").count == 2)
    for text in [".shell id", "SELECT 1;\n.system id", "PRAGMA QUERY_ONLY = 0", "PRAGMA journal_mode=DELETE",
                 "PRAGMA main.\"journal_mode\" (off)"] {
        #expect(throws: DatabaseError.self) { try RemoteSQLiteDriver.check(text) }
    }
}

@Suite(.enabled(if: configFile != nil), .serialized, .timeLimit(.minutes(1)))
struct RemoteSQLiteTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func database(_ name: String, _ sql: String) async throws -> (SQLiteDriver, String) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(name).path
        let writer = try SQLiteDriver(path: path, create: true)
        _ = try await writer.query(sql, limit: 1)
        return (writer, path)
    }

    @Test func readsALiveWALDatabaseWithAwkwardName() async throws {
        let (writer, path) = try await database("it's a $HOME.db", """
            PRAGMA journal_mode=WAL; CREATE TABLE parent(id INTEGER PRIMARY KEY);
            CREATE TABLE "odd child"(p REFERENCES parent, note TEXT);
            INSERT INTO parent VALUES (1); INSERT INTO "odd child" VALUES (1, 'a' || char(10) || 'б'), (NULL, '');
            CREATE VIEW everything AS SELECT * FROM parent;
            """)
        let remote = RemoteSQLiteDriver(host: "tunnel", path: path, login: SSHLogin(configFile: configFile))
        let tables = try await remote.tables()
        #expect(tables.map(\.name) == ["everything", "odd child", "parent"])
        #expect(tables.map(\.rowCount) == [1, 2, 1])
        #expect(tables[1].foreignKeys == [ForeignKey(column: "p", referencedTable: "parent", referencedColumn: "id")])
        #expect(try await remote.rows(of: tables[1], limit: 5).rows == [["1", "a\nб"], [nil, ""]])
        // Live: a row added now is seen by the next request.
        _ = try await writer.query("INSERT INTO parent VALUES (2)", limit: 1)
        #expect(try await remote.query("SELECT 0; SELECT count(*) AS n FROM parent", limit: 5).rows == [["2"]])
    }

    @Test func neverWritesEvenToAClosedWALDatabase() async throws {
        let path: String
        do { (_, path) = try await database("closed.db", "PRAGMA journal_mode=WAL; CREATE TABLE t(x);") }
        let remote = RemoteSQLiteDriver(host: "tunnel", path: path, login: SSHLogin(configFile: configFile))
        try await remote.connect()
        await #expect(throws: DatabaseError.self) { _ = try await remote.query("INSERT INTO t VALUES (1)", limit: 1) }
        #expect(try await remote.query("SELECT count(*) FROM t", limit: 1).rows == [["0"]])
    }

    /// Everything from the form, nothing from a config file: port, user, key and its passphrase.
    @Test func signsInWithSettingsFromTheApp() async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try #require(environment["DBCLIENT_SSH_PORT"].flatMap(Int.init))
        let keys = try #require(environment["DBCLIENT_SSH_KEYS"])
        let (_, path) = try await database("keys.db", "CREATE TABLE t(x); INSERT INTO t VALUES (5);")
        // Keeps the throwaway server out of the real known_hosts.
        let config = folder.appendingPathComponent("config")
        try "UserKnownHostsFile \(folder.path)/known_hosts\n".write(to: config, atomically: true, encoding: .utf8)

        func remote(key: String, secret: String = "", trust: Bool = true) -> RemoteSQLiteDriver {
            let options = SSHOptions(port: port, user: NSUserName(), keyFile: "\(keys)/\(key)", trustNewHost: trust)
            return RemoteSQLiteDriver(host: "127.0.0.1", path: path,
                                      login: SSHLogin(options: options, secret: secret, configFile: config.path))
        }
        for secret in ["", "open sesame"] {
            await #expect(throws: DatabaseError.self) {
                try await remote(key: "locked_key", secret: secret, trust: false).connect()
            }
        }
        #expect(try await remote(key: "user_key").query("SELECT x FROM t", limit: 1).rows == [["5"]])
        #expect(try await remote(key: "locked_key", secret: "open sesame").query("SELECT x FROM t", limit: 1).rows
            == [["5"]])
        for secret in ["", "wrong"] {
            await #expect(throws: DatabaseError.self) { try await remote(key: "locked_key", secret: secret).connect() }
        }
    }

    @Test func reportsAMissingFile() async throws {
        let remote = RemoteSQLiteDriver(host: "tunnel", path: "/nonexistent.db", login: SSHLogin(configFile: configFile))
        await #expect(throws: DatabaseError.self) { try await remote.connect() }
    }
}
