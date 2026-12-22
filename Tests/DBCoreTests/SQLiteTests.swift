import Foundation
import Testing
@testable import DBCore

private func temporaryDatabase(_ sql: String) async throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db").path
    let driver = try SQLiteDriver(path: path, create: true)
    _ = try await driver.query(sql, limit: 0)
    return path
}

private let schema = """
CREATE TABLE "odd ""name" (id INTEGER PRIMARY KEY, note TEXT, data BLOB);
INSERT INTO "odd ""name" VALUES (1, NULL, x'0102'), (2, '', NULL), (3, 'a' || char(0) || 'b', NULL);
CREATE VIEW broken AS SELECT * FROM "odd ""name";
"""

@Test func listsTablesWithCountsAndKeys() async throws {
    let driver = try SQLiteDriver(path: try await temporaryDatabase(schema))
    let tables = try await driver.tables()
    #expect(tables.map(\.name) == ["broken", "odd \"name"])
    #expect(tables[1].rowCount == 3)
    #expect(tables[1].columns.map(\.isPrimaryKey) == [true, false, false])
    let data = try await driver.rows(of: tables[1], limit: 10)
    #expect(data.rows == [["1", nil, "<blob 2 bytes>"], ["2", "", nil], ["3", "a\0b", nil]])
    #expect(data.columns.first?.isPrimaryKey == true)
}

@Test func returnsLastResultAndMarksTruncation() async throws {
    let driver = try SQLiteDriver(path: try await temporaryDatabase(schema))
    let result = try await driver.query("SELECT 1; SELECT id FROM \"odd \"\"name\"; -- done", limit: 2)
    #expect(result.rows == [["1"], ["2"]])
    #expect(result.isTruncated)
}

@Test func readOnlyByDefaultAndWritableOnRequest() async throws {
    let path = try await temporaryDatabase(schema)
    let reader = try SQLiteDriver(path: path)
    await #expect(throws: DatabaseError.self) {
        _ = try await reader.query("DELETE FROM \"odd \"\"name\"", limit: 10)
    }
    let writer = try SQLiteDriver(path: path, writable: true)
    let result = try await writer.query("DELETE FROM \"odd \"\"name\" WHERE id > 1 RETURNING id", limit: 1)
    #expect(result.changedRows == 2)
}

@Test func rejectsMissingAndForeignFiles() async throws {
    #expect(throws: DatabaseError.self) { _ = try SQLiteDriver(path: "/nonexistent/nothing.db") }
    let text = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
    try Data(String(repeating: "not a database ", count: 100).utf8).write(to: text)
    #expect(throws: DatabaseError.self) { _ = try SQLiteDriver(path: text.path) }
}

@Test(.timeLimit(.minutes(1))) func cancellingInterruptsARunawayQuery() async throws {
    let driver = try SQLiteDriver(path: try await temporaryDatabase(schema))
    let task = Task {
        try await driver.query("WITH RECURSIVE r(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM r) SELECT sum(x) FROM r",
                               limit: 1)
    }
    try await Task.sleep(for: .milliseconds(200))
    task.cancel()
    await #expect(throws: (any Error).self) { _ = try await task.value }
}

@Test func sampleDatabaseMatchesDemoCounts() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/sample.db")
    try await SampleDatabase.create(at: url)
    let tables = try await SQLiteDriver(path: url.path).tables()
    let expected = DemoDriver.tableList(for: .sqlite).sorted { $0.name < $1.name }
    #expect(tables.map(\.rowCount) == expected.map(\.rowCount))
}

@Test func jsonKeepsDuplicateColumnNames() throws {
    let result = ResultSet(columns: [Column("id", ""), Column("id", "")], rows: [["1", "2"]])
    let objects = try #require(JSONSerialization.jsonObject(with: Export.json(result)) as? [[String: String]])
    #expect(objects == [["id": "1", "id_2": "2"]])
}
