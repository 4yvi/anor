import Foundation
import SQLite3

/// A SQLite database on an SSH server, read live: every request runs `sqlite3` there, read-only.
///
/// SQLite has no server process to connect to, and reading its file over a network file system can corrupt it,
/// so the query travels to the file instead.
public actor RemoteSQLiteDriver: DatabaseDriver {
    private let host: String
    private let path: String
    private let login: SSHLogin

    public init(host: String, path: String, login: SSHLogin = SSHLogin()) {
        self.host = host
        self.path = path
        self.login = login
    }

    /// Fails early on a wrong host, path or a server without `sqlite3`.
    public func connect() async throws {
        _ = try await run(["SELECT count(*) FROM sqlite_schema"], stopOnError: true)
    }

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let results = try await run(Self.statements(text), stopOnError: true)
        var result = results.last { !$0.columns.isEmpty } ?? ResultSet(columns: [], rows: [])
        if result.rows.count > limit {
            result.rows.removeLast(result.rows.count - limit)
            result.isTruncated = true
        }
        return result
    }

    public func definition(of table: TableInfo) async throws -> String {
        try SQLiteDriver.script(try await query(SQLiteDriver.definitionQuery(table.name), limit: 1_000))
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        var result = try await query("SELECT * FROM \(SQLiteDriver.quote(table.name))" + page.clause(keys: keys),
                                     limit: page.limit)
        // `sqlite3` prints no header for an empty result, and never prints types.
        result.columns = table.columns
        return result
    }

    public func tables() async throws -> [TableInfo] {
        let listed = "name NOT LIKE 'sqlite\\_%' ESCAPE '\\'"
        func columnsQuery(_ type: String) -> String {
            "SELECT m.name, p.name, p.type, p.pk FROM sqlite_schema m, pragma_table_info(m.name) p "
                + "WHERE m.type = '\(type)'"
        }
        // One round trip. A broken view or a build without dbstat fails only its own statement.
        let schema = try await run([
            "SELECT name, type FROM sqlite_schema WHERE type IN ('table', 'view') AND \(listed) ORDER BY name",
            columnsQuery("table"),
            columnsQuery("view"),
            "SELECT m.name, f.seq, f.\"table\", f.\"from\", f.\"to\" "
                + "FROM sqlite_schema m, pragma_foreign_key_list(m.name) f WHERE m.type = 'table'",
            "SELECT name, sum(pgsize) FROM dbstat GROUP BY name"
        ], stopOnError: false)
        guard schema.count == 5 else { throw DatabaseError(message: "Could not read the list of tables.") }
        let names = schema[0].rows.compactMap(\.first).compactMap(\.self)
        guard !names.isEmpty else { return [] }
        let counts = try await run(names.map { "SELECT count(*) FROM \(SQLiteDriver.quote($0))" }, stopOnError: false)

        let columns = Dictionary(grouping: schema[1].rows + schema[2].rows) { $0[0] ?? "" }
        let keys = Dictionary(grouping: schema[3].rows) { $0[0] ?? "" }
        let sizes = Dictionary(schema[4].rows.compactMap { row in
            row[0].flatMap { name in row[1].flatMap(Int.init).map { (name, $0) } }
        }, uniquingKeysWith: +)
        func primaryKey(_ table: String, position: Int) -> String? {
            let info = columns.first { $0.key.caseInsensitiveCompare(table) == .orderedSame }?.value ?? []
            let primary = info.filter { $0[3] != "0" }
                .sorted { ($0[3].flatMap(Int.init) ?? 0) < ($1[3].flatMap(Int.init) ?? 0) }
            return position < primary.count ? primary[position][1] : nil
        }

        return names.enumerated().map { index, name in
            let count = index < counts.count ? counts[index].rows.first?.first.flatMap(\.self).flatMap(Int.init) : nil
            return TableInfo(
                name: name, rowCount: count, byteSize: sizes[name],
                columns: (columns[name] ?? []).map {
                    Column($0[1] ?? "", ($0[2] ?? "").lowercased(), primaryKey: $0[3] != "0")
                },
                foreignKeys: (keys[name] ?? []).compactMap { row in
                    guard let parent = row[2], let column = row[3],
                          let target = row[4] ?? primaryKey(parent, position: row[1].flatMap(Int.init) ?? 0)
                    else { return nil }
                    return ForeignKey(column: column, referencedTable: parent, referencedColumn: target)
                })
        }
    }

    // MARK: Input

    /// Splits where SQLite itself sees a statement end, so that each result can be told apart.
    static func statements(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == ";" && sqlite3_complete(current) != 0 {
                result.append(current)
                current = ""
            }
        }
        if !current.allSatisfy({ $0.isWhitespace }) { result.append(current + "\n;") }
        return result
    }

    /// `sqlite3` would obey lines starting with a dot (`.shell` runs programs on the server).
    static func check(_ statement: String) throws {
        guard !statement.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix(".") }) else {
            throw DatabaseError(message: "Lines starting with a dot are sqlite3 commands and are not allowed.")
        }
        let changesGuard = #"query_only|journal_mode["'`\]]?\s*(=|\(|/\*|--)"#
        guard statement.range(of: changesGuard, options: [.regularExpression, .caseInsensitive]) == nil else {
            throw DatabaseError(message: "Remote databases are read-only.")
        }
    }

    static func script(path: String, statements: [String], stopOnError: Bool, mark: String) -> String {
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let file = path.hasPrefix("~/") ? "\"$HOME\"/" + quoted(String(path.dropFirst(2))) : quoted(path)
        // A dot command is only recognised between statements, so each one is closed; an empty `;` does no harm.
        let input = statements.map { ".print \(mark)\n\($0)\n;" }.joined(separator: "\n")
        return """
            f=\(file)
            [ -f "$f" ] || { echo "No such file on the server: $f" >&2; exit 1; }
            [ -r "$f" ] || { echo "No permission to read: $f" >&2; exit 1; }
            command -v sqlite3 >/dev/null 2>&1 || { echo "Install sqlite3 on the server." >&2; exit 1; }
            run() { if command -v timeout >/dev/null 2>&1; then timeout 120 sqlite3 "$@"; else sqlite3 "$@"; fi; }
            # Read-only cannot open a WAL database whose helper files are absent; query_only still forbids changes.
            mode=-readonly
            sqlite3 -readonly "$f" 'SELECT count(*) FROM sqlite_schema' >/dev/null 2>&1 || mode=
            run -safe $mode -cmd '.timeout 5000' "$f" <<'\(mark)_END'
            \(stopOnError ? ".bail on" : ".bail off")
            PRAGMA query_only = 1;
            .headers on
            .mode quote
            \(input)
            \(mark)_END

            """
    }

    // MARK: Output

    /// Reads `.mode quote` output, where every value is an SQL literal: `NULL`, `12`, `'text'`, `x'0a'`.
    static func parse(_ output: String) -> ResultSet {
        var records: [[String?]] = []
        var record: [String?] = []
        var index = output.unicodeScalars.startIndex
        let scalars = output.unicodeScalars

        func skip(_ prefix: String) -> Bool {
            guard scalars[index...].starts(with: prefix.unicodeScalars) else { return false }
            index = scalars.index(index, offsetBy: prefix.unicodeScalars.count)
            return true
        }
        /// The rest of a quoted literal; a doubled quote stands for itself.
        func text() -> String {
            var value = String.UnicodeScalarView()
            while index < scalars.endIndex {
                let scalar = scalars[index]
                index = scalars.index(after: index)
                if scalar == "'" && !skip("'") { break }
                value.append(scalar)
            }
            return String(value)
        }

        while index < scalars.endIndex {
            if skip("unistr('") {
                record.append(unescape(text()))
                _ = skip(")")
            } else if skip("x'") || skip("X'") {
                record.append("<blob \(text().count / 2) bytes>")
            } else if skip("'") {
                record.append(text())
            } else {
                var value = String.UnicodeScalarView()
                while index < scalars.endIndex, scalars[index] != ",", scalars[index] != "\n" {
                    value.append(scalars[index])
                    index = scalars.index(after: index)
                }
                record.append(String(value) == "NULL" ? nil : String(value))
            }
            if !skip(",") {
                _ = skip("\r")
                _ = skip("\n")
                records.append(record)
                record = []
            }
        }
        guard let header = records.first else { return ResultSet(columns: [], rows: []) }
        return ResultSet(columns: header.map { Column($0 ?? "", "") }, rows: Array(records.dropFirst()))
    }

    /// Newer `sqlite3` writes control characters as `\uXXXX` inside `unistr()`.
    private static func unescape(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var rest = Substring(text).unicodeScalars
        while let scalar = rest.popFirst() {
            guard scalar == "\\", let kind = rest.first else {
                result.append(scalar)
                continue
            }
            let length = kind == "u" ? 4 : kind == "U" ? 8 : kind == "+" ? 6 : 0
            if length == 0 {
                result.append(rest.removeFirst())
                continue
            }
            rest.removeFirst()
            if let code = UInt32(String(rest.prefix(length)), radix: 16), let decoded = Unicode.Scalar(code) {
                result.append(decoded)
            }
            rest.removeFirst(min(length, rest.count))
        }
        return String(result)
    }

    // MARK: ssh

    private func run(_ statements: [String], stopOnError: Bool) async throws -> [ResultSet] {
        try statements.forEach(Self.check)
        let mark = "DBC" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let script = Self.script(path: path, statements: statements, stopOnError: stopOnError, mark: mark)
        let (status, output, errors) = try await SSHCommand.run(host: host, script: script, login: login)
        let parts = output.components(separatedBy: mark + "\n").dropFirst()
        // With `.bail off` a failed statement is expected and leaves its part empty.
        if status != 0 && (stopOnError || parts.count != statements.count) {
            let message = login.explain(errors)
            throw DatabaseError(message: status == 124 ? "The query took more than 120 seconds." : message)
        }
        return parts.map(Self.parse)
    }
}

enum SSHCommand {
    private static let outputLimit = 64_000_000

    /// Runs `script` with `sh` on the server. Cancelling the task ends the connection.
    static func run(host: String, script: String, login: SSHLogin) async throws -> (Int32, String, String) {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try login.prepare(process) + ["-T", "--", host, "sh -s"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Writing to an ssh that has already quit must not kill the app with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        // `waitUntilExit` spins a run loop and can hang on a concurrency thread; the handler cannot.
        let (exit, finished) = AsyncStream.makeStream(of: Int32.self)
        process.terminationHandler = {
            finished.yield($0.terminationStatus)
            finished.finish()
        }
        return try await withTaskCancellationHandler {
            try process.run()
            // Both pipes are drained while ssh runs, so that neither can fill up and stall it.
            let collected = Task.detached { () -> Data? in
                var data = Data()
                while let chunk = try? output.fileHandleForReading.read(upToCount: 1 << 16), !chunk.isEmpty {
                    data.append(chunk)
                    if data.count > outputLimit {
                        process.terminate()
                        return nil
                    }
                }
                return data
            }
            let complaints = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
            try? input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
            try? input.fileHandleForWriting.close()
            let data = await collected.value
            let text = await complaints.value
            var status: Int32 = -1
            for await code in exit { status = code }
            try Task.checkCancellation()
            guard let data else { throw DatabaseError(message: "The result is too large. Add a LIMIT.") }
            return (status, String(decoding: data, as: UTF8.self),
                    String(decoding: text, as: UTF8.self))
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
