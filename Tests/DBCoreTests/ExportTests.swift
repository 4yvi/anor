import Foundation
import Testing
@testable import DBCore

private let sample = ResultSet(columns: [Column("a", "text"), Column("b", "text")],
                               rows: [["x,y", nil], ["say \"hi\"", ""], ["line\r\nbreak", "плюс"]])

@Test func csvQuotesAndKeepsNullDistinctFromEmpty() {
    #expect(Export.csv(sample) == "a,b\r\n\"x,y\",\r\n\"say \"\"hi\"\"\",\"\"\r\n\"line\r\nbreak\",плюс\r\n")
}

@Test func jsonKeepsNull() throws {
    let objects = try #require(JSONSerialization.jsonObject(with: Export.json(sample)) as? [[String: Any]])
    #expect(objects.count == 3)
    #expect(objects[0]["b"] is NSNull)
    #expect(objects[1]["b"] as? String == "")
}

@Test func demoRowsMatchColumns() {
    for table in Engine.allCases.flatMap(DemoDriver.tableList(for:)) {
        let result = DemoDriver.rows(of: table, limit: 50)
        #expect(result.rows.count == min(50, table.rowCount ?? 0))
        #expect(result.columns == table.columns)
        #expect(result.rows.allSatisfy { $0.count == table.columns.count })
    }
}
