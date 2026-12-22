import DBCore
import SwiftUI

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @FocusState private var searchFocused: Bool

    private var engine: Engine { model.connection?.engine ?? .sqlite }

    private var tables: [TableInfo] {
        model.tables.filter { model.search.isEmpty || $0.name.localizedCaseInsensitiveContains(model.search) }
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search \(engine.objectsTitle.lowercased())", text: $model.search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                Button("⌥⌘F") { searchFocused = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .keyboardShortcut("f", modifiers: [.command, .option])
            }
            .padding(10)
            .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 12))
            .padding(10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    row("Connections", symbol: "square.grid.2x2", screen: .connections)
                    if model.connection != nil { row("Console", symbol: "terminal", screen: .editor) }
                    if !model.connections.isEmpty { connectionList }
                    if !model.tables.isEmpty { tableList }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder private var connectionList: some View {
        // A single tile would only repeat the row below it.
        if model.connections.count > 1 {
            HStack(spacing: 8) {
                ForEach(model.connections.prefix(3)) { ConnectionTile(connection: $0) }
            }
            .padding(.vertical, 8)
        }
        header("Databases")
        ForEach(model.connections) { connection in
            SidebarRow(isSelected: connection.id == model.connection?.id) {
                model.open(connection)
            } label: {
                EngineBadge(engine: connection.engine)
                Text(connection.name).lineLimit(1)
                Spacer()
                StatusDot(isOnline: model.isOnline(connection), isProduction: connection.isProduction)
            }
            .contextMenu { ConnectionMenu(connection: connection) }
        }
    }

    @ViewBuilder private var tableList: some View {
        header(engine.objectsTitle)
        ForEach(tables) { table in
            SidebarRow(isSelected: model.screen == .table && table.id == model.table?.id) {
                model.show(table)
            } label: {
                Image(systemName: "tablecells").foregroundStyle(.secondary).frame(width: 26)
                Text(table.name).lineLimit(1)
                Spacer()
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

struct ConnectionMenu: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo

    var body: some View {
        if connection.server != nil { Button("Edit…") { model.edit(connection) } }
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

struct ConnectionTile: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo

    var body: some View {
        Button {
            model.open(connection)
        } label: {
            EngineBadge(engine: connection.engine, size: 30)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.cardFill, in: .rect(cornerRadius: 14))
                .overlay(alignment: .topTrailing) {
                    StatusDot(isOnline: model.isOnline(connection), isProduction: connection.isProduction).padding(7)
                }
        }
        .buttonStyle(.plain)
        .help(connection.name)
        .accessibilityLabel(connection.name)
    }
}
