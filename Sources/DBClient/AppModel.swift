import AppKit
import DBCore
import SwiftUI
import UniformTypeIdentifiers

enum Screen: String {
    case connections, database, table
}

/// The tabs of the database screen.
enum DatabaseSection {
    case tables, diagram, console
}

@MainActor @Observable
final class AppModel {
    static let rowLimit = 10_000

    var screen = Screen.connections
    var section = DatabaseSection.tables
    private(set) var connections: [ConnectionInfo] = []
    private(set) var connection: ConnectionInfo?
    private(set) var tables: [TableInfo] = []
    private(set) var table: TableInfo?
    var isLoading: Bool { connection.map { loads[$0.id] != nil } ?? false }
    /// When the table list on screen was read.
    var loadedAt: Date? { connection.flatMap { snapshots[$0.id]?.date } }
    /// Table lists and rows already read, so that switching between databases does not read them again.
    private var snapshots: [UUID: (tables: [TableInfo], date: Date)] = [:]
    var rows = RowCache()
    /// The page and order each table is shown with.
    var pages: [String: Page] = [:]
    /// Names of the tables open as tabs, per connection.
    private(set) var openTables: [UUID: [String]] = [:]
    /// Unsaved changes per table, with the rows they were made against. They survive leaving the table.
    var pending: [String: (result: ResultSet, changes: TableChanges)] = [:]
    /// Running reads, one per connection: switching away does not throw their work out.
    private var loads: [UUID: Task<Void, Never>] = [:]
    private(set) var writable: Set<UUID> = []
    /// Part of a table name; filters the sidebar and the database screen.
    var search = ""
    var foundTables: [TableInfo] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? tables : tables.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    var tableOrder = TableOrder()
    var showSidebar = true
    var failure: String?
    /// Console tabs per connection: texts, results and running queries outlive the screen.
    var consoles: [UUID: ConsoleTabs] = [:]

    /// The add or edit wizard, when open.
    var draft: ConnectionDraft?
    /// One attempt per connection, so that two screens asking at once open one driver.
    private var drivers: [UUID: Task<any DatabaseDriver, any Error>] = [:]
    private var online: Set<UUID> = []
    /// Grows with every reload, so that open data is read again.
    private(set) var generation = 0
    private let arguments = CommandLine.arguments
    /// `--demo` shows invented connections and `--open <file>` a single database; neither touches the saved list.
    private var isTemporary: Bool { arguments.contains("--demo") || arguments.contains("--open") }

    private static let folder = URL.applicationSupportDirectory.appendingPathComponent("DBClient")
    private static var listFile: URL { folder.appendingPathComponent("connections.json") }

    func isOnline(_ connection: ConnectionInfo) -> Bool { online.contains(connection.id) }

    func start() async {
        guard connections.isEmpty else { return }
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        if arguments.contains("--demo") {
            connections = DemoDriver.connections
        } else if let target = value(after: "--open") {
            if ["postgres://", "mysql://", "clickhouse://", "redis://", "mongodb://"].contains(where: target.hasPrefix) {
                addTemporaryServer(target)
            } else {
                add(URL(fileURLWithPath: target))
            }
        } else if let data = try? Data(contentsOf: Self.listFile) {
            do {
                connections = try JSONDecoder().decode([ConnectionInfo].self, from: data)
            } catch {
                // Keep the unreadable list: the next save would otherwise overwrite it.
                try? FileManager.default.moveItem(at: Self.listFile, to: Self.listFile.appendingPathExtension("broken"))
                failure = "The saved connection list could not be read and was set aside."
            }
        }

        // Flags used for screenshots.
        // `--add`, optionally followed by an engine and `ssh` or `direct`, opens the wizard at that point.
        if let index = arguments.firstIndex(of: "--add") {
            var wizard = ConnectionDraft()
            let rest = arguments.dropFirst(index + 1)
            wizard.engine = rest.first.flatMap { name in Engine.allCases.first { $0.rawValue.lowercased() == name } }
            if let engine = wizard.engine { wizard.server.port = AddDatabaseSheet.port(for: engine) }
            if let place = rest.dropFirst().first { wizard.overSSH = place == "ssh" }
            draft = wizard
        }
        if let name = value(after: "--connection"), let match = connections.first(where: { $0.name == name }) {
            open(match)
        }
        // `--screen editor` is the console tab of the database screen.
        let wanted = value(after: "--screen")
        if let target = wanted == "editor" ? .database : wanted.flatMap(Screen.init) {
            if connection == nil, target != .connections, let first = connections.first { open(first) }
            await connection.flatMap { loads[$0.id] }?.value
            if target == .table { table = tables.first { $0.name == "orders" } ?? tables.first }
            screen = target
            if wanted == "editor" { section = .console }
            if arguments.contains("--diagram") { section = .diagram }
        }
    }

    /// `--open postgres://user@host:port/database`, or `mysql://`, `clickhouse://`, `redis://host:port/0`, `mongodb://`; the password
    /// comes from `PGPASSWORD`, `MYSQL_PWD`, `CLICKHOUSE_PASSWORD`,
    /// `REDISCLI_AUTH` or `MONGODB_PASSWORD`. Nothing is stored.
    private func addTemporaryServer(_ address: String) {
        guard let url = URLComponents(string: address), let host = url.host else { return }
        let engine: Engine = switch url.scheme {
        case "mysql": .mysql
        case "clickhouse": .clickhouse
        case "redis": .redis
        case "mongodb": .mongodb
        default: .postgres
        }
        guard url.user != nil || engine.hasValuePanel else { return }
        let server = ServerSettings(host: host, port: url.port ?? AddDatabaseSheet.port(for: engine),
                                    database: String(url.path.dropFirst()), user: url.user ?? "", tls: .off)
        let info = ConnectionInfo(name: engine == .redis ? host : server.database, engine: engine,
                                  location: "\(host):\(server.port)/\(server.database)", server: server)
        let environment = ProcessInfo.processInfo.environment
        let driver: any DatabaseDriver = switch engine {
        case .mysql: MySQLDriver(settings: server, password: environment["MYSQL_PWD"] ?? "")
        case .clickhouse: ClickHouseDriver(settings: server, password: environment["CLICKHOUSE_PASSWORD"] ?? "")
        case .redis: RedisDriver(settings: server, password: environment["REDISCLI_AUTH"] ?? "")
        case .mongodb: MongoDriver(settings: server, password: environment["MONGODB_PASSWORD"] ?? "")
        default: PostgresDriver(settings: server, password: environment["PGPASSWORD"] ?? "")
        }
        drivers[info.id] = Task { driver }
        online.insert(info.id)
        connections.append(info)
        open(info)
    }

    func chooseDatabase() {
        let panel = NSOpenPanel()
        panel.message = "Choose a SQLite database"
        panel.allowedContentTypes = [.data]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        add(url)
    }

    func openSample() async {
        do {
            let url = Self.folder.appendingPathComponent("bookshop-sample.db")
            try await SampleDatabase.create(at: url)
            add(url)
        } catch {
            failure = error.localizedDescription
        }
    }

    private func add(_ url: URL) {
        if let known = connections.first(where: { $0.location == url.path }) {
            open(known)
            return
        }
        let new = ConnectionInfo(name: url.deletingPathExtension().lastPathComponent, engine: .sqlite,
                                 location: url.path)
        // A file that is not a database is reported and not remembered.
        do {
            let driver = try SQLiteDriver(path: url.path)
            drivers[new.id] = Task { driver }
            online.insert(new.id)
        } catch {
            failure = "\(url.lastPathComponent): \(error.localizedDescription)"
            return
        }
        connections.append(new)
        save()
        open(new)
    }

    /// Forgets the connection. The database file stays where it is.
    func remove(_ target: ConnectionInfo) {
        connections.removeAll { $0.id == target.id }
        drop(target.id)
        forget(target.id)
        Keychain.delete(for: target.id)
        Keychain.delete(for: target.id, suffix: Keychain.sshSuffix)
        consoles[target.id]?.reset()
        consoles[target.id] = nil
        openTables[target.id] = nil
        pending = pending.filter { !$0.key.hasPrefix("\(target.id) ") }
        writable.remove(target.id)
        if connection?.id == target.id {
            connection = nil
            table = nil
            tables = []
            screen = .connections
        }
        save()
    }

    private func save() {
        guard !isTemporary else { return }
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(connections).write(to: Self.listFile, options: .atomic)
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Connects before saving, so that a wrong address or password never reaches the list.
    func save(_ form: ConnectionDraft) async throws {
        let id = form.existing?.id ?? UUID()
        var server = form.server
        server.host = server.host.trimmingCharacters(in: .whitespaces)
        server.user = server.user.trimmingCharacters(in: .whitespaces)
        server.sshHost = form.overSSH == true ? server.sshHost.trimmingCharacters(in: .whitespaces) : ""
        if server.database.isEmpty {
            server.database = form.engine == .clickhouse ? "default" : form.engine == .redis ? "0" : server.user
        }
        if form.engine == .redis && Int(server.database) == nil {
            throw DatabaseError(message: "The Redis database is a number, usually 0.")
        }
        var ssh = form.ssh
        ssh.user = ssh.user.trimmingCharacters(in: .whitespaces)
        server.ssh = form.overSSH == true ? ssh : nil
        let secret = form.overSSH == true ? form.sshSecret : ""
        let login = SSHLogin(options: server.ssh, secret: secret)

        let info: ConnectionInfo
        let driver: any DatabaseDriver
        if form.engine == .sqlite && form.overSSH == true {
            let remote = RemoteFile(sshHost: server.sshHost, path: form.path.trimmingCharacters(in: .whitespaces),
                                    ssh: server.ssh)
            let live = RemoteSQLiteDriver(host: remote.sshHost, path: remote.path, login: login)
            try await live.connect()
            driver = live
            let fileName = ((remote.path as NSString).lastPathComponent as NSString).deletingPathExtension
            info = ConnectionInfo(id: id, name: form.name.isEmpty ? fileName : form.name, engine: .sqlite,
                                  location: "\(remote.sshHost):\(remote.path)", isProduction: form.isProduction,
                                  remote: remote)
        } else if form.engine == .sqlite {
            driver = try SQLiteDriver(path: form.path)
            let fileName = URL(fileURLWithPath: form.path).deletingPathExtension().lastPathComponent
            info = ConnectionInfo(id: id, name: form.name.isEmpty ? fileName : form.name, engine: .sqlite,
                                  location: form.path, isProduction: form.isProduction)
        } else {
            let engine = form.engine ?? .postgres
            if engine == .mysql {
                let mysql = MySQLDriver(settings: server, password: form.password, login: login)
                try await mysql.connect()
                driver = mysql
            } else if engine == .clickhouse {
                let clickhouse = ClickHouseDriver(settings: server, password: form.password, login: login)
                try await clickhouse.connect()
                driver = clickhouse
            } else if engine == .redis {
                let redis = RedisDriver(settings: server, password: form.password, login: login)
                try await redis.connect()
                driver = redis
            } else if engine == .mongodb {
                let mongo = MongoDriver(settings: server, password: form.password, login: login)
                try await mongo.connect()
                driver = mongo
            } else {
                let postgres = PostgresDriver(settings: server, password: form.password, login: login)
                try await postgres.connect()
                driver = postgres
            }
            info = ConnectionInfo(id: id, name: !form.name.isEmpty ? form.name : engine == .redis ? server.host : server.database,
                                  engine: engine,
                                  location: "\(server.host):\(server.port)/\(server.database)",
                                  isProduction: form.isProduction, server: server)
        }
        try Task.checkCancellation()
        if info.server != nil { try Keychain.save(form.password, for: id) }
        try Keychain.save(secret, for: id, suffix: Keychain.sshSuffix)
        drop(id)
        forget(id)
        consoles[id]?.reset()
        writable.remove(id)
        drivers[id] = Task { driver }
        online.insert(id)
        if let index = connections.firstIndex(where: { $0.id == id }) {
            connections[index] = info
        } else {
            connections.append(info)
        }
        save()
        if connection?.id == id { connection = nil }
        open(info)
    }

    func edit(_ target: ConnectionInfo) {
        var form = ConnectionDraft(existing: target, engine: target.engine, name: target.name,
                                   isProduction: target.isProduction)
        if let server = target.server {
            form.server = server
            form.overSSH = !server.sshHost.isEmpty
            form.password = Keychain.password(for: target.id)
            form.ssh = server.ssh ?? SSHOptions()
        } else if let remote = target.remote {
            form.server.sshHost = remote.sshHost
            form.ssh = remote.ssh ?? SSHOptions()
            form.path = remote.path
            form.overSSH = true
        } else {
            form.path = target.location
            form.overSSH = false
        }
        if form.overSSH == true { form.sshSecret = Keychain.password(for: target.id, suffix: Keychain.sshSuffix) }
        draft = form
    }

    private func drop(_ id: UUID) {
        drivers[id] = nil
        online.remove(id)
    }

    func driver(for target: ConnectionInfo) async throws -> any DatabaseDriver {
        if let attempt = drivers[target.id] { return try await attempt.value }
        let isDemo = arguments.contains("--demo")
        let allowWrites = writable.contains(target.id)
        let attempt = Task { () throws -> any DatabaseDriver in
            if isDemo { return DemoDriver(engine: target.engine) }
            if let remote = target.remote {
                let secret = Keychain.password(for: target.id, suffix: Keychain.sshSuffix)
                let live = RemoteSQLiteDriver(host: remote.sshHost, path: remote.path,
                                              login: SSHLogin(options: remote.ssh, secret: secret))
                try await live.connect()
                return live
            }
            if target.engine == .sqlite { return try SQLiteDriver(path: target.location, writable: allowWrites) }
            if target.engine == .postgres, let server = target.server {
                let driver = PostgresDriver(
                    settings: server, password: Keychain.password(for: target.id), writable: allowWrites,
                    login: SSHLogin(options: server.ssh,
                                    secret: Keychain.password(for: target.id, suffix: Keychain.sshSuffix)))
                try await driver.connect()
                return driver
            }
            if target.engine == .mysql, let server = target.server {
                let driver = MySQLDriver(
                    settings: server, password: Keychain.password(for: target.id), writable: allowWrites,
                    login: SSHLogin(options: server.ssh,
                                    secret: Keychain.password(for: target.id, suffix: Keychain.sshSuffix)))
                try await driver.connect()
                return driver
            }
            if target.engine == .clickhouse, let server = target.server {
                let driver = ClickHouseDriver(
                    settings: server, password: Keychain.password(for: target.id), writable: allowWrites,
                    login: SSHLogin(options: server.ssh,
                                    secret: Keychain.password(for: target.id, suffix: Keychain.sshSuffix)))
                try await driver.connect()
                return driver
            }
            if target.engine == .redis, let server = target.server {
                let driver = RedisDriver(
                    settings: server, password: Keychain.password(for: target.id), writable: allowWrites,
                    login: SSHLogin(options: server.ssh,
                                    secret: Keychain.password(for: target.id, suffix: Keychain.sshSuffix)))
                try await driver.connect()
                return driver
            }
            if target.engine == .mongodb, let server = target.server {
                let driver = MongoDriver(
                    settings: server, password: Keychain.password(for: target.id), writable: allowWrites,
                    login: SSHLogin(options: server.ssh,
                                    secret: Keychain.password(for: target.id, suffix: Keychain.sshSuffix)))
                try await driver.connect()
                return driver
            }
            throw DatabaseError(message: "\(target.engine.rawValue) is not supported yet.")
        }
        drivers[target.id] = attempt
        do {
            let driver = try await attempt.value
            if drivers[target.id] == attempt {
                online.insert(target.id)
            }
            return driver
        } catch {
            if drivers[target.id] == attempt { drop(target.id) }
            throw error
        }
    }

    func setWritable(_ allow: Bool, for target: ConnectionInfo) {
        if allow { writable.insert(target.id) } else { writable.remove(target.id) }
        drop(target.id)
        // Unsaved values must not survive into a read-only view.
        if !allow { pending = pending.filter { !$0.key.hasPrefix("\(target.id) ") } }
        // Nobody should edit values that were read a while ago.
        if allow && connection?.id == target.id { generation += 1 }
    }

    /// Shows a database, from the cache when it has been read before.
    func open(_ target: ConnectionInfo) {
        if target.id != connection?.id {
            table = nil
            search = ""
        }
        connection = target
        screen = .database
        section = .tables
        if let snapshot = snapshots[target.id] {
            tables = snapshot.tables
        } else {
            tables = []
            if loads[target.id] == nil { load(target) }
        }
    }

    /// Shows the console tab of a database, with the given query tab selected.
    func openConsole(_ target: ConnectionInfo, tab: Int? = nil) {
        open(target)
        section = .console
        if let tab { changeConsole(target.id) { $0.select(tab) } }
    }

    func console(for id: UUID) -> ConsoleTabs { consoles[id] ?? ConsoleTabs() }

    func changeConsole(_ id: UUID, _ edit: (inout ConsoleTabs) -> Void) {
        var console = console(for: id)
        edit(&console)
        consoles[id] = console
    }

    func show(_ target: TableInfo) {
        table = target
        screen = .table
        guard let id = connection?.id, openTables[id]?.contains(target.name) != true else { return }
        openTables[id, default: []].append(target.name)
    }

    /// Closing the current tab moves to its neighbour; closing the last one returns to the database.
    func closeTable(_ name: String) {
        guard let id = connection?.id, let index = openTables[id]?.firstIndex(of: name) else { return }
        openTables[id]?.remove(at: index)
        guard table?.name == name else { return }
        let rest = openTables[id] ?? []
        let next = rest.isEmpty ? nil : rest[min(index, rest.count - 1)]
        if let next, let found = tables.first(where: { $0.name == next }) {
            show(found)
        } else {
            table = nil
            screen = .database
        }
    }

    func runConsole(_ text: String, tab: Int, on target: ConnectionInfo) {
        var console = consoles[target.id] ?? ConsoleTabs()
        console.update(tab) { current in
            current.running?.cancel()
            current.result = nil
            current.failure = nil
            current.running = Task {
                do {
                    let data = try await driver(for: target).query(text, limit: Self.rowLimit)
                    // A stopped or replaced run must not overwrite what is in the tab.
                    guard !Task.isCancelled else { return }
                    finish(tab, on: target) { $0.result = data }
                    // Anything may have changed, including the structure.
                    if writable.contains(target.id) && connection?.id == target.id { reload() }
                } catch {
                    // Stopped by the Stop button; a replaced run was already overwritten above.
                    guard !Task.isCancelled else { return }
                    finish(tab, on: target) { $0.failure = error.localizedDescription }
                }
            }
        }
        consoles[target.id] = console
    }

    func stopConsole(tab: Int, on target: ConnectionInfo) {
        finish(tab, on: target) { $0.running?.cancel() }
    }

    private func finish(_ tab: Int, on target: ConnectionInfo, _ change: (inout ConsoleTab) -> Void) {
        consoles[target.id]?.update(tab) {
            change(&$0)
            $0.running = nil
        }
    }

    /// Reads the database again, forgetting what was cached.
    func reload() {
        guard let target = connection else { return }
        forget(target.id)
        load(target)
    }

    private func forget(_ id: UUID) {
        loads[id]?.cancel()
        loads[id] = nil
        snapshots[id] = nil
        rows.remove(connection: id)
    }

    private func load(_ target: ConnectionInfo) {
        loads[target.id] = Task {
            do {
                let found = try await driver(for: target).tables()
                guard !Task.isCancelled else { return }
                snapshots[target.id] = (found, Date())
                if connection?.id == target.id {
                    tables = found
                    table = table.flatMap { old in found.first { $0.name == old.name } }
                    generation += 1
                }
            } catch {
                guard !Task.isCancelled else { return }
                drop(target.id)
                if connection?.id == target.id {
                    tables = []
                    table = nil
                }
                failure = "\(target.name): \(error.localizedDescription)"
            }
            loads[target.id] = nil
        }
    }
}
