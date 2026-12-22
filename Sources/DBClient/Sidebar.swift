import DBCore
import SwiftUI

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @FocusState private var searchFocused: Bool
    @State private var filter: Engine?

    /// Engines among the saved connections, in their usual order.
    private var engines: [Engine] {
        Engine.allCases.filter { engine in model.connections.contains { $0.engine == engine } }
    }

    /// A filter for an engine that has no connections left no longer applies.
    private var activeFilter: Engine? { filter.flatMap { engines.contains($0) && engines.count > 1 ? $0 : nil } }

    private var engine: Engine { model.connection?.engine ?? .sqlite }

    private var tables: [TableInfo] { model.foundTables }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            SearchField(prompt: "Search \(engine.objectsTitle.lowercased())", text: $model.search,
                        focused: $searchFocused) {
                Button("⌥⌘F") { searchFocused = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            .background {
                Button("Search") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .padding(10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    row("Connections", symbol: "square.grid.2x2", screen: .connections)
                    if !model.connections.isEmpty { connectionList }
                    if let connection = model.connection { consoleList(connection) }
                    if !model.tables.isEmpty {
                        tableList
                    } else if model.isLoading {
                        header(engine.objectsTitle)
                        Skeleton(shape: .sidebar)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder private var connectionList: some View {
        // With one kind of database there is nothing to filter.
        if engines.count > 1 {
            HStack(spacing: 8) {
                ForEach(engines, id: \.self) { engine in
                    EngineFilter(engine: engine, isOn: activeFilter == engine) {
                        filter = activeFilter == engine ? nil : engine
                    }
                }
            }
            .padding(.vertical, 8)
        }
        header("Databases")
        ForEach(model.connections.filter { activeFilter == nil || $0.engine == activeFilter }) { connection in
            ConnectionRow(connection: connection)
        }
    }

    /// The query tabs of the current database. Above the tables, which can be a long list.
    @ViewBuilder private func consoleList(_ connection: ConnectionInfo) -> some View {
        let console = model.console(for: connection.id)
        HStack {
            header("Consoles")
            Spacer()
            Button("New console", systemImage: "plus") {
                model.openConsole(connection)
                model.changeConsole(connection.id) { $0.add() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .contentShape(.rect)
            .padding(.top, 8)
            .help("New console")
        }
        ForEach(console.tabs) { tab in
            SidebarRow(isSelected: model.screen == .database && model.section == .console
                       && tab.id == console.selected.id) {
                model.openConsole(connection, tab: tab.id)
            } label: {
                Image(systemName: "terminal").foregroundStyle(.secondary).frame(width: 26)
                Text(tab.title).lineLimit(1)
                Spacer()
                if tab.running != nil {
                    Circle().fill(Theme.selection).frame(width: 6, height: 6).accessibilityLabel("Running")
                }
            }
            .contextMenu {
                Button("Close") { model.changeConsole(connection.id) { $0.close(tab.id) } }
                    .disabled(console.tabs.count == 1)
            }
        }
    }

    @ViewBuilder private var tableList: some View {
        header(engine.objectsTitle)
        if tables.isEmpty { Text("No matches").font(.callout).foregroundStyle(.secondary).padding(.leading, 6) }
        ForEach(tables) { table in
            SidebarRow(isSelected: model.screen == .table && table.id == model.table?.id) {
                model.show(table)
            } label: {
                Image(systemName: "tablecells").foregroundStyle(.secondary).frame(width: 26)
                Text(table.name).lineLimit(1)
                Spacer()
                if let connection = model.connection, model.pending["\(connection.id) \(table.name)"] != nil {
                    Circle().fill(.yellow).frame(width: 6, height: 6).accessibilityLabel("Unsaved changes")
                }
                Text(countText(table))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(EdgeInsets(top: 12, leading: 6, bottom: 4, trailing: 0))
    }

    private func row(_ title: String, symbol: String, screen: Screen) -> some View {
        SidebarRow(isSelected: model.screen == screen) {
            model.screen = screen
        } label: {
            Image(systemName: symbol).frame(width: 26)
            Text(title)
            Spacer()
        }
    }
}

/// A database in the sidebar; pointing at it offers its console.
struct ConnectionRow: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo
    @State private var isHovered = false

    private var isCurrent: Bool { connection.id == model.connection?.id && model.screen != .connections }
    private var isInConsole: Bool { isCurrent && model.screen == .database && model.section == .console }

    var body: some View {
        SidebarRow(isSelected: connection.id == model.connection?.id) {
            model.open(connection)
        } label: {
            EngineBadge(engine: connection.engine)
            Text(connection.name).lineLimit(1)
            Spacer()
            if connection.isProduction { ProductionBadge() }
            // Room for the console button, so that nothing moves when it appears.
            Color.clear.frame(width: 24, height: 1)
            StatusDot(isOnline: model.isOnline(connection))
        }
        .overlay(alignment: .trailing) {
            // A sibling of the row: a button inside a button would not get its own clicks.
            Button("Open console of \(connection.name)", systemImage: "terminal") { model.openConsole(connection) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(isInConsole ? Theme.selection : .secondary)
                .frame(width: 24, height: 24)
                .contentShape(.rect)
                .opacity(isHovered || isInConsole ? 1 : 0)
                .help("Open console")
                .padding(.trailing, 24)
        }
        .onHover { isHovered = $0 }
        .contextMenu { ConnectionMenu(connection: connection) }
    }
}

/// A search box with a clear button; Escape empties it too.
struct SearchField<Accessory: View>: View {
    let prompt: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            field
                .textFieldStyle(.plain)
                .onExitCommand { text = "" }
            if text.isEmpty {
                accessory
            } else {
                Button("Clear search", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private var field: some View {
        if let focused {
            TextField(prompt, text: $text).focused(focused)
        } else {
            TextField(prompt, text: $text)
        }
    }
}

struct ConnectionMenu: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo

    var body: some View {
        Button("Open console") { model.openConsole(connection) }
        Button("Edit…") { model.edit(connection) }
        Button("Remove from list") { model.remove(connection) }
    }
}

struct SidebarRow<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder var label: Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) { label }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(isSelected ? Color.white.opacity(0.1) : .clear, in: .rect(cornerRadius: 10))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Shows only the databases of one kind; a second click shows all again.
struct EngineFilter: View {
    let engine: Engine
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            EngineBadge(engine: engine, size: 26)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(isOn ? Color.white.opacity(0.14) : Theme.cardFill, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(isOn ? Color.accentColor : .clear, lineWidth: 1.5))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isOn ? "Show all databases" : "Show only \(engine.rawValue)")
        .accessibilityLabel("Show only \(engine.rawValue)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
