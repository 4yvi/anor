import AppKit
import DBCore
import SwiftUI

/// NSTableView wrapper: SwiftUI's Table does not take a dynamic set of columns well and is slow on large results.
struct ResultGrid: NSViewRepresentable {
    let result: ResultSet
    /// Not `nil` when cells can be edited; holds the values not yet saved.
    var edits: Binding<CellEdits>?
    /// The rows to show, as indices into the result; `nil` shows all.
    var rows: [Int]?
    /// Cells found by a search, and the one the arrows stand on.
    var matches: Set<CellRef> = []
    var current: CellRef?
    /// Rows before this page, for the numbering.
    var offset = 0
    var sort: Page.Sort?
    /// Not `nil` when a click on a header sorts.
    var onSort: ((String) -> Void)?

    fileprivate struct Display: Equatable {
        var rows: [Int]?
        var matches: Set<CellRef>
        var current: CellRef?
        var offset: Int
        var sort: Page.Sort?
    }

    fileprivate var display: Display { Display(rows: rows, matches: matches, current: current, offset: offset, sort: sort) }

    func makeCoordinator() -> Coordinator { Coordinator(result) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.style = .inset
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 24
        table.gridStyleMask = .solidVerticalGridLineMask
        table.gridColor = .white.withAlphaComponent(0.07)
        table.allowsColumnReordering = false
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
        context.coordinator.display = display
        context.coordinator.onSort = onSort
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
        coordinator.onSort = onSort
        let previous = coordinator.display
        coordinator.display = display
        if changed {
            coordinator.result = result
            rebuildColumns(table)
        }
        if redraw || previous != display {
            coordinator.shown = edits?.wrappedValue ?? [:]
            table.reloadData()
        }
        if changed || previous.sort != sort { markSort(table) }
        if let current, previous.current != current, let row = coordinator.visibleRow(of: current.row) {
            table.scrollRowToVisible(row)
            table.scrollColumnToVisible(current.column + 1)
        }
    }

    private func rebuildColumns(_ table: NSTableView) {
        table.tableColumns.forEach(table.removeTableColumn)
        let numbers = NSTableColumn(identifier: .init("#"))
        numbers.title = ""
        numbers.width = 46
        table.addTableColumn(numbers)
        for (index, column) in result.columns.enumerated() {
            let item = NSTableColumn(identifier: .init(String(index)))
            item.title = column.name
            if column.isPrimaryKey { item.headerCell.attributedStringValue = keyTitle(column.name) }
            item.headerToolTip = column.type
            let isText = column.type.contains("text") || column.type.contains("char") || column.type.isEmpty
            item.width = isText ? 180 : 130
            table.addTableColumn(item)
        }
        markSort(table)
    }

    private func keyTitle(_ name: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let title = NSMutableAttributedString()
        if let key = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "Primary key")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)
                .applying(.init(paletteColors: [.systemYellow]))) {
            let icon = NSTextAttachment()
            icon.image = key
            title.append(NSAttributedString(attachment: icon))
            title.append(NSAttributedString(string: " "))
        }
        title.append(NSAttributedString(string: name))
        title.addAttributes([.font: font, .foregroundColor: NSColor.headerTextColor],
                            range: NSRange(location: 0, length: title.length))
        return title
    }

    private func markSort(_ table: NSTableView) {
        for item in table.tableColumns {
            let name = Int(item.identifier.rawValue).flatMap {
                result.columns.indices.contains($0) ? result.columns[$0].name : nil
            }
            let image = sort != nil && sort?.column == name
                ? NSImage(named: sort?.ascending == true ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator")
                : nil
            table.setIndicatorImage(image, in: item)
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
        fileprivate var display = Display(matches: [], offset: 0)
        var onSort: ((String) -> Void)?

        init(_ result: ResultSet) { self.result = result }

        func numberOfRows(in tableView: NSTableView) -> Int { display.rows?.count ?? result.rows.count }

        /// The row of the result shown at a row of the table.
        private func resultRow(_ row: Int) -> Int {
            guard let rows = display.rows else { return row }
            return rows.indices.contains(row) ? rows[row] : -1
        }

        func visibleRow(of row: Int) -> Int? {
            guard let rows = display.rows else { return row < result.rows.count ? row : nil }
            return rows.firstIndex(of: row)
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let index = Int(tableColumn.identifier.rawValue), result.columns.indices.contains(index) else { return }
            onSort?(result.columns[index].name)
        }

        private func current(_ cell: CellRef) -> String? {
            if let edited = edits?.wrappedValue[cell] { return edited }
            return result.rows[cell.row][cell.column]
        }

        private func canEdit(_ cell: CellRef) -> Bool {
            edits != nil && !TableEdit.isBlob(result.rows[cell.row][cell.column])
        }

        private func cell(row: Int, column: Int) -> CellRef? {
            let source = row >= 0 ? resultRow(row) : -1
            guard let table, column >= 0, source >= 0, source < result.rows.count,
                  let index = Int(table.tableColumns[column].identifier.rawValue) else { return nil }
            return CellRef(row: source, column: index)
        }

        private func show(_ cell: CellRef, in field: NSTextField) {
            let value = current(cell)
            // A placeholder, not a text: entering an absent value must not turn it into the word.
            field.stringValue = value ?? ""
            field.placeholderString = value == nil ? "NULL" : nil
            field.textColor = .labelColor
            let isEdited = edits?.wrappedValue.keys.contains(cell) == true
            let isFound = display.matches.contains(cell)
            field.drawsBackground = isEdited || isFound
            field.backgroundColor = isEdited ? .systemYellow.withAlphaComponent(0.25)
                : isFound ? .systemCyan.withAlphaComponent(display.current == cell ? 0.55 : 0.25) : .clear
            field.isEditable = canEdit(cell)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn else { return nil }
            guard let index = Int(tableColumn.identifier.rawValue) else {
                let number = NSTextField(labelWithString: String(display.offset + resultRow(row) + 1))
                number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                number.textColor = .tertiaryLabelColor
                number.alignment = .right
                return number
            }
            guard resultRow(row) >= 0 else { return nil }
            let field = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? NSTextField
                ?? {
                    let field = NSTextField(labelWithString: "")
                    field.identifier = tableColumn.identifier
                    field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                    field.lineBreakMode = .byTruncatingTail
                    return field
                }()
            field.delegate = self
            show(CellRef(row: resultRow(row), column: index), in: field)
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
