import DBCore
import SwiftUI

struct TableScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = false
    @State private var result: ResultSet?
    @State private var failure: String?
    @State private var duration: Duration?
    @State private var readAt: Date?
    @State private var changes = TableChanges()
    @State private var selection: Set<Int> = []
    @State private var review: Review?
    @State private var definition: Definition?
    @State private var search = GridSearch()
    @State private var showSearch = CommandLine.arguments.contains("--find")
    @FocusState private var searchFocused: Bool
    /// The match the arrows stand on.
    @State private var match = 0

    private struct Definition: Identifiable {
        let id = UUID()
        let table: String
        let script: String
    }

    private struct Review: Identifiable {
        let id = UUID()
        let statements: [String]
    }

    var body: some View {
        if let connection = model.connection, let table = model.table {
            content(connection, table)
                .task(id: "\(connection.id) \(table.hashValue) \(model.generation) \(page(connection, table))") {
                    await load(connection, table)
                }
                .onChange(of: model.writable.contains(connection.id)) { changes = TableChanges(loaded: changes.loaded) }
                .onChange(of: changes) { keep(connection, table) }
                .onChange(of: search) { match = 0 }
                .sheet(item: $definition) { DefinitionSheet(table: $0.table, script: $0.script) }
                .sheet(item: $review) { review in
                    ReviewSheet(connection: connection, statements: review.statements) {
                        try await model.driver(for: connection).apply(review.statements)
                        changes = TableChanges(loaded: changes.loaded)
                        model.pending[key(connection, table)] = nil
                        model.reload()
                    }
                }
        }
    }

    // MARK: Layout

    private func content(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        VStack(spacing: 14) {
            ScreenHeader(title: table.name, subtitle: subtitle(connection, table), engine: connection.engine) {
                Button("All \(connection.engine.objectsTitle.lowercased())", systemImage: "chevron.left") {
                    model.screen = .database
                }
                if let result {
                    ExportMenu(result: result, name: table.name,
                               table: ConsoleLanguage(connection.engine) == .sql ? (table, connection.engine) : nil)
                }
                if connection.engine.editsRows {
                    WritesButton(connection: connection)
                }
                if !connection.engine.hasValuePanel {
                    Button("Columns", systemImage: "sidebar.trailing") { withAnimation { showInspector.toggle() } }
                }
            }
            tabs(connection)
            HStack(spacing: 14) {
                Card {
                    toolbar(connection, table)
                    if showSearch { searchBar }
                    grid(connection, table)
                }
                if connection.engine.hasValuePanel {
                    if let key = selectedKey { KeyPanel(connection: connection, key: key, table: table.name) }
                } else if showInspector {
                    columns(table)
                }
            }
        }
    }

    /// The open tables of this database. ⌘W closes the current one.
    private func tabs(_ connection: ConnectionInfo) -> some View {
        let names = (model.openTables[connection.id] ?? []).filter { name in model.tables.contains { $0.name == name } }
        return HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(names, id: \.self) { name in tab(name, connection) }
                }
            }
            .scrollIndicators(.never)
            Spacer(minLength: 0)
        }
        .background {
            Button("Close table") { if let name = model.table?.name { model.closeTable(name) } }
                .keyboardShortcut("w")
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private func tab(_ name: String, _ connection: ConnectionInfo) -> some View {
        let isSelected = model.table?.name == name
        return HStack(spacing: 8) {
            Button {
                if let found = model.tables.first(where: { $0.name == name }) { model.show(found) }
            } label: {
                Label(name, systemImage: "tablecells").lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if connection.isProduction { ProductionBadge() }
            if model.pending["\(connection.id) \(name)"] != nil {
                Circle().fill(.yellow).frame(width: 6, height: 6).accessibilityLabel("Unsaved changes")
            }
            Button("Close \(name)", systemImage: "xmark") { model.closeTable(name) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .tabChip(isSelected: isSelected)
    }

    private func subtitle(_ connection: ConnectionInfo, _ table: TableInfo) -> String {
        var parts = [connection.name, "\(countText(table)) \(connection.engine.rowsTitle.lowercased())"]
        if let size = table.totalByteSize { parts.append(byteText(size)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func grid(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        if let result {
            let editable = canWrite(connection) && TableEdit.obstacle(table: table, result: result) == nil
            let found = matches(result)
            ResultGrid(
                result: result, changes: editable ? $changes : nil, selection: $selection,
                rows: showSearch && search.filtersRows && !search.text.isEmpty ? unique(found.map(\.row)) : nil,
                matches: Set(found), current: found.indices.contains(match) ? found[match] : nil,
                offset: page(connection, table).offset, sort: page(connection, table).sort,
                onSort: { column in
                    // Values being edited belong to the rows on screen.
                    // Keys are read one page at a time, so only their names can be put in order.
                    let canSort = changes.isEmpty && (connection.engine != .redis || column == "key")
                    if canSort { setPage(connection, table) { $0.toggleSort(column) } }
                })
            editingBar(connection, table, result)
        } else if let failure {
            ContentUnavailableView("Cannot read", systemImage: "exclamationmark.triangle",
                                   description: Text(failure))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Skeleton(shape: .grid).frame(maxHeight: .infinity, alignment: .top).clipped()
        }
    }

    // MARK: Toolbar

    private func toolbar(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        let page = page(connection, table)
        let shown = result?.rows.count ?? 0
        let hasMore = result?.isTruncated == true
        // An estimate cannot tell where the last page starts.
        let total = table.isEstimate ? nil : table.rowCount
        return HStack(spacing: 4) {
            Group {
                tool("First page", "backward.end", isOn: page.offset > 0) { $0.offset = 0 }
                tool("Previous page", "chevron.left", isOn: page.offset > 0) { $0.offset = max(0, $0.offset - $0.limit) }
                Menu {
                    ForEach(Page.sizes, id: \.self) { size in
                        Button("\(size.formatted()) rows") {
                            setPage(connection, table) { $0.limit = size; $0.offset = 0 }
                        }
                    }
                } label: {
                    Text(shown == 0 ? "\(page.limit.formatted()) rows"
                         : "\((page.offset + 1).formatted())–\((page.offset + shown).formatted())"
                         + (total.map { " of \($0.formatted())" } ?? ""))
                        .monospacedDigit()
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .fixedSize()
                .padding(.horizontal, 6)
                .help("Rows per page: \(page.limit.formatted())")
                tool("Next page", "chevron.right", isOn: hasMore) { $0.offset += $0.limit }
                tool("Last page", "forward.end", isOn: hasMore && total != nil) {
                    $0.offset = max(0, ((total ?? 1) - 1) / $0.limit * $0.limit)
                }
            }
            .disabled(!changes.isEmpty)
            separator
            iconButton("Read again (⌘R)", "arrow.clockwise", isOn: changes.isEmpty) { model.reload() }
            if connection.engine.editsRows {
                separator
                rowTools(connection, table)
            }
            separator
            iconButton("Find in data (⌘F)", "magnifyingglass", isActive: showSearch) { toggleSearch() }
                .keyboardShortcut("f")
            if ConsoleLanguage(connection.engine) == .sql {
                Button("DDL") { showDefinition(connection, table) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .contentShape(.rect)
                    .help("Show the SQL that creates this table")
            }
            Spacer()
            if let readAt, let duration {
                Text("\(timeText(duration)) · \(readAt.formatted(date: .omitted, time: .shortened))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Load time and when the rows were read")
            }
        }
    }

    /// Add, delete, revert and send. Off until writes are on.
    @ViewBuilder private func rowTools(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        let editable = result.map { canWrite(connection) && TableEdit.obstacle(table: table, result: $0) == nil }
            ?? false
        let hint = canWrite(connection) ? "" : " (turn writes on first)"
        iconButton("Add row\(hint)", "plus", isOn: editable) {
            endTyping()
            showSearch = false
            changes.addRow()
        }
        iconButton("Delete selected rows\(hint)", "minus", isOn: editable && !selection.isEmpty) {
            endTyping()
            changes.delete(selection)
            selection = []
        }
        iconButton("Revert selected rows, or everything", "arrow.uturn.backward", isOn: !changes.isEmpty) {
            endTyping()
            if selection.isEmpty {
                changes = TableChanges(loaded: changes.loaded)
            } else {
                changes.revert(selection)
                selection = []
            }
        }
        iconButton("Review and apply (⌘S)", "arrow.up", isOn: !changes.isEmpty) {
            if let result { startReview(connection, table, result) }
        }
    }

    private func showDefinition(_ connection: ConnectionInfo, _ table: TableInfo) {
        Task {
            do {
                let script = try await model.driver(for: connection).definition(of: table)
                definition = Definition(table: table.name, script: script)
            } catch {
                model.failure = error.localizedDescription
            }
        }
    }

    /// Opens the search bar ready to type. ⌘F with the bar open and the cursor elsewhere returns to it.
    private func toggleSearch() {
        if showSearch && !searchFocused {
            searchFocused = true
        } else {
            showSearch.toggle()
        }
    }

    private var separator: some View { Divider().frame(height: 16).padding(.horizontal, 6) }

    private func tool(_ title: String, _ symbol: String, isOn: Bool,
                      _ change: @escaping (inout Page) -> Void) -> some View {
        iconButton(title, symbol, isOn: isOn) {
            if let connection = model.connection, let table = model.table { setPage(connection, table, change) }
        }
    }

    private func iconButton(_ title: String, _ symbol: String, isOn: Bool = true, isActive: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .frame(width: 26, height: 24)
            .contentShape(.rect)
            .foregroundStyle(isActive ? Theme.selection : .primary)
            .background(isActive ? Theme.selection.opacity(0.14) : .clear, in: .rect(cornerRadius: 6))
            .opacity(isOn ? 1 : 0.3)
            .disabled(!isOn)
            .help(title)
    }

    // MARK: Search

    private var searchBar: some View {
        let found = result.map(matches) ?? []
        return HStack(spacing: 8) {
            SearchField(prompt: "Find in the loaded rows", text: $search.text, focused: $searchFocused) {}
                // The bar has just appeared: the cursor goes straight into it.
                .onAppear { searchFocused = true }
                .frame(width: 260)
                .onSubmit { step(1, found.count) }
            toggle("Cc", "Match case", $search.matchesCase)
            toggle(".*", "Regular expression", $search.isRegex)
            toggle("W", "Whole word", $search.wholeWord)
            separator
            iconButton("Previous match", "arrow.up", isOn: !found.isEmpty) { step(-1, found.count) }
            iconButton("Next match", "arrow.down", isOn: !found.isEmpty) { step(1, found.count) }
            if !search.text.isEmpty {
                Text(found.isEmpty ? "No matches" : "\(min(match + 1, found.count)) of \(found.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Toggle("Filter rows", isOn: $search.filtersRows).toggleStyle(.checkbox)
            Spacer(minLength: 0)
        }
    }

    private func toggle(_ title: String, _ help: String, _ isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            Text(title).font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(width: 28, height: 24)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn.wrappedValue ? Theme.selection : .secondary)
        .background(isOn.wrappedValue ? Theme.selection.opacity(0.14) : .clear, in: .rect(cornerRadius: 6))
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func matches(_ result: ResultSet) -> [CellRef] {
        guard showSearch else { return [] }
        var rows = result.rows
            + Array(repeating: Array(repeating: String?.none, count: result.columns.count), count: changes.added)
        for (cell, value) in changes.edits where cell.row < rows.count { rows[cell.row][cell.column] = value }
        return search.matches(in: rows)
    }

    private func step(_ by: Int, _ count: Int) {
        if count > 0 { match = (match + by + count) % count }
    }

    private func unique(_ rows: [Int]) -> [Int] {
        rows.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    // MARK: Editing

    private func canWrite(_ connection: ConnectionInfo) -> Bool {
        model.writable.contains(connection.id) && connection.remote == nil && connection.engine.editsRows
    }

    /// Below the grid while writes are on: what can be done, or what is waiting to be saved.
    @ViewBuilder
    private func editingBar(_ connection: ConnectionInfo, _ table: TableInfo, _ result: ResultSet) -> some View {
        if canWrite(connection) {
            HStack(spacing: 10) {
                if let obstacle = TableEdit.obstacle(table: table, result: result) {
                    Text(obstacle)
                } else if changes.isEmpty {
                    Text("Double-click a cell to edit, right-click for NULL and more.")
                } else {
                    Text(changes.changedRows == 1 ? "1 unsaved row" : "\(changes.changedRows) unsaved rows")
                        .foregroundStyle(.yellow)
                }
                Spacer()
                if !changes.isEmpty {
                    Button("Discard") { endTyping(); changes = TableChanges(loaded: changes.loaded) }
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
            let statements = try TableEdit.statements(table: table, result: result, changes: changes,
                                                      engine: connection.engine)
            if !statements.isEmpty { review = Review(statements: statements) }
        } catch {
            model.failure = error.localizedDescription
        }
    }

    // MARK: Columns

    /// The first cell of the one selected row: a Redis key or a document's `_id`.
    private var selectedKey: String? {
        guard selection.count == 1, let row = selection.first,
              let result, result.rows.indices.contains(row) else { return nil }
        return result.rows[row].first ?? nil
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

    // MARK: Reading

    private func key(_ connection: ConnectionInfo, _ table: TableInfo) -> String { "\(connection.id) \(table.name)" }

    private func keep(_ connection: ConnectionInfo, _ table: TableInfo) {
        if changes.isEmpty {
            model.pending[key(connection, table)] = nil
        } else if let result {
            model.pending[key(connection, table)] = (result, changes)
        }
    }

    private func page(_ connection: ConnectionInfo, _ table: TableInfo) -> Page {
        model.pages[key(connection, table)] ?? Page()
    }

    private func setPage(_ connection: ConnectionInfo, _ table: TableInfo, _ change: (inout Page) -> Void) {
        var page = page(connection, table)
        change(&page)
        model.pages[key(connection, table)] = page
    }

    private func load(_ connection: ConnectionInfo, _ table: TableInfo) async {
        let page = page(connection, table)
        result = nil
        failure = nil
        duration = nil
        changes = TableChanges()
        selection = []
        review = nil
        readAt = nil
        match = 0
        // Unsaved changes stay with the rows they were made against.
        if canWrite(connection), let pending = model.pending[self.key(connection, table)] {
            result = pending.result
            changes = pending.changes
            return
        }
        // The same table read differently is a different entry.
        let key = "\(table.name) \(page)"
        if !canWrite(connection), let cached = model.rows.entry(connection: connection.id, table: key) {
            changes = TableChanges(loaded: cached.result.rows.count)
            result = cached.result
            duration = cached.duration
            readAt = cached.date
            return
        }
        do {
            let driver = try await model.driver(for: connection)
            let start = ContinuousClock.now
            let data = try await driver.rows(of: table, page: page)
            guard !Task.isCancelled else { return }
            let took = ContinuousClock.now - start
            duration = took
            changes = TableChanges(loaded: data.rows.count)
            result = data
            let entry = RowCache.Entry(result: data, duration: took)
            readAt = entry.date
            model.rows.store(entry, connection: connection.id, table: key)
            // For screenshots: `--find` searches, `--edit` fills in two changes, `--review` opens them.
            let flags = CommandLine.arguments
            if flags.contains("--demo"), flags.contains("--find") { search.text = "shipped" }
            if flags.contains("--demo"), flags.contains("--ddl") { showDefinition(connection, table) }
            if flags.contains("--demo"), flags.contains("--edit"), data.rows.count > 3 {
                if !canWrite(connection) { model.setWritable(true, for: connection) }
                try? await Task.sleep(for: .milliseconds(500))
                changes.edits = [CellRef(row: 1, column: 2): "shipped", CellRef(row: 3, column: 5): String?.none]
                changes.delete([5])
                let row = changes.addRow()
                changes.edits[CellRef(row: row, column: 2)] = "new"
                if flags.contains("--review") { startReview(connection, table, data) }
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

/// The SQL that creates a table, to read or copy.
struct DefinitionSheet: View {
    let table: String
    let script: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("DDL · \(table)").font(.title2.weight(.semibold))
            ScrollView {
                Text(script)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Theme.wellFill, in: .rect(cornerRadius: 10))
            HStack {
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(script, forType: .string)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 620, height: 420)
    }
}
