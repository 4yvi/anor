import DBCore
import SwiftUI
import UniformTypeIdentifiers

/// What the wizard collects; `existing` is nil for a new connection.
struct ConnectionDraft: Identifiable {
    let id = UUID()
    var existing: ConnectionInfo?
    var engine: Engine?
    /// `nil` until the user has said where the database is.
    var overSSH: Bool?
    var name = ""
    var server = ServerSettings()
    var password = ""
    var ssh = SSHOptions(trustNewHost: true)
    var sshSecret = ""
    /// SQLite: a file on this Mac, or a path on the SSH server.
    var path = ""
    var isProduction = false
}

struct AddDatabaseSheet: View {
    private enum Step: String {
        case type = "Database", place = "Location", ssh = "SSH", details = "Details"
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ConnectionDraft
    @State private var step: Step
    @State private var failure: String?
    @State private var saving: Task<Void, Never>?
    @State private var choosingFile = false

    private let sshHosts = SSHConfig.hosts(
        in: (try? String(contentsOf: .homeDirectory.appendingPathComponent(".ssh/config"), encoding: .utf8)) ?? "")

    init(draft: ConnectionDraft) {
        _draft = State(initialValue: draft)
        let start: Step = if draft.engine == nil {
            .type
        } else if draft.existing != nil {
            .details
        } else if draft.overSSH == nil {
            .place
        } else {
            draft.overSSH == true ? .ssh : .details
        }
        _step = State(initialValue: start)
    }

    /// The usual port; ClickHouse has another one for HTTPS.
    static func port(for engine: Engine, encrypted: Bool = false) -> Int {
        switch engine {
        case .mysql: 3306
        case .redis: 6379
        case .clickhouse: encrypted ? 8443 : 8123
        default: 5432
        }
    }

    private var steps: [Step] { draft.overSSH == true ? [.type, .place, .ssh, .details] : [.type, .place, .details] }
    private var isSQLite: Bool { draft.engine == .sqlite }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Group {
                switch step {
                case .type: typeStep
                case .place: placeStep
                case .ssh: sshStep
                case .details: detailsStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if let failure {
                ScrollView { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                    .frame(maxHeight: 70)
            }
            footer
        }
        .padding(20)
        .frame(width: 560, height: 560)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { draft.path = url.path }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.existing == nil ? "Add database" : "Edit connection").font(.title2.weight(.semibold))
            if draft.existing == nil {
                HStack(spacing: 6) {
                    ForEach(Array(steps.enumerated()), id: \.element) { index, item in
                        Text("\(index + 1). \(item.rawValue)")
                            .font(.callout.weight(item == step ? .semibold : .regular))
                            .foregroundStyle(item == step ? .primary : .secondary)
                        if index < steps.count - 1 {
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
    }

    private var typeStep: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
            ForEach(Engine.allCases, id: \.self) { engine in
                let isReady = [.sqlite, .postgres, .mysql, .clickhouse, .redis].contains(engine)
                choice(isSelected: draft.engine == engine) {
                    draft.engine = engine
                    draft.server.port = Self.port(for: engine)
                    draft.overSSH = nil
                    draft.path = ""
                    step = .place
                } label: {
                    EngineBadge(engine: engine, size: 40)
                    Text(engine == .mysql ? "MySQL / MariaDB" : engine.rawValue).font(.headline)
                    Text(isReady ? " " : "Coming soon").font(.caption).foregroundStyle(.secondary)
                }
                .disabled(!isReady)
                .opacity(isReady ? 1 : 0.4)
            }
        }
    }

    private var placeStep: some View {
        VStack(spacing: 12) {
            placeChoice(overSSH: false, symbol: "laptopcomputer",
                        title: isSQLite ? "A file on this Mac" : "Connect directly",
                        detail: isSQLite ? "Open a .db or .sqlite file."
                            : "The server is reachable from this Mac: local, VPN or public address.")
            placeChoice(overSSH: true, symbol: "lock.shield",
                        title: isSQLite ? "A file on a server, over SSH" : "Through an SSH tunnel",
                        detail: isSQLite ? "Live and read-only: queries run on the server. Needs sqlite3 3.37+ there."
                            : "The database port is closed to the outside, but you can SSH to the server.")
        }
    }

    private func placeChoice(overSSH: Bool, symbol: String, title: String, detail: String) -> some View {
        choice(isSelected: draft.overSSH == overSSH) {
            draft.overSSH = overSSH
            draft.path = ""
            draft.server.sshHost = ""
            // The tunnel already encrypts the way to the server.
            draft.server.tls = overSSH ? .off : .verified
            if let engine = draft.engine { draft.server.port = Self.port(for: engine, encrypted: !overSSH) }
            step = overSSH ? .ssh : .details
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title).frame(width: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer()
            }
        }
    }

    private var sshStep: some View {
        Form {
            Section {
                TextField("Server address", text: $draft.server.sshHost, prompt: Text("example.com or 203.0.113.5"))
                TextField("Port", value: $draft.ssh.port, format: .number.grouping(.never), prompt: Text("22"))
                TextField("User", text: $draft.ssh.user, prompt: Text("root"))
                if !sshHosts.isEmpty {
                    Picker("From ~/.ssh/config", selection: $draft.server.sshHost) {
                        Text("—").tag("")
                        ForEach(sshHosts, id: \.self) { Text($0).tag($0) }
                        if !draft.server.sshHost.isEmpty && !sshHosts.contains(draft.server.sshHost) {
                            Text("typed above").tag(draft.server.sshHost)
                        }
                    }
                }
            }
            Section {
                LabeledContent("Key file") {
                    Text(draft.ssh.keyFile.isEmpty ? "ssh defaults" : draft.ssh.keyFile)
                        .lineLimit(1).truncationMode(.middle)
                    Button("Choose…") { chooseKey() }
                    if !draft.ssh.keyFile.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { draft.ssh.keyFile = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                    }
                }
                SecureField("Passphrase or password", text: $draft.sshSecret, prompt: Text("if needed"))
                Toggle("Trust a new server", isOn: $draft.ssh.trustNewHost)
            } footer: {
                Text("The passphrase is kept in the Keychain. A server seen for the first time is remembered; "
                    + "if its key changes later, the connection is refused.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    /// An open panel rather than `fileImporter`: keys live in the hidden `~/.ssh`.
    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.directoryURL = .homeDirectory.appendingPathComponent(".ssh")
        panel.message = "Choose the private key (the file without .pub)"
        if panel.runModal() == .OK, let url = panel.url {
            draft.ssh.keyFile = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    private var detailsStep: some View {
        Form {
            if isSQLite {
                Section {
                    if draft.overSSH == true {
                        TextField("Path on the server", text: $draft.path, prompt: Text("/srv/app/data.db"))
                    } else {
                        LabeledContent("File") {
                            Text(draft.path.isEmpty ? "not chosen" : (draft.path as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle)
                            Button("Choose…") { choosingFile = true }
                        }
                    }
                }
            } else {
                Section {
                    TextField("Host", text: $draft.server.host)
                    TextField("Port", value: $draft.server.port, format: .number.grouping(.never))
                    TextField("Database", text: $draft.server.database,
                              prompt: Text(draft.engine == .mysql ? "required"
                                  : draft.engine == .clickhouse ? "default"
                                  : draft.engine == .redis ? "0" : "same as user"))
                    TextField("User", text: $draft.server.user,
                              prompt: Text(draft.engine == .redis ? "optional" : ""))
                    SecureField("Password", text: $draft.password, prompt: Text("stored in Keychain"))
                    Picker("Encryption", selection: $draft.server.tls) {
                        ForEach(TLSMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .onChange(of: draft.server.tls) { old, new in
                        // Follow the usual port unless another one was typed.
                        if let engine = draft.engine,
                           draft.server.port == Self.port(for: engine, encrypted: old != .off) {
                            draft.server.port = Self.port(for: engine, encrypted: new != .off)
                        }
                    }
                } footer: {
                    if draft.overSSH == true {
                        Text("Host and port are as seen from the SSH server, usually localhost.")
                    }
                }
            }
            Section {
                TextField("Name", text: $draft.name, prompt: Text("optional"))
                Toggle("Production (marked PROD)", isOn: $draft.isProduction)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func choice<Label: View>(isSelected: Bool, action: @escaping () -> Void,
                                     @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            VStack(spacing: 8) { label() }
                .frame(maxWidth: .infinity)
                .padding(16)
                .background(Theme.cardFill, in: .rect(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(isSelected ? Color.accentColor : .clear, lineWidth: 2))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var canContinue: Bool {
        switch step {
        case .type: draft.engine != nil
        case .place: draft.overSSH != nil
        case .ssh:
            !draft.server.sshHost.trimmingCharacters(in: .whitespaces).isEmpty
                && (draft.ssh.port.map { (1...65_535).contains($0) } ?? true)
        case .details:
            isSQLite ? !draft.path.isEmpty
                : !draft.server.host.isEmpty && (!draft.server.user.isEmpty || draft.engine == .redis) && (1...65_535).contains(draft.server.port)
                    && (draft.engine != .mysql || !draft.server.database.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var footer: some View {
        HStack {
            if saving != nil { PendingLabel(text: "Connecting…") }
            Spacer()
            Button("Cancel") {
                saving?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            if draft.existing == nil, let index = steps.firstIndex(of: step), index > 0 {
                Button("Back") {
                    failure = nil
                    step = steps[index - 1]
                }
                .disabled(saving != nil)
            }
            Button(step == .details ? "Connect and save" : "Continue") {
                if step == .details {
                    save()
                } else if let index = steps.firstIndex(of: step) {
                    step = steps[index + 1]
                }
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canContinue || saving != nil)
        }
    }

    private func save() {
        failure = nil
        saving = Task {
            do {
                try await model.save(draft)
                dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            saving = nil
        }
    }
}
