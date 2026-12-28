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
        let sizes = tables.compactMap(\.totalByteSize)
        let data = tables.compactMap(\.byteSize).reduce(0, +)
        let indexes = tables.compactMap(\.indexByteSize).reduce(0, +)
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
                    // Redis would have to be asked about every key to add up a size.
                    if engine != .redis {
                        StatCard(title: "Size",
                                 value: isWaiting ? nil : sizes.isEmpty ? "—" : byteText(sizes.reduce(0, +)),
                                 symbol: "internaldrive",
                                 detail: sizes.isEmpty ? nil : "data \(byteText(data)) · indexes \(byteText(indexes))")
                    }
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
                    sortHeader("Name", .name)
                    Spacer()
                    sortHeader(engine.rowsTitle, .rows).frame(width: 110, alignment: .trailing)
                    // Every Redis group shows the same columns, so counting them says nothing.
                    if engine != .redis {
                        sortHeader(engine == .mongodb ? "Fields" : "Columns", .columns)
                            .frame(width: 90, alignment: .trailing)
                    }
                    if engine != .redis {
                        sortHeader("Data", .data).frame(width: 90, alignment: .trailing)
                        sortHeader("Indexes", .indexes).frame(width: 90, alignment: .trailing)
                        sortHeader("Total", .size).frame(width: 90, alignment: .trailing)
                    }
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
                            ForEach(model.tableOrder.sorted(tables)) {
                                row($0, engine: engine, largest: largest)
                            }
                        }
                    }
                }
    }

    private func sizeText(_ bytes: Int?) -> some View {
        Text(bytes.map(byteText) ?? "—").foregroundStyle(.secondary).lineLimit(1)
            .frame(width: 90, alignment: .trailing)
    }

    /// A column title that sorts the list; the arrow marks the column in use.
    private func sortHeader(_ title: String, _ key: TableOrder.Key) -> some View {
        let order = model.tableOrder
        return Button { model.tableOrder.toggle(key) } label: {
            HStack(spacing: 4) {
                Text(title)
                if order.key == key {
                    Image(systemName: order.ascending ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold))
                }
            }
            .foregroundStyle(order.key == key ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Sort by \(title.lowercased())")
        .accessibilityValue(order.key == key ? (order.ascending ? "ascending" : "descending") : "")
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
                    .frame(width: max(4, 120 * Double(table.rowCount ?? 0) / Double(largest)), height: 6)
                    .frame(width: 120, alignment: .trailing)
                    .accessibilityHidden(true)
                Text(countText(table)).frame(width: 110, alignment: .trailing)
                if engine != .redis {
                    Text(table.columns.count.formatted()).foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .trailing)
                }
                if engine != .redis {
                    sizeText(table.byteSize)
                    sizeText(table.indexByteSize)
                    sizeText(table.totalByteSize)
                }
            }
            .monospacedDigit()
            .padding(10)
            .background(Theme.wellFill, in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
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
        return model.tables.first { $0.name == name }?.sqlName ?? engine.quote(name)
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
                                CheatSheet(language: language, engine: connection.engine) { example in
                                    text(tab, connection).wrappedValue += "\n" + example
                                    showHelp = false
                                }
                            }
                        if let result = tab.result { ExportMenu(result: result, name: "query") }
                    }
                    .buttonStyle(.panel)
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
                                .buttonStyle(.panel)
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
                // SwiftUI does not refresh the action of an invisible button, so the tab is looked up on every press.
                Button("Close tab") { change { $0.close($0.selected.id) } }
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
    var detail: String?

    var body: some View {
        Card {
            Label(title, systemImage: symbol).foregroundStyle(.secondary)
            if let value {
                Text(value).font(.system(size: 28, weight: .semibold).monospacedDigit()).lineLimit(1)
            } else {
                SkeletonValue()
            }
            Text(detail ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct ExportMenu: View {
    let result: ResultSet
    let name: String
    /// Set for a table: rows can then be written back as `INSERT` statements.
    var table: (info: TableInfo, engine: Engine)?
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu("Export", systemImage: "square.and.arrow.up") {
            if result.isTruncated { Text("Exports the \(result.rows.count.formatted()) rows shown") }
            Button("CSV…") { save("csv") { Data(Export.csv(result).utf8) } }
            Button("JSON…") { save("json") { try Export.json(result) } }
            if let table {
                Button("SQL Inserts…") {
                    save("sql") { Data(Export.sqlInserts(result, table: table.info, engine: table.engine).utf8) }
                }
            }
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

func byteText(_ bytes: Int) -> String {
    Int64(bytes).formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US")))
}

func timeText(_ duration: Duration) -> String {
    let milliseconds = Int(duration / .milliseconds(1))
    return milliseconds < 1000 ? "\(milliseconds) ms" : String(format: "%.1f s", Double(milliseconds) / 1000)
}

private func rowsText(_ result: ResultSet) -> String {
    let count = result.rows.count.formatted()
    return result.isTruncated ? "first \(count) rows" : "\(count) rows"
}
