import Foundation
import NIOCore

/// PostgreSQL, optionally through an SSH tunnel. Read-only unless asked otherwise.
///
/// Read-only is a guard against accidents, set with `default_transaction_read_only`; a statement can switch it off.
/// Access rights on the server are the real protection.
public actor PostgresDriver: DatabaseDriver {
    private let settings: ServerSettings
    private let password: String
    private let writable: Bool
    private let login: SSHLogin
    private var tunnel: SSHTunnel?
    private var connecting: Task<(PostgresSession, any Channel), any Error>?

    public init(settings: ServerSettings, password: String, writable: Bool = false, login: SSHLogin? = nil) {
        self.settings = settings
        self.password = password
        self.writable = writable
        self.login = login ?? SSHLogin(options: settings.ssh)
    }

    deinit {
        connecting?.cancel()
        let task = connecting
        Task { try? await task?.value.1.close() }
    }

    /// Opens the connection now, so that a wrong password is reported when the connection is added.
    public func connect() async throws { _ = try await session() }

    public func close() async {
        if let channel = try? await connecting?.value.1 { try? await channel.close() }
        connecting = nil
        tunnel = nil
    }

    private func session() async throws -> (PostgresSession, any Channel) {
        if let connecting {
            if let open = try? await connecting.value, open.1.isActive { return open }
            // Someone else may have started again while this call was waiting.
            if self.connecting != connecting { return try await session() }
        }
        let task = Task { try await self.open() }
        connecting = task
        return try await task.value
    }

    private func open() async throws -> (PostgresSession, any Channel) {
        var host = settings.host
        var port = settings.port
        tunnel = nil
        if !settings.sshHost.isEmpty {
            let opened = try await SSHTunnel.open(destination: settings.sshHost, host: host, port: port,
                                                  login: login)
            tunnel = opened
            host = "127.0.0.1"
            port = opened.localPort
        }
        return try await PostgresSession.connect(PostgresLogin(
            host: host, port: port, serverName: settings.host, database: settings.database, user: settings.user,
            password: password, tls: settings.tls, readOnly: !writable))
    }

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let (session, channel) = try await session()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await session.query(text, limit: limit, id: id, on: channel)
        } onCancel: {
            session.cancel(id, on: channel)
        }
    }

    public func apply(_ statements: [String]) async throws {
        guard writable else { throw DatabaseError(message: "Writes are off for this connection.") }
        // A connection of its own: nothing else can slip into the transaction, and a lost one is not reopened,
        // which would run the remaining statements outside it.
        let worker = PostgresDriver(settings: settings, password: password, writable: true, login: login)
        let (session, channel) = try await worker.session()
        func run(_ sql: String) async throws -> ResultSet {
            try await session.query(sql, limit: 1, id: UUID(), on: channel)
        }
        do {
            _ = try await run("BEGIN")
            for statement in statements {
                guard try await run(statement).changedRows == 1 else { throw TableEdit.rowMismatch }
            }
            _ = try await run("COMMIT")
        } catch {
            _ = try? await run("ROLLBACK")
            await worker.close()
            throw error
        }
        await worker.close()
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        let name = table.sqlName ?? SQLiteDriver.quote(table.name)
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        var result = try await query("SELECT * FROM \(name)" + page.clause(keys: keys), limit: page.limit)
        for index in result.columns.indices {
            result.columns[index].isPrimaryKey = keys.contains(result.columns[index].name)
        }
        return result
    }

    /// Rebuilt from the catalog: PostgreSQL does not keep the original statement.
    public func definition(of table: TableInfo) async throws -> String {
        let name = table.sqlName ?? SQLiteDriver.quote(table.name)
        let literal = "'" + name.replacingOccurrences(of: "'", with: "''") + "'"
        let oid = "\(name.contains("\\") ? "E" + literal.replacingOccurrences(of: "\\", with: "\\\\") : literal)::regclass"
        func column(_ sql: String) async throws -> [String] {
            try await query(sql, limit: 10_000).rows.compactMap { $0.first ?? nil }
        }
        if let view = try await column("SELECT pg_get_viewdef(oid, true) FROM pg_class "
                                       + "WHERE oid = \(oid) AND relkind IN ('v', 'm')").first {
            return "CREATE VIEW \(name) AS\n\(view)"
        }
        let columns = try await column("""
            SELECT quote_ident(a.attname) || ' ' || format_type(a.atttypid, a.atttypmod)
                || CASE WHEN a.attidentity = 'a' THEN ' GENERATED ALWAYS AS IDENTITY'
                        WHEN a.attidentity = 'd' THEN ' GENERATED BY DEFAULT AS IDENTITY'
                        WHEN a.attgenerated = 's' THEN ' GENERATED ALWAYS AS (' || pg_get_expr(d.adbin, d.adrelid) || ') STORED'
                        ELSE coalesce(' DEFAULT ' || pg_get_expr(d.adbin, d.adrelid), '') END
                || CASE WHEN a.attnotnull THEN ' NOT NULL' ELSE '' END
            FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(oid) AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
            """)
        // NOT NULL is already on the column; PostgreSQL 18 lists it as a constraint too.
        let constraints = try await column("""
            SELECT 'CONSTRAINT ' || quote_ident(conname) || ' ' || pg_get_constraintdef(oid, true)
            FROM pg_constraint WHERE conrelid = \(oid) AND contype <> 'n' ORDER BY contype <> 'p', conname
            """)
        let indexes = try await column("""
            SELECT pg_get_indexdef(i.indexrelid) || ';' FROM pg_index i
            WHERE i.indrelid = \(oid)
              AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid)
            ORDER BY 1
            """)
        let body = (columns + constraints).map { "    " + $0 }.joined(separator: ",\n")
        return (["CREATE TABLE \(name) (\n\(body)\n);"] + indexes).joined(separator: "\n\n")
    }

    private static let userTables = """
        c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
        AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'
        """

    public func tables() async throws -> [TableInfo] {
        let list = try await query("""
            SELECT c.oid, n.nspname, c.relname, c.relkind, c.reltuples::bigint,
                   CASE WHEN c.relkind IN ('r', 'm') THEN pg_table_size(c.oid) END,
                   CASE WHEN c.relkind IN ('r', 'm') THEN pg_indexes_size(c.oid) END
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(Self.userTables) ORDER BY n.nspname, c.relname
            """, limit: 5000).rows
        let columns = try await query("""
            SELECT a.attrelid, a.attname, format_type(a.atttypid, a.atttypmod),
                   EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary
                           AND a.attnum = ANY (i.indkey))
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE a.attnum > 0 AND NOT a.attisdropped AND \(Self.userTables) ORDER BY a.attrelid, a.attnum
            """, limit: 100_000).rows
        let keys = try await query("""
            SELECT k.conrelid, a.attname, k.confrelid, b.attname
            FROM pg_constraint k
            CROSS JOIN LATERAL unnest(k.conkey, k.confkey) AS pair(child, parent)
            JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = pair.child
            JOIN pg_attribute b ON b.attrelid = k.confrelid AND b.attnum = pair.parent
            WHERE k.contype = 'f'
            """, limit: 20_000).rows

        func display(_ schema: String, _ name: String) -> String { schema == "public" ? name : "\(schema).\(name)" }
        let names = Dictionary(list.map { ($0[0] ?? "", display($0[1] ?? "", $0[2] ?? "")) },
                               uniquingKeysWith: { first, _ in first })
        let byTable = Dictionary(grouping: columns) { $0[0] ?? "" }
        let keysByTable = Dictionary(grouping: keys) { $0[0] ?? "" }

        var result: [TableInfo] = []
        for row in list {
            try Task.checkCancellation()
            let oid = row[0] ?? ""
            let schema = row[1] ?? ""
            let sqlName = SQLiteDriver.quote(schema) + "." + SQLiteDriver.quote(row[2] ?? "")
            let size = row[5].flatMap(Int.init)
            var count = row[4].flatMap(Int.init).flatMap { $0 < 0 ? nil : $0 }
            var isEstimate = true
            // Counting is exact but expensive: only for small tables. Views are not run at all.
            if row[3] == "r", let size, size < 8_000_000 {
                if let exact = try? await query("SELECT count(*) FROM \(sqlName)", limit: 1).rows.first?.first {
                    count = exact.flatMap(Int.init)
                    isEstimate = false
                }
            }
            if row[3] == "v" || row[3] == "f" { count = nil }
            result.append(TableInfo(
                name: names[oid] ?? "", rowCount: count, byteSize: size,
                columns: (byTable[oid] ?? []).map {
                    Column($0[1] ?? "", $0[2] ?? "", primaryKey: $0[3] == "t")
                },
                foreignKeys: (keysByTable[oid] ?? []).compactMap { key in
                    guard let column = key[1], let parent = key[2].flatMap({ names[$0] }), let target = key[3]
                    else { return nil }
                    return ForeignKey(column: column, referencedTable: parent, referencedColumn: target)
                },
                isEstimate: isEstimate && count != nil, sqlName: sqlName, indexByteSize: row[6].flatMap(Int.init)))
        }
        return result
    }
}
