import DBCore
import SwiftUI

/// Turns writing on and off for the open database.
struct WritesButton: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionInfo

    var body: some View {
        let isWritable = model.writable.contains(connection.id)
        Button(isWritable ? "Writes on" : "Read only", systemImage: isWritable ? "lock.open" : "lock") {
            model.setWritable(!isWritable, for: connection)
        }
        .tint(isWritable ? .red : nil)
        .help(isWritable ? "Block changes to this database" : "Allow changes to this database")
        // Remote SQLite is read-only for now.
        .disabled(connection.remote != nil)
    }
}

/// The statements about to run, shown before anything changes.
struct ReviewSheet: View {
    let connection: ConnectionInfo
    let statements: [String]
    let apply: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?
    @State private var isApplying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Review changes").font(.title2.weight(.semibold))
                if connection.isProduction { ProductionBadge() }
            }
            Text("\(statements.count == 1 ? "1 row" : "\(statements.count) rows") in \(connection.name). "
                + "They run in one transaction: all or nothing.")
                .foregroundStyle(.secondary)
            ScrollView {
                Text(statements.joined(separator: "\n"))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Theme.wellFill, in: .rect(cornerRadius: 10))
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if isApplying { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isApplying)
                Button(connection.isProduction ? "Apply to production" : "Apply") {
                    isApplying = true
                    failure = nil
                    Task {
                        do {
                            try await apply()
                            dismiss()
                        } catch {
                            failure = error.localizedDescription
                        }
                        isApplying = false
                    }
                }
                .buttonStyle(.glassProminent)
                .tint(connection.isProduction ? .red : nil)
                .disabled(isApplying)
            }
        }
        .padding(20)
        .frame(width: 620, height: 420)
        .interactiveDismissDisabled(isApplying)
    }
}
