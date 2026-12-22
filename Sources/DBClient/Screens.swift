import DBCore
import SwiftUI

struct ConnectionsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            ScreenHeader(title: "Connections", subtitle: "\(model.connections.count) saved") {
                Button("Sample database", systemImage: "books.vertical") { Task { await model.openSample() } }
                Button("Add database…", systemImage: "plus") { model.draft = ConnectionDraft() }
            }
            if model.connections.isEmpty {
                ContentUnavailableView {
                    Label("No databases yet", systemImage: "cylinder")
                } description: {
                    Text("Add a SQLite or PostgreSQL database, or try the sample bookshop.")
                } actions: {
                    Button("Add database…") { model.draft = ConnectionDraft() }
                    Button("Create sample database") { Task { await model.openSample() } }
                }
                .frame(maxHeight: .infinity)
            } else {
                grid
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                ForEach(model.connections) { connection in
                    Button {
                        model.open(connection)
                    } label: {
                        card(connection)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { ConnectionMenu(connection: connection) }
                }
            }
        }
    }

    private func card(_ connection: ConnectionInfo) -> some View {
        Card {
            HStack {
                EngineBadge(engine: connection.engine, size: 40)
                Spacer()
                StatusDot(isOnline: model.isOnline(connection), isProduction: connection.isProduction)
            }
            Text(connection.name).font(.title2.weight(.semibold)).lineLimit(1)
            Text((connection.location as NSString).abbreviatingWithTildeInPath)
                .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text(connection.isProduction ? "\(connection.engine.rawValue) · production" : connection.engine.rawValue)
                .font(.callout)
                .foregroundStyle(connection.isProduction ? Color.red : .secondary)
        }
    }
}

/// Opened when a database is picked: what is inside and how big it is.
struct DatabaseScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showDiagram = CommandLine.arguments.contains("--diagram")

    var body: some View {
        if let connection = model.connection {
            content(connection)
        }
    }

    private func subtitle(_ connection: ConnectionInfo) -> String {
        let text = "\(connection.engine.rawValue) · \((connection.location as NSString).abbreviatingWithTildeInPath)"
        return connection.remote == nil ? text : "\(text) · live over SSH"
    }

    private func content(_ connection: ConnectionInfo) -> some View {
        let engine = connection.engine
        let tables = model.tables
        let sizes = tables.compactMap(\.byteSize)
        return VStack(spacing: 14) {
            ScreenHeader(title: connection.name,
                         subtitle: subtitle(connection),
                         engine: engine) {
                Button("Refresh", systemImage: "arrow.clockwise") { model.reload() }
                Button("Console", systemImage: "terminal") { model.screen = .editor }
            }
            HStack(spacing: 14) {
                StatCard(title: engine.objectsTitle, value: tables.count.formatted(), symbol: "tablecells")
                StatCard(title: engine.rowsTitle,
                         value: (tables.contains(where: \.isEstimate) ? "~" : "")
                             + tables.compactMap(\.rowCount).reduce(0, +).formatted(), symbol: "number")
                StatCard(title: "Size", value: sizes.isEmpty ? "—" : byteText(sizes.reduce(0, +)),
                         symbol: "internaldrive")
            }
            // Only engines with foreign keys have something to draw.
            let hasSchema = engine != .redis && engine != .mongodb && engine != .clickhouse
            Card {
                if hasSchema {
                    Picker("View", selection: $showDiagram) {
                        Text(engine.objectsTitle).tag(false)
                        Text("Diagram").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                } else {
                    Text(engine.objectsTitle).font(.headline)
                }
                if hasSchema && showDiagram && !tables.isEmpty {
                    SchemaDiagram(tables: tables, tint: engine.tint) { model.show($0) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(connection.id)
                } else {
                    list(tables, engine: engine)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder private func list(_ tables: [TableInfo], engine: Engine) -> some View {
                HStack {
                    Text("Name")
                    Spacer()
                    Text(engine.rowsTitle).frame(width: 110, alignment: .trailing)
                    Text(engine == .redis || engine == .mongodb ? "Fields" : "Columns")
                        .frame(width: 90, alignment: .trailing)
                    Text("Size").frame(width: 100, alignment: .trailing)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                if tables.isEmpty {
                    Group {
                        if model.isLoading { ProgressView() } else { Text("Nothing here yet").foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            let largest = max(1, tables.compactMap(\.rowCount).max() ?? 1)
                            ForEach(tables.sorted { ($0.rowCount ?? 0) > ($1.rowCount ?? 0) }) {
                                row($0, engine: engine, largest: largest)
                            }
                        }
                    }
                }
    }

    private func row(_ table: TableInfo, engine: Engine, largest: Int) -> some View {
        Button {
            model.show(table)
        } label: {
            HStack {
                Image(systemName: "tablecells").foregroundStyle(.secondary)
                Text(table.name).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                Capsule()
                    .fill(engine.tint.opacity(0.5))
                    .frame(width: max(4, 160 * Double(table.rowCount ?? 0) / Double(largest)), height: 6)
                    .frame(width: 160, alignment: .trailing)
                    .accessibilityHidden(true)
                Text(countText(table)).frame(width: 110, alignment: .trailing)
                Text(table.columns.count.formatted()).foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
                Text(table.byteSize.map(byteText) ?? "—").foregroundStyle(.secondary).frame(width: 100, alignment: .trailing)
            }
            .monospacedDigit()
            .padding(10)
            .background(Theme.wellFill, in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct TableScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = true
    @State private var result: ResultSet?
    @State private var failure: String?
    @State private var duration: Duration?

    var body: some View {
        if let connection = model.connection, let table = model.table {
            content(connection, table)
                .task(id: "\(connection.id) \(table.hashValue) \(model.generation)") { await load(connection, table) }
        }
    }

    private func content(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        VStack(spacing: 14) {
            ScreenHeader(title: table.name, subtitle: connection.name, engine: connection.engine) {
                Button("All \(connection.engine.objectsTitle.lowercased())", systemImage: "chevron.left") {
                    model.screen = .database
                }
                if let result { ExportMenu(result: result, name: table.name) }
                Button("Columns", systemImage: "sidebar.trailing") { withAnimation { showInspector.toggle() } }
            }
            HStack(spacing: 14) {
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        StatCard(title: connection.engine.rowsTitle, value: countText(table),
                                 symbol: "number")
                        StatCard(title: "Size", value: table.byteSize.map(byteText) ?? "—", symbol: "internaldrive")
                        StatCard(title: "Load time", value: duration.map(timeText) ?? "—", symbol: "clock")
                    }
                    Card(title: "Data", detail: result.map(rowsText)) {
                        if let result {
                            ResultGrid(result: result)
                        } else if let failure {
                            ContentUnavailableView("Cannot read", systemImage: "exclamationmark.triangle",
                                                   description: Text(failure))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                if showInspector { columns(table) }
            }
        }
    }

    private func columns(_ table: TableInfo) -> some View {
        Card(title: "Columns", detail: "\(table.columns.count)") {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(Array(table.columns.enumerated()), id: \.offset) { _, column in
                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundStyle(.yellow)
                                .opacity(column.isPrimaryKey ? 1 : 0)
                                .accessibilityHidden(!column.isPrimaryKey)
                            Text(column.name).lineLimit(1)
                            Spacer()
                            Text(column.type).font(.callout.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(width: 230)
    }

    private func load(_ connection: ConnectionInfo, _ table: TableInfo) async {
        result = nil
        failure = nil
        duration = nil
        do {
            let driver = try await model.driver(for: connection)
            let start = ContinuousClock.now
            let data = try await driver.rows(of: table, limit: AppModel.rowLimit)
            guard !Task.isCancelled else { return }
            duration = ContinuousClock.now - start
            result = data
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

struct EditorScreen: View {
    @Environment(AppModel.self) private var model
    @State private var result: ResultSet?
    @State private var failure: String?
    @State private var running: Task<Void, Never>?
    @State private var showHelp = false

    var body: some View {
        if let connection = model.connection {
            content(connection)
                .onChange(of: connection.id) { reset() }
                .onDisappear { running?.cancel() }
                .task {
                    if CommandLine.arguments.contains("--run") { run(connection) }
                    showHelp = CommandLine.arguments.contains("--cheatsheet")
                }
        }
    }

    private func draft(_ connection: ConnectionInfo) -> Binding<String> {
        Binding {
            model.drafts[connection.id]
                ?? ConsoleLanguage(connection.engine).sample(object: sampleObject(connection.engine))
        } set: {
            model.drafts[connection.id] = $0
        }
    }

    private func sampleObject(_ engine: Engine) -> String {
        guard let name = model.tables.first(where: { $0.name == "orders" })?.name ?? model.tables.first?.name else {
            return "sqlite_schema"
        }
        // PostgreSQL folds unquoted names to lower case.
        let plain = name.allSatisfy { ($0.isLetter && (engine != .postgres || $0.isLowercase)) || $0.isNumber || $0 == "_" }
        if ConsoleLanguage(engine) != .sql || plain { return name }
        return model.tables.first { $0.name == name }?.sqlName ?? SQLiteDriver.quote(name)
    }

    private func content(_ connection: ConnectionInfo) -> some View {
        let language = ConsoleLanguage(connection.engine)
        return VStack(spacing: 14) {
            ScreenHeader(title: "Console", subtitle: "\(connection.name) · \(language.rawValue)",
                         engine: connection.engine) {
                let isWritable = model.writable.contains(connection.id)
                Button(isWritable ? "Writes on" : "Read only", systemImage: isWritable ? "lock.open" : "lock") {
                    model.setWritable(!isWritable, for: connection)
                }
                .tint(isWritable ? .red : nil)
                .help(isWritable ? "Block changes to this database" : "Allow this console to change the database")
                // Remote SQLite is read-only for now.
                .disabled(running != nil || connection.remote != nil)
                Button("Help", systemImage: "questionmark.circle") { showHelp.toggle() }
                    .keyboardShortcut("/")
                    .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                        CheatSheet(language: language) { example in
                            draft(connection).wrappedValue += "\n" + example
                            showHelp = false
                        }
                    }
                if let result { ExportMenu(result: result, name: "query") }
            }
            Card {
                CodeEditor(text: draft(connection), language: language)
                    .padding(8)
                    .background(Theme.wellFill, in: .rect(cornerRadius: 12))
                    .frame(height: 190)
                    .overlay(alignment: .bottomTrailing) {
                        GlassEffectContainer {
                            if let running {
                                Button("Stop", systemImage: "stop.fill") { running.cancel() }
                                    .buttonStyle(.glass)
                                    .keyboardShortcut(".")
                            } else {
                                Button("Run", systemImage: "play.fill") { run(connection) }
                                    .buttonStyle(.glassProminent)
                                    .keyboardShortcut(.return)
                            }
                        }
                        .padding(10)
                    }
            }
            Card(title: "Result", detail: result.map(rowsText)) {
                // The card aligns leading; placeholders must fill it to sit in the middle.
                output.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private var output: some View {
        if running != nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let failure {
            ContentUnavailableView("Query failed", systemImage: "exclamationmark.triangle",
                                   description: Text(failure))
                .textSelection(.enabled)
        } else if let result, !result.columns.isEmpty {
            ResultGrid(result: result)
        } else if let result {
            ContentUnavailableView("Done", systemImage: "checkmark.circle",
                                   description: Text("Rows changed: \(result.changedRows)"))
        } else {
            ContentUnavailableView("No result yet", systemImage: "play.circle", description: Text("Press ⌘↩ to run."))
                .frame(maxHeight: .infinity)
        }
    }

    private func reset() {
        running?.cancel()
        running = nil
        result = nil
        failure = nil
    }

    private func run(_ connection: ConnectionInfo) {
        let text = draft(connection).wrappedValue
        reset()
        running = Task {
            do {
                let data = try await model.driver(for: connection).query(text, limit: AppModel.rowLimit)
                // A stopped or replaced run must not overwrite what is on screen.
                guard !Task.isCancelled else { return }
                result = data
                if model.writable.contains(connection.id) { model.reload() }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            running = nil
        }
    }
}

struct StatCard: View {
    let title: String
    let value: String
    let symbol: String

    var body: some View {
        Card {
            Label(title, systemImage: symbol).foregroundStyle(.secondary)
            Text(value).font(.system(size: 28, weight: .semibold).monospacedDigit()).lineLimit(1)
        }
    }
}

struct ExportMenu: View {
    let result: ResultSet
    let name: String
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu("Export", systemImage: "square.and.arrow.up") {
            if result.isTruncated { Text("Exports the \(result.rows.count.formatted()) rows shown") }
            Button("CSV…") { save("csv") { Data(Export.csv(result).utf8) } }
            Button("JSON…") { save("json") { try Export.json(result) } }
        }
        .menuStyle(.button)
        .fixedSize()
        .disabled(result.columns.isEmpty)
    }

    private func save(_ fileExtension: String, data: () throws -> Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(name).\(fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data().write(to: url, options: .atomic)
        } catch {
            model.failure = error.localizedDescription
        }
    }
}

func countText(_ table: TableInfo) -> String {
    guard let count = table.rowCount else { return "?" }
    return (table.isEstimate ? "~" : "") + count.formatted()
}

private func byteText(_ bytes: Int) -> String {
    Int64(bytes).formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US")))
}

private func timeText(_ duration: Duration) -> String {
    let milliseconds = Int(duration / .milliseconds(1))
    return milliseconds < 1000 ? "\(milliseconds) ms" : String(format: "%.1f s", Double(milliseconds) / 1000)
}

private func rowsText(_ result: ResultSet) -> String {
    let count = result.rows.count.formatted()
    return result.isTruncated ? "first \(count) rows" : "\(count) rows"
}
