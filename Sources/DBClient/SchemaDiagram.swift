import DBCore
import SwiftUI

/// Tables with their columns, joined along foreign keys. Hovering a table highlights its relations.
struct SchemaDiagram: View {
    let tables: [TableInfo]
    let tint: Color
    let open: (TableInfo) -> Void
    @State private var zoom = 1.0
    @State private var hovered: String?

    private static let width = 220.0, header = 34.0, row = 22.0, gapX = 90.0, gapY = 24.0, margin = 24.0

    var body: some View {
        let layout = SchemaLayout(tables: tables)
        let frames = frames(layout)
        let size = CGSize(width: (frames.values.map(\.maxX).max() ?? 0) + Self.margin,
                          height: (frames.values.map(\.maxY).max() ?? 0) + Self.margin)
        ZStack(alignment: .bottomTrailing) {
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for link in layout.links { draw(link, frames: frames, in: &context) }
                    }
                    .accessibilityHidden(true)
                    ForEach(tables) { table in
                        if let frame = frames[table.name] {
                            box(table, links: layout.links)
                                .frame(width: frame.width, height: frame.height)
                                .offset(x: frame.minX, y: frame.minY)
                        }
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .scaleEffect(zoom, anchor: .topLeading)
                .frame(width: size.width * zoom, height: size.height * zoom, alignment: .topLeading)
            }
            GlassEffectContainer {
                HStack(spacing: 6) {
                    Button { zoom = max(0.4, zoom - 0.15) } label: {
                        Image(systemName: "minus").frame(width: 14, height: 14)
                    }
                    .accessibilityLabel("Zoom out")
                    Button("\(Int((zoom * 100).rounded()))%") { zoom = 1 }
                    Button { zoom = min(1.6, zoom + 0.15) } label: {
                        Image(systemName: "plus").frame(width: 14, height: 14)
                    }
                    .accessibilityLabel("Zoom in")
                }
                .buttonStyle(.glass)
                .monospacedDigit()
            }
            .padding(8)
        }
        .overlay(alignment: .bottomLeading) {
            if layout.links.isEmpty {
                Text("This database declares no foreign keys.")
                    .foregroundStyle(.secondary).padding(10)
            }
        }
    }

    private func frames(_ layout: SchemaLayout) -> [String: CGRect] {
        let byName = Dictionary(uniqueKeysWithValues: tables.map { ($0.name, $0) })
        var frames: [String: CGRect] = [:]
        for (level, names) in layout.levels.enumerated() {
            var y = Self.margin
            for name in names {
                let height = Self.header + Self.row * Double(byName[name]?.columns.count ?? 0) + 8
                frames[name] = CGRect(x: Self.margin + Double(level) * (Self.width + Self.gapX), y: y,
                                      width: Self.width, height: height)
                y += height + Self.gapY
            }
        }
        return frames
    }

    /// Vertical centre of a column's line inside its table box.
    private func anchor(_ table: String, _ column: String, frames: [String: CGRect]) -> Double? {
        guard let frame = frames[table],
              let index = tables.first(where: { $0.name == table })?.columns
                  .firstIndex(where: { $0.name.caseInsensitiveCompare(column) == .orderedSame })
        else { return nil }
        return frame.minY + Self.header + Self.row * (Double(index) + 0.5)
    }

    private func draw(_ link: SchemaLayout.Link, frames: [String: CGRect], in context: inout GraphicsContext) {
        guard let child = frames[link.table], let parent = frames[link.referencedTable],
              let fromY = anchor(link.table, link.column, frames: frames),
              let toY = anchor(link.referencedTable, link.referencedColumn, frames: frames)
        else { return }
        // Leftwards to the referenced table; within one column, or in a cycle, the line loops out on the right.
        let leftwards = child.minX > parent.maxX
        let rightwards = parent.minX > child.maxX
        let start = CGPoint(x: leftwards ? child.minX : child.maxX, y: fromY)
        let end = CGPoint(x: rightwards ? parent.minX : parent.maxX, y: toY)
        let bend = leftwards || rightwards ? abs(end.x - start.x) / 2 : 50
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end,
                      control1: CGPoint(x: start.x + (leftwards ? -bend : bend), y: start.y),
                      control2: CGPoint(x: end.x + (rightwards ? -bend : bend), y: end.y))
        let isActive = hovered == nil || hovered == link.table || hovered == link.referencedTable
        let color = tint.opacity(isActive ? 0.9 : 0.15)
        context.stroke(path, with: .color(color), lineWidth: hovered != nil && isActive ? 2.5 : 1.5)
        // The dot marks the referenced end.
        context.fill(Path(ellipseIn: CGRect(x: end.x - 4, y: end.y - 4, width: 8, height: 8)), with: .color(color))
    }

    private func box(_ table: TableInfo, links: [SchemaLayout.Link]) -> some View {
        let related = hovered.map { name in
            name == table.name || links.contains {
                ($0.table == name && $0.referencedTable == table.name)
                    || ($0.referencedTable == name && $0.table == table.name)
            }
        } ?? true
        let foreign = Set(table.foreignKeys.map { $0.column.lowercased() })
        return Button {
            open(table)
        } label: {
            VStack(spacing: 0) {
                HStack {
                    Text(table.name).font(.headline).lineLimit(1)
                    Spacer()
                    Text(table.rowCount?.formatted() ?? "?").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: Self.header)
                .background(tint.opacity(0.14))
                ForEach(Array(table.columns.enumerated()), id: \.offset) { _, column in
                    let isForeign = foreign.contains(column.name.lowercased())
                    HStack(spacing: 6) {
                        Image(systemName: column.isPrimaryKey ? "key.fill" : "link")
                            .font(.system(size: 9))
                            .foregroundStyle(column.isPrimaryKey ? Color.yellow : tint)
                            .opacity(column.isPrimaryKey || isForeign ? 1 : 0)
                            .frame(width: 12)
                        Text(column.name).lineLimit(1)
                        Spacer()
                        Text(column.type).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .padding(.horizontal, 10)
                    .frame(height: Self.row)
                }
                Spacer(minLength: 0)
            }
            .background(Color(white: 0.09))
            .clipShape(.rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(hovered == table.name ? 0.35 : 0.1)))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(related ? 1 : 0.35)
        .onHover { inside in
            if inside { hovered = table.name } else if hovered == table.name { hovered = nil }
        }
    }
}
