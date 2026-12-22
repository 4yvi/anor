import Foundation

/// Which part of a table to read, and in what order.
public struct Page: Hashable, Sendable {
    public struct Sort: Hashable, Sendable {
        public var column: String
        public var ascending: Bool

        public init(column: String, ascending: Bool) {
            self.column = column
            self.ascending = ascending
        }
    }

    public static let sizes = [100, 200, 500, 1_000, 10_000]

    public var offset: Int
    public var limit: Int
    public var sort: Sort?

    public init(offset: Int = 0, limit: Int = 200, sort: Sort? = nil) {
        self.offset = offset
        self.limit = limit
        self.sort = sort
    }

    /// A click on a header: ascending, then descending, then the table's own order. Sorting starts over.
    public mutating func toggleSort(_ column: String) {
        offset = 0
        sort = if sort?.column != column {
            Sort(column: column, ascending: true)
        } else if sort?.ascending == true {
            Sort(column: column, ascending: false)
        } else {
            nil
        }
    }

    /// The SQL that follows `SELECT * FROM name`, asking for one row more than shown to tell whether more exist.
    /// The primary key breaks ties, so that pages do not overlap.
    func clause(keys: [String], engine: Engine = .sqlite) -> String {
        var order: [String] = []
        if let sort { order.append(engine.quote(sort.column) + (sort.ascending ? "" : " DESC")) }
        order += keys.filter { $0 != sort?.column }.map(engine.quote)
        let ordered = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ")
        let fetch = limit < Int.max ? limit + 1 : limit
        return ordered + " LIMIT \(fetch)" + (offset > 0 ? " OFFSET \(offset)" : "")
    }
}

/// Looking for text in the loaded rows.
public struct GridSearch: Equatable, Sendable {
    public var text = ""
    public var matchesCase = false
    public var isRegex = false
    public var wholeWord = false
    /// Show only the rows with a match.
    public var filtersRows = true

    public init() {}

    /// Cells that match, row by row. An unfinished regular expression matches nothing.
    public func matches(in rows: [[String?]]) -> [CellRef] {
        guard !text.isEmpty else { return [] }
        var pattern = isRegex ? text : NSRegularExpression.escapedPattern(for: text)
        if wholeWord { pattern = #"(?<![\p{L}\p{N}_])(?:"# + pattern + #")(?![\p{L}\p{N}_])"# }
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: matchesCase ? [] : .caseInsensitive) else { return [] }
        var found: [CellRef] = []
        for (row, values) in rows.enumerated() {
            for (column, value) in values.enumerated() {
                guard let value else { continue }
                if regex.firstMatch(in: value, range: NSRange(location: 0, length: (value as NSString).length)) != nil {
                    found.append(CellRef(row: row, column: column))
                }
            }
        }
        return found
    }
}

/// The order of the tables on the database overview.
public struct TableOrder: Hashable, Sendable {
    public enum Key: Sendable { case name, rows, columns, data, indexes, size }

    public var key: Key
    public var ascending: Bool

    public init(key: Key = .rows, ascending: Bool = false) {
        self.key = key
        self.ascending = ascending
    }

    /// A click on a header. Names start from A, numbers from the largest; a second click reverses.
    public mutating func toggle(_ clicked: Key) {
        ascending = key == clicked ? !ascending : clicked == .name
        key = clicked
    }

    /// Unknown counts and sizes stay at the end either way; equal values go by name.
    public func sorted(_ tables: [TableInfo]) -> [TableInfo] {
        tables.sorted { first, second in
            let byName = first.name.localizedStandardCompare(second.name) == .orderedAscending
            let values: (Int?, Int?)
            switch key {
            case .name: return ascending ? byName : second.name.localizedStandardCompare(first.name) == .orderedAscending
            case .rows: values = (first.rowCount, second.rowCount)
            case .columns: values = (first.columns.count, second.columns.count)
            case .data: values = (first.byteSize, second.byteSize)
            case .indexes: values = (first.indexByteSize, second.indexByteSize)
            case .size: values = (first.totalByteSize, second.totalByteSize)
            }
            return switch values {
            case let (a?, b?) where a != b: ascending ? a < b : a > b
            case (_?, nil): true
            case (nil, _?): false
            default: byName
            }
        }
    }
}
