import Foundation
import Testing
@testable import DBCore

private func table(_ name: String, references: [String] = []) -> TableInfo {
    TableInfo(name: name, rowCount: 0, byteSize: nil, columns: [Column("id", "integer", primaryKey: true)],
              foreignKeys: references.map { ForeignKey(column: "id", referencedTable: $0, referencedColumn: "id") })
}

@Test func referencedTablesComeFirst() {
    let layout = SchemaLayout(tables: [table("reviews", references: ["Books"]), table("books", references: ["authors"]),
                                       table("authors"), table("lonely")])
    #expect(layout.levels == [["authors", "lonely"], ["books"], ["reviews"]])
    #expect(layout.links.map(\.referencedTable).sorted() == ["authors", "books"])
}

@Test func cyclesSelfReferencesAndUnknownTargetsEnd() {
    let layout = SchemaLayout(tables: [table("a", references: ["b", "a", "gone"]), table("b", references: ["a"])])
    #expect(layout.levels.flatMap { $0 }.sorted() == ["a", "b"])
    #expect(layout.links.count == 3)
    #expect(SchemaLayout(tables: []).levels.isEmpty)
}

@Test func sqliteReportsForeignKeys() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db").path
    let driver = try SQLiteDriver(path: path, create: true)
    _ = try await driver.query("""
        CREATE TABLE parent(key INTEGER PRIMARY KEY);
        CREATE TABLE child(a INTEGER REFERENCES parent, b INTEGER REFERENCES Parent(key));
        """, limit: 0)
    let child = try #require(try await driver.tables().first { $0.name == "child" })
    #expect(child.foreignKeys.map(\.column).sorted() == ["a", "b"])
    // `REFERENCES parent` without a column means its primary key.
    #expect(child.foreignKeys.allSatisfy { $0.referencedColumn == "key" })
}

@Test func sampleReferencesPointAtExistingRows() throws {
    for engine in Engine.allCases {
        let tables = DemoDriver.tableList(for: engine)
        for table in tables {
            for key in table.foreignKeys {
                let parent = try #require(tables.first { $0.name == key.referencedTable })
                let ids = Set(DemoDriver.rows(of: parent).rows.compactMap { $0[0] })
                let index = try #require(table.columns.firstIndex { $0.name == key.column })
                #expect(DemoDriver.rows(of: table, limit: 500).rows.allSatisfy { ids.contains($0[index] ?? "") })
            }
        }
    }
}
