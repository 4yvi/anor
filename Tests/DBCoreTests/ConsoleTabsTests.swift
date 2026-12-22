import Testing
@testable import DBCore

@Suite struct ConsoleTabsTests {
    @Test func untouchedConsoleHasStableTabs() {
        var stored = ConsoleTabs()
        stored.update(ConsoleTabs().selected.id) { $0.failure = "reached" }
        #expect(stored.selected.failure == "reached")
    }

    @Test func addingSelectsAndNumbers() {
        var console = ConsoleTabs()
        console.add()
        console.add()
        #expect(console.tabs.map(\.title) == ["Query 1", "Query 2", "Query 3"])
        #expect(console.selected.number == 3)
    }

    @Test func closingMovesToTheNeighbourAndKeepsTheLastTab() {
        var console = ConsoleTabs()
        console.add()
        console.add()
        console.select(console.tabs[1].id)
        console.close(console.tabs[1].id)
        #expect(console.selected.number == 3)
        console.close(console.tabs[1].id)
        console.close(console.tabs[0].id)
        #expect(console.tabs.map(\.number) == [1])
    }

    @Test func closedTabIgnoresALateResult() {
        var console = ConsoleTabs()
        console.add()
        let closed = console.selected.id
        console.close(closed)
        console.update(closed) { $0.failure = "late" }
        #expect(console.tabs.allSatisfy { $0.failure == nil })
    }

    @Test func cancellingAQueuedQueryLeavesTheRunningOne() async throws {
        let driver = try SQLiteDriver(path: ":memory:", writable: true)
        let slow = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000000) \
            SELECT count(*) FROM n
            """
        let first = Task { try await driver.query(slow, limit: 1) }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { try await driver.query("SELECT 1", limit: 1) }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        #expect(try await first.value.rows == [["3000000"]])
    }
}
