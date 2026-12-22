import Foundation

/// Everything `ssh` needs besides the destination.
public struct SSHLogin: Sendable {
    var options: SSHOptions
    /// Key passphrase or account password; empty when the agent or an open key is enough.
    var secret: String
    var configFile: String?

    public init(options: SSHOptions? = nil, secret: String = "", configFile: String? = nil) {
        self.options = options ?? SSHOptions()
        self.secret = secret
        self.configFile = configFile
    }

    /// Sets the environment of the `ssh` process and returns its first arguments.
    func prepare(_ process: Process) throws -> [String] {
        var arguments = configFile.map { ["-F", $0] } ?? []
        var settings = ["ConnectTimeout=10", "ServerAliveInterval=30"]
        if options.trustNewHost { settings.append("StrictHostKeyChecking=accept-new") }
        if secret.isEmpty {
            // There is no terminal to type into: fail instead of waiting.
            settings.append("BatchMode=yes")
        } else {
            // `ssh` asks a helper program, which reads the secret from the environment, never from the disk.
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = try Self.askPass().path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DBCLIENT_SSH_SECRET"] = secret
            process.environment = environment
            settings.append("NumberOfPasswordPrompts=1")
            // Otherwise the question about an unknown server would be answered with the secret.
            if !options.trustNewHost { settings.append("StrictHostKeyChecking=yes") }
        }
        if let port = options.port { arguments += ["-p", String(port)] }
        if !options.user.isEmpty { arguments += ["-l", options.user] }
        if !options.keyFile.isEmpty {
            arguments += ["-i", (options.keyFile as NSString).expandingTildeInPath]
            settings.append("IdentitiesOnly=yes")
            // The secret is this key's passphrase: a server that rejects the key must not get it as a password.
            if !secret.isEmpty { settings.append("PreferredAuthentications=publickey") }
        }
        return arguments + settings.flatMap { ["-o", $0] }
    }

    /// The message of a failed `ssh`, with advice for the usual causes.
    func explain(_ errors: String) -> String {
        var text = errors.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("Warning: Permanently added") }.joined(separator: "\n")
        if text.contains("Host key verification failed") {
            text += "\nThe server is new or its key has changed. For a new server turn on “Trust a new server”."
        } else if text.contains("Permission denied (") {
            text += "\nCheck the user and the key file. A protected key needs its passphrase."
        }
        return text
    }

    private static func askPass() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dbclient-askpass.sh")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$DBCLIENT_SSH_SECRET\"\n".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
