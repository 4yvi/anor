import Foundation
import NIOCore

/// MongoDB 4.4 and newer, one server, optionally through an SSH tunnel.
///
/// The server has no read-only session, so without writes the console runs only statements known to read.
public actor MongoDriver: KeyValueDriver {
    private let settings: ServerSettings
    private let password: String
    private let writable: Bool
    private let login: SSHLogin
    private var tunnel: SSHTunnel?
    private var connecting: Task<(MongoSession, any Channel), any Error>?
    /// `_id` of the documents shown last, by collection and the text in the cell.
    private var shownIDs: [String: [String: BSON]] = [:]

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

    private func session() async throws -> (MongoSession, any Channel) {
        if let connecting {
            if let open = try? await connecting.value, open.1.isActive { return open }
            // Someone else may have started again while this call was waiting.
            if self.connecting != connecting { return try await session() }
        }
        let task = Task { try await self.open() }
        connecting = task
        return try await task.value
    }

    private func open() async throws -> (MongoSession, any Channel) {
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
        let (session, channel) = try await MongoSession.connect(host: host, port: port, serverName: settings.host,
                                                                tls: settings.tls)
        do {
            try Self.check(try await session.send(BSONDocument([("hello", .int32(1)), ("$db", .string("admin"))]),
                                                  on: channel))
            if !settings.user.isEmpty { try await authenticate(session, channel) }
        } catch {
            try? await channel.close()
            throw error
        }
        return (session, channel)
    }

    /// Accounts are usually kept in `admin`; otherwise in the database itself.
    private func authenticate(_ session: MongoSession, _ channel: any Channel) async throws {
        do {
            try await authenticate(session, channel, source: "admin")
        } catch is DatabaseError where settings.database != "admin" && channel.isActive {
            try await authenticate(session, channel, source: settings.database)
        }
    }

    /// `SCRAM-SHA-256`: the password is never sent, and the server proves it knows it too.
    private func authenticate(_ session: MongoSession, _ channel: any Channel, source: String) async throws {
        let user = settings.user.replacingOccurrences(of: "=", with: "=3D")
            .replacingOccurrences(of: ",", with: "=2C")
        var scram = Scram(password: password, user: user)
        func send(_ fields: [(String, BSON)]) async throws -> (BSONDocument, String) {
            let reply = try await session.send(BSONDocument(fields + [("$db", .string(source))]), on: channel)
            try Self.check(reply)
            guard case .binary(_, let payload)? = reply["payload"] else {
                throw DatabaseError(message: "The server sent an invalid sign-in reply.")
            }
            return (reply, String(decoding: payload, as: UTF8.self))
        }
        func payload(_ text: String) -> BSON { .binary(subtype: 0, bytes: Array(text.utf8)) }
        let (first, challenge) = try await send([
            ("saslStart", .int32(1)), ("mechanism", .string("SCRAM-SHA-256")),
            ("payload", payload(scram.clientFirst)), ("options", .doc([("skipEmptyExchange", .bool(true))]))
        ])
        let conversation = first["conversationId"] ?? .int32(1)
        let (second, proof) = try await send([
            ("saslContinue", .int32(1)), ("conversationId", conversation),
            ("payload", payload(try scram.clientFinal(serverFirst: challenge, minimumRounds: 4096)))
        ])
        try scram.verify(serverFinal: proof)
        if second["done"] != .bool(true) {
            let last = try await session.send(BSONDocument([
                ("saslContinue", .int32(1)), ("conversationId", conversation), ("payload", payload("")),
                ("$db", .string(source))
            ]), on: channel)
            try Self.check(last)
        }
    }

    private static func check(_ reply: BSONDocument) throws {
        if reply["ok"]?.int == 1 {
            // A write can fail while the command itself succeeds.
            let failure = reply["writeErrors"]?.items.first ?? reply["writeConcernError"]
            if let message = failure?.documentValue?["errmsg"]?.text { throw DatabaseError(message: message) }
            return
        }
        throw DatabaseError(message: reply["errmsg"]?.text ?? "The command failed.")
    }

    /// Runs a command on the database; a cancelled wait drops the connection.
    private func run(_ fields: [(String, BSON)], reading: Bool = true) async throws -> BSONDocument {
        let (session, channel) = try await session()
        var command = BSONDocument(fields)
        command["$db"] = .string(settings.database)
        if reading {
            command["$readPreference"] = .doc([("mode", .string("primaryPreferred"))])
        }
        let sent = command
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                let reply = try await session.send(sent, on: channel)
                try Self.check(reply)
                return reply
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            channel.close(promise: nil)
        }
    }

    /// Follows a cursor until it ends or `limit` documents are read.
    private func documents(_ fields: [(String, BSON)], limit: Int) async throws -> [BSONDocument] {
        let reply = try await run(fields)
        var cursor = reply["cursor"]?.documentValue
        var found = (cursor?["firstBatch"]?.items ?? []).compactMap(\.documentValue)
        while let id = cursor?["id"], id.int != 0, let namespace = cursor?["ns"]?.text {
            let collection = BSON.string(String(namespace.drop { $0 != "." }.dropFirst()))
            if found.count >= limit {
                _ = try? await run([("killCursors", collection), ("cursors", .array([id]))])
                break
            }
            cursor = try await run([("getMore", id), ("collection", collection),
                                    ("batchSize", .int32(Int32(clamping: limit - found.count)))])["cursor"]?
                .documentValue
            found += (cursor?["nextBatch"]?.items ?? []).compactMap(\.documentValue)
        }
        return Array(found.prefix(limit))
    }

    private static let timeLimit = ("maxTimeMS", BSON.int32(60_000))

    private static func table(_ documents: [BSONDocument]) -> (columns: [Column], rows: [[String?]]) {
        var names: [String] = []
        var types: [String: String] = [:]
        var seen: Set<String> = []
        for document in documents {
            for field in document.fields {
                if seen.insert(field.name).inserted { names.append(field.name) }
                if types[field.name] == nil && field.value != .null { types[field.name] = field.value.typeName }
            }
        }
        if let index = names.firstIndex(of: "_id") { names.insert(names.remove(at: index), at: 0) }
        let columns = names.map { Column($0, types[$0] ?? "null", primaryKey: $0 == "_id") }
        let rows = documents.map { document in
            let values = Dictionary(document.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
            return names.map { values[$0]?.cell }
        }
        return (columns, rows)
    }

    // MARK: Console

    public func query(_ text: String, limit: Int) async throws -> ResultSet {
        let statements = try MongoShell.statements(in: text)
        // Checked before anything runs, so that a script does not stop half way.
        if !writable, let statement = statements.first(where: \.writes) {
            throw DatabaseError(message: "\(statement.method) may change data. Turn writes on to run it.")
        }
        var result = ResultSet(columns: [], rows: [])
        for statement in statements { result = try await run(statement, limit: limit) }
        return result
    }

    private func run(_ statement: MongoStatement, limit: Int) async throws -> ResultSet {
        let arguments = statement.arguments
        let name = BSON.string(statement.collection ?? "")
        func document(_ index: Int) throws -> BSON {
            guard arguments.indices.contains(index), arguments[index].documentValue != nil else {
                throw DatabaseError(message: "\(statement.method) needs a document as argument \(index + 1).")
            }
            return arguments[index]
        }
        func optional(_ index: Int) -> BSON { arguments.indices.contains(index) ? arguments[index] : .doc([]) }
        func rows(_ found: [BSONDocument], truncated: Bool = false) -> ResultSet {
            let table = Self.table(found)
            return ResultSet(columns: table.columns, rows: table.rows, isTruncated: truncated)
        }
        func changed(_ reply: BSONDocument, _ key: String = "n") -> ResultSet {
            let count = (reply[key]?.int ?? 0) + (reply["upserted"]?.items.count ?? 0)
            return ResultSet(columns: [], rows: [], changedRows: count)
        }
        func value(_ title: String, _ values: [BSON]) -> ResultSet {
            ResultSet(columns: [Column(title, values.first?.typeName ?? "")],
                      rows: values.prefix(limit).map { [$0.cell] }, isTruncated: values.count > limit)
        }

        switch statement.method {
        case "showCollections":
            return value("collection", try await collections().map { .string($0.name) })
        case "find", "findOne":
            var command: [(String, BSON)] = [("find", name), ("filter", optional(0)), Self.timeLimit]
            if arguments.count > 1 { command.append(("projection", arguments[1])) }
            if let sort = statement.sort { command.append(("sort", .document(sort))) }
            if let skip = statement.skip { command.append(("skip", .int32(Int32(clamping: skip)))) }
            // One more than shown tells whether there is more.
            var wanted = limit + 1
            if let own = statement.method == "findOne" ? 1 : statement.limit, own > 0 {
                wanted = min(wanted, own)
                command.append(("limit", .int32(Int32(clamping: own))))
            }
            let found = try await documents(command, limit: wanted)
            return rows(Array(found.prefix(limit)), truncated: found.count > limit)
        case "aggregate":
            let found = try await documents([("aggregate", name), ("pipeline", optional(0).items.isEmpty
                ? .array([]) : optional(0)), ("cursor", .doc([])), Self.timeLimit], limit: limit + 1)
            return rows(Array(found.prefix(limit)), truncated: found.count > limit)
        case "countDocuments":
            let found = try await documents([("aggregate", name), ("pipeline", .array([
                .doc([("$match", optional(0))]), .doc([("$count", .string("count"))])
            ])), ("cursor", .doc([])), Self.timeLimit], limit: 1)
            return value("count", [found.first?["count"] ?? .int32(0)])
        case "estimatedDocumentCount":
            return value("count", [try await run([("count", name), Self.timeLimit])["n"] ?? .int32(0)])
        case "distinct":
            guard let field = arguments.first?.text else { throw DatabaseError(message: "distinct needs a field name.") }
            let reply = try await run([("distinct", name), ("key", .string(field)), ("query", optional(1)),
                                       Self.timeLimit])
            return value(field, reply["values"]?.items ?? [])
        case "getIndexes":
            return rows(try await documents([("listIndexes", name), ("cursor", .doc([]))], limit: limit))
        case "insertOne", "insertMany":
            let list = statement.method == "insertOne" ? [try document(0)] : optional(0).items
            return changed(try await run([("insert", name), ("documents", .array(list))], reading: false))
        case "updateOne", "updateMany", "replaceOne":
            let change = try document(1)
            let usesOperators = change.documentValue?.names.allSatisfy { $0.hasPrefix("$") } == true
            // The server would quietly replace the whole document.
            if statement.method == "replaceOne" ? usesOperators : !usesOperators {
                throw DatabaseError(message: statement.method == "replaceOne"
                    ? "replaceOne takes a document, not operators such as $set."
                    : "\(statement.method) takes operators such as $set.")
            }
            let upsert = optional(2).documentValue?["upsert"] == .bool(true)
            let update = BSON.doc([("q", try document(0)), ("u", change),
                                   ("multi", .bool(statement.method == "updateMany")), ("upsert", .bool(upsert))])
            return changed(try await run([("update", name), ("updates", .array([update]))], reading: false),
                           "nModified")
        case "deleteOne", "deleteMany":
            let delete = BSON.doc([("q", try document(0)),
                                   ("limit", .int32(statement.method == "deleteOne" ? 1 : 0))])
            return changed(try await run([("delete", name), ("deletes", .array([delete]))], reading: false))
        case "createIndex":
            let keys = try document(0)
            let title = keys.documentValue?.fields.map { "\($0.name)_\($0.value.cell ?? "")" }.joined(separator: "_")
            var index = BSONDocument([("key", keys), ("name", .string(title ?? ""))])
            for field in optional(1).documentValue?.fields ?? [] { index[field.name] = field.value }
            _ = try await run([("createIndexes", name), ("indexes", .array([.document(index)]))], reading: false)
            return value("index", [index["name"] ?? .null])
        case "dropIndex":
            _ = try await run([("dropIndexes", name), ("index", optional(0))], reading: false)
            return changed(BSONDocument())
        case "drop":
            _ = try await run([("drop", name)], reading: false)
            return changed(BSONDocument())
        case "runCommand":
            guard let command = try document(0).documentValue else { return value("reply", []) }
            let reply = try await run(command.fields.map { ($0.name, $0.value) }, reading: false)
            return rows([reply])
        default:
            throw DatabaseError(message: "\(statement.method) is not supported in this console.")
        }
    }

    // MARK: Collections

    private func collections() async throws -> [(name: String, isView: Bool)] {
        try await documents([("listCollections", .int32(1)), ("authorizedCollections", .bool(true)),
                             ("nameOnly", .bool(true)), ("cursor", .doc([]))], limit: 10_000)
            .compactMap { found in found["name"]?.text.map { ($0, found["type"]?.text == "view") } }
            .filter { !$0.name.hasPrefix("system.") }
            .sorted { $0.name < $1.name }
    }

    public func tables() async throws -> [TableInfo] {
        var tables: [TableInfo] = []
        for collection in try await collections() {
            let name = BSON.string(collection.name)
            var count: Int?
            var size: Int?
            var indexSize: Int?
            if !collection.isView {
                // Needs a right that a limited account may lack; the count alone does not.
                let stats = try? await documents([("aggregate", name), ("pipeline", .array([
                    .doc([("$collStats", .doc([("storageStats", .doc([]))]))])
                ])), ("cursor", .doc([]))], limit: 1).first?["storageStats"]?.documentValue
                count = stats?["count"]?.int
                size = stats?["size"]?.int
                indexSize = stats?["totalIndexSize"]?.int
                if count == nil { count = try? await run([("count", name)])["n"]?.int }
            }
            // Documents need not share fields, so the list comes from the first ones.
            let sample = (try? await documents([("find", name), ("limit", .int32(20)), Self.timeLimit], limit: 20)) ?? []
            tables.append(TableInfo(name: collection.name, rowCount: count, byteSize: size, columns: Self.table(sample).columns,
                                    indexByteSize: indexSize))
            try Task.checkCancellation()
        }
        return tables
    }

    public func rows(of table: TableInfo, page: Page) async throws -> ResultSet {
        let sort = page.sort.map { ($0.column, BSON.int32($0.ascending ? 1 : -1)) } ?? ("_id", .int32(1))
        let found = try await documents([
            ("find", .string(table.name)), ("sort", .doc([sort])), ("skip", .int64(Int64(page.offset))),
            ("limit", .int64(Int64(page.limit + 1))), Self.timeLimit
        ], limit: page.limit + 1)
        let shown = Array(found.prefix(page.limit))
        shownIDs[table.name] = Dictionary(shown.compactMap { document in
            document["_id"].map { ($0.cell ?? "null", $0) }
        }, uniquingKeysWith: { first, _ in first })
        let result = Self.table(shown)
        return ResultSet(columns: result.columns.isEmpty ? table.columns : result.columns, rows: result.rows,
                         isTruncated: found.count > page.limit)
    }

    /// The whole document with this `_id`, written out.
    public func contents(of key: String, in table: String, limit: Int) async throws -> ResultSet {
        guard let id = shownIDs[table]?[key] else { throw DatabaseError(message: "Read the documents again.") }
        let found = try await documents([("find", .string(table)), ("filter", .doc([("_id", id)])),
                                         ("limit", .int32(1)), Self.timeLimit], limit: 1)
        guard let document = found.first else { throw DatabaseError(message: "The document no longer exists.") }
        return ResultSet(columns: [Column("document", "object")],
                         rows: [[BSON.document(document).written(indent: 0)]])
    }

    public func definition(of table: TableInfo) async throws -> String {
        try await query("db.getCollection(\(BSON.string(table.name).written(indent: nil))).getIndexes()", limit: 100)
            .rows.map { $0.compactMap(\.self).joined(separator: " ") }.joined(separator: "\n")
    }

    public func apply(_ statements: [String]) async throws {
        throw DatabaseError(message: "Documents are changed with statements in the console.")
    }
}
