import DBCore
import SwiftUI

/// What the form edits; `existing` is nil for a new connection.
struct ServerDraft: Identifiable {
    let id = UUID()
    var existing: ConnectionInfo?
    var name = ""
    var server = ServerSettings()
    var password = ""
    var isProduction = false
}

struct ServerForm: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var draft: ServerDraft
    @State private var failure: String?
    @State private var saving: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.existing == nil ? "New PostgreSQL connection" : "Edit connection")
                .font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Name", text: $draft.name, prompt: Text("Shop database"))
                    TextField("Host", text: $draft.server.host)
                    TextField("Port", value: $draft.server.port, format: .number.grouping(.never))
                    TextField("Database", text: $draft.server.database, prompt: Text("same as user"))
                    TextField("User", text: $draft.server.user)
                    SecureField("Password", text: $draft.password, prompt: Text("stored in Keychain"))
                }
                Section {
                    Picker("Encryption", selection: $draft.server.tls) {
                        ForEach(TLSMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    TextField("SSH tunnel", text: $draft.server.sshHost, prompt: Text("user@host or ssh config alias"))
                    Toggle("Production (marked red)", isOn: $draft.isProduction)
                } footer: {
                    Text("With SSH, Host is the database address as seen from the SSH server. "
                        + "Keys come from your ssh agent or config.")
                }
            }
            .formStyle(.grouped)
            if let failure {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
                    .padding(.horizontal, 20).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") {
                    saving?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Connect and save") { save() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving != nil || draft.server.host.isEmpty || draft.server.user.isEmpty
                        || !(1...65_535).contains(draft.server.port))
            }
            .padding(20)
        }
        .frame(width: 500, height: 560)
    }

    private func save() {
        failure = nil
        saving = Task {
            do {
                try await model.save(draft)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            saving = nil
        }
    }
}
