import Foundation

public enum Export {
    /// RFC 4180. NULL is written as an empty unquoted field, an empty string as `""`.
    public static func csv(_ result: ResultSet) -> String {
        func field(_ value: String?) -> String {
            guard let value else { return "" }
            let needsQuotes = value.isEmpty || value.unicodeScalars.contains { ",\"\r\n".unicodeScalars.contains($0) }
            guard needsQuotes else { return value }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let header = result.columns.map { field($0.name) }.joined(separator: ",")
        let body = result.rows.map { $0.map(field).joined(separator: ",") }
        return ([header] + body).joined(separator: "\r\n") + "\r\n"
    }

    /// One `INSERT` per row. Binary values cannot be written as text and become NULL, with a note.
    public static func sqlInserts(_ result: ResultSet, table: TableInfo, engine: Engine) -> String {
        let name = table.sqlName ?? engine.quote(table.name)
        let columns = result.columns.map { engine.quote($0.name) }.joined(separator: ", ")
        var hasBinary = false
        let lines = result.rows.map { row in
            let values = row.map { value -> String in
                guard let value else { return "NULL" }
                if TableEdit.isBlob(value) {
                    hasBinary = true
                    return "NULL"
                }
                let quoted = "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
                if engine == .mysql || engine == .clickhouse { return quoted.replacingOccurrences(of: "\\", with: "\\\\") }
                return engine == .postgres && value.contains("\\")
                    ? "E" + quoted.replacingOccurrences(of: "\\", with: "\\\\") : quoted
            }
            return "INSERT INTO \(name) (\(columns)) VALUES (\(values.joined(separator: ", ")));\n"
        }
        return (hasBinary ? "-- Binary values are not exported.\n" : "") + lines.joined()
    }

    public static func json(_ result: ResultSet) throws -> Data {
        let objects: [[String: Any]] = result.rows.map { row in
            var object: [String: Any] = [:]
            for (column, value) in zip(result.columns, row) {
                var key = column.name
                var copy = 2
                while object[key] != nil {
                    key = "\(column.name)_\(copy)"
                    copy += 1
                }
                object[key] = value ?? NSNull()
            }
            return object
        }
        return try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
    }
}
