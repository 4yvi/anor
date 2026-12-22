import Foundation
import NIOCore

/// MySQL and MariaDB, optionally through an SSH tunnel. Read-only unless asked otherwise.
///
/// Read-only is a guard against accidents, set with `SET SESSION TRANSACTION READ ONLY`; a statement can switch
/// it off. Access rights on the server are the real protection.
public actor MySQLDriver: DatabaseDriver {
    private let settings: ServerSettings
    private let password: String
    private let writable: Bool
    private let login: SSHLogin
    private var tunnel: SSHTunnel?
    private var connecting: Task<(MySQLSession, any Channel), any Error>?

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

    private func session() async throws -> (MySQLSession, any Channel) {
        if let connecting {
            if let open = try? await connecting.value, open.1.isActive { return open }
            // Someone else may have started again while this call was waiting.
            if self.connecting != connecting { return try await session() }
        }
        let task = Task { try await self.open() }
        connecting = task
        return try await task.value
    }

    private func open() async throws -> (MySQLSession, any Channel) {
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
        let (session, channel) = try await MySQLSession.connect(MySQLLogin(
            host: host, port: port, serverName: settings.host, database: settings.database, user: settings.user,
            password: password, tls: settings.tls))
        func run(_ sql: String) async throws {
            _ = try await session.query(sql, limit: 0, id: UUID(), on: channel)
        }
        do {
            // The editor escapes backslashes, so the server must read them that way.
            try await run("SET SESSION sql_mode = REPLACE(@@sql_mode, 'NO_BACKSLASH_ESCAPES', '')")
            if !writable { try await run("SET SESSION TRANSACTION READ ONLY") }
        } catch {
            try? await channel.close()
            throw error
        }
        // MySQL 8 otherwise reports sizes up to a day old. MariaDB has no such setting.
        try? await run("SET SESSION information_schema_stats_expiry = 0")
        return (session, channel)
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
        let worker = MySQLDriver(settings: settings, password: password, writable: true, login: login)
        let (session, channel) = try await worker.session()
        func run(_ sql: String) async throws -> ResultSet {
            try await session.query(sql, limit: 1, id: UUID(), on: channel)
        }
        do {
            _ = try await run("START TRANSACTION")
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
        let name = table.sqlName ?? Engine.mysql.quote(table.name)
        let keys = table.columns.filter(\.isPrimaryKey).map(\.name)
        var result = try await query("SELECT * FROM \(name)" + page.clause(keys: keys, engine: .mysql),
                                     limit: page.limit)
        for index in result.columns.indices {
            result.columns[index].isPrimaryKey = keys.contains(result.columns[index].name)
        }
        return result
    }

    public func definition(of table: TableInfo) async throws -> String {
        let name = table.sqlName ?? Engine.mysql.quote(table.name)
        // Works for views too; the statement is the second column either way.
        let result = try await query("SHOW CREATE TABLE \(name)", limit: 1)
        guard let row = result.rows.first, row.count > 1, let script = row[1] else {
            throw DatabaseError(message: "No definition is stored for this table.")
        }
        return script + ";"
    }

    public func tables() async throws -> [TableInfo] {
        let list = try await query("""
            SELECT TABLE_NAME, TABLE_TYPE, TABLE_ROWS, DATA_LENGTH, INDEX_LENGTH FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME
            """, limit: 5000).rows
        let columns = try await query("""
            SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, COLUMN_KEY FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME, ORDINAL_POSITION
            """, limit: 100_000).rows
        let keys = try await query("""
            SELECT TABLE_NAME, COLUMN_NAME, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
            FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_SCHEMA = DATABASE()
            ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
            """, limit: 20_000).rows
        let byTable = Dictionary(grouping: columns) { $0[0] ?? "" }
        let keysByTable = Dictionary(grouping: keys) { $0[0] ?? "" }

        var result: [TableInfo] = []
        for row in list {
            try Task.checkCancellation()
            let name = row[0] ?? ""
            let isView = row[1]?.contains("VIEW") == true
            let size = row[3].flatMap(Int.init)
            var count = row[2].flatMap(Int.init)
            var isEstimate = true
            // InnoDB only estimates; counting is exact but expensive, so only small tables. Views are not run.
            if !isView, let size, size < 8_000_000 {
                if let exact = try? await query("SELECT count(*) FROM \(Engine.mysql.quote(name))", limit: 1)
                    .rows.first?.first {
                    count = exact.flatMap(Int.init)
                    isEstimate = false
                }
            }
            if isView { count = nil }
            result.append(TableInfo(
                name: name, rowCount: count, byteSize: isView ? nil : size,
                columns: (byTable[name] ?? []).map {
                    Column($0[1] ?? "", $0[2] ?? "", primaryKey: $0[3] == "PRI")
                },
                foreignKeys: (keysByTable[name] ?? []).compactMap { key in
                    guard let column = key[1], let parent = key[2], let target = key[3] else { return nil }
                    return ForeignKey(column: column, referencedTable: parent, referencedColumn: target)
                },
                isEstimate: isEstimate && count != nil, sqlName: Engine.mysql.quote(name),
                indexByteSize: isView ? nil : row[4].flatMap(Int.init)))
        }
        return result
    }
}
