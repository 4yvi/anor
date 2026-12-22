import Foundation
import NIOCore

/// A store that can show everything held under one key of a group, or one document of a collection.
public protocol KeyValueDriver: DatabaseDriver {
    func contents(of key: String, in table: String, limit: Int) async throws -> ResultSet
}

/// Redis and Valkey, optionally through an SSH tunnel.
///
/// Keys are shown in groups by the part before the first colon; a group reads like a table. Redis has no
/// read-only session, so without writes the console runs only commands known to read.
public actor RedisDriver: KeyValueDriver {
    private let settings: ServerSettings
    private let password: String
    private let writable: Bool
    private let login: SSHLogin
    private var tunnel: SSHTunnel?
    private var connecting: Task<(RedisSession, any Channel), any Error>?
    /// Keys of each group as of the last look, sorted; kept as bytes since a key need not be text.
    private var groups: [String: [[UInt8]]] = [:]
    private var shownKeys: [String: [UInt8]] = [:]

    private static let scanLimit = 200_000
    private static let ungrouped = "(no prefix)"

    public init(settings: ServerSettings, password: String, writable: Bool = false, login: SSHLogin? = nil) {
        self.settings = settings
        self.password = password
        self.writable = writable
        self.login = login ?? SSHLogin(options: settings.ssh)
    }

    deinit {
        let task = connecting
        Task { try? await task?.value.1.close() }
    }

    /// Opens the connection now, so that a wrong password is reported when the connection is added.
    public func connect() async throws { _ = try await session() }

    private func session() async throws -> (RedisSession, any Channel) {
        if let connecting {
            if let open = try? await connecting.value, open.1.isActive { return open }
            // Someone else may have started again while this call was waiting.
            if self.connecting != connecting { return try await session() }
        }
        let task = Task { try await self.open() }
        connecting = task
        return try await task.value
    }

    private func open() async throws -> (RedisSession, any Channel) {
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
        // AUTH carries the password as it is: without TLS only to this Mac or into an SSH tunnel.
        if settings.tls == .off && !password.isEmpty && !["localhost", "127.0.0.1", "::1"].contains(host) {
            throw DatabaseError(message: "The password would cross the network in clear text. Turn TLS on.")
        }
        let (session, channel) = try await RedisSession.connect(host: host, port: port, serverName: settings.host,
                                                                tls: settings.tls)
        var greeting: [[String]] = []
        if !password.isEmpty { greeting.append(["AUTH"] + (settings.user.isEmpty ? [] : [settings.user]) + [password]) }
        if let number = Int(settings.database), number != 0 { greeting.append(["SELECT", String(number)]) }
        greeting.append(["PING"])
        do {
            for reply in try await session.send(greeting.map(Self.encode), on: channel) {
                if case .error(let message) = reply { throw DatabaseError(message: message) }
            }
        } catch {
            try? await channel.close()
            throw error
        }
        return (session, channel)
    }

    private static func encode(_ command: [String]) -> [[UInt8]] { command.map { Array($0.utf8) } }

    /// Sends commands; a cancelled wait drops the connection, which is the only way to stop a blocking command.
    private func send(_ commands: [[[UInt8]]]) async throws -> [RedisReply] {
        let (session, channel) = try await session()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await session.send(commands, on: channel)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            channel.close(promise: nil)
        }
    }

    private func one(_ command: [[UInt8]]) async throws -> RedisReply {
        let reply = try await send([command]).first ?? .bytes(nil)
        if case .error(let message) = reply { throw DatabaseError(message: message) }
        return reply
    }

    private func one(_ name: String, _ key: [UInt8], _ rest: String...) async throws -> RedisReply {
        try await one([Array(name.utf8), key] + rest.map { Array($0.utf8) })
    }

    // MARK: Console

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let commands = try text.split(whereSeparator: \.isNewline)
            .filter { !$0.drop(while: \.isWhitespace).hasPrefix("#") }
            .map { try RedisCommands.arguments(of: String($0)) }
            .filter { !$0.isEmpty }
        // Checked before anything runs, so that a script does not stop half way.
        for command in commands {
            if let obstacle = RedisCommands.obstacle(to: command, writable: writable) {
                throw DatabaseError(message: obstacle)
            }
        }
        var result = ResultSet(columns: [], rows: [])
        for command in commands {
            result = Self.table(try await one(Self.encode(command)), of: command, limit: limit)
        }
        return result
    }

    private static func table(_ reply: RedisReply, of command: [String], limit: Int) -> ResultSet {
        guard case .array(let items?) = reply else {
            return ResultSet(columns: [Column("reply", "")], rows: [[reply.text]])
        }
        let name = command[0].lowercased()
        let isPairs = name == "hgetall" || (name == "config" && command.count > 1)
            || command.contains { $0.lowercased() == "withscores" }
        if isPairs && items.count.isMultiple(of: 2) {
            let pairs = stride(from: 0, to: items.count, by: 2).map { [items[$0].text, items[$0 + 1].text] }
            return ResultSet(columns: [Column("field", ""), Column("value", "")], rows: Array(pairs.prefix(limit)),
                             isTruncated: pairs.count > limit)
        }
        let rows = items.prefix(limit).enumerated().map { [String($0.offset + 1), $0.element.text] }
        return ResultSet(columns: [Column("#", ""), Column("value", "")], rows: rows, isTruncated: items.count > limit)
    }

    // MARK: Groups of keys

    public func tables() async throws -> [TableInfo] {
        var cursor = Array("0".utf8)
        var keys: Set<[UInt8]> = []
        repeat {
            let reply = try await one([Array("SCAN".utf8), cursor, Array("COUNT".utf8), Array("1000".utf8)]).items
            guard reply.count == 2, let next = reply[0].data else {
                throw DatabaseError(message: "Could not read the list of keys.")
            }
            cursor = next
            keys.formUnion(reply[1].items.compactMap(\.data))
            try Task.checkCancellation()
        } while cursor != Array("0".utf8) && keys.count < Self.scanLimit

        let isPartial = cursor != Array("0".utf8)
        groups = Dictionary(grouping: keys, by: Self.group).mapValues { $0.sorted { $0.lexicographicallyPrecedes($1) } }
        return groups.keys.sorted().map { name in
            TableInfo(name: name, rowCount: groups[name]?.count, byteSize: nil,
                      columns: ["key", "type", "ttl", "size", "value"].map { Column($0, "") }, isEstimate: isPartial)
        }
    }

    private static func group(of key: [UInt8]) -> String {
        guard let colon = key.firstIndex(of: UInt8(ascii: ":")) else { return ungrouped }
        return RedisReply.show(Array(key[..<colon])) + ":*"
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        if groups[table.name] == nil { _ = try await tables() }
        var keys = groups[table.name] ?? []
        // Only the names are known without reading every value, so only they can be sorted.
        if page.sort?.column == "key" && page.sort?.ascending == false { keys.reverse() }
        let shown = Array(keys.dropFirst(page.offset).prefix(page.limit))
        let about = try await send(shown.flatMap { key in
            [[Array("TYPE".utf8), key], [Array("PTTL".utf8), key],
             [Array("MEMORY".utf8), Array("USAGE".utf8), key]]
        })
        let types = shown.indices.map { about[$0 * 3].text ?? "" }
        let previews = try await send(zip(shown, types).map { key, type in
            let count = ["hash": "HLEN", "list": "LLEN", "set": "SCARD", "zset": "ZCARD", "stream": "XLEN"][type]
            if let count { return [Array(count.utf8), key] }
            return [Array("GETRANGE".utf8), key, Array("0".utf8), Array("199".utf8)]
        })
        shownKeys = Dictionary(shown.map { (RedisReply.show($0), $0) }, uniquingKeysWith: { first, _ in first })
        let rows = shown.indices.map { index -> [String?] in
            let type = types[index]
            let lifetime = about[index * 3 + 1].number ?? -1
            let preview: String? = switch previews[index] {
            case .integer(let count): "\(count) \(type == "hash" ? "fields" : "items")"
            case .error: nil
            case let reply: reply.text
            }
            return [RedisReply.show(shown[index]), type, lifetime < 0 ? nil : String((lifetime + 999) / 1000),
                    about[index * 3 + 2].number.map(String.init), preview]
        }
        return ResultSet(columns: table.columns, rows: rows, isTruncated: page.offset + rows.count < keys.count)
    }

    // MARK: One key

    public func contents(of name: String, in table: String = "", limit: Int) async throws -> ResultSet {
        let key = shownKeys[name] ?? Array(name.utf8)
        func result(_ columns: [String], _ rows: [[String?]]) -> ResultSet {
            ResultSet(columns: columns.map { Column($0, "") }, rows: Array(rows.prefix(limit)),
                      isTruncated: rows.count > limit)
        }
        func pairs(_ items: [RedisReply]) -> [[String?]] {
            stride(from: 0, to: items.count - 1, by: 2).map { [items[$0].text, items[$0 + 1].text] }
        }
        /// `HSCAN` and `SSCAN` give a part at a time; collected until there is enough to show.
        func scan(_ command: String, width: Int) async throws -> [RedisReply] {
            var cursor = "0"
            var items: [RedisReply] = []
            repeat {
                let reply = try await one(command, key, cursor, "COUNT", "500").items
                guard reply.count == 2 else { break }
                cursor = reply[0].text ?? "0"
                items += reply[1].items
            } while cursor != "0" && items.count <= limit * width
            return items
        }
        switch try await one("TYPE", key).text {
        case "string":
            // Up to a megabyte: more is not readable in a cell anyway.
            return result(["value"], [[try await one("GETRANGE", key, "0", "1048575").text]])
        case "hash":
            return result(["field", "value"], pairs(try await scan("HSCAN", width: 2)))
        case "set":
            return result(["member"], try await scan("SSCAN", width: 1).map { [$0.text] })
        case "list":
            let items = try await one("LRANGE", key, "0", String(limit)).items
            return result(["index", "value"], items.enumerated().map { [String($0.offset), $0.element.text] })
        case "zset":
            return result(["member", "score"],
                          pairs(try await one("ZRANGE", key, "0", String(limit), "WITHSCORES").items))
        case "stream":
            let entries = try await one("XRANGE", key, "-", "+", "COUNT", String(limit + 1)).items
            return result(["id", "fields"], entries.map { entry in
                [entry.items.first?.text, entry.items.last?.text]
            })
        case "none":
            throw DatabaseError(message: "The key no longer exists.")
        case let type:
            throw DatabaseError(message: "Values of type \(type ?? "unknown") cannot be shown yet.")
        }
    }

    public func apply(_ statements: [String]) async throws {
        throw DatabaseError(message: "Keys are changed with commands in the console.")
    }
}
