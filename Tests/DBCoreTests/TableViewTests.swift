import Foundation
import Testing
@testable import DBCore

@Suite struct TableViewTests {
    private let rows: [[String?]] = [["1", "JOHNNY", "Lollobrigida"], ["2", "Matthew", "Johansson"], ["3", nil, "John"]]

    private func search(_ text: String, _ change: (inout GridSearch) -> Void = { _ in }) -> [Int] {
        var search = GridSearch()
        search.text = text
        change(&search)
        return search.matches(in: rows).map { $0.row * 10 + $0.column }
    }

    @Test func findsTextInAnyColumn() {
        #expect(search("joh") == [1, 12, 22])
        #expect(search("Joh") { $0.matchesCase = true } == [12, 22])
        #expect(search("john") { $0.wholeWord = true } == [22])
        #expect(search("^j.*y$") { $0.isRegex = true } == [1])
        #expect(search("(") { $0.isRegex = true } == [])
        #expect(search("(") == [])
        #expect(search("") == [])
    }

    @Test func headerClicksCycleThroughTheOrders() {
        var page = Page(offset: 400)
        page.toggleSort("a")
        #expect(page.sort == Page.Sort(column: "a", ascending: true) && page.offset == 0)
        page.toggleSort("a")
        #expect(page.sort?.ascending == false)
        page.toggleSort("a")
        #expect(page.sort == nil)
    }

    @Test func readsPagesInOrder() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let driver = try SQLiteDriver(path: path, create: true)
        _ = try await driver.query("""
            CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT);
            INSERT INTO t VALUES (1, 'b'), (2, 'a'), (3, 'b'), (4, 'a'), (5, 'c');
            """, limit: 1)
        let table = try #require(try await driver.tables().first)
        func ids(_ page: Page) async throws -> ([String], Bool) {
            let result = try await driver.rows(of: table, page: page)
            return (result.rows.map { $0[0] ?? "" }, result.isTruncated)
        }
        #expect(try await ids(Page(limit: 2)) == (["1", "2"], true))
        #expect(try await ids(Page(offset: 4, limit: 2)) == (["5"], false))
        let byName = Page.Sort(column: "name", ascending: true)
        #expect(try await ids(Page(limit: 3, sort: byName)).0 == ["2", "4", "1"])
        #expect(try await ids(Page(offset: 3, limit: 3, sort: byName)).0 == ["3", "5"])
    }
}

@Suite struct DefinitionTests {
    private func database() async throws -> SQLiteDriver {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let driver = try SQLiteDriver(path: path, create: true)
        _ = try await driver.query("""
            CREATE TABLE t(id INTEGER PRIMARY KEY, note TEXT);
            CREATE INDEX t_note ON t(note);
            INSERT INTO t VALUES (1, 'it''s'), (2, NULL);
            """, limit: 1)
        return driver
    }

    @Test func showsTheTableAndItsIndexes() async throws {
        let driver = try await database()
        let table = try #require(try await driver.tables().first)
        #expect(try await driver.definition(of: table)
            == "CREATE TABLE t(id INTEGER PRIMARY KEY, note TEXT);\n\nCREATE INDEX t_note ON t(note);")
    }

    @Test func exportedInsertsRebuildTheRows() async throws {
        let driver = try await database()
        let table = try #require(try await driver.tables().first)
        let data = try await driver.rows(of: table, limit: 10)
        let script = Export.sqlInserts(data, table: table, engine: .sqlite)
        #expect(script == """
            INSERT INTO "t" ("id", "note") VALUES ('1', 'it''s');
            INSERT INTO "t" ("id", "note") VALUES ('2', NULL);

            """)
        _ = try await driver.query("DELETE FROM t;" + script, limit: 1)
        #expect(try await driver.query("SELECT * FROM t ORDER BY id", limit: 10).rows == data.rows)
    }
}
