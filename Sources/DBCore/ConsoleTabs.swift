import Foundation

/// One console tab: its text and what its last run returned.
public struct ConsoleTab: Identifiable {
    public let number: Int
    /// The number, so that the untouched console, which is not stored yet, is the same every time it is made.
    public var id: Int { number }
    /// `nil` until edited: the screen shows a sample query instead.
    public var text: String?
    public var result: ResultSet?
    public var failure: String?
    public var running: Task<Void, Never>?

    init(number: Int, text: String? = nil) {
        self.number = number
        self.text = text
    }

    public var title: String { "Query \(number)" }
}

/// The tabs of one database. There is always at least one.
public struct ConsoleTabs {
    public private(set) var tabs = [ConsoleTab(number: 1)]
    private var selectedID: Int?
    /// Numbers are never reused, so a late result cannot land in a newer tab.
    private var lastNumber = 1

    public init() {}

    public var selected: ConsoleTab { tabs.first { $0.id == selectedID } ?? tabs[0] }
    public var isRunning: Bool { tabs.contains { $0.running != nil } }

    public mutating func select(_ id: Int) {
        if tabs.contains(where: { $0.id == id }) { selectedID = id }
    }

    /// Opens an empty tab and selects it.
    public mutating func add() {
        lastNumber += 1
        let tab = ConsoleTab(number: lastNumber, text: "")
        tabs.append(tab)
        selectedID = tab.id
    }

    /// Stops the tab's query. The neighbour takes over when the selected tab goes; the last tab stays.
    public mutating func close(_ id: Int) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = selected.id == id
        tabs[index].running?.cancel()
        tabs.remove(at: index)
        if wasSelected { selectedID = tabs[min(index, tabs.count - 1)].id }
    }

    /// Does nothing for a tab that was closed meanwhile.
    public mutating func update(_ id: Int, _ change: (inout ConsoleTab) -> Void) {
        if let index = tabs.firstIndex(where: { $0.id == id }) { change(&tabs[index]) }
    }

    /// Stops every query and drops the results; the texts stay.
    public mutating func reset() {
        for index in tabs.indices {
            tabs[index].running?.cancel()
            tabs[index].running = nil
            tabs[index].result = nil
            tabs[index].failure = nil
        }
    }
}
