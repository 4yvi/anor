import Foundation
import Testing
@testable import DBCore

/// Needs a server started by `scripts/test-mysql.sh`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DBCLIENT_MYSQL_PORT"] != nil))
struct MySQLTests {
    private let environment = ProcessInfo.processInfo.environment

    private func settings(user: String = "tester", tls: TLSMode = .required) -> ServerSettings {
        ServerSettings(host: "127.0.0.1", port: Int(environment["DBCLIENT_MYSQL_PORT"] ?? "") ?? 0,
                       database: "shop", user: user, tls: tls)
    }

    private func driver(writable: Bool = false, user: String = "tester", password: String = "secret pass",
                        tls: TLSMode = .required) -> MySQLDriver {
        MySQLDriver(settings: settings(user: user, tls: tls), password: password, writable: writable)
    }

    private func prepare() async throws -> MySQLDriver {
        let writer = driver(writable: true)
        _ = try await writer.query("""
            DROP VIEW IF EXISTS recent;
            DROP TABLE IF EXISTS `order`, people;
            CREATE TABLE people (id int AUTO_INCREMENT PRIMARY KEY, name varchar(100));
            CREATE TABLE `order` (id int AUTO_INCREMENT PRIMARY KEY, person int, note text,
                price decimal(8,2) DEFAULT 1.50, raw varbinary(16), flag bit(1), placed datetime,
                INDEX by_note (note(20)), FOREIGN KEY (person) REFERENCES people (id));
            CREATE VIEW recent AS SELECT id FROM `order`;
            INSERT INTO people (name) VALUES ('Анна'), ('O''Brien');
            INSERT INTO `order` (person, note, raw, flag, placed)
                VALUES (1, 'back\\\\slash', X'00FF', b'1', '2026-01-02 03:04:05'), (2, NULL, 'plain', b'0', NULL);
            """, limit: 0)
        return writer
    }

    private func orders(_ driver: MySQLDriver) async throws -> TableInfo {
        try #require(try await driver.tables().first { $0.name == "order" })
    }

    @Test func describesTheSchema() async throws {
        let driver = try await prepare()
        let tables = try await driver.tables()
        #expect(tables.map(\.name) == ["order", "people", "recent"])
        let order = tables[0]
        #expect(order.rowCount == 2 && !order.isEstimate)
        #expect((order.byteSize ?? 0) > 0 && (order.indexByteSize ?? 0) > 0)
        #expect(order.columns.first?.isPrimaryKey == true)
        #expect(order.columns.first { $0.name == "price" }?.type == "decimal(8,2)")
        #expect(order.foreignKeys == [ForeignKey(column: "person", referencedTable: "people", referencedColumn: "id")])
        #expect(tables[2].rowCount == nil && tables[2].byteSize == nil)
    }

    @Test func readsEveryValueAsText() async throws {
        let driver = try await prepare()
        let result = try await driver.rows(of: try await orders(driver), page: Page())
        #expect(result.columns.map(\.name) == ["id", "person", "note", "price", "raw", "flag", "placed"])
        #expect(result.rows[0] == ["1", "1", "back\\slash", "1.50", "<blob 2 bytes>", "1", "2026-01-02 03:04:05"])
        #expect(result.rows[1] == ["2", "2", nil, "1.50", "plain", "0", nil])
        let empty = try await driver.query("SELECT name FROM people WHERE id < 0", limit: 10)
        #expect(empty.columns.map(\.name) == ["name"] && empty.rows.isEmpty)
    }

    @Test func pagesAndSorts() async throws {
        let driver = try await prepare()
        let page = Page(offset: 1, limit: 1, sort: .init(column: "note", ascending: false))
        let result = try await driver.rows(of: try await orders(driver), page: page)
        #expect(result.rows.map { $0[0] } == ["2"] && !result.isTruncated)
    }

    @Test func appliesEditsInOneTransaction() async throws {
        let writer = try await prepare()
        let table = try await orders(writer)
        let data = try await writer.rows(of: table, page: Page())
        var changes = TableChanges(loaded: data.rows.count)
        changes.edits[CellRef(row: 0, column: 2)] = .some("it's \\ here")
        // The same value again still counts as one matched row.
        changes.edits[CellRef(row: 1, column: 3)] = .some("1.50")
        changes.addRow()
        try await writer.apply(try TableEdit.statements(table: table, result: data, changes: changes, engine: .mysql))
        let after = try await writer.rows(of: table, page: Page())
        #expect(after.rows.count == 3 && after.rows[0][2] == "it's \\ here" && after.rows[2][3] == "1.50")

        await #expect(throws: DatabaseError.self) {
            try await writer.apply(["DELETE FROM `order` WHERE `id` = 2;", "DELETE FROM `order` WHERE `id` = 99;"])
        }
        #expect(try await writer.query("SELECT count(*) FROM `order`", limit: 1).rows == [["3"]])
    }

    @Test func exportedInsertsRebuildTheRows() async throws {
        let writer = try await prepare()
        let table = try #require(try await writer.tables().first { $0.name == "people" })
        let data = try await writer.rows(of: table, limit: 10)
        let script = Export.sqlInserts(data, table: table, engine: .mysql)
        _ = try await writer.query("SET foreign_key_checks = 0; DELETE FROM people;" + script, limit: 0)
        #expect(try await writer.rows(of: table, limit: 10).rows == data.rows)
        _ = try await writer.query("SET foreign_key_checks = 1", limit: 0)
    }

    @Test func refusesToWriteUnlessAsked() async throws {
        _ = try await prepare()
        let reader = driver()
        for statement in ["DELETE FROM `order`", "CREATE TABLE nope (id int)"] {
            await #expect(throws: DatabaseError.self) { _ = try await reader.query(statement, limit: 1) }
        }
        #expect(try await reader.query("SELECT count(*) FROM `order`", limit: 1).rows == [["2"]])
    }

    @Test func showsTheDefinition() async throws {
        let driver = try await prepare()
        #expect(try await driver.definition(of: try await orders(driver)).hasPrefix("CREATE TABLE `order` ("))
        let view = try #require(try await driver.tables().first { $0.name == "recent" })
        #expect(try await driver.definition(of: view).contains("VIEW `recent`"))
    }

    @Test func readsLargeValuesAndLimitsRows() async throws {
        let driver = driver()
        let large = try await driver.query("SELECT repeat('x', 17000000)", limit: 1)
        #expect(large.rows.first?.first??.count == 17_000_000)
        let many = try await driver.query("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3", limit: 2)
        #expect(many.rows == [["1"], ["2"]] && many.isTruncated)
    }

    @Test func cancellingStopsARunningQuery() async throws {
        let driver = driver()
        try await driver.connect()
        let started = Date()
        let task = Task { try await driver.query("SELECT sleep(30)", limit: 1) }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        _ = try? await task.value
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(try await driver.query("SELECT 1", limit: 1).rows == [["1"]])
    }

    @Test func signsInEveryWayTheServerAsks() async throws {
        for user in (environment["DBCLIENT_MYSQL_USERS"] ?? "tester").split(separator: ",").map(String.init) {
            // Without TLS first: an account not yet cached needs the sealed password then.
            for tls in [TLSMode.off, .required] {
                let driver = driver(user: user, tls: tls)
                #expect(try await driver.query("SELECT 1", limit: 1).rows == [["1"]], "\(user) \(tls)")
                await driver.close()
            }
            await #expect(throws: DatabaseError.self, "\(user)") {
                try await self.driver(user: user, password: "wrong").connect()
            }
        }
        // The server's certificate is self-signed.
        await #expect(throws: DatabaseError.self) { try await self.driver(tls: .verified).connect() }
    }
}
