import Foundation
import os
import SQLite3

public struct DatabaseError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }

    public init(message: String) { self.message = message }
}

/// SQLite through the system library. Read-only unless asked otherwise.
public actor SQLiteDriver: DatabaseDriver {
    /// Only `sqlite3_interrupt` touches the handle outside the actor, and SQLite allows that from any thread.
    private nonisolated(unsafe) let handle: OpaquePointer
    /// The query in progress, so that cancelling another one does not interrupt it.
    private let running = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    public init(path: String, writable: Bool = false, create: Bool = false) throws {
        var flags = writable || create ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        if create { flags |= SQLITE_OPEN_CREATE }
        var opened = Self.openHandle(path, flags: flags)
        // A WAL database without its helper files cannot be opened read-only: SQLite has to create them.
        // Open it for writing and forbid changes on the connection instead.
        if !writable, !create, case .failure(let error) = opened, error.code == SQLITE_CANTOPEN,
           FileManager.default.fileExists(atPath: path) {
            opened = Self.openHandle(path, flags: SQLITE_OPEN_READWRITE).flatMap { pointer in
                guard sqlite3_exec(pointer, "PRAGMA query_only = 1", nil, nil, nil) == SQLITE_OK else {
                    sqlite3_close_v2(pointer)
                    return .failure(error)
                }
                // Without this a statement could simply switch the guard off again.
                sqlite3_set_authorizer(pointer, { _, action, name, value, _, _ in
                    action == SQLITE_PRAGMA && value != nil && name.map {
                        ["query_only", "journal_mode"].contains(String(cString: $0).lowercased())
                    } == true ? SQLITE_DENY : SQLITE_OK
                }, nil)
                return .success(pointer)
            }
        }
        switch opened {
        case .success(let pointer): handle = pointer
        case .failure(let error): throw DatabaseError(message: error.message)
        }
    }

    private struct OpenFailure: Error {
        let code: Int32
        let message: String
    }

    private static func openHandle(_ path: String, flags: Int32) -> Result<OpaquePointer, OpenFailure> {
        var pointer: OpaquePointer?
        var status = sqlite3_open_v2(path, &pointer, flags, nil)
        if status == SQLITE_OK, let pointer {
            sqlite3_busy_timeout(pointer, 3000)
            // Opening is lazy: read the schema now so that a file that is not a database fails here.
            status = sqlite3_exec(pointer, "SELECT count(*) FROM sqlite_schema", nil, nil, nil)
            if status == SQLITE_OK { return .success(pointer) }
        }
        let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open the database"
        sqlite3_close_v2(pointer)
        return .failure(OpenFailure(code: status & 0xff, message: message))
    }

    deinit { sqlite3_close_v2(handle) }

    public static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    public func tables() throws -> [TableInfo] {
        let names = try run("""
            SELECT name FROM sqlite_schema
            WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'
            ORDER BY name
            """, limit: .max).rows.compactMap(\.first).compactMap(\.self)
        // dbstat is optional in SQLite builds; without it sizes stay unknown.
        let sizes = Self.sizes((try? run(Self.sizesQuery, limit: .max))?.rows ?? [])

        return try names.map { name in
            try Task.checkCancellation()
            let quoted = Self.quote(name)
            let info = (try? run("PRAGMA table_info(\(quoted))", limit: .max))?.rows ?? []
            let columns = info.map { Column($0[1] ?? "", ($0[2] ?? "").lowercased(), primaryKey: $0[5] != "0") }
            // id, seq, table, from, to, ... A missing "to" means the primary key of the referenced table.
            let references = (try? run("PRAGMA foreign_key_list(\(quoted))", limit: .max))?.rows ?? []
            let keys = references.compactMap { row -> ForeignKey? in
                guard let parent = row[2], let column = row[3] else { return nil }
                guard let target = row[4] ?? primaryKey(of: parent, position: row[1].flatMap(Int.init) ?? 0)
                else { return nil }
                return ForeignKey(column: column, referencedTable: parent, referencedColumn: target)
            }
            let count = (try? run("SELECT count(*) FROM \(quoted)", limit: 1))?.rows.first?.first
            return TableInfo(name: name, rowCount: count.flatMap(\.self).flatMap(Int.init),
                             byteSize: sizes[name]?.data, columns: columns, foreignKeys: keys,
                             indexByteSize: sizes[name]?.indexes)
        }
    }

    /// Pages belong to tables and indexes separately; the schema says which table an index is for.
    static let sizesQuery = """
        SELECT m.tbl_name, sum(CASE WHEN m.type = 'index' THEN 0 ELSE s.bytes END),
               sum(CASE WHEN m.type = 'index' THEN s.bytes ELSE 0 END)
        FROM (SELECT name, sum(pgsize) AS bytes FROM dbstat GROUP BY name) s
        JOIN sqlite_schema m ON m.name = s.name GROUP BY m.tbl_name
        """

    static func sizes(_ rows: [[String?]]) -> [String: (data: Int, indexes: Int)] {
        Dictionary(rows.compactMap { row in
            row[0].map { ($0, (data: row[1].flatMap(Int.init) ?? 0, indexes: row[2].flatMap(Int.init) ?? 0)) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func primaryKey(of table: String, position: Int) -> String? {
        let info = (try? run("PRAGMA table_info(\(Self.quote(table)))", limit: .max))?.rows ?? []
        let keys = info.filter { $0[5] != "0" }.sorted { ($0[5].flatMap(Int.init) ?? 0) < ($1[5].flatMap(Int.init) ?? 0) }
        return position < keys.count ? keys[position][1] : nil
    }

    /// The statements as they were written: the table or view first, then its indexes and triggers.
    static func definitionQuery(_ name: String) -> String {
        "SELECT sql FROM sqlite_schema WHERE tbl_name = '\(name.replacingOccurrences(of: "'", with: "''"))' "
            + "AND sql IS NOT NULL ORDER BY type NOT IN ('table', 'view'), type, name"
    }

    static func script(_ result: ResultSet) throws -> String {
        let statements = result.rows.compactMap { $0.first ?? nil }
        if statements.isEmpty { throw DatabaseError(message: "No definition is stored for this table.") }
        return statements.map { $0 + ";" }.joined(separator: "\n\n")
    }

    public func definition(of table: TableInfo) async throws -> String {
        try Self.script(try await query(Self.definitionQuery(table.name), limit: 1_000))
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        var result = try await query("SELECT * FROM \(Self.quote(table.name))" + page.clause(keys: keys),
                                     limit: page.limit)
        for index in result.columns.indices {
            result.columns[index].isPrimaryKey = keys.contains(result.columns[index].name)
        }
        return result
    }

    /// Runs every statement and returns the last result that has columns. Cancelling the task interrupts SQLite.
    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            running.withLock { $0 = id }
            defer { running.withLock { $0 = nil } }
            return try run(text, limit: limit)
        } onCancel: {
            // A query still waiting for its turn must not interrupt the one that is running.
            running.withLock { if $0 == id { sqlite3_interrupt(handle) } }
        }
    }

    public func apply(_ statements: [String]) async throws {
        // Off by default in SQLite: without it an edit could break references, and cascades would not run.
        let before = try run("PRAGMA foreign_keys", limit: 1).rows.first?.first.flatMap(\.self) ?? "0"
        _ = try run("PRAGMA foreign_keys = ON", limit: 0)
        defer { _ = try? run("PRAGMA foreign_keys = \(before)", limit: 0) }
        _ = try run("BEGIN IMMEDIATE", limit: 0)
        do {
            for statement in statements {
                _ = try run(statement, limit: 0)
                // Unlike the total count, this leaves out rows changed by triggers and cascades.
                guard sqlite3_changes(handle) == 1 else { throw TableEdit.rowMismatch }
            }
            _ = try run("COMMIT", limit: 0)
        } catch {
            _ = try? run("ROLLBACK", limit: 0)
            throw error
        }
    }

    /// Creates tables and fills them in one transaction. Used to build the sample database.
    public func load(_ tables: [(TableInfo, ResultSet)]) throws {
        _ = try run("BEGIN", limit: 0)
        do {
            for (table, data) in tables {
                let columns = table.columns.map {
                    Self.quote($0.name) + " " + $0.type + ($0.isPrimaryKey ? " PRIMARY KEY" : "")
                }
                let references = table.foreignKeys.map {
                    "FOREIGN KEY (\(Self.quote($0.column))) REFERENCES "
                        + "\(Self.quote($0.referencedTable)) (\(Self.quote($0.referencedColumn)))"
                }
                _ = try run("CREATE TABLE \(Self.quote(table.name)) (\((columns + references).joined(separator: ", ")))", limit: 0)
                let marks = Array(repeating: "?", count: columns.count).joined(separator: ", ")
                let insert = try prepare("INSERT INTO \(Self.quote(table.name)) VALUES (\(marks))")
                defer { sqlite3_finalize(insert) }
                for row in data.rows {
                    for (index, value) in row.enumerated() {
                        if let value {
                            sqlite3_bind_text(insert, Int32(index + 1), value, -1,
                                              unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                        } else {
                            sqlite3_bind_null(insert, Int32(index + 1))
                        }
                    }
                    guard sqlite3_step(insert) == SQLITE_DONE else { throw lastError() }
                    sqlite3_reset(insert)
                }
            }
            _ = try run("COMMIT", limit: 0)
        } catch {
            _ = try? run("ROLLBACK", limit: 0)
            throw error
        }
    }

    private func lastError() -> DatabaseError { DatabaseError(message: String(cString: sqlite3_errmsg(handle))) }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw lastError()
        }
        return statement
    }

    private func run(_ sql: String, limit: Int) throws -> ResultSet {
        var result = ResultSet(columns: [], rows: [])
        let before = sqlite3_total_changes(handle)
        try sql.withCString { start in
            var next: UnsafePointer<CChar>? = start
            while let current = next, current.pointee != 0 {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(handle, current, -1, &statement, &next) == SQLITE_OK else { throw lastError() }
                // Trailing whitespace or a comment prepares to nothing.
                guard let statement else { continue }
                defer { sqlite3_finalize(statement) }
                if let rows = try step(statement, limit: limit) { result = rows }
            }
        }
        result.changedRows = Int(sqlite3_total_changes(handle) - before)
        return result
    }

    private func step(_ statement: OpaquePointer, limit: Int) throws -> ResultSet? {
        let count = sqlite3_column_count(statement)
        var result = ResultSet(columns: (0..<count).map { index in
            Column(sqlite3_column_name(statement, index).map { String(cString: $0) } ?? "",
                   sqlite3_column_decltype(statement, index).map { String(cString: $0).lowercased() } ?? "")
        }, rows: [])

        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                // A statement that writes must run to the end even when its rows are not all kept.
                if result.rows.count >= limit {
                    result.isTruncated = true
                    if sqlite3_stmt_readonly(statement) != 0 { return result }
                    continue
                }
                result.rows.append((0..<count).map { value(statement, $0) })
            case SQLITE_DONE:
                return count > 0 ? result : nil
            default:
                throw lastError()
            }
        }
    }

    private func value(_ statement: OpaquePointer, _ index: Int32) -> String? {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_NULL:
            return nil
        case SQLITE_BLOB:
            return "<blob \(sqlite3_column_bytes(statement, index)) bytes>"
        default:
            guard let text = sqlite3_column_text(statement, index) else { return "" }
            let length = Int(sqlite3_column_bytes(statement, index))
            return String(decoding: UnsafeBufferPointer(start: text, count: length), as: UTF8.self)
        }
    }
}
