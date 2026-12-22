import DBCore
import SwiftUI

/// Everything held under the selected Redis key, or the selected MongoDB document.
struct KeyPanel: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo
    let key: String
    let table: String

    @State private var result: ResultSet?
    @State private var failure: String?

    var body: some View {
        Card(title: key, detail: detail) {
            Group {
                if let failure {
                    Text(failure).foregroundStyle(.secondary).textSelection(.enabled)
                } else if let result, result.columns.count == 1, result.rows.count == 1 {
                    ScrollView {
                        Text(result.rows[0][0] ?? "")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let result {
                    ResultGrid(result: result)
                } else {
                    Skeleton(shape: .grid).frame(maxHeight: .infinity, alignment: .top).clipped()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 360)
        .task(id: "\(connection.id) \(key) \(model.generation)") {
            result = nil
            failure = nil
            do {
                guard let driver = try await model.driver(for: connection) as? any KeyValueDriver else {
                    failure = "No values in the demo."
                    return
                }
                let found = try await driver.contents(of: key, in: table, limit: 1_000)
                if !Task.isCancelled { result = found }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private var detail: String {
        guard let result, result.columns.count > 1 else { return "" }
        return result.isTruncated ? "first \(result.rows.count.formatted())" : result.rows.count.formatted()
    }
}
