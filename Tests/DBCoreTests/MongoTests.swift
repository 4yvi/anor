import Foundation
import NIOCore
import Testing
@testable import DBCore

@Suite struct MongoFormatTests {
    @Test func documentsSurviveTheRoundTrip() throws {
        let document = BSONDocument([
            ("double", .double(1.5)), ("text", .string("héllo")), ("nested", .doc([("list", .array([.int32(1), .null]))])),
            ("bin", .binary(subtype: 0, bytes: [1, 2])), ("id", .objectID(Array(repeating: 7, count: 12))),
            ("yes", .bool(true)), ("at", .date(1_767_225_600_000)), ("re", .regex(pattern: "a", options: "i")),
            ("long", .int64(1 << 40)), ("ts", .timestamp(5)), ("dec", .decimal128(low: 1, high: 0x3040 << 48))
        ])
        var buffer = ByteBuffer(bytes: document.encoded)
        #expect(try BSONDocument.read(&buffer) == document && buffer.readableBytes == 0)
    }

    @Test func rejectsBrokenDocuments() {
        for bytes: [UInt8] in [[], [4, 0, 0, 0], [50, 0, 0, 0, 2, 97, 0], [13, 0, 0, 0, 2, 97, 0, 99, 0, 0, 0, 0, 0]] {
            var buffer = ByteBuffer(bytes: bytes)
            #expect(throws: DatabaseError.self) { _ = try BSONDocument.read(&buffer) }
        }
    }

    @Test func writesDecimals() {
        let bias: UInt64 = 6176
        func text(_ coefficient: UInt64, _ exponent: Int, negative: Bool = false) -> String {
            BSON.decimal(low: coefficient, high: (negative ? 1 << 63 : 0) | UInt64(Int(bias) + exponent) << 49)
        }
        #expect(text(1234, -2) == "12.34" && text(5, -3, negative: true) == "-0.005" && text(42, 0) == "42")
        #expect(text(12, 3) == "1.2E+4" && text(1, -10) == "1E-10")
    }

    @Test func readsShellStatements() throws {
        let statements = try MongoShell.statements(in: """
            // newest first
            db.books.find({ price: { $gt: 10 }, title: /dune/i, 'a.b': "x\\n", })
              .sort({ year: -1 }).limit(5);
            db.fs.files.countDocuments()
            db.getCollection("odd name").insertOne({ _id: ObjectId("0102030405060708090a0b0c"),
              at: ISODate("2026-01-01T00:00:00Z"), big: NumberLong("5000000000"), other: {"$oid": "0102030405060708090a0b0c"} })
            show collections
            """)
        #expect(statements.map(\.method) == ["find", "countDocuments", "insertOne", "showCollections"])
        #expect(statements.map(\.collection) == ["books", "fs.files", "odd name", nil])
        #expect(statements[0].limit == 5 && statements[0].sort == BSONDocument([("year", .int32(-1))]))
        let filter = try #require(statements[0].arguments.first?.documentValue)
        #expect(filter["title"] == .regex(pattern: "dune", options: "i") && filter["a.b"] == .string("x\n"))
        let added = try #require(statements[2].arguments.first?.documentValue)
        #expect(added["at"] == .date(1_767_225_600_000) && added["big"] == .int64(5_000_000_000))
        #expect(added["_id"] == added["other"])
    }

    @Test(arguments: ["db.books", "books.find()", "db.a.find({a: })", "db.a.find().explain()", "db.a.find('x)",
                      "db.a.find({a: foo})", "db.dropDatabase()"])
    func reportsMistakes(_ text: String) {
        #expect(throws: DatabaseError.self) { _ = try MongoShell.statements(in: text) }
    }

    @Test func knowsWhatWrites() throws {
        func writes(_ text: String) throws -> Bool { try #require(try MongoShell.statements(in: text).first).writes }
        #expect(try !writes("db.a.aggregate([{$match: {}}])") && !writes("db.a.distinct('x')"))
        for text in ["db.a.aggregate([{$out: 'b'}])", "db.a.aggregate([{$match: {}}, {$merge: {into: 'b'}}])",
                     "db.a.insertOne({})", "db.a.drop()", "db.runCommand({ping: 1})", "db.a.findOneAndDelete({})"] {
            #expect(try writes(text), "\(text)")
        }
    }
}

/// Needs a server started by `scripts/test-mongodb.sh`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DBCLIENT_MONGO_PORT"] != nil))
struct MongoTests {
    private let environment = ProcessInfo.processInfo.environment

    private func driver(writable: Bool = false, password: String = "secret,= pass", tls: TLSMode = .off) -> MongoDriver {
        let port = environment[tls == .off ? "DBCLIENT_MONGO_PORT" : "DBCLIENT_MONGO_TLS_PORT"] ?? ""
        let settings = ServerSettings(host: "127.0.0.1", port: Int(port) ?? 0, database: "shop", user: "root", tls: tls)
        return MongoDriver(settings: settings, password: password, writable: writable)
    }

    private func prepare() async throws {
        let writer = driver(writable: true)
        _ = try await writer.query("""
            db.books.drop()
            db.empty.drop()
            db.runCommand({ create: "empty" })
            db.books.insertMany([
              { _id: 1, title: "Dune", price: 12.5, tags: ["sf"], at: ISODate("2026-01-02") },
              { _id: 2, title: "Emma", price: 9, author: { name: "Austen" } },
              { _id: 3, title: "Solaris", price: null }
            ])
            db.books.createIndex({ title: 1 })
            """, limit: 10)
    }

    @Test func listsCollectionsWithCountsAndSizes() async throws {
        try await prepare()
        let tables = try await driver().tables()
        #expect(tables.map(\.name) == ["books", "empty"])
        let books = try #require(tables.first)
        #expect(books.rowCount == 3 && (books.byteSize ?? 0) > 0 && (books.indexByteSize ?? 0) > 0)
        #expect(books.columns.map(\.name) == ["_id", "title", "price", "tags", "at", "author"])
        #expect(tables.last?.rowCount == 0)
    }

    @Test func readsPagesAndOneDocument() async throws {
        try await prepare()
        let driver = driver()
        let books = try #require(try await driver.tables().first)
        let first = try await driver.rows(of: books, page: Page(limit: 2))
        #expect(first.rows.map { $0[1] } == ["Dune", "Emma"] && first.isTruncated)
        #expect(first.rows[0][4] == "2026-01-02T00:00:00.000Z" && first.rows[0][3] == "[\"sf\"]", "\(first.rows[0])")
        let sorted = try await driver.rows(of: books, page: Page(sort: .init(column: "title", ascending: false)))
        #expect(sorted.rows.first?[1] == "Solaris" && !sorted.isTruncated)
        let document = try await driver.contents(of: "2", in: "books", limit: 1).rows[0][0] ?? ""
        #expect(document.contains("\"author\": {\n    \"name\": \"Austen\"\n  }"), "\(document)")
    }

    @Test func runsTheConsole() async throws {
        try await prepare()
        let reader = driver()
        func rows(_ text: String) async throws -> [[String?]] { try await reader.query(text, limit: 100).rows }
        #expect(try await rows("db.books.find({ price: { $gt: 10 } }, { _id: 0, title: 1 })") == [["Dune"]])
        #expect(try await rows("db.books.countDocuments({ price: null })") == [["1"]])
        #expect(try await rows("db.books.distinct('title')").count == 3)
        #expect(try await rows("db.books.aggregate([{ $group: { _id: null, n: { $sum: 1 } } }])") == [[nil, "3"]])
        #expect(try await rows("db.books.getIndexes()").count == 2)
        #expect(try await rows("show collections").count == 2)
        #expect(try await reader.query("db.books.find()", limit: 2).isTruncated)
        await #expect(throws: DatabaseError.self) { _ = try await rows("db.books.find()\ndb.books.deleteMany({})") }
        await #expect(throws: DatabaseError.self) { _ = try await rows("db.books.find({ $bad: 1 })") }
        #expect(try await rows("db.books.countDocuments()") == [["3"]])
    }

    @Test func changesDataWhenAllowed() async throws {
        try await prepare()
        let writer = driver(writable: true)
        func changed(_ text: String) async throws -> Int { try await writer.query(text, limit: 10).changedRows }
        #expect(try await changed("db.books.updateMany({ _id: { $lt: 3 } }, { $set: { price: 1 } })") == 2)
        #expect(try await changed("db.books.deleteOne({ _id: 3 })") == 1)
        await #expect(throws: DatabaseError.self) { _ = try await changed("db.books.updateOne({_id: 1}, {price: 2})") }
        await #expect(throws: DatabaseError.self) { _ = try await changed("db.books.insertOne({ _id: 1 })") }
    }

    @Test func followsTheCursorPastTheFirstBatch() async throws {
        let writer = driver(writable: true)
        let documents = (0..<500).map { "{ _id: \($0) }" }.joined(separator: ",")
        _ = try await writer.query("db.many.drop()\ndb.many.insertMany([\(documents)])", limit: 1)
        let found = try await writer.query("db.many.find()", limit: 300)
        #expect(found.rows.count == 300 && found.isTruncated)
        #expect(try await writer.query("db.many.find()", limit: 1000).rows.count == 500)
        _ = try await writer.query("db.many.drop()", limit: 1)
    }

    @Test func checksThePasswordAndTheCertificate() async throws {
        await #expect(throws: DatabaseError.self) { try await self.driver(password: "wrong").connect() }
        if environment["DBCLIENT_MONGO_TLS_PORT"] != nil {
            try await driver(tls: .required).connect()
            // The server's certificate is self-signed.
            await #expect(throws: DatabaseError.self) { try await self.driver(tls: .verified).connect() }
        }
    }
}
