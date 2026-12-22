import AppKit
import DBCore
import SwiftUI

/// NSTableView wrapper: SwiftUI's Table does not take a dynamic set of columns well and is slow on large results.
struct ResultGrid: NSViewRepresentable {
    let result: ResultSet

    func makeCoordinator() -> Coordinator { Coordinator(result) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.style = .inset
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 24
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        rebuildColumns(table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.result != result, let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.result = result
        rebuildColumns(table)
        table.reloadData()
    }

    private func rebuildColumns(_ table: NSTableView) {
        table.tableColumns.forEach(table.removeTableColumn)
        for (index, column) in result.columns.enumerated() {
            let item = NSTableColumn(identifier: .init(String(index)))
            item.title = column.isPrimaryKey ? "\(column.name) · PK" : column.name
            item.headerToolTip = column.type
            let isText = column.type.contains("text") || column.type.contains("char") || column.type.isEmpty
            item.width = isText ? 180 : 110
            table.addTableColumn(item)
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var result: ResultSet

        init(_ result: ResultSet) { self.result = result }

        func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let index = Int(tableColumn.identifier.rawValue) else { return nil }
            let field = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? NSTextField
                ?? {
                    let field = NSTextField(labelWithString: "")
                    field.identifier = tableColumn.identifier
                    field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                    field.lineBreakMode = .byTruncatingTail
                    return field
                }()
            let value = result.rows[row][index]
            field.stringValue = value ?? "NULL"
            field.textColor = value == nil ? .tertiaryLabelColor : .labelColor
            return field
        }
    }
}
