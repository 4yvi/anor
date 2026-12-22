import Foundation

/// The language a console speaks for a given engine: highlighting rules, a sample and a cheat sheet.
public enum ConsoleLanguage: String, Sendable {
    case sql = "SQL", mongo = "MongoDB shell", redis = "Redis commands"

    public init(_ engine: Engine) {
        switch engine {
        case .mongodb: self = .mongo
        case .redis: self = .redis
        default: self = .sql
        }
    }

    public enum TokenKind: Sendable { case keyword, string, number, comment }

    public struct Token: Equatable, Sendable {
        public let kind: TokenKind
        /// UTF-16 range, ready for NSTextStorage.
        public let range: NSRange
    }

    public struct Command: Identifiable, Sendable {
        public var id: String { example }
        public let example: String
        public let summary: String
    }

    var keywords: Set<String> {
        let list = switch self {
        case .sql:
            "select from where and or not in is null like between order by group having limit offset join left right "
            + "inner outer on as insert into values update set delete create table alter drop index view distinct "
            + "union all case when then else end asc desc count sum avg min max explain with primary key"
        case .mongo:
            "db find findone insertone insertmany updateone updatemany deleteone deletemany replaceone aggregate sort "
            + "limit skip countdocuments distinct getindexes createindex getcollection show collections objectid isodate "
            + "true false null"
        case .redis:
            "get set del exists expire ttl keys scan type hget hset hgetall lpush rpush lrange sadd smembers zadd "
            + "zrange incr decr mget mset info dbsize ping"
        }
        return Set(list.split(separator: " ").map(String.init))
    }

    /// What completion offers on top of the common words.
    func keywords(for engine: Engine) -> Set<String> {
        guard engine == .clickhouse else { return keywords }
        // No rows to update or a primary key to declare the usual way, and words of its own instead.
        return keywords.subtracting(["update", "set", "primary", "key"]).union([
            "final", "prewhere", "sample", "array", "format", "settings", "engine", "optimize", "show", "describe",
            "uniq", "quantile"
        ])
    }

    private var pattern: String {
        let string = #"(?<string>'(?:\\.|[^'\\])*'?|"(?:\\.|[^"\\])*"?)"#
        let number = #"(?<number>\b\d+(?:\.\d+)?\b)"#
        return switch self {
        case .sql: #"(?<comment>--[^\n]*|/\*[\s\S]*?(?:\*/|$))|"# + string + #"|(?<word>[\p{L}_][\p{L}\p{N}_]*)|"# + number
        case .mongo: #"(?<comment>//[^\n]*|/\*[\s\S]*?(?:\*/|$))|"# + string + #"|(?<word>\$?[\p{L}_][\p{L}\p{N}_]*)|"# + number
        // Keys such as session:1000 are one word, so their digits are not numbers.
        case .redis: string + #"|(?<word>[\p{L}_][\p{L}\p{N}_:*.\-]*)|"# + number
        }
    }

    public func tokens(in text: String) -> [Token] {
        // The pattern is a constant covered by tests.
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        let keywords = keywords
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            func group(_ name: String) -> NSRange? {
                let range = match.range(withName: name)
                return range.location == NSNotFound ? nil : range
            }
            if self != .redis, let range = group("comment") { return Token(kind: .comment, range: range) }
            if let range = group("string") { return Token(kind: .string, range: range) }
            if let range = group("number") { return Token(kind: .number, range: range) }
            guard let range = group("word") else { return nil }
            let word = source.substring(with: range).lowercased()
            let isOperator = self == .mongo && word.hasPrefix("$")
            // A Redis command is only the first word of a line: `GET set` reads the key "set".
            let lineStart = source.lineRange(for: NSRange(location: range.location, length: 0)).location
            let before = source.substring(with: NSRange(location: lineStart, length: range.location - lineStart))
            if self == .redis, !before.allSatisfy(\.isWhitespace) { return nil }
            return isOperator || keywords.contains(word) ? Token(kind: .keyword, range: range) : nil
        }
    }

    public func sample(object: String) -> String {
        switch self {
        case .sql: "SELECT *\nFROM \(object)\nLIMIT 100;"
        case .mongo:
            // A name the shell cannot write bare.
            object.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
                ? "// first documents\ndb.\(object).find({}).limit(100)"
                : "db.getCollection(\"\(object)\").find({}).limit(100)"
        case .redis: "SCAN 0 MATCH \(object.hasPrefix("(") ? "*" : object) COUNT 100"
        }
    }

    private static let clickhouse: [(String, String)] = [
        ("SELECT * FROM table LIMIT 100;", "Read rows"),
        ("SELECT * FROM table WHERE column = 'value';", "Filter"),
        ("SELECT column, count() FROM table GROUP BY column ORDER BY count() DESC;", "Count by group"),
        ("SELECT toStartOfDay(time_column) AS day, count() FROM table GROUP BY day ORDER BY day;", "Count by day"),
        ("SELECT * FROM table ORDER BY column LIMIT 1 BY column;", "One row for each value"),
        ("DESCRIBE TABLE table;", "Columns and their types"),
        ("INSERT INTO table (column) VALUES ('value');", "Add a row"),
        ("ALTER TABLE table UPDATE column = 'value' WHERE id = 1;",
         "Change rows: rewrites data in the background, never without WHERE"),
        ("DELETE FROM table WHERE id = 1;", "Remove rows, never without WHERE")
    ]

    public func cheatSheet(for engine: Engine) -> [Command] {
        let pairs: [(String, String)] = if engine == .clickhouse { Self.clickhouse } else { switch self {
        case .sql: [
            ("SELECT * FROM table LIMIT 100;", "Read rows"),
            ("SELECT * FROM table WHERE column = 'value';", "Filter"),
            ("SELECT column, COUNT(*) FROM table GROUP BY column;", "Count by group"),
            ("SELECT * FROM a JOIN b ON b.a_id = a.id;", "Join tables"),
            ("INSERT INTO table (column) VALUES ('value');", "Add a row"),
            ("UPDATE table SET column = 'value' WHERE id = 1;", "Change rows, never without WHERE"),
            ("DELETE FROM table WHERE id = 1;", "Remove rows, never without WHERE")
        ]
        case .mongo: [
            ("db.collection.find({}).limit(100)", "Read documents"),
            ("db.collection.find({ price: { $gt: 10 } })", "Filter"),
            ("db.collection.countDocuments({})", "Count"),
            ("db.collection.insertOne({ name: \"value\" })", "Add a document"),
            ("db.collection.updateOne({ _id: 1 }, { $set: { name: \"value\" } })", "Change one document"),
            ("db.collection.deleteOne({ _id: 1 })", "Remove one document")
        ]
        case .redis: [
            ("SCAN 0 MATCH prefix:* COUNT 100", "List keys without blocking the server"),
            ("TYPE key", "Kind of value"),
            ("GET key", "Read a string"),
            ("HGETALL key", "Read a hash"),
            ("SET key value EX 60", "Write with a lifetime in seconds"),
            ("TTL key", "Seconds left to live"),
            ("DEL key", "Remove a key")
        ]
        } }
        return pairs.map { Command(example: $0.0, summary: $0.1) }
    }
}
