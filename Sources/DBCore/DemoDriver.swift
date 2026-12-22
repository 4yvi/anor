import Foundation

/// Invented data for the design prototype and screenshots. Replaced by real drivers in stage 1.
public struct DemoDriver: DatabaseDriver {
    public let engine: Engine

    public init(engine: Engine = .sqlite) { self.engine = engine }

    public static let connections = [
        ConnectionInfo(name: "bookshop", engine: .sqlite, location: "~/demo/bookshop.db"),
        ConnectionInfo(name: "analytics", engine: .postgres, location: "db.example.com:5432",
                       isProduction: true),
        ConnectionInfo(name: "cache", engine: .redis, location: "localhost:6379"),
        ConnectionInfo(name: "catalog", engine: .mongodb, location: "localhost:27017"),
        ConnectionInfo(name: "events", engine: .clickhouse, location: "localhost:8123")
    ]

    public func tables() async throws -> [TableInfo] { Self.tableList(for: engine) }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        var result = Self.rows(of: table, limit: page.sort == nil ? page.offset + page.limit : 100_000)
        if let sort = page.sort, let index = result.columns.firstIndex(where: { $0.name == sort.column }) {
            result.rows.sort {
                let order = ($0[index] ?? "").localizedStandardCompare($1[index] ?? "")
                return order == (sort.ascending ? .orderedAscending : .orderedDescending)
            }
        }
        result.rows = Array(result.rows.dropFirst(page.offset).prefix(page.limit))
        result.isTruncated = page.offset + result.rows.count < (table.rowCount ?? 0)
        return result
    }

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        Self.rows(of: Self.tableList(for: engine)[0], limit: min(limit, 200))
    }

    public static func tableList(for engine: Engine) -> [TableInfo] {
        func table(_ name: String, _ rows: Int, _ kilobytes: Int, _ columns: [(String, String)],
                   references: [String: String] = [:]) -> TableInfo {
            TableInfo(name: name, rowCount: rows, byteSize: kilobytes * 1000,
                      columns: columns.enumerated().map { Column($1.0, $1.1, primaryKey: $0 == 0) },
                      foreignKeys: references.sorted { $0.key < $1.key }.map {
                          ForeignKey(column: $0.key, referencedTable: $0.value, referencedColumn: "id")
                      },
                      indexByteSize: engine == .redis ? nil : kilobytes * 180)
        }
        switch engine {
        case .sqlite, .mysql:
            return [
                table("orders", 12_480, 3_400, [("id", "integer"), ("customer_id", "integer"), ("status", "text"),
                                                ("total", "numeric"), ("created_at", "date"), ("note", "text")],
                      references: ["customer_id": "customers"]),
                table("customers", 2_316, 610, [("id", "integer"), ("name", "text"), ("email", "text"),
                                                ("created_at", "date")]),
                table("books", 845, 240, [("id", "integer"), ("title", "text"), ("author_id", "integer"),
                                          ("price", "numeric")], references: ["author_id": "authors"]),
                table("authors", 312, 48, [("id", "integer"), ("name", "text")]),
                table("reviews", 5_902, 1_900, [("id", "integer"), ("book_id", "integer"), ("rating", "integer"),
                                                ("note", "text")], references: ["book_id": "books"])
            ]
        case .postgres:
            return [
                table("sessions", 84_210, 22_000, [("id", "integer"), ("user_id", "integer"),
                                                   ("created_at", "date"), ("status", "text")],
                      references: ["user_id": "users"]),
                table("users", 6_730, 1_800, [("id", "integer"), ("name", "text"), ("email", "text")]),
                table("reports", 128, 96, [("id", "integer"), ("title", "text"), ("created_at", "date")])
            ]
        case .clickhouse:
            return [
                table("page_views", 98_400, 41_000, [("id", "integer"), ("url", "text"), ("created_at", "date")]),
                table("clicks", 37_050, 12_500, [("id", "integer"), ("url", "text"), ("created_at", "date")])
            ]
        case .mongodb:
            return [
                table("products", 1_204, 820, [("_id", "integer"), ("title", "text"), ("price", "numeric")]),
                table("categories", 36, 12, [("_id", "integer"), ("name", "text")])
            ]
        case .redis:
            return [
                table("session:*", 412, 180, [("key", "text"), ("status", "text")]),
                table("cart:*", 97, 64, [("key", "text"), ("total", "numeric")]),
                table("rate_limit:*", 18, 4, [("key", "text"), ("rating", "integer")])
            ]
        }
    }

    public static func rows(of table: TableInfo, limit: Int = 100_000) -> ResultSet {
        let total = table.rowCount ?? 0
        let count = max(0, min(limit, total))
        let rows = (0..<count).map { row in table.columns.map { value($0, row: row, table: table.name) } }
        return ResultSet(columns: table.columns, rows: rows, isTruncated: count < total)
    }

    private static let people = ["Ada Park", "Noor Haddad", "Kenji Mori", "Lena Vogel", "Mateo Cruz", "Iris Novak"]
    private static let titles = ["Quiet Harbor", "The Glass Orchard", "North of Noon", "Paper Lanterns"]

    private static func value(_ column: Column, row: Int, table: String) -> String? {
        let states = ["paid", "shipped", "new", "paid", "refunded"]
        // References stay inside the referenced table, whose ids start at 1000.
        switch column.name {
        case "customer_id": return String(1000 + row % 2_316)
        case "author_id": return String(1000 + row % 312)
        case "book_id": return String(1000 + row % 845)
        case "user_id": return String(1000 + row % 6_730)
        case "id", "_id": return String(1000 + row)
        case "key": return table.replacingOccurrences(of: "*", with: String(1000 + row))
        case "name": return people[row % people.count]
        case "title": return titles[row % titles.count]
        case "email": return "user\(1000 + row)@example.com"
        case "status": return states[row % states.count]
        case "total", "price": return String(format: "%.2f", Double((row * 7919) % 20_000) / 100 + 5)
        case "created_at": return String(format: "2026-%02d-%02d", row % 12 + 1, row % 28 + 1)
        case "note": return row % 9 == 0 ? nil : "leave at the door"
        case "url": return "https://example.com/page/\(row % 40)"
        case "rating": return String(row % 5 + 1)
        default: return String(1 + (row * 31) % 500)
        }
    }
}
