import Foundation

public enum Engine: String, CaseIterable, Sendable, Codable {
    case sqlite = "SQLite", postgres = "PostgreSQL", mysql = "MySQL"
    case clickhouse = "ClickHouse", mongodb = "MongoDB", redis = "Redis"

    /// A table or column name, quoted the way the engine reads it.
    public func quote(_ identifier: String) -> String {
        let mark = self == .mysql || self == .clickhouse ? "`" : "\""
        let name = self == .clickhouse ? identifier.replacingOccurrences(of: "\\", with: "\\\\") : identifier
        return mark + name.replacingOccurrences(of: mark, with: mark + mark) + mark
    }
}

public enum TLSMode: String, CaseIterable, Sendable, Codable {
    case off = "Off", required = "Encrypt, do not verify", verified = "Encrypt and verify"
}

public struct ServerSettings: Hashable, Sendable, Codable {
    public var host: String
    public var port: Int
    public var database: String
    public var user: String
    public var tls: TLSMode
    /// Empty for a direct connection, otherwise `user@host` or an alias from `~/.ssh/config`.
    public var sshHost: String
    public var ssh: SSHOptions?

    public init(host: String = "localhost", port: Int = 5432, database: String = "", user: String = "",
                tls: TLSMode = .verified, sshHost: String = "", ssh: SSHOptions? = nil) {
        self.ssh = ssh
        self.host = host
        self.port = port
        self.database = database
        self.user = user
        self.tls = tls
        self.sshHost = sshHost
    }
}

/// How to sign in to an SSH server. Empty fields fall back to `~/.ssh/config` and the ssh agent.
/// The key passphrase or password is not here: it belongs in the Keychain.
public struct SSHOptions: Hashable, Sendable, Codable {
    public var port: Int?
    public var user: String
    public var keyFile: String
    /// Accept the key of a server seen for the first time. A changed key is always refused.
    public var trustNewHost: Bool

    public init(port: Int? = nil, user: String = "", keyFile: String = "", trustNewHost: Bool = false) {
        self.port = port
        self.user = user
        self.keyFile = keyFile
        self.trustNewHost = trustNewHost
    }
}

/// A SQLite file on an SSH server.
public struct RemoteFile: Hashable, Sendable, Codable {
    public var sshHost: String
    public var path: String
    public var ssh: SSHOptions?

    public init(sshHost: String, path: String, ssh: SSHOptions? = nil) {
        self.ssh = ssh
        self.sshHost = sshHost
        self.path = path
    }
}

/// A saved connection. Never holds a password: those belong in the Keychain.
public struct ConnectionInfo: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var name: String
    public var engine: Engine
    public var location: String
    public var isProduction: Bool
    /// `nil` for file databases.
    public var server: ServerSettings?
    public var remote: RemoteFile?

    public init(id: UUID = UUID(), name: String, engine: Engine, location: String, isProduction: Bool = false,
                server: ServerSettings? = nil, remote: RemoteFile? = nil) {
        self.remote = remote
        self.id = id
        self.server = server
        self.name = name
        self.engine = engine
        self.location = location
        self.isProduction = isProduction
    }
}

public struct Column: Hashable, Sendable {
    public var name: String
    public var type: String
    public var isPrimaryKey: Bool

    public init(_ name: String, _ type: String, primaryKey: Bool = false) {
        self.name = name
        self.type = type
        self.isPrimaryKey = primaryKey
    }
}

/// A tabular result. `nil` cells are SQL NULL.
public struct ResultSet: Sendable, Equatable {
    public var columns: [Column]
    public var rows: [[String?]]
    /// More rows exist than were fetched.
    public var isTruncated: Bool
    /// Rows changed by the statements that produced this result.
    public var changedRows: Int

    public init(columns: [Column], rows: [[String?]], isTruncated: Bool = false, changedRows: Int = 0) {
        self.columns = columns
        self.rows = rows
        self.isTruncated = isTruncated
        self.changedRows = changedRows
    }
}

public struct ForeignKey: Hashable, Sendable {
    public var column: String
    public var referencedTable: String
    public var referencedColumn: String

    public init(column: String, referencedTable: String, referencedColumn: String) {
        self.column = column
        self.referencedTable = referencedTable
        self.referencedColumn = referencedColumn
    }
}

public struct TableInfo: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    /// `nil` when the engine could not count, for example a broken virtual table.
    public var rowCount: Int?
    /// The rows, without indexes. `nil` when the engine does not report sizes.
    public var byteSize: Int?
    /// All indexes of the table together.
    public var indexByteSize: Int?
    public var totalByteSize: Int? {
        byteSize == nil && indexByteSize == nil ? nil : (byteSize ?? 0) + (indexByteSize ?? 0)
    }
    public var columns: [Column]
    public var foreignKeys: [ForeignKey]
    /// The row count comes from planner statistics, not from counting.
    public var isEstimate: Bool
    /// Quoted, schema-qualified name for SQL when `name` alone is not enough.
    public var sqlName: String?

    public init(name: String, rowCount: Int?, byteSize: Int?, columns: [Column], foreignKeys: [ForeignKey] = [],
                isEstimate: Bool = false, sqlName: String? = nil, indexByteSize: Int? = nil) {
        self.indexByteSize = indexByteSize
        self.isEstimate = isEstimate
        self.sqlName = sqlName
        self.name = name
        self.rowCount = rowCount
        self.byteSize = byteSize
        self.columns = columns
        self.foreignKeys = foreignKeys
    }
}

/// What every engine implements. Document and key-value shapes arrive with MongoDB and Redis.
public protocol DatabaseDriver: Sendable {
    func tables() async throws -> [TableInfo]
    func rows(of table: TableInfo, page: Page) async throws -> ResultSet
    func query(_ text: String, limit: Int) async throws -> ResultSet
    /// The SQL that creates the table.
    func definition(of table: TableInfo) async throws -> String
    /// Runs the statements in one transaction. Each must change exactly one row, otherwise nothing is saved.
    func apply(_ statements: [String]) async throws
}

extension DatabaseDriver {
    /// Built from what is known about the table, for engines that cannot give the original.
    public func definition(of table: TableInfo) async throws -> String {
        let keys = table.columns.filter(\.isPrimaryKey).map { SQLiteDriver.quote($0.name) }
        var lines = table.columns.map { "    \(SQLiteDriver.quote($0.name)) \($0.type)" }
        if !keys.isEmpty { lines.append("    PRIMARY KEY (\(keys.joined(separator: ", ")))") }
        lines += table.foreignKeys.map {
            "    FOREIGN KEY (\(SQLiteDriver.quote($0.column))) REFERENCES "
                + "\(SQLiteDriver.quote($0.referencedTable)) (\(SQLiteDriver.quote($0.referencedColumn)))"
        }
        return "CREATE TABLE \(SQLiteDriver.quote(table.name)) (\n" + lines.joined(separator: ",\n") + "\n);"
    }

    public func rows(of table: TableInfo, limit: Int) async throws -> ResultSet {
        try await rows(of: table, page: Page(limit: limit))
    }

    public func apply(_ statements: [String]) async throws {
        throw DatabaseError(message: "This database is read-only here.")
    }
}
