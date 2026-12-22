import DBCore
import SwiftUI

struct TableScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = false
    @State private var result: ResultSet?
    @State private var failure: String?
    @State private var duration: Duration?
    @State private var readAt: Date?
    @State private var edits: CellEdits = [:]
    @State private var review: Review?
    @State private var search = GridSearch()
    @State private var showSearch = CommandLine.arguments.contains("--find")
    /// The match the arrows stand on.
    @State private var match = 0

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
                // Unsaved values must not survive into a read-only view.
                .onChange(of: model.writable.contains(connection.id)) { edits = [:] }
                .onChange(of: search) { match = 0 }
                .sheet(item: $review) { review in
                    ReviewSheet(connection: connection, statements: review.statements) {
                        try await model.driver(for: connection).apply(review.statements)
                        edits = [:]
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
                if let result { ExportMenu(result: result, name: table.name) }
                if connection.engine == .sqlite || connection.engine == .postgres {
                    WritesButton(connection: connection)
                }
                Button("Columns", systemImage: "sidebar.trailing") { withAnimation { showInspector.toggle() } }
            }
            HStack(spacing: 14) {
                Card {
                    toolbar(connection, table)
                    if showSearch { searchBar }
                    grid(connection, table)
                }
                if showInspector { columns(table) }
            }
        }
    }

    private func subtitle(_ connection: ConnectionInfo, _ table: TableInfo) -> String {
        var parts = [connection.name, "\(countText(table)) \(connection.engine.rowsTitle.lowercased())"]
        if let size = table.byteSize { parts.append(byteText(size)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func grid(_ connection: ConnectionInfo, _ table: TableInfo) -> some View {
        if let result {
            let editable = canWrite(connection) && TableEdit.obstacle(table: table, result: result) == nil
            let found = matches(result)
            ResultGrid(
                result: result, edits: editable ? $edits : nil,
                rows: showSearch && search.filtersRows && !search.text.isEmpty ? unique(found.map(\.row)) : nil,
                matches: Set(found), current: found.indices.contains(match) ? found[match] : nil,
                offset: page(connection, table).offset, sort: page(connection, table).sort,
                onSort: { column in
                    // Values being edited belong to the rows on screen.
                    if edits.isEmpty { setPage(connection, table) { $0.toggleSort(column) } }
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
            .disabled(!edits.isEmpty)
            separator
            iconButton("Read again (⌘R)", "arrow.clockwise", isOn: edits.isEmpty) { model.reload() }
            separator
            iconButton("Find in data (⌘F)", "magnifyingglass", isActive: showSearch) { showSearch.toggle() }
                .keyboardShortcut("f")
            Spacer()
            if let readAt, let duration {
                Text("\(timeText(duration)) · \(readAt.formatted(date: .omitted, time: .shortened))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Load time and when the rows were read")
            }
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
            SearchField(prompt: "Find in the loaded rows", text: $search.text) {}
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
        for (cell, value) in edits { rows[cell.row][cell.column] = value }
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

    // MARK: Columns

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

    private func page(_ connection: ConnectionInfo, _ table: TableInfo) -> Page {
        model.pages["\(connection.id) \(table.name)"] ?? Page()
    }

    private func setPage(_ connection: ConnectionInfo, _ table: TableInfo, _ change: (inout Page) -> Void) {
        var page = page(connection, table)
        change(&page)
        model.pages["\(connection.id) \(table.name)"] = page
    }

    private func load(_ connection: ConnectionInfo, _ table: TableInfo) async {
        let page = page(connection, table)
        result = nil
        failure = nil
        duration = nil
        edits = [:]
        review = nil
        readAt = nil
        match = 0
        // The same table read differently is a different entry.
        let key = "\(table.name) \(page)"
        if !canWrite(connection), let cached = model.rows.entry(connection: connection.id, table: key) {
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
            result = data
            let entry = RowCache.Entry(result: data, duration: took)
            readAt = entry.date
            model.rows.store(entry, connection: connection.id, table: key)
            // For screenshots: `--find` searches, `--edit` fills in two changes, `--review` opens them.
            let flags = CommandLine.arguments
            if flags.contains("--demo"), flags.contains("--find") { search.text = "shipped" }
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
