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

/// Turns edited cells into `UPDATE` statements that find each row by its primary key.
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
        if let obstacle = obstacle(table: table, result: result) { throw DatabaseError(message: obstacle) }
        let types = Dictionary(table.columns.map { ($0.name, $0.type.lowercased()) }, uniquingKeysWith: { a, _ in a })
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        let name = table.sqlName ?? SQLiteDriver.quote(table.name)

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
            // `E''` means the same whatever `standard_conforming_strings` says.
            return value.contains("\\") ? "E" + quoted.replacingOccurrences(of: "\\", with: "\\\\") : quoted
        }

        return try Dictionary(grouping: edits.keys, by: \.row).sorted { $0.key < $1.key }.map { row, cells in
            let changes = try cells.sorted { $0.column < $1.column }.map { cell in
                let column = result.columns[cell.column].name
                return "\(SQLiteDriver.quote(column)) = \(try literal(edits[cell] ?? nil, column: column))"
            }
            let conditions = try keys.map { key in
                let index = result.columns.firstIndex { $0.name == key }!
                let value = result.rows[row][index]
                return SQLiteDriver.quote(key) + (value == nil ? " IS NULL" : " = \(try literal(value, column: key))")
            }
            return "UPDATE \(name) SET \(changes.joined(separator: ", ")) WHERE \(conditions.joined(separator: " AND "));"
        }
    }

    static let rowMismatch = DatabaseError(
        message: "A statement did not match exactly one row: it may have been changed or deleted. Nothing was saved.")
}
