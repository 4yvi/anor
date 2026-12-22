import AppKit
import DBCore
import SwiftUI
import UniformTypeIdentifiers

enum Screen: String {
    case connections, database, table, editor
}

@MainActor @Observable
final class AppModel {
    static let rowLimit = 10_000

    var screen = Screen.connections
    private(set) var connections: [ConnectionInfo] = []
    private(set) var connection: ConnectionInfo?
    private(set) var tables: [TableInfo] = []
    private(set) var table: TableInfo?
    private(set) var isLoading = false
    private(set) var writable: Set<UUID> = []
    var search = ""
    var showSidebar = true
    var failure: String?
    /// Console text per connection, so switching databases does not lose it.
    var drafts: [UUID: String] = [:]

    /// The server connection form, when open.
    var draft: ServerDraft?
    /// One attempt per connection, so that two screens asking at once open one driver.
    private var drivers: [UUID: Task<any DatabaseDriver, any Error>] = [:]
    private var online: Set<UUID> = []
    private var loading: Task<Void, Never>?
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
            if target.hasPrefix("postgres://") {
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
        if arguments.contains("--new-server") { draft = ServerDraft() }
        if let name = value(after: "--connection"), let match = connections.first(where: { $0.name == name }) {
            open(match)
        }
        if let target = value(after: "--screen").flatMap(Screen.init) {
            if connection == nil, target != .connections, let first = connections.first { open(first) }
            await loading?.value
            if target == .table { table = tables.first { $0.name == "orders" } ?? tables.first }
            screen = target
        }
    }

    /// `--open postgres://user@host:port/database`, password from `PGPASSWORD`. Nothing is stored.
    private func addTemporaryServer(_ address: String) {
        guard let url = URLComponents(string: address), let host = url.host, let user = url.user else { return }
        let server = ServerSettings(host: host, port: url.port ?? 5432, database: String(url.path.dropFirst()),
                                    user: user, tls: .off)
        let info = ConnectionInfo(name: server.database, engine: .postgres,
                                  location: "\(host):\(server.port)/\(server.database)", server: server)
        let driver = PostgresDriver(settings: server,
                                    password: ProcessInfo.processInfo.environment["PGPASSWORD"] ?? "")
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
        Keychain.delete(for: target.id)
        drafts[target.id] = nil
        writable.remove(target.id)
        if connection?.id == target.id {
            loading?.cancel()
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
    func save(_ form: ServerDraft) async throws {
        var server = form.server
        server.host = server.host.trimmingCharacters(in: .whitespaces)
        server.user = server.user.trimmingCharacters(in: .whitespaces)
        server.sshHost = server.sshHost.trimmingCharacters(in: .whitespaces)
        if server.database.isEmpty { server.database = server.user }
        let id = form.existing?.id ?? UUID()
        let info = ConnectionInfo(id: id, name: form.name.isEmpty ? server.database : form.name, engine: .postgres,
                                  location: "\(server.host):\(server.port)/\(server.database)",
                                  isProduction: form.isProduction, server: server)
        let driver = PostgresDriver(settings: server, password: form.password)
        try await driver.connect()
        try Task.checkCancellation()
        try Keychain.save(form.password, for: id)
        drop(id)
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
        guard let server = target.server else { return }
        draft = ServerDraft(existing: target, name: target.name, server: server,
                            password: Keychain.password(for: target.id), isProduction: target.isProduction)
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
            if target.engine == .sqlite { return try SQLiteDriver(path: target.location, writable: allowWrites) }
            if target.engine == .postgres, let server = target.server {
                let driver = PostgresDriver(settings: server, password: Keychain.password(for: target.id),
                                            writable: allowWrites)
                try await driver.connect()
                return driver
            }
            throw DatabaseError(message: "\(target.engine.rawValue) is not supported yet.")
        }
        drivers[target.id] = attempt
        do {
            let driver = try await attempt.value
            if drivers[target.id] == attempt { online.insert(target.id) }
            return driver
        } catch {
            if drivers[target.id] == attempt { drop(target.id) }
            throw error
        }
    }

    func setWritable(_ allow: Bool, for target: ConnectionInfo) {
        if allow { writable.insert(target.id) } else { writable.remove(target.id) }
        drop(target.id)
    }

    func open(_ target: ConnectionInfo) {
        if target.id != connection?.id {
            tables = []
            table = nil
            search = ""
        }
        connection = target
        screen = .database
        reload()
    }

    func show(_ target: TableInfo) {
        table = target
        screen = .table
    }

    /// Reads the table list again. Only the latest request may publish its answer.
    func reload() {
        guard let target = connection else { return }
        loading?.cancel()
        isLoading = true
        loading = Task {
            do {
                let found = try await driver(for: target).tables()
                guard !Task.isCancelled else { return }
                tables = found
                table = table.flatMap { old in found.first { $0.name == old.name } }
            } catch {
                guard !Task.isCancelled else { return }
                tables = []
                table = nil
                drop(target.id)
                failure = "\(target.name): \(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}
