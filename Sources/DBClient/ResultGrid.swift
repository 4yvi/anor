import AppKit
import DBCore
import SwiftUI

/// NSTableView wrapper: SwiftUI's Table does not take a dynamic set of columns well and is slow on large results.
struct ResultGrid: NSViewRepresentable {
    let result: ResultSet
    /// Not `nil` when cells can be edited; holds what is not yet saved.
    var changes: Binding<TableChanges>?
    /// Selected rows, as indices into the result and the added rows after it.
    var selection: Binding<Set<Int>>?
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
        table.style = .plain
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 24
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.gridColor = .white.withAlphaComponent(0.11)
        table.intercellSpacing = NSSize(width: 1, height: 1)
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
        context.coordinator.changes = changes
        context.coordinator.selection = selection
        context.coordinator.shown = changes?.wrappedValue ?? TableChanges()
        context.coordinator.display = display
        context.coordinator.onSort = onSort
        rebuildColumns(table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let table = scroll.documentView as? NSTableView else { return }
        let changed = coordinator.result != result
        let redraw = changed || coordinator.shown != (changes?.wrappedValue ?? TableChanges())
            || (coordinator.changes == nil) != (changes == nil)
        let added = changes?.wrappedValue.added ?? 0
        let isGrowing = added > coordinator.shown.added
        coordinator.changes = changes
        coordinator.selection = selection
        coordinator.onSort = onSort
        let previous = coordinator.display
        coordinator.display = display
        if changed {
            coordinator.result = result
            rebuildColumns(table)
        }
        if redraw || previous != display {
            coordinator.shown = changes?.wrappedValue ?? TableChanges()
            table.reloadData()
            coordinator.restoreSelection()
        }
        if isGrowing && table.numberOfRows > 0 {
            table.scrollRowToVisible(table.numberOfRows - 1)
            table.selectRowIndexes([table.numberOfRows - 1], byExtendingSelection: false)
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
        var changes: Binding<TableChanges>?
        var selection: Binding<Set<Int>>?
        /// The changes the cells were last drawn with.
        var shown = TableChanges()
        weak var table: NSTableView?
        fileprivate var display = Display(matches: [], offset: 0)
        var onSort: ((String) -> Void)?

        init(_ result: ResultSet) { self.result = result }

        private var added: Int { changes?.wrappedValue.added ?? 0 }
        private var loadedShown: Int { display.rows?.count ?? result.rows.count }

        func numberOfRows(in tableView: NSTableView) -> Int { loadedShown + added }

        /// The row of the result, or added row, shown at a row of the table; -1 when there is none.
        private func resultRow(_ row: Int) -> Int {
            if row < 0 { return -1 }
            if row >= loadedShown { return row < loadedShown + added ? result.rows.count + row - loadedShown : -1 }
            return display.rows?[row] ?? row
        }

        func visibleRow(of row: Int) -> Int? {
            if row >= result.rows.count { return loadedShown + row - result.rows.count }
            guard let rows = display.rows else { return row }
            return rows.firstIndex(of: row)
        }

        private var isRestoring = false

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isRestoring, let table, let selection else { return }
            let rows = Set(table.selectedRowIndexes.map(resultRow).filter { $0 >= 0 })
            // Not during a view update: SwiftUI would ignore the change.
            Task { @MainActor in selection.wrappedValue = rows }
        }

        func restoreSelection() {
            guard let table, let selection else { return }
            isRestoring = true
            table.selectRowIndexes(IndexSet(selection.wrappedValue.compactMap(visibleRow).filter {
                $0 < table.numberOfRows
            }), byExtendingSelection: false)
            isRestoring = false
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let index = Int(tableColumn.identifier.rawValue), result.columns.indices.contains(index) else { return }
            onSort?(result.columns[index].name)
        }

        private func original(_ cell: CellRef) -> String? {
            cell.row < result.rows.count ? result.rows[cell.row][cell.column] : nil
        }

        private func current(_ cell: CellRef) -> String? {
            if let edited = changes?.wrappedValue.edits[cell] { return edited }
            return original(cell)
        }

        private func isDeleted(_ row: Int) -> Bool { changes?.wrappedValue.deleted.contains(row) == true }

        private func canEdit(_ cell: CellRef) -> Bool {
            changes != nil && !isDeleted(cell.row) && !TableEdit.isBlob(original(cell))
        }

        private func cell(row: Int, column: Int) -> CellRef? {
            let source = row >= 0 ? resultRow(row) : -1
            guard let table, column >= 0, source >= 0,
                  let index = Int(table.tableColumns[column].identifier.rawValue) else { return nil }
            return CellRef(row: source, column: index)
        }

        private func show(_ cell: CellRef, in field: NSTextField) {
            let value = current(cell)
            let isEdited = changes?.wrappedValue.edits.keys.contains(cell) == true
            let isAdded = cell.row >= result.rows.count
            // A placeholder, not a text: entering an absent value must not turn it into the word.
            field.placeholderString = value == nil ? (isAdded && !isEdited ? "<default>" : "NULL") : nil
            if isDeleted(cell.row), let value {
                field.attributedStringValue = NSAttributedString(string: value, attributes: [
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue, .font: field.font as Any,
                    .foregroundColor: NSColor.secondaryLabelColor
                ])
            } else {
                field.stringValue = value ?? ""
                field.textColor = .labelColor
            }
            let isFound = display.matches.contains(cell)
            let background: NSColor? = if isDeleted(cell.row) {
                .systemRed.withAlphaComponent(0.22)
            } else if isFound {
                .systemCyan.withAlphaComponent(display.current == cell ? 0.55 : 0.25)
            } else if isAdded {
                .systemGreen.withAlphaComponent(isEdited ? 0.28 : 0.16)
            } else if isEdited {
                .systemYellow.withAlphaComponent(0.25)
            } else {
                nil
            }
            (field.superview as? GridCell)?.fill = background
            field.isEditable = canEdit(cell)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn else { return nil }
            let view = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? GridCell
                ?? GridCell(identifier: tableColumn.identifier)
            guard let field = view.textField else { return nil }
            guard let index = Int(tableColumn.identifier.rawValue) else {
                let source = resultRow(row)
                field.stringValue = source >= result.rows.count ? "+" : String(display.offset + source + 1)
                field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                field.textColor = .tertiaryLabelColor
                field.alignment = .right
                return view
            }
            guard resultRow(row) >= 0 else { return nil }
            field.delegate = self
            show(CellRef(row: resultRow(row), column: index), in: field)
            return view
        }

        // MARK: Editing

        @objc func beginEditing(_ sender: NSTableView) {
            guard let cell = cell(row: sender.clickedRow, column: sender.clickedColumn), canEdit(cell) else { return }
            guard let view = sender.view(atColumn: sender.clickedColumn, row: sender.clickedRow,
                                         makeIfNecessary: false) as? GridCell, let field = view.textField else { return }
            field.selectText(nil)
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
            guard let changes else { return }
            if cell.row < result.rows.count && value == original(cell) {
                changes.wrappedValue.edits.removeValue(forKey: cell)
            } else {
                changes.wrappedValue.edits.updateValue(value, forKey: cell)
            }
            shown = changes.wrappedValue
        }

        // MARK: Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let changes, let cell = cell(row: table.clickedRow, column: max(table.clickedColumn, 1))
            else { return }
            func add(_ title: String, _ action: Selector) {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = cell
            }
            if canEdit(cell) && current(cell) != nil { add("Set NULL", #selector(setNull(_:))) }
            if changes.wrappedValue.edits.keys.contains(cell) { add("Revert cell", #selector(revert(_:))) }
            add("Add row", #selector(addRow(_:)))
            if isDeleted(cell.row) {
                add("Restore row", #selector(revertRow(_:)))
            } else {
                add("Delete row", #selector(deleteRow(_:)))
            }
        }

        @objc private func setNull(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            set(nil, for: cell)
            table?.reloadData()
        }

        @objc private func revert(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            if cell.row < result.rows.count {
                set(original(cell), for: cell)
            } else {
                changes?.wrappedValue.edits.removeValue(forKey: cell)
            }
            table?.reloadData()
        }

        @objc private func addRow(_ item: NSMenuItem) { changes?.wrappedValue.addRow() }

        @objc private func deleteRow(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            changes?.wrappedValue.delete([cell.row])
        }

        @objc private func revertRow(_ item: NSMenuItem) {
            guard let cell = item.representedObject as? CellRef else { return }
            changes?.wrappedValue.revert([cell.row])
        }
    }
}

/// One cell: a single line of text in the middle of the row.
private final class GridCell: NSTableCellView {
    var fill: NSColor? { didSet { needsDisplay = true } }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let field = NSTextField(labelWithString: "")
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            field.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Cells are made in code.") }

    override func draw(_ dirtyRect: NSRect) {
        fill?.setFill()
        if fill != nil { bounds.fill() }
    }
}
