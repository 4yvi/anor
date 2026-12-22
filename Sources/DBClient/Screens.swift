import AppKit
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
                StatusDot(isOnline: model.isOnline(connection))
            }
            Text(connection.name).font(.title2.weight(.semibold)).lineLimit(1)
            Text((connection.location as NSString).abbreviatingWithTildeInPath)
                .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(connection.engine.rawValue)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if connection.isProduction { ProductionBadge() }
            }
        }
    }
}

/// Opened when a database is picked: what is inside and how big it is.
struct DatabaseScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let connection = model.connection {
            content(connection)
        }
    }

    private func clockText(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    private func subtitle(_ connection: ConnectionInfo) -> String {
        let text = "\(connection.engine.rawValue) · \((connection.location as NSString).abbreviatingWithTildeInPath)"
        let place = connection.remote == nil ? text : "\(text) · live over SSH"
        if model.isLoading { return "\(place) · loading…" }
        return model.loadedAt.map { "\(place) · loaded \(clockText($0))" } ?? place
    }

    private func content(_ connection: ConnectionInfo) -> some View {
        let engine = connection.engine
        let tables = model.tables
        let sizes = tables.compactMap(\.byteSize)
        let isWaiting = tables.isEmpty && model.isLoading
        return VStack(spacing: 14) {
            ScreenHeader(title: connection.name,
                         subtitle: subtitle(connection),
                         engine: engine) {
                Button("Refresh", systemImage: "arrow.clockwise") { model.reload() }
            }
            // Only engines with foreign keys have something to draw.
            let hasSchema = engine != .redis && engine != .mongodb && engine != .clickhouse
            let section = model.section == .diagram && !hasSchema ? .tables : model.section
            HStack(spacing: 6) {
                sectionTab(engine.objectsTitle, .tables, shown: section)
                if hasSchema { sectionTab("Diagram", .diagram, shown: section) }
                sectionTab("Console", .console, shown: section)
                Spacer()
            }
            if section == .console {
                ConsoleView(connection: connection).id(connection.id)
            } else {
                HStack(spacing: 14) {
                    StatCard(title: engine.objectsTitle, value: isWaiting ? nil : tables.count.formatted(),
                             symbol: "tablecells")
                    StatCard(title: engine.rowsTitle,
                             value: isWaiting ? nil : (tables.contains(where: \.isEstimate) ? "~" : "")
                                 + tables.compactMap(\.rowCount).reduce(0, +).formatted(), symbol: "number")
                    StatCard(title: "Size", value: isWaiting ? nil : sizes.isEmpty ? "—" : byteText(sizes.reduce(0, +)),
                             symbol: "internaldrive")
                }
                Card {
                    // The diagram always shows the whole schema: links would be lost with hidden tables.
                    if section == .tables {
                        @Bindable var model = model
                        HStack(spacing: 12) {
                            SearchField(prompt: "Find a \(engine == .redis || engine == .mongodb ? "name" : "table")",
                                        text: $model.search) {}
                                .frame(width: 280)
                            if !model.search.isEmpty {
                                Text("\(model.foundTables.count) of \(tables.count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if section == .diagram && !tables.isEmpty {
                        SchemaDiagram(tables: tables, tint: engine.tint) { model.show($0) }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .id(connection.id)
                    } else if tables.isEmpty || !model.foundTables.isEmpty {
                        list(model.foundTables, engine: engine)
                    } else {
                        ContentUnavailableView.search(text: model.search)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private func sectionTab(_ title: String, _ section: DatabaseSection, shown: DatabaseSection) -> some View {
        Button { model.section = section } label: {
            Text(title).tabChip(isSelected: section == shown).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(section == shown ? .isSelected : [])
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
                    if model.isLoading {
                        Skeleton(shape: .list).frame(maxHeight: .infinity, alignment: .top)
                    } else {
                        Text("Nothing here yet").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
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
    @State private var readAt: Date?
    @State private var edits: CellEdits = [:]
    @State private var review: Review?

    private struct Review: Identifiable {
        let id = UUID()
        let statements: [String]
    }

    var body: some View {
        if let connection = model.connection, let table = model.table {
            content(connection, table)
                .task(id: "\(connection.id) \(table.hashValue) \(model.generation)") { await load(connection, table) }
                // Unsaved values must not survive into a read-only view.
                .onChange(of: model.writable.contains(connection.id)) { edits = [:] }
                .sheet(item: $review) { review in
                    ReviewSheet(connection: connection, statements: review.statements) {
                        try await model.driver(for: connection).apply(review.statements)
                        edits = [:]
                        model.reload()
                    }
                }
        }
    }

    private func canWrite(_ connection: ConnectionInfo) -> Bool {
        model.writable.contains(connection.id) && connection.remote == nil
    }

    /// Below the grid while writes are on: what can be done, or what is waiting to be saved.
    @ViewBuilder
    private func editingBar(_ connection: ConnectionInfo, _ table: TableInfo, _ result: ResultSet) -> some View {
        if canWrite(connection) {
            HStack(spacing: 10) {
                if let obstacle = TableEdit.obstacle(table: table, result: result) {
                    Text(obstacle)
                } else if edits.isEmpty {
                    Text("Double-click a cell to edit, right-click for NULL.")
                } else {
                    Text(edits.count == 1 ? "1 unsaved change" : "\(edits.count) unsaved changes")
                        .foregroundStyle(.yellow)
                }
                Spacer()
                if !edits.isEmpty {
                    Button("Discard") { endTyping(); edits = [:] }
                    Button("Review SQL…") { startReview(connection, table, result) }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut("s")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    /// A value still being typed counts too.
    private func endTyping() { NSApp.keyWindow?.makeFirstResponder(nil) }

    private func startReview(_ connection: ConnectionInfo, _ table: TableInfo, _ result: ResultSet) {
        endTyping()
        do {
            let statements = try TableEdit.statements(table: table, result: result, edits: edits,
                                                      engine: connection.engine)
            if !statements.isEmpty { review = Review(statements: statements) }
        } catch {
            model.failure = error.localizedDescription
        }
    }

    private func content(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        VStack(spacing: 14) {
            ScreenHeader(title: table.name, subtitle: connection.name, engine: connection.engine) {
                Button("All \(connection.engine.objectsTitle.lowercased())", systemImage: "chevron.left") {
                    model.screen = .database
                }
                if let result { ExportMenu(result: result, name: table.name) }
                if connection.engine == .sqlite || connection.engine == .postgres {
                    WritesButton(connection: connection)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { model.reload() }
                    .labelStyle(.iconOnly)
                    .help("Read again (⌘R)")
                Button("Columns", systemImage: "sidebar.trailing") { withAnimation { showInspector.toggle() } }
            }
            HStack(spacing: 14) {
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        StatCard(title: connection.engine.rowsTitle, value: countText(table),
                                 symbol: "number")
                        StatCard(title: "Size", value: table.byteSize.map(byteText) ?? "—", symbol: "internaldrive")
                        StatCard(title: "Load time",
                                 value: result == nil && failure == nil ? nil : duration.map(timeText) ?? "—",
                                 symbol: "clock")
                    }
                    Card(title: "Data", detail: result.map { data in
                        readAt.map { "\(rowsText(data)) · loaded \($0.formatted(date: .omitted, time: .shortened))" }
                            ?? rowsText(data)
                    }) {
                        if let result {
                            let editable = canWrite(connection)
                                && TableEdit.obstacle(table: table, result: result) == nil
                            ResultGrid(result: result, edits: editable ? $edits : nil)
                            editingBar(connection, table, result)
                        } else if let failure {
                            ContentUnavailableView("Cannot read", systemImage: "exclamationmark.triangle",
                                                   description: Text(failure))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Skeleton(shape: .grid).frame(maxHeight: .infinity, alignment: .top).clipped()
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
        edits = [:]
        review = nil
        readAt = nil
        if !canWrite(connection), let cached = model.rows.entry(connection: connection.id, table: table.name) {
            result = cached.result
            duration = cached.duration
            readAt = cached.date
            return
        }
        do {
            let driver = try await model.driver(for: connection)
            let start = ContinuousClock.now
            let data = try await driver.rows(of: table, limit: AppModel.rowLimit)
            guard !Task.isCancelled else { return }
            let took = ContinuousClock.now - start
            duration = took
            result = data
            let entry = RowCache.Entry(result: data, duration: took)
            readAt = entry.date
            model.rows.store(entry, connection: connection.id, table: table.name)
            // For screenshots: `--edit` fills in two changes, `--review` opens them.
            let flags = CommandLine.arguments
            if flags.contains("--demo"), flags.contains("--edit"), data.rows.count > 3 {
                if !canWrite(connection) { model.setWritable(true, for: connection) }
                try? await Task.sleep(for: .milliseconds(500))
                edits = [CellRef(row: 1, column: 2): "shipped", CellRef(row: 3, column: 5): String?.none]
                if flags.contains("--review") { startReview(connection, table, data) }
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

struct ConsoleView: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo
    @State private var showHelp = false
    @State private var popup: CompletionPopup?

    var body: some View {
        content(connection)
            .onChange(of: console(connection).selected.id) { popup = nil }
            .task {
                if CommandLine.arguments.contains("--run") && console(connection).selected.result == nil {
                    run(connection)
                }
                showHelp = CommandLine.arguments.contains("--cheatsheet")
            }
    }

    private func console(_ connection: ConnectionInfo) -> ConsoleTabs { model.console(for: connection.id) }

    private func change(_ connection: ConnectionInfo, _ edit: (inout ConsoleTabs) -> Void) {
        model.changeConsole(connection.id, edit)
    }

    /// The text of one tab; the first one starts with a sample query.
    private func text(_ tab: ConsoleTab, _ connection: ConnectionInfo) -> Binding<String> {
        Binding {
            console(connection).tabs.first { $0.id == tab.id }?.text
                ?? ConsoleLanguage(connection.engine).sample(object: sampleObject(connection.engine))
        } set: { value in
            change(connection) { $0.update(tab.id) { $0.text = value } }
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
        let console = console(connection)
        let tab = console.selected
        return VStack(spacing: 14) {
            HStack(spacing: 12) {
                ConsoleTabBar(console: console) { edit in change(connection, edit) }
                GlassEffectContainer {
                    HStack(spacing: 8) {
                        WritesButton(connection: connection)
                            .disabled(console.isRunning)
                        Button("Help", systemImage: "questionmark.circle") { showHelp.toggle() }
                            .keyboardShortcut("/")
                            .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                                CheatSheet(language: language) { example in
                                    text(tab, connection).wrappedValue += "\n" + example
                                    showHelp = false
                                }
                            }
                        if let result = tab.result { ExportMenu(result: result, name: "query") }
                    }
                    .buttonStyle(.glass)
                }
            }
            Card(title: "Result", detail: tab.result.map(rowsText)) {
                // The card aligns leading; placeholders must fill it to sit in the middle.
                output(tab).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(tab.id)
            }
            Card {
                CodeEditor(text: text(tab, connection), language: language, suggest: { text, cursor, requested in
                    Completion.suggest(in: text, cursor: cursor, tables: model.tables, engine: connection.engine,
                                       requested: requested)
                }, popup: $popup)
                    .id(tab.id)
                    .overlay(alignment: .topLeading) {
                        if let popup { CompletionList(popup: popup) }
                    }
                    .zIndex(1)
                    .padding(8)
                    .background(Theme.wellFill, in: .rect(cornerRadius: 12))
                    .frame(height: 190)
                    .overlay(alignment: .bottomTrailing) {
                        GlassEffectContainer {
                            if tab.running != nil {
                                Button("Stop", systemImage: "stop.fill") {
                                    model.stopConsole(tab: tab.id, on: connection)
                                }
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
        }
    }

    @ViewBuilder private func output(_ tab: ConsoleTab) -> some View {
        if tab.running != nil {
            Skeleton(shape: .grid).frame(maxHeight: .infinity, alignment: .top).clipped()
        } else if let failure = tab.failure {
            ContentUnavailableView("Query failed", systemImage: "exclamationmark.triangle",
                                   description: Text(failure))
                .textSelection(.enabled)
        } else if let result = tab.result, !result.columns.isEmpty {
            ResultGrid(result: result)
        } else if let result = tab.result {
            ContentUnavailableView("Done", systemImage: "checkmark.circle",
                                   description: Text("Rows changed: \(result.changedRows)"))
        } else {
            ContentUnavailableView("No result yet", systemImage: "play.circle", description: Text("Press ⌘↩ to run."))
                .frame(maxHeight: .infinity)
        }
    }

    private func run(_ connection: ConnectionInfo) {
        let tab = console(connection).selected
        popup = nil
        model.runConsole(text(tab, connection).wrappedValue, tab: tab.id, on: connection)
    }
}

/// Tabs above the result: ⌘T opens one, ⌘W closes the current one.
struct ConsoleTabBar: View {
    let console: ConsoleTabs
    let change: ((inout ConsoleTabs) -> Void) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(console.tabs) { tab in chip(tab) }
                }
            }
            .scrollIndicators(.never)
            .fixedSize(horizontal: console.tabs.count < 6, vertical: true)
            Button("New tab", systemImage: "plus") { change { $0.add() } }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .padding(8)
                .contentShape(.rect)
                .keyboardShortcut("t")
                .help("New tab (⌘T)")
            Spacer(minLength: 0)
        }
        .background {
            // With a single tab ⌘W keeps closing the window.
            if console.tabs.count > 1 {
                Button("Close tab") { change { $0.close(console.selected.id) } }
                    .keyboardShortcut("w")
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
    }

    private func chip(_ tab: ConsoleTab) -> some View {
        let isSelected = tab.id == console.selected.id
        return HStack(spacing: 8) {
            Button(tab.title) { change { $0.select(tab.id) } }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            if tab.running != nil {
                Circle().fill(Theme.selection).frame(width: 6, height: 6).accessibilityLabel("Running")
            }
            if console.tabs.count > 1 {
                Button("Close \(tab.title)", systemImage: "xmark") { change { $0.close(tab.id) } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .tabChip(isSelected: isSelected)
    }
}

struct StatCard: View {
    let title: String
    /// `nil` while loading.
    let value: String?
    let symbol: String

    var body: some View {
        Card {
            Label(title, systemImage: symbol).foregroundStyle(.secondary)
            if let value {
                Text(value).font(.system(size: 28, weight: .semibold).monospacedDigit()).lineLimit(1)
            } else {
                SkeletonValue()
            }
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
