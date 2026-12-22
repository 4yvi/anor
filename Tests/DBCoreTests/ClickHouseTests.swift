import Foundation
import Testing
@testable import DBCore

@Suite struct ClickHouseFormatTests {
    @Test func hasHintsOfItsOwn() {
        let examples = ConsoleLanguage.sql.cheatSheet(for: .clickhouse).map(\.example)
        #expect(examples.contains { $0.hasPrefix("ALTER TABLE table UPDATE") })
        #expect(!examples.contains { $0.hasPrefix("UPDATE ") })
        #expect(ConsoleLanguage.sql.keywords(for: .clickhouse).contains("prewhere"))
        #expect(ConsoleLanguage.sql.cheatSheet(for: .sqlite).contains { $0.example.hasPrefix("PRAGMA") })
        #expect(ConsoleLanguage.sql.cheatSheet(for: .mysql).contains { $0.example == "SHOW TABLES;" })
        #expect(!ConsoleLanguage.sql.cheatSheet(for: .postgres).contains { $0.example == "SHOW TABLES;" })
        #expect(!ConsoleLanguage.sql.keywords(for: .mysql).contains("prewhere"))
    }

    @Test func readsTabSeparatedValues() {
        #expect(ClickHouseDriver.fields("a\\tb\\\\c\t\\N\t\\\\N\t\t[1,2]") == ["a\tb\\c", nil, "\\N", "", "[1,2]"])
    }
}

/// Needs a server started by `scripts/test-clickhouse.sh`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DBCLIENT_CH_PORT"] != nil))
struct ClickHouseTests {
    private let environment = ProcessInfo.processInfo.environment

    private func driver(writable: Bool = false, user: String = "tester", password: String = "secret pass",
                        tls: TLSMode = .off) -> ClickHouseDriver {
        let port = environment[tls == .off ? "DBCLIENT_CH_PORT" : "DBCLIENT_CH_TLS_PORT"] ?? ""
        let settings = ServerSettings(host: "127.0.0.1", port: Int(port) ?? 0, database: "shop", user: user, tls: tls)
        return ClickHouseDriver(settings: settings, password: password, writable: writable)
    }

    private func prepare() async throws -> ClickHouseDriver {
        let writer = driver(writable: true)
        for statement in [
            "DROP TABLE IF EXISTS `order`",
            """
            CREATE TABLE `order` (id UInt64, note Nullable(String), tags Array(String), price Decimal(8,2))
            ENGINE = MergeTree ORDER BY id
            """,
            """
            INSERT INTO `order` VALUES (2, NULL, [], 1.5), (1, 'back\\\\slash\\tand tab', ['a','b'], 10),
            (3, 'Анна', ['c'], 0)
            """
        ] {
            _ = try await writer.query(statement, limit: 1)
        }
        return writer
    }

    private func order(_ driver: ClickHouseDriver) async throws -> TableInfo {
        try #require(try await driver.tables().first { $0.name == "order" })
    }

    @Test func describesTheSchema() async throws {
        let driver = try await prepare()
        let table = try await order(driver)
        #expect(table.rowCount == 3 && (table.byteSize ?? 0) > 0 && (table.indexByteSize ?? 0) > 0)
        #expect(table.columns.map(\.type) == ["UInt64", "Nullable(String)", "Array(String)", "Decimal(8, 2)"])
    }

    @Test func readsPagesInTheOrderOfTheTable() async throws {
        let driver = try await prepare()
        let table = try await order(driver)
        let first = try await driver.rows(of: table, page: Page(limit: 2))
        #expect(first.rows == [["1", "back\\slash\tand tab", "['a','b']", "10"], ["2", nil, "[]", "1.5"]])
        #expect(first.isTruncated)
        let sorted = try await driver.rows(of: table, page: Page(offset: 2, sort: .init(column: "price", ascending: false)))
        #expect(sorted.rows.map { $0[0] } == ["3"] && !sorted.isTruncated)
    }

    @Test func exportedInsertsRebuildTheRows() async throws {
        let writer = try await prepare()
        let table = try await order(writer)
        let data = try await writer.query("SELECT id, note FROM `order` ORDER BY id", limit: 10)
        let script = Export.sqlInserts(data, table: table, engine: .clickhouse)
        _ = try await writer.query("TRUNCATE TABLE `order`", limit: 1)
        // One statement per request.
        for statement in script.split(separator: "\n") { _ = try await writer.query(String(statement), limit: 1) }
        #expect(try await writer.query("SELECT id, note FROM `order` ORDER BY id", limit: 10).rows == data.rows)
    }

    @Test func refusesToWriteUnlessAsked() async throws {
        _ = try await prepare()
        let reader = driver()
        for statement in ["TRUNCATE TABLE `order`", "CREATE TABLE nope (a Int8) ENGINE = Memory",
                          "INSERT INTO `order` (id) VALUES (9)"] {
            await #expect(throws: DatabaseError.self) { _ = try await reader.query(statement, limit: 1) }
        }
        // Asking to lift the guard is refused, and the statement is not repeated without it.
        for statement in ["SELECT 1 SETTINGS readonly = 0", "TRUNCATE TABLE `order` SETTINGS readonly = 0"] {
            await #expect(throws: DatabaseError.self) { _ = try await reader.query(statement, limit: 1) }
        }
        #expect(try await reader.query("SELECT count() FROM `order`", limit: 1).rows == [["3"]])
    }

    @Test func showsDefinitionsFormatsAndErrors() async throws {
        let driver = try await prepare()
        let script = try await driver.definition(of: try await order(driver))
        #expect(script.hasPrefix("CREATE TABLE shop.") && script.contains("ORDER BY id"), "\(script)")
        let json = try await driver.query("SELECT 1 AS a FORMAT JSONEachRow", limit: 10)
        #expect(json.columns.map(\.name) == ["JSONEachRow"] && json.rows == [["{\"a\":1}"]])
        await #expect(throws: DatabaseError.self) { _ = try await driver.query("SELEC 1", limit: 1) }
        let empty = try await driver.query("SELECT id FROM `order` WHERE id = 0", limit: 10)
        #expect(empty.rows.isEmpty)
        let many = try await driver.query("SELECT number FROM system.numbers LIMIT 100000", limit: 2)
        #expect(many.rows == [["0"], ["1"]] && many.isTruncated)
        #expect(try await driver.query("SELECT 1 + 1", limit: 1).rows == [["2"]])
    }

    @Test func cancellingStopsARunningQuery() async throws {
        let driver = driver()
        try await driver.connect()
        let started = Date()
        let task = Task { try await driver.query("SELECT sleepEachRow(1) FROM numbers(30) SETTINGS max_block_size = 1", limit: 100) }
        try await Task.sleep(for: .milliseconds(700))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func checksThePasswordAndTheCertificate() async throws {
        await #expect(throws: DatabaseError.self) { try await self.driver(password: "wrong").connect() }
        if environment["DBCLIENT_CH_TLS_PORT"] != nil {
            #expect(try await driver(tls: .required).query("SELECT 1", limit: 1).rows == [["1"]])
            // The server's certificate is self-signed.
            await #expect(throws: DatabaseError.self) { try await self.driver(tls: .verified).connect() }
        }
    }
}
