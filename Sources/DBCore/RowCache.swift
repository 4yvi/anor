import Foundation

/// Recently read tables, so that going back to one is instant. The least recently used go first.
public struct RowCache: Sendable {
    public struct Entry: Sendable {
        public var result: ResultSet
        public var duration: Duration
        public var date: Date

        public init(result: ResultSet, duration: Duration, date: Date = Date()) {
            self.result = result
            self.duration = duration
            self.date = date
        }
    }

    private struct Key: Hashable, Sendable {
        var connection: UUID
        var table: String
    }

    private let limit: Int
    private var entries: [Key: Entry] = [:]
    /// Oldest first.
    private var order: [Key] = []
    private var cells = 0

    /// `limit` is the number of cells kept in memory.
    public init(limit: Int = 1_500_000) { self.limit = limit }

    public mutating func entry(connection: UUID, table: String) -> Entry? {
        let key = Key(connection: connection, table: table)
        guard let entry = entries[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return entry
    }

    public mutating func store(_ entry: Entry, connection: UUID, table: String) {
        let key = Key(connection: connection, table: table)
        remove(key)
        guard size(entry) <= limit else { return }
        entries[key] = entry
        order.append(key)
        cells += size(entry)
        while cells > limit, let oldest = order.first { remove(oldest) }
    }

    public mutating func remove(connection: UUID) {
        order.filter { $0.connection == connection }.forEach { remove($0) }
    }

    private mutating func remove(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        order.removeAll { $0 == key }
        cells -= size(entry)
    }

    private func size(_ entry: Entry) -> Int { entry.result.rows.count * max(entry.result.columns.count, 1) }
}
