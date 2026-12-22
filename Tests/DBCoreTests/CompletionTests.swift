import Foundation
import Testing
@testable import DBCore

@Suite struct CompletionTests {
    private let tables = [
        TableInfo(name: "orders", rowCount: 1, byteSize: nil,
                  columns: [Column("id", "integer"), Column("status", "text"), Column("customer_id", "integer")]),
        TableInfo(name: "customers", rowCount: 1, byteSize: nil, columns: [Column("id", "integer"), Column("Full Name", "text")]),
        TableInfo(name: "audit.Log", rowCount: 1, byteSize: nil, columns: [Column("at", "text")],
                  sqlName: "\"audit\".\"Log\"")
    ]

    /// `|` marks the cursor.
    private func suggest(_ marked: String, engine: Engine = .sqlite, requested: Bool = false) -> Completion? {
        let cursor = (marked as NSString).range(of: "|").location
        return Completion.suggest(in: marked.replacingOccurrences(of: "|", with: ""), cursor: cursor,
                                  tables: tables, engine: engine, requested: requested)
    }

    private func labels(_ marked: String, requested: Bool = false) -> [String] {
        suggest(marked, requested: requested)?.items.map(\.label) ?? []
    }

    @Test func keywordsFollowTheTypedCase() {
        #expect(labels("sel|").first == "select")
        #expect(labels("SEL|").first == "SELECT")
    }

    @Test func tablesAfterFrom() {
        #expect(labels("SELECT * FROM ord|") == ["orders"])
        #expect(labels("SELECT * FROM |", requested: true) == ["orders", "customers", "audit.Log"])
        #expect(suggest("SELECT * FROM |") == nil)
    }

    @Test func columnsOfTheTablesInTheStatement() {
        #expect(labels("SELECT sta| FROM orders") == ["status"])
        #expect(labels("SELECT * FROM customers; SELECT cust| FROM orders").first == "customer_id")
    }

    @Test func columnsAfterAnAliasOrATableName() {
        #expect(labels("SELECT o.| FROM orders o") == ["id", "status", "customer_id"])
        #expect(labels("SELECT c.fu| FROM orders AS o JOIN customers AS c ON c.id = o.customer_id") == ["Full Name"])
        #expect(labels("SELECT * FROM orders WHERE orders.st|") == ["status", "customer_id"])
        #expect(labels("SELECT a.|, b.id FROM orders a, customers b") == ["id", "status", "customer_id"])
    }

    @Test func aKeywordIsNotAnAlias() {
        #expect(!labels("SELECT * FROM orders WHERE whe|").contains("orders"))
        #expect(labels("SELECT * FROM orders where i|").contains("id"))
    }

    @Test func namesAreQuotedWhenNeeded() {
        #expect(suggest("SELECT c.fu| FROM customers c")?.items.first?.insert == "\"Full Name\"")
        #expect(suggest("SELECT * FROM Lo|", engine: .postgres)?.items.first?.insert == "\"audit\".\"Log\"")
        #expect(suggest("SELECT * FROM audit.|")?.items.first?.insert == "Log")
    }

    @Test func nothingInsideStringsCommentsOrNumbers() {
        #expect(suggest("SELECT 'sel|'") == nil)
        #expect(suggest("SELECT 'sel|") == nil)
        #expect(suggest("-- sel|") == nil)
        #expect(suggest("/* sel| */") == nil)
        #expect(suggest("SELECT 12|") == nil)
    }

    @Test func aFinishedWordClosesTheList() {
        #expect(suggest("SELECT * FROM orders|") == nil)
        #expect(suggest("redis|", engine: .redis) == nil)
    }

    @Test func aFinishedKeywordIsLeftAlone() {
        #expect(suggest("SELECT * FROM orders WHERE id = 1 or|") == nil)
        #expect(labels("SELECT * FROM orders WHERE id = 1 or|", requested: true).contains("orders"))
    }

    @Test func replacesOnlyTheTypedPart() {
        #expect(suggest("SELECT * FROM cus|")?.range == NSRange(location: 14, length: 3))
    }
}
