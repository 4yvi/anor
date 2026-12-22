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
