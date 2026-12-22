import Foundation
import Testing
@testable import DBCore

private func entry(rows: Int) -> RowCache.Entry {
    RowCache.Entry(result: ResultSet(columns: [Column("a", "")], rows: Array(repeating: ["x"], count: rows)),
                   duration: .zero)
}

@Test func keepsRecentTablesWithinTheLimit() {
    var cache = RowCache(limit: 10)
    let first = UUID()
    let second = UUID()
    cache.store(entry(rows: 4), connection: first, table: "a")
    cache.store(entry(rows: 4), connection: second, table: "a")
    #expect(cache.entry(connection: first, table: "a")?.result.rows.count == 4)
    // "a" of the second connection is now the least recently used.
    cache.store(entry(rows: 4), connection: first, table: "b")
    #expect(cache.entry(connection: second, table: "a") == nil)
    #expect(cache.entry(connection: first, table: "a") != nil)
    cache.store(entry(rows: 11), connection: first, table: "a")
    #expect(cache.entry(connection: first, table: "a") == nil)
    cache.remove(connection: first)
    #expect(cache.entry(connection: first, table: "b") == nil)
}
