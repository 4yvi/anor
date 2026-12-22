import AppKit
import DBCore
import SwiftUI

/// NSTableView wrapper: SwiftUI's Table does not take a dynamic set of columns well and is slow on large results.
struct ResultGrid: NSViewRepresentable {
    let result: ResultSet
    /// Not `nil` when cells can be edited; holds the values not yet saved.
    var edits: Binding<CellEdits>?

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
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.beginEditing(_:))
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        context.coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        context.coordinator.edits = edits
        rebuildColumns(table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let table = scroll.documentView as? NSTableView else { return }
        let changed = coordinator.result != result
        let redraw = changed || coordinator.shown != (edits?.wrappedValue ?? [:])
            || (coordinator.edits == nil) != (edits == nil)
        coordinator.edits = edits
        if changed {
            coordinator.result = result
            rebuildColumns(table)
        }
        if redraw {
            coordinator.shown = edits?.wrappedValue ?? [:]
            table.reloadData()
        }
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

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate,
                             NSMenuDelegate {
        var result: ResultSet
        var edits: Binding<CellEdits>?
        /// The edits the cells were last drawn with.
        var shown: CellEdits = [:]
        weak var table: NSTableView?

        init(_ result: ResultSet) { self.result = result }

        func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }

        private func current(_ cell: CellRef) -> String? {
            if let edited = edits?.wrappedValue[cell] { return edited }
            return result.rows[cell.row][cell.column]
        }

        private func canEdit(_ cell: CellRef) -> Bool {
            edits != nil && !TableEdit.isBlob(result.rows[cell.row][cell.column])
        }

        private func cell(row: Int, column: Int) -> CellRef? {
            guard let table, row >= 0, column >= 0, row < result.rows.count,
                  let index = Int(table.tableColumns[column].identifier.rawValue) else { return nil }
            return CellRef(row: row, column: index)
        }

        private func show(_ cell: CellRef, in field: NSTextField) {
            let value = current(cell)
            // A placeholder, not a text: entering an absent value must not turn it into the word.
            field.stringValue = value ?? ""
            field.placeholderString = value == nil ? "NULL" : nil
            field.textColor = .labelColor
            let isEdited = edits?.wrappedValue.keys.contains(cell) == true
            field.drawsBackground = isEdited
            field.backgroundColor = isEdited ? .systemYellow.withAlphaComponent(0.25) : .clear
            field.isEditable = canEdit(cell)
        }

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
            field.delegate = self
            show(CellRef(row: row, column: index), in: field)
            return field
        }

        // MARK: Editing

        @objc func beginEditing(_ sender: NSTableView) {
            guard let cell = cell(row: sender.clickedRow, column: sender.clickedColumn), canEdit(cell) else { return }
            sender.editColumn(sender.clickedColumn, row: sender.clickedRow, with: nil, select: true)
        }

        func control(_ control: NSControl, textShouldBeginEditing fieldEditor: NSText) -> Bool {
            guard let table, let cell = cell(row: table.row(for: control), column: table.column(for: control)) else {
                return false
            }
            return canEdit(cell)
        }

        /// Set once the text is changed: leaving a cell untouched must not count as an edit.
        private var isTyped = false

        func controlTextDidChange(_ notification: Notification) { isTyped = true }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)), let table, let field = control as? NSTextField,
                  let cell = cell(row: table.row(for: field), column: table.column(for: field)) else { return false }
            isTyped = false
            field.abortEditing()
            show(cell, in: field)
            table.window?.makeFirstResponder(table)
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            defer { isTyped = false }
            guard isTyped, let table, let field = notification.object as? NSTextField,
                  let cell = cell(row: table.row(for: field), column: table.column(for: field)),
                  canEdit(cell) else { return }
            let text = field.stringValue
            // Leaving an empty field over NULL keeps NULL.
            let value = text.isEmpty && current(cell) == nil ? nil : Optional(text)
            set(value, for: cell)
            show(cell, in: field)
        }

        private func set(_ value: String?, for cell: CellRef) {
            guard let edits else { return }
            if value == result.rows[cell.row][cell.column] {
                edits.wrappedValue.removeValue(forKey: cell)
            } else {
                edits.wrappedValue.updateValue(value, forKey: cell)
            }
            shown = edits.wrappedValue
        }

        // MARK: Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let cell = cell(row: table.clickedRow, column: table.clickedColumn),
                  canEdit(cell) else { return }
            func add(_ title: String, _ action: Selector) {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = cell
            }
            if current(cell) != nil { add("Set NULL", #selector(setNull(_:))) }
            if edits?.wrappedValue.keys.contains(cell) == true { add("Revert cell", #selector(revert(_:))) }
        }

        @objc private func setNull(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            set(nil, for: cell)
            table?.reloadData()
        }

        @objc private func revert(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            set(result.rows[cell.row][cell.column], for: cell)
            table?.reloadData()
        }
    }
}
