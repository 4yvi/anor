import Foundation

public enum SampleDatabase {
    /// Writes the invented bookshop to a new SQLite file. An existing file is left untouched.
    public static func create(at url: URL) async throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let driver = try SQLiteDriver(path: url.path, create: true)
        do {
            try await driver.load(DemoDriver.tableList(for: .sqlite).map { ($0, DemoDriver.rows(of: $0)) })
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
