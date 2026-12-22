import Foundation

/// One statement of the console, written as in `mongosh`.
struct MongoStatement: Equatable {
    /// `nil` for `db.runCommand` and `show collections`.
    var collection: String?
    var method: String
    var arguments: [BSON]
    var sort: BSONDocument?
    var limit: Int?
    var skip: Int?

    private static let reading: Set<String> = [
        "find", "findOne", "countDocuments", "estimatedDocumentCount", "distinct", "aggregate", "getIndexes",
        "showCollections"
    ]

    /// Anything not known to read counts as a write.
    var writes: Bool {
        guard Self.reading.contains(method) else { return true }
        // An aggregation can store its result.
        return method == "aggregate" && (arguments.first?.items ?? []).contains { stage in
            stage.documentValue?.names.contains { $0 == "$out" || $0 == "$merge" } == true
        }
    }
}

/// Reads statements and the relaxed JSON of the shell: bare keys, single quotes, `ObjectId("…")`, `/regex/`.
struct MongoShell {
    private let text: [Character]
    private var index = 0

    private init(_ text: String) { self.text = Array(text) }

    static func statements(in text: String) throws -> [MongoStatement] {
        var shell = MongoShell(text)
        var statements: [MongoStatement] = []
        while true {
            while shell.take(";") {}
            if shell.peek() == nil { return statements }
            statements.append(try shell.statement())
        }
    }

    private mutating func statement() throws -> MongoStatement {
        let first = identifier()
        if first == "show" {
            guard identifier() == "collections" else { throw error("Only `show collections` is supported") }
            return MongoStatement(collection: nil, method: "showCollections", arguments: [])
        }
        guard first == "db", take(".") else { throw error("A statement starts with db.") }
        var path: [String] = []
        var collection: String?
        var method = identifier()
        // Names with dots, such as fs.files, run up to the word followed by a bracket.
        while peek() != "(" {
            path.append(method)
            guard !method.isEmpty, take(".") else { throw error("Expected db.collection.method(…)") }
            method = identifier()
        }
        if path.isEmpty && method == "getCollection" {
            guard let name = try arguments().first?.text, take(".") else {
                throw error("Expected db.getCollection(\"name\").method(…)")
            }
            collection = name
            method = identifier()
        } else if !path.isEmpty {
            collection = path.joined(separator: ".")
        }
        var statement = MongoStatement(collection: collection, method: method, arguments: try arguments())
        if collection == nil && method != "runCommand" { throw error("Expected db.collection.\(method)(…)") }
        while take(".") {
            let name = identifier()
            let values = try arguments()
            switch name {
            case "sort": statement.sort = values.first?.documentValue
            case "limit": statement.limit = values.first?.int
            case "skip": statement.skip = values.first?.int
            case "toArray", "pretty": break
            default: throw error(".\(name)() is not supported")
            }
        }
        return statement
    }

    private mutating func arguments() throws -> [BSON] {
        guard take("(") else { throw error("Expected (") }
        return try list(until: ")")
    }

    /// Values separated by commas, up to the closing bracket; a trailing comma is allowed.
    private mutating func list(until close: Character) throws -> [BSON] {
        var items: [BSON] = []
        while !take(close) {
            items.append(try value())
            if !take(",") {
                guard take(close) else { throw error("Expected \(close)") }
                break
            }
        }
        return items
    }

    private var depth = 0

    private mutating func value() throws -> BSON {
        depth += 1
        defer { depth -= 1 }
        guard depth < 100, let next = peek() else { throw error("A value is missing or nested too deeply") }
        switch next {
        case "{":
            index += 1
            return try object()
        case "[":
            index += 1
            return .array(try list(until: "]"))
        case "\"", "'": return .string(try string())
        case "/": return try regex()
        default:
            if next == "-" || next.isNumber { return try number() }
            var word = identifier()
            if word == "new" { word = identifier() }
            switch word {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            case "ObjectId", "ISODate", "Date", "NumberLong", "NumberInt":
                return try typed(word, try arguments().first)
            default: throw error(word.isEmpty ? "Unexpected \(next)" : "Unknown word \(word)")
            }
        }
    }

    private func typed(_ kind: String, _ argument: BSON?) throws -> BSON {
        let text = argument?.text
        switch kind {
        case "ObjectId":
            let digits = Array(text ?? "")
            let bytes = stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
            guard digits.count == 24, bytes.count == 12 else { throw error("ObjectId takes 24 hex digits") }
            return .objectID(bytes)
        case "ISODate", "Date":
            let formats: [Date.ISO8601FormatStyle] = [
                .init(includingFractionalSeconds: true), .init(), .init().year().month().day()
            ]
            guard let text, let date = formats.lazy.compactMap({ try? $0.parse(text) }).first else {
                throw error("Write dates as ISODate(\"2026-01-31T12:00:00Z\")")
            }
            return .date(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        case "NumberLong":
            guard let number = text.flatMap({ Int64($0) }) ?? argument?.int.map(Int64.init) else {
                throw error("NumberLong takes a whole number")
            }
            return .int64(number)
        default:
            guard let number = (text.flatMap({ Int32($0) })) ?? argument?.int.flatMap({ Int32(exactly: $0) }) else {
                throw error("NumberInt takes a whole number")
            }
            return .int32(number)
        }
    }

    private mutating func object() throws -> BSON {
        var document = BSONDocument()
        while !take("}") {
            guard let next = peek() else { throw error("Expected }") }
            let key = next == "\"" || next == "'" ? try string() : identifier()
            guard !key.isEmpty, take(":") else { throw error("Expected name: value") }
            document.fields.append(.init(name: key, value: try value()))
            if !take(",") {
                guard take("}") else { throw error("Expected , or }") }
                break
            }
        }
        // Extended JSON, as copied from other tools.
        if document.fields.count == 1, let text = document.fields[0].value.text {
            if document.fields[0].name == "$oid" { return try typed("ObjectId", .string(text)) }
            if document.fields[0].name == "$date" { return try typed("ISODate", .string(text)) }
        }
        return .document(document)
    }

    private mutating func string() throws -> String {
        let quote = text[index]
        index += 1
        var result = ""
        while index < text.count {
            let character = text[index]
            index += 1
            if character == quote { return result }
            guard character == "\\", index < text.count else {
                result.append(character)
                continue
            }
            let escaped = text[index]
            index += 1
            switch escaped {
            case "n": result += "\n"
            case "t": result += "\t"
            case "r": result += "\r"
            case "u":
                guard index + 4 <= text.count, let code = UInt32(String(text[index..<index + 4]), radix: 16),
                      let scalar = Unicode.Scalar(code) else { throw error("Bad \\u escape") }
                result.unicodeScalars.append(scalar)
                index += 4
            default: result.append(escaped)
            }
        }
        throw error("A quote is not closed")
    }

    private mutating func regex() throws -> BSON {
        index += 1
        var pattern = ""
        while index < text.count && text[index] != "/" && !text[index].isNewline {
            if text[index] == "\\" && index + 1 < text.count {
                pattern.append(text[index])
                index += 1
            }
            pattern.append(text[index])
            index += 1
        }
        guard index < text.count, text[index] == "/" else { throw error("A regular expression is not closed") }
        index += 1
        return .regex(pattern: pattern, options: identifier(skippingSpace: false))
    }

    private mutating func number() throws -> BSON {
        var digits = ""
        while index < text.count, "+-.eE0123456789".contains(text[index]) {
            digits.append(text[index])
            index += 1
        }
        if let value = Int32(digits) { return .int32(value) }
        if let value = Int64(digits) { return .int64(value) }
        guard let value = Double(digits) else { throw error("\(digits) is not a number") }
        return .double(value)
    }

    private mutating func identifier(skippingSpace: Bool = true) -> String {
        if skippingSpace { skip() }
        var word = ""
        while index < text.count, text[index].isLetter || text[index].isNumber || "_$".contains(text[index]) {
            word.append(text[index])
            index += 1
        }
        return word
    }

    /// Spaces and comments.
    private mutating func skip() {
        while index < text.count {
            let next = index + 1 < text.count ? text[index + 1] : " "
            if text[index].isWhitespace {
                index += 1
            } else if text[index] == "/" && next == "/" {
                while index < text.count && !text[index].isNewline { index += 1 }
            } else if text[index] == "/" && next == "*" {
                index += 2
                while index < text.count && !(text[index - 1] == "*" && text[index] == "/") { index += 1 }
                index = min(index + 1, text.count)
            } else {
                return
            }
        }
    }

    private mutating func peek() -> Character? {
        skip()
        return index < text.count ? text[index] : nil
    }

    private mutating func take(_ character: Character) -> Bool {
        guard peek() == character else { return false }
        index += 1
        return true
    }

    private func error(_ message: String) -> DatabaseError {
        let line = text[..<min(index, text.count)].count(where: \.isNewline) + 1
        return DatabaseError(message: "\(message) (line \(line)).")
    }
}
