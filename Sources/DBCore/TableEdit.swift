import Foundation

/// A cell of a loaded result.
public struct CellRef: Hashable, Sendable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }
}

/// Values typed into the grid and not yet saved. A `nil` value means SQL NULL.
public typealias CellEdits = [CellRef: String?]

/// Everything typed, added and marked for removal in a table, not yet saved.
/// Rows are numbered as in the loaded result, and added rows follow it.
public struct TableChanges: Equatable, Sendable {
    /// The number of rows loaded; indices from here on are added rows.
    public var loaded: Int
    public var edits: CellEdits
    public private(set) var added: Int
    public private(set) var deleted: Set<Int>

    public init(loaded: Int = 0, edits: CellEdits = [:]) {
        self.loaded = loaded
        self.edits = edits
        added = 0
        deleted = []
    }

    public var isEmpty: Bool { edits.isEmpty && added == 0 && deleted.isEmpty }
    public var rowCount: Int { loaded + added }
    public func isAdded(_ row: Int) -> Bool { row >= loaded }

    /// Rows that differ from the database: added, removed or edited.
    public var changedRows: Int {
        added + deleted.count + Set(edits.keys.map(\.row).filter { $0 < loaded && !deleted.contains($0) }).count
    }

    /// Returns the index of the new row.
    @discardableResult
    public mutating func addRow() -> Int {
        added += 1
        return rowCount - 1
    }

    /// A loaded row is marked for removal and loses its edits; an added one simply goes away.
    public mutating func delete(_ rows: Set<Int>) {
        // From the end, so that earlier indices stay valid while added rows are taken out.
        for row in rows.sorted(by: >) where row >= 0 && row < rowCount {
            if isAdded(row) {
                removeAdded(row)
            } else {
                deleted.insert(row)
                edits = edits.filter { $0.key.row != row }
            }
        }
    }

    public mutating func revert(_ rows: Set<Int>) {
        for row in rows.sorted(by: >) where row >= 0 && row < rowCount {
            if isAdded(row) {
                removeAdded(row)
            } else {
                deleted.remove(row)
                edits = edits.filter { $0.key.row != row }
            }
        }
    }

    private mutating func removeAdded(_ row: Int) {
        added -= 1
        var moved = CellEdits()
        for (cell, value) in edits where cell.row != row {
            moved.updateValue(value, forKey: CellRef(row: cell.row > row ? cell.row - 1 : cell.row,
                                                     column: cell.column))
        }
        edits = moved
    }
}

/// Turns changes into `DELETE`, `UPDATE` and `INSERT` statements that find each row by its primary key.
public enum TableEdit {
    /// Why the table cannot be edited, or `nil` when it can.
    public static func obstacle(table: TableInfo, result: ResultSet) -> String? {
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        if keys.isEmpty { return "No primary key: rows cannot be told apart, so editing is off." }
        let indices = keys.compactMap { key in result.columns.firstIndex { $0.name == key } }
        if indices.count != keys.count { return "The primary key is not in the result." }
        if result.rows.contains(where: { row in indices.contains { isBlob(row[$0]) } }) {
            return "The primary key is binary, editing is not supported."
        }
        return nil
    }

    /// Binary values are shown as a placeholder and must not be written back.
    public static func isBlob(_ value: String?) -> Bool {
        value?.hasPrefix("<blob ") == true && value?.hasSuffix(" bytes>") == true
    }

    public static func statements(table: TableInfo, result: ResultSet, edits: CellEdits,
                                  engine: Engine) throws -> [String] {
        try statements(table: table, result: result, changes: TableChanges(loaded: result.rows.count, edits: edits),
                       engine: engine)
    }

    /// Removals first, so that a new row may take the key of a removed one.
    public static func statements(table: TableInfo, result: ResultSet, changes: TableChanges,
                                  engine: Engine) throws -> [String] {
        if let obstacle = obstacle(table: table, result: result) { throw DatabaseError(message: obstacle) }
        let types = Dictionary(table.columns.map { ($0.name, $0.type.lowercased()) }, uniquingKeysWith: { a, _ in a })
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        let name = table.sqlName ?? engine.quote(table.name)

        func literal(_ value: String?, column: String) throws -> String {
            guard let value else { return "NULL" }
            guard !value.contains("\0") else { throw DatabaseError(message: "A value cannot contain a zero byte.") }
            let quoted = "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
            if engine == .sqlite {
                // A column without a type keeps a number as a number only when it is written as one.
                let type = types[column] ?? ""
                let isNumber = value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil
                return (type.isEmpty || type.contains("blob")) && isNumber ? value : quoted
            }
            // MySQL reads a backslash as an escape in any string.
            if engine == .mysql { return quoted.replacingOccurrences(of: "\\", with: "\\\\") }
            // `E''` means the same whatever `standard_conforming_strings` says.
            return value.contains("\\") ? "E" + quoted.replacingOccurrences(of: "\\", with: "\\\\") : quoted
        }

        func condition(row: Int) throws -> String {
            try keys.map { key in
                let index = result.columns.firstIndex { $0.name == key }!
                let value = result.rows[row][index]
                return engine.quote(key) + (value == nil ? " IS NULL" : " = \(try literal(value, column: key))")
            }.joined(separator: " AND ")
        }

        let removals = try changes.deleted.sorted().map { "DELETE FROM \(name) WHERE \(try condition(row: $0));" }
        let byRow = Dictionary(grouping: changes.edits.keys, by: \.row).mapValues {
            $0.sorted { $0.column < $1.column }
        }
        let updates = try byRow.filter { $0.key < changes.loaded && !changes.deleted.contains($0.key) }
            .sorted { $0.key < $1.key }.map { row, cells in
                let set = try cells.map { cell in
                    let column = result.columns[cell.column].name
                    return "\(engine.quote(column)) = \(try literal(changes.edits[cell] ?? nil, column: column))"
                }
                return "UPDATE \(name) SET \(set.joined(separator: ", ")) WHERE \(try condition(row: row));"
            }
        // Columns left alone are not named, so that defaults and generated keys apply.
        let inserts = try (changes.loaded..<changes.rowCount).map { row in
            let cells = byRow[row] ?? []
            if cells.isEmpty { return "INSERT INTO \(name) \(engine == .mysql ? "() VALUES ()" : "DEFAULT VALUES");" }
            let columns = cells.map { engine.quote(result.columns[$0.column].name) }
            let values = try cells.map {
                try literal(changes.edits[$0] ?? nil, column: result.columns[$0.column].name)
            }
            return "INSERT INTO \(name) (\(columns.joined(separator: ", "))) VALUES (\(values.joined(separator: ", ")));"
        }
        return removals + updates + inserts
    }

    static let rowMismatch = DatabaseError(
        message: "A statement did not match exactly one row: it may have been changed or deleted. Nothing was saved.")
}
