import Foundation

/// Places tables for the relationship diagram: referenced tables on the left, the ones pointing at them to the right.
public struct SchemaLayout: Equatable, Sendable {
    public struct Link: Hashable, Sendable {
        public let table: String
        public let column: String
        public let referencedTable: String
        public let referencedColumn: String
    }

    /// Table names column by column, left to right, each column top to bottom.
    public let levels: [[String]]
    public let links: [Link]

    public init(tables: [TableInfo]) {
        // SQLite matches identifiers without regard to case.
        let byName = Dictionary(tables.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let links = tables.flatMap { table in
            table.foreignKeys.compactMap { key -> Link? in
                guard let parent = byName[key.referencedTable.lowercased()] else { return nil }
                return Link(table: table.name, column: key.column, referencedTable: parent.name,
                            referencedColumn: key.referencedColumn)
            }
        }
        let parents = Dictionary(grouping: links.filter { $0.table != $0.referencedTable }, by: \.table)
            .mapValues { Set($0.map(\.referencedTable)) }

        var depth: [String: Int] = [:]
        var visiting: Set<String> = []
        func level(of name: String) -> Int {
            if let known = depth[name] { return known }
            // A cycle of references: stop here so that the walk ends.
            guard visiting.insert(name).inserted else { return 0 }
            let value = (parents[name] ?? []).sorted().map { level(of: $0) + 1 }.max() ?? 0
            visiting.remove(name)
            depth[name] = value
            return value
        }
        let names = tables.map(\.name).sorted()
        names.forEach { _ = level(of: $0) }

        var levels: [[String]] = []
        var row: [String: Int] = [:]
        for index in 0...(depth.values.max() ?? 0) {
            // Next to the tables they point at, so that lines cross less.
            func weight(_ name: String) -> Double {
                let rows = (parents[name] ?? []).compactMap { row[$0] }
                if rows.isEmpty { return links.contains { $0.referencedTable == name } ? 0 : .greatestFiniteMagnitude }
                return Double(rows.reduce(0, +)) / Double(rows.count)
            }
            let column = names.filter { depth[$0] == index }.sorted { (weight($0), $0) < (weight($1), $1) }
            for (position, name) in column.enumerated() { row[name] = position }
            if !column.isEmpty { levels.append(column) }
        }
        self.levels = levels
        self.links = links
    }
}
