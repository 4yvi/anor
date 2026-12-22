import Foundation
import Testing
@testable import DBCore

private func driver(_ sql: String) async throws -> SQLiteDriver {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    let driver = try SQLiteDriver(path: path, create: true)
    _ = try await driver.query(sql, limit: 1)
    return driver
}

private func edit(_ driver: SQLiteDriver, _ table: String, _ edits: CellEdits) async throws -> [String] {
    let info = try #require(try await driver.tables().first { $0.name == table })
    let data = try await driver.rows(of: info, limit: 100)
    return try TableEdit.statements(table: info, result: data, edits: edits, engine: .sqlite)
}

private func all(_ driver: SQLiteDriver, _ sql: String) async throws -> [[String?]] {
    try await driver.query(sql, limit: 100).rows
}

@Test func addsAndRemovesRows() async throws {
    let database = try await driver("""
        CREATE TABLE t(id INTEGER PRIMARY KEY, note TEXT DEFAULT 'new');
        INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three');
        """)
    let info = try #require(try await database.tables().first)
    let data = try await database.rows(of: info, limit: 100)
    var changes = TableChanges(loaded: data.rows.count, edits: [CellRef(row: 1, column: 1): "edited away"])
    let first = changes.addRow()
    let second = changes.addRow()
    let third = changes.addRow()
    changes.edits[CellRef(row: second, column: 1)] = "typed"
    changes.edits.updateValue(nil, forKey: CellRef(row: third, column: 1))
    changes.delete([1, first])
    #expect(changes.changedRows == 3 && changes.added == 2)
    let statements = try TableEdit.statements(table: info, result: data, changes: changes, engine: .sqlite)
    #expect(statements == [
        #"DELETE FROM "t" WHERE "id" = '2';"#,
        #"INSERT INTO "t" ("note") VALUES ('typed');"#,
        #"INSERT INTO "t" ("note") VALUES (NULL);"#
    ])
    try await database.apply(statements)
    #expect(try await all(database, "SELECT id, note FROM t ORDER BY id")
        == [["1", "one"], ["3", "three"], ["4", "typed"], ["5", nil]])
}

@Test func anUntouchedNewRowTakesTheDefaults() async throws {
    let database = try await driver("CREATE TABLE t(id INTEGER PRIMARY KEY, note TEXT DEFAULT 'new');")
    let info = try #require(try await database.tables().first)
    var changes = TableChanges()
    changes.addRow()
    let empty = ResultSet(columns: info.columns, rows: [])
    try await database.apply(try TableEdit.statements(table: info, result: empty, changes: changes, engine: .sqlite))
    #expect(try await all(database, "SELECT id, note FROM t") == [["1", "new"]])
}

@Test func revertingRestoresRows() {
    var changes = TableChanges(loaded: 2, edits: [CellRef(row: 0, column: 0): "x"])
    changes.delete([1])
    changes.addRow()
    changes.revert([0, 1, 2])
    #expect(changes.isEmpty)
}

@Test func buildsOneUpdatePerRow() throws {
    let table = TableInfo(name: "t", rowCount: 2, byteSize: nil, columns: [
        Column("id", "integer", primaryKey: true), Column("a\"b", "text"), Column("note", "text")
    ], foreignKeys: [], sqlName: "\"s\".\"t\"")
    let result = ResultSet(columns: table.columns, rows: [["1", "x", nil], ["2", "y", "z"]])
    let edits: CellEdits = [CellRef(row: 1, column: 2): String?.none, CellRef(row: 1, column: 1): "it's",
                            CellRef(row: 0, column: 2): #"a\b"#]
    #expect(try TableEdit.statements(table: table, result: result, edits: edits, engine: .postgres) == [
        #"UPDATE "s"."t" SET "note" = E'a\\b' WHERE "id" = '1';"#,
        #"UPDATE "s"."t" SET "a""b" = 'it''s', "note" = NULL WHERE "id" = '2';"#
    ])
}

@Test func tablesWithoutAUsableKeyAreNotEditable() {
    var table = TableInfo(name: "t", rowCount: 1, byteSize: nil, columns: [Column("a", "text")], foreignKeys: [])
    #expect(TableEdit.obstacle(table: table, result: ResultSet(columns: table.columns, rows: [["1"]])) != nil)
    table.columns = [Column("a", "blob", primaryKey: true)]
    #expect(TableEdit.obstacle(table: table, result: ResultSet(columns: table.columns, rows: [["<blob 2 bytes>"]])) != nil)
}

@Test func savesEditsIncludingKeysWithoutAType() async throws {
    let database = try await driver("""
        CREATE TABLE t(a, b INTEGER, note TEXT, PRIMARY KEY (a, b));
        INSERT INTO t VALUES (1, 1, 'one'), ('1', 2, 'text key');
        """)
    let statements = try await edit(database, "t", [CellRef(row: 0, column: 2): "first",
                                                    CellRef(row: 1, column: 1): "3"])
    // The key '1' is text in a column without a type, so it is written as a number and matches nothing:
    // the whole change is refused instead of hitting another row.
    await #expect(throws: DatabaseError.self) { try await database.apply(statements) }
    #expect(try await all(database, "SELECT note, b FROM t ORDER BY b") == [["one", "1"], ["text key", "2"]])

    let first = try await edit(database, "t", [CellRef(row: 0, column: 2): "first"])
    try await database.apply(first)
    #expect(try await all(database, "SELECT note FROM t ORDER BY b") == [["first"], ["text key"]])
}

@Test func refusedChangesLeaveNothingBehind() async throws {
    let database = try await driver("""
        CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE c(id INTEGER PRIMARY KEY, p INTEGER REFERENCES p);
        INSERT INTO p VALUES (1, 'a'), (2, 'b'); INSERT INTO c VALUES (1, 1);
        """)
    for bad in [CellRef(row: 1, column: 1), CellRef(row: 1, column: 0)] {
        let value: String? = bad.column == 1 ? nil : "1"
        let statements = try await edit(database, "p", [CellRef(row: 0, column: 1): "changed", bad: value])
        await #expect(throws: DatabaseError.self) { try await database.apply(statements) }
    }
    let dangling = try await edit(database, "c", [CellRef(row: 0, column: 1): "99"])
    await #expect(throws: DatabaseError.self) { try await database.apply(dangling) }
    #expect(try await all(database, "SELECT name FROM p ORDER BY id") == [["a"], ["b"]])
    #expect(try await all(database, "SELECT p FROM c") == [["1"]])
}
