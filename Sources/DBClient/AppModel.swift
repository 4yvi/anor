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

    private var drivers: [UUID: any DatabaseDriver] = [:]
    private var loading: Task<Void, Never>?
    private let arguments = CommandLine.arguments
    /// `--demo` shows invented connections and `--open <file>` a single database; neither touches the saved list.
    private var isTemporary: Bool { arguments.contains("--demo") || arguments.contains("--open") }

    private static let folder = URL.applicationSupportDirectory.appendingPathComponent("DBClient")
    private static var listFile: URL { folder.appendingPathComponent("connections.json") }

    func isOnline(_ connection: ConnectionInfo) -> Bool { drivers[connection.id] != nil }

    func start() async {
        guard connections.isEmpty else { return }
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        if arguments.contains("--demo") {
            connections = DemoDriver.connections
        } else if let path = value(after: "--open") {
            add(URL(fileURLWithPath: path))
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
            drivers[new.id] = try SQLiteDriver(path: url.path)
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
        drivers[target.id] = nil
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

    func driver(for target: ConnectionInfo) throws -> any DatabaseDriver {
        if let driver = drivers[target.id] { return driver }
        let driver: any DatabaseDriver
        if arguments.contains("--demo") {
            driver = DemoDriver(engine: target.engine)
        } else if target.engine == .sqlite {
            driver = try SQLiteDriver(path: target.location, writable: writable.contains(target.id))
        } else {
            throw DatabaseError(message: "\(target.engine.rawValue) is not supported yet.")
        }
        drivers[target.id] = driver
        return driver
    }

    func setWritable(_ allow: Bool, for target: ConnectionInfo) {
        if allow { writable.insert(target.id) } else { writable.remove(target.id) }
        drivers[target.id] = nil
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
                drivers[target.id] = nil
                failure = "\(target.name): \(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}
