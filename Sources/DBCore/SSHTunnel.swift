import Foundation

/// Local port forwarding through the system `ssh`, so that `~/.ssh/config`, the agent and known hosts apply.
public final class SSHTunnel: @unchecked Sendable {
    public let localPort: Int
    private let process: Process

    private static let lock = NSLock()
    private nonisolated(unsafe) static var running: [ObjectIdentifier: Process] = [:]

    private init(localPort: Int, process: Process) {
        self.localPort = localPort
        self.process = process
        Self.lock.withLock { Self.running[ObjectIdentifier(self)] = process }
    }

    deinit {
        process.terminate()
        Self.lock.withLock { Self.running[ObjectIdentifier(self)] = nil }
    }

    /// Child processes outlive the app unless stopped.
    public static func closeAll() {
        lock.withLock { running.values.forEach { $0.terminate() } }
    }

    /// BatchMode: there is no terminal to type a passphrase into, keys must come from the agent or config.
    static func options(configFile: String?) -> [String] {
        (configFile.map { ["-F", $0] } ?? [])
            + ["BatchMode=yes", "ConnectTimeout=10", "ServerAliveInterval=30"].flatMap { ["-o", $0] }
    }

    public static func open(destination: String, host: String, port: Int,
                            configFile: String? = nil) async throws -> SSHTunnel {
        let localPort = try freePort()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = options(configFile: configFile) + ["-o", "ExitOnForwardFailure=yes"]
        let target = host.contains(":") ? "[\(host)]" : host
        arguments += ["-N", "-T", "-L", "127.0.0.1:\(localPort):\(target):\(port)", "--", destination]
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let tunnel = SSHTunnel(localPort: localPort, process: process)
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                let text = String(decoding: errors.fileHandleForReading.availableData, as: UTF8.self)
                throw DatabaseError(message: "SSH tunnel failed. " + text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if isListening(localPort) { return tunnel }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DatabaseError(message: "SSH tunnel did not open in time.")
    }

    private static func address(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private static func withSocket<T>(port: Int, _ body: (Int32, UnsafeMutablePointer<sockaddr>) -> T) -> T? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var value = address(port: port)
        return withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(descriptor, $0) }
        }
    }

    private static func freePort() throws -> Int {
        let port = withSocket(port: 0) { descriptor, pointer -> Int? in
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard bind(descriptor, pointer, length) == 0, getsockname(descriptor, pointer, &length) == 0 else {
                return nil
            }
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                Int(in_port_t(bigEndian: $0.pointee.sin_port))
            }
        }
        guard case let port?? = port else { throw DatabaseError(message: "No free local port.") }
        return port
    }

    private static func isListening(_ port: Int) -> Bool {
        withSocket(port: port) { connect($0, $1, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } ?? false
    }
}
