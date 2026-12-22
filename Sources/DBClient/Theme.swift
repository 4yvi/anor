import DBCore
import SwiftUI

enum Theme {
    static let windowGradient = LinearGradient(
        colors: [Color(red: 0.055, green: 0.055, blue: 0.063), Color(red: 0.027, green: 0.066, blue: 0.078)],
        startPoint: .top, endPoint: .bottom)
    static let cardFill = Color.white.opacity(0.04)
    static let wellFill = Color.black.opacity(0.35)
    static let online = Color(red: 0.36, green: 0.80, blue: 0.56)
    /// The selected tab: the cyan of the window's glow rather than the system blue.
    static let selection = Color(red: 0.42, green: 0.84, blue: 0.90)
    static let cardRadius: CGFloat = 20
}

extension Engine {
    /// What the engine calls its top-level objects.
    var objectsTitle: String {
        switch self {
        case .mongodb: "Collections"
        case .redis: "Key groups"
        default: "Tables"
        }
    }

    /// Whether cells can be edited in the grid.
    var editsRows: Bool { self == .sqlite || self == .postgres || self == .mysql }

    /// Selecting a row shows all of it beside the grid.
    var hasValuePanel: Bool { self == .redis || self == .mongodb }

    var rowsTitle: String {
        switch self {
        case .mongodb: "Documents"
        case .redis: "Keys"
        default: "Rows"
        }
    }

    var symbol: String {
        switch self {
        case .sqlite: "cylinder.fill"
        case .postgres: "cylinder.split.1x2.fill"
        case .mysql: "tablecells.fill"
        case .clickhouse: "chart.bar.fill"
        case .mongodb: "leaf.fill"
        case .redis: "bolt.fill"
        }
    }

    var tint: Color {
        switch self {
        case .sqlite: .cyan
        case .postgres: .blue
        case .mysql: .orange
        case .clickhouse: .yellow
        case .mongodb: .green
        case .redis: .red
        }
    }
}

extension View {
    /// The look of every tab in the app.
    func tabChip(isSelected: Bool) -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? Theme.selection : Color.secondary)
            .background(isSelected ? Theme.selection.opacity(0.14) : Color.white.opacity(0.04),
                        in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Theme.selection.opacity(isSelected ? 0.35 : 0)))
    }
}

/// Opaque-enough content card. Glass is reserved for navigation and controls.
struct Card<Content: View>: View {
    var title: String?
    var detail: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack(spacing: 8) {
                    Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if let detail { Text(detail).foregroundStyle(.secondary) }
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardFill, in: .rect(cornerRadius: Theme.cardRadius))
    }
}

struct EngineBadge: View {
    let engine: Engine
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: engine.symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(engine.tint)
            .frame(width: size, height: size)
            .background(Theme.wellFill, in: .rect(cornerRadius: size * 0.3))
    }
}

/// Green once the database has been reached, grey before that.
struct StatusDot: View {
    let isOnline: Bool

    var body: some View {
        Circle()
            .fill(isOnline ? Theme.online : Color.secondary.opacity(0.4))
            .frame(width: 8, height: 8)
            .help(isOnline ? "Connected" : "Not connected yet")
            .accessibilityLabel(isOnline ? "Connected" : "Not connected")
    }
}

/// Marks a production database, whether or not it is connected.
struct ProductionBadge: View {
    var body: some View {
        Text("PROD")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.red)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.red.opacity(0.16), in: .rect(cornerRadius: 5))
            .accessibilityLabel("Production")
    }
}
