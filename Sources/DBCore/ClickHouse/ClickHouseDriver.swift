import Foundation
import Security

/// ClickHouse over its HTTP interface, optionally through an SSH tunnel.
///
/// Read-only connections send `readonly=2`. It is a guard against accidents: the server still lets
/// `CREATE … SETTINGS readonly = 0` through, so access rights on the server are the real protection.
/// Rows cannot be edited: ClickHouse has no unique keys and no transactions.
public actor ClickHouseDriver: DatabaseDriver {
    private struct Server: Sendable {
        var url: URL
        var session: URLSession
        var isReadOnlyByProfile = false
    }

    private let settings: ServerSettings
    private let password: String
    private let writable: Bool
    private let login: SSHLogin
    private var tunnel: SSHTunnel?
    private var connecting: Task<Server, any Error>?

    public init(settings: ServerSettings, password: String, writable: Bool = false, login: SSHLogin? = nil) {
        self.settings = settings
        self.password = password
        self.writable = writable
        self.login = login ?? SSHLogin(options: settings.ssh)
    }

    deinit {
        let task = connecting
        Task { try? await task?.value.session.invalidateAndCancel() }
    }

    /// Opens the connection now, so that a wrong password is reported when the connection is added.
    public func connect() async throws { _ = try await query("SELECT 1", limit: 1) }

    private func server() async throws -> Server {
        if let connecting {
            if let open = try? await connecting.value { return open }
            // Someone else may have started again while this call was waiting.
            if self.connecting != connecting { return try await server() }
        }
        let task = Task { try await self.open() }
        connecting = task
        return try await task.value
    }

    private func open() async throws -> Server {
        var host = settings.host
        var port = settings.port
        tunnel = nil
        if !settings.sshHost.isEmpty {
            let opened = try await SSHTunnel.open(destination: settings.sshHost, host: host, port: port,
                                                  login: login)
            tunnel = opened
            host = "127.0.0.1"
            port = opened.localPort
        }
        // The password travels in a header: without TLS only to this Mac or into an SSH tunnel.
        if settings.tls == .off && !password.isEmpty && !["localhost", "127.0.0.1", "::1"].contains(host) {
            throw DatabaseError(message: "The password would cross the network in clear text. Turn TLS on.")
        }
        var parts = URLComponents()
        parts.scheme = settings.tls == .off ? "http" : "https"
        parts.host = host.contains(":") ? "[\(host)]" : host
        parts.port = port
        parts.path = "/"
        guard let url = parts.url else { throw DatabaseError(message: "The server address is not valid.") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        let trust = ClickHouseTrust(mode: settings.tls, serverName: settings.host)
        var server = Server(url: url,
                            session: URLSession(configuration: configuration, delegate: trust, delegateQueue: nil))
        if !writable { server.isReadOnlyByProfile = try await isReadOnlyByProfile(server) }
        return server
    }

    // MARK: Requests

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let server = try await server()
        return try await send(text, limit: limit, readOnly: !writable && !server.isReadOnlyByProfile, to: server)
    }

    /// A profile that already forbids writes also refuses the setting. Asked once, with a query of our own:
    /// a statement of the user must never be repeated without the guard.
    private func isReadOnlyByProfile(_ server: Server) async throws -> Bool {
        do {
            _ = try await send("SELECT 1", limit: 1, readOnly: true, to: server)
            return false
        } catch let error as DatabaseError where error.message.contains("Cannot modify 'readonly' setting") {
            return true
        }
    }

    private func send(_ text: String, limit: Int, readOnly: Bool, to server: Server) async throws -> ResultSet {
        let id = UUID().uuidString
        var items = [
            URLQueryItem(name: "database", value: settings.database.isEmpty ? "default" : settings.database),
            URLQueryItem(name: "default_format", value: Self.format),
            URLQueryItem(name: "query_id", value: id),
            // Errors come with a status, not in the middle of a half-sent answer.
            URLQueryItem(name: "wait_end_of_query", value: "1"),
            URLQueryItem(name: "cancel_http_readonly_queries_on_client_close", value: "1")
        ]
        if limit < Int.max {
            items.append(URLQueryItem(name: "max_result_rows", value: String(limit + 1)))
            items.append(URLQueryItem(name: "result_overflow_mode", value: "break"))
        }
        if readOnly { items.append(URLQueryItem(name: "readonly", value: "2")) }
        let request = try request(server, items: items, body: text)
        do {
            try Task.checkCancellation()
            let (data, response) = try await server.session.data(for: request)
            return try Self.result(data, response, limit: limit)
        } catch {
            if Task.isCancelled {
                kill(id, on: server)
                throw CancellationError()
            }
            if let error = error as? DatabaseError { throw error }
            connecting = nil
            throw DatabaseError(message: "Cannot reach the server: \(error.localizedDescription)")
        }
    }

    private func request(_ server: Server, items: [URLQueryItem], body: String) throws -> URLRequest {
        var parts = URLComponents(url: server.url, resolvingAgainstBaseURL: false)
        parts?.queryItems = items
        // A plus sign is read as a space by the server.
        let encoded = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = encoded
        guard let url = parts?.url else { throw DatabaseError(message: "The server address is not valid.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue(settings.user.isEmpty ? "default" : settings.user, forHTTPHeaderField: "X-ClickHouse-User")
        request.setValue(password, forHTTPHeaderField: "X-ClickHouse-Key")
        return request
    }

    /// Closing the request stops a reading query; this also stops one that writes.
    private func kill(_ id: String, on server: Server) {
        guard let request = try? request(server, items: [], body: "KILL QUERY WHERE query_id = '\(id)' ASYNC")
        else { return }
        server.session.dataTask(with: request).resume()
    }

    // MARK: Answers

    private static let format = "TabSeparatedWithNamesAndTypes"

    private static func result(_ data: Data, _ response: URLResponse, limit: Int) throws -> ResultSet {
        guard let http = response as? HTTPURLResponse else {
            throw DatabaseError(message: "The server did not answer over HTTP.")
        }
        let text = String(decoding: data, as: UTF8.self)
        guard http.statusCode == 200 else {
            var message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let version = message.range(of: " (version ") { message = String(message[..<version.lowerBound]) }
            throw DatabaseError(message: message.isEmpty ? "The server answered \(http.statusCode)." : message)
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var result = ResultSet(columns: [], rows: [])
        let summary = http.value(forHTTPHeaderField: "X-ClickHouse-Summary")
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
        result.changedRows = summary?["written_rows"].flatMap(Int.init) ?? 0
        if lines.isEmpty { return result }
        // A `FORMAT` clause in the query wins over ours: its output is shown as it came.
        if let sent = http.value(forHTTPHeaderField: "X-ClickHouse-Format"), sent != format {
            result.columns = [Column(sent, "")]
            result.rows = lines.prefix(limit).map { [String($0)] }
            result.isTruncated = lines.count > limit
            return result
        }
        guard lines.count >= 2 else { throw DatabaseError(message: "The server sent an incomplete answer.") }
        let types = fields(lines[1])
        result.columns = zip(fields(lines[0]), types).map { Column($0 ?? "", $1 ?? "") }
        let rows = lines.dropFirst(2)
        result.rows = rows.prefix(limit).map { fields($0) }
        result.isTruncated = rows.count > limit
        return result
    }

    /// One line of tab-separated values. `\N` is NULL; a literal backslash arrives doubled.
    static func fields(_ line: Substring) -> [String?] {
        line.split(separator: "\t", omittingEmptySubsequences: false).map { field in
            if field == "\\N" { return nil }
            guard field.contains("\\") else { return String(field) }
            var value = ""
            var isEscaped = false
            for character in field.unicodeScalars {
                if isEscaped {
                    let plain: Unicode.Scalar = switch character {
                    case "n": "\n"
                    case "t": "\t"
                    case "r": "\r"
                    case "0": "\0"
                    case "b": "\u{8}"
                    case "f": "\u{C}"
                    default: character
                    }
                    value.unicodeScalars.append(plain)
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else {
                    value.unicodeScalars.append(character)
                }
            }
            return value
        }
    }

    // MARK: Schema

    private static func literal(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    public func apply(_ statements: [String]) async throws {
        throw DatabaseError(message: "Rows cannot be edited in ClickHouse. Use the console.")
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        let name = table.sqlName ?? Engine.clickhouse.quote(table.name)
        // Without an order pages could overlap, so the table's sorting key breaks ties.
        let key = try await query("""
            SELECT sorting_key FROM system.tables WHERE database = currentDatabase() AND name = \(Self.literal(table.name))
            """, limit: 1).rows.first?.first ?? nil
        var order: [String] = []
        if let sort = page.sort {
            order.append(Engine.clickhouse.quote(sort.column) + (sort.ascending ? "" : " DESC"))
        }
        if let key, !key.isEmpty { order.append(key) }
        let ordered = order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", ")
        let skipped = page.offset > 0 ? " OFFSET \(page.offset)" : ""
        return try await query("SELECT * FROM \(name)\(ordered) LIMIT \(page.limit + 1)\(skipped)", limit: page.limit)
    }

    public func definition(of table: TableInfo) async throws -> String {
        let name = table.sqlName ?? Engine.clickhouse.quote(table.name)
        let result = try await query("SHOW CREATE TABLE \(name)", limit: 1)
        guard let script = result.rows.first?.first ?? nil else {
            throw DatabaseError(message: "No definition is stored for this table.")
        }
        return script + ";"
    }

    public func tables() async throws -> [TableInfo] {
        let list = try await query("""
            SELECT name, engine, total_rows, total_bytes FROM system.tables
            WHERE database = currentDatabase() AND NOT is_temporary AND name NOT LIKE '.inner%' ORDER BY name
            """, limit: 5000).rows
        let columns = try await query("""
            SELECT table, name, type FROM system.columns WHERE database = currentDatabase() ORDER BY table, position
            """, limit: 100_000).rows
        // Parts tell data from indexes; an account may not be allowed to read them.
        let parts = (try? await query("""
            SELECT table, sum(bytes_on_disk),
                   sum(primary_key_size + marks_bytes + secondary_indices_compressed_bytes + secondary_indices_marks_bytes)
            FROM system.parts WHERE database = currentDatabase() AND active GROUP BY table
            """, limit: 5000).rows) ?? []
        let byTable = Dictionary(grouping: columns) { $0[0] ?? "" }
        let sizes = Dictionary(parts.compactMap { row in
            row[0].map { ($0, (total: row[1].flatMap(Int.init) ?? 0, indexes: row[2].flatMap(Int.init) ?? 0)) }
        }, uniquingKeysWith: { first, _ in first })

        return list.map { row in
            let name = row[0] ?? ""
            let size = sizes[name]
            return TableInfo(
                name: name, rowCount: row[2].flatMap(Int.init),
                byteSize: size.map { max(0, $0.total - $0.indexes) } ?? row[3].flatMap(Int.init),
                columns: (byTable[name] ?? []).map { Column($0[1] ?? "", $0[2] ?? "") },
                sqlName: Engine.clickhouse.quote(name), indexByteSize: size?.indexes)
        }
    }
}

/// Applies the chosen TLS mode, and never follows a redirect: it would carry the password elsewhere.
private final class ClickHouseTrust: NSObject, URLSessionTaskDelegate {
    private let mode: TLSMode
    /// The name the certificate must carry; differs from the address behind an SSH tunnel.
    private let serverName: String

    init(mode: TLSMode, serverName: String) {
        self.mode = mode
        self.serverName = serverName
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        if mode == .required { return completionHandler(.useCredential, URLCredential(trust: trust)) }
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString))
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
