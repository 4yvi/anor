import Foundation
import NIOCore

/// The fields of a BSON document, in the order they were written.
struct BSONDocument: Sendable, Equatable {
    struct Field: Sendable, Equatable {
        var name: String
        var value: BSON
    }

    var fields: [Field]

    init(_ fields: [(String, BSON)] = []) {
        self.fields = fields.map { Field(name: $0.0, value: $0.1) }
    }

    var names: [String] { fields.map(\.name) }
    var isEmpty: Bool { fields.isEmpty }

    subscript(name: String) -> BSON? {
        get { fields.first { $0.name == name }?.value }
        set {
            if let index = fields.firstIndex(where: { $0.name == name }) {
                if let newValue { fields[index].value = newValue } else { fields.remove(at: index) }
            } else if let newValue {
                fields.append(Field(name: name, value: newValue))
            }
        }
    }
}

indirect enum BSON: Sendable, Equatable {
    case double(Double)
    case string(String)
    case document(BSONDocument)
    case array([BSON])
    case binary(subtype: UInt8, bytes: [UInt8])
    case objectID([UInt8])
    case bool(Bool)
    /// Milliseconds since 1970.
    case date(Int64)
    case null
    case regex(pattern: String, options: String)
    case int32(Int32)
    case timestamp(UInt64)
    case int64(Int64)
    case decimal128(low: UInt64, high: UInt64)
    case code(String)
    case minKey, maxKey

    static func doc(_ fields: [(String, BSON)]) -> BSON { .document(BSONDocument(fields)) }

    var int: Int? {
        switch self {
        case .int32(let value): Int(value)
        case .int64(let value): Int(value)
        case .double(let value): Int(exactly: value.rounded())
        default: nil
        }
    }

    var text: String? { if case .string(let value) = self { value } else { nil } }
    var documentValue: BSONDocument? { if case .document(let value) = self { value } else { nil } }
    var items: [BSON] { if case .array(let value) = self { value } else { [] } }

    var typeName: String {
        switch self {
        case .double: "double"
        case .string: "string"
        case .document: "object"
        case .array: "array"
        case .binary: "binData"
        case .objectID: "objectId"
        case .bool: "bool"
        case .date: "date"
        case .null: "null"
        case .regex: "regex"
        case .int32: "int"
        case .timestamp: "timestamp"
        case .int64: "long"
        case .decimal128: "decimal"
        case .code: "javascript"
        case .minKey: "minKey"
        case .maxKey: "maxKey"
        }
    }
}

// MARK: Bytes

extension BSONDocument {
    var encoded: [UInt8] {
        var body: [UInt8] = []
        for field in fields { field.value.encode(name: field.name, into: &body) }
        return Int32(body.count + 5).bytes + body + [0]
    }

    /// Reads a document and moves past it. The data comes from a server, so nothing in it is trusted.
    static func read(_ buffer: inout ByteBuffer, depth: Int = 0) throws -> BSONDocument {
        let broken = DatabaseError(message: "The server sent a malformed document.")
        guard depth < 100, let length = buffer.readInteger(endianness: .little, as: Int32.self), length >= 5,
              var body = buffer.readSlice(length: Int(length) - 4) else { throw broken }
        var document = BSONDocument()
        while let type = body.readInteger(as: UInt8.self), type != 0 {
            guard let name = body.readCString() else { throw broken }
            func int32() throws -> Int32 {
                guard let value = body.readInteger(endianness: .little, as: Int32.self) else { throw broken }
                return value
            }
            func int64() throws -> Int64 {
                guard let value = body.readInteger(endianness: .little, as: Int64.self) else { throw broken }
                return value
            }
            func string() throws -> String {
                let count = Int(try int32())
                guard count >= 1, let value = body.readString(length: count - 1),
                      body.readInteger(as: UInt8.self) == 0 else { throw broken }
                return value
            }
            func bytes(_ count: Int) throws -> [UInt8] {
                guard count >= 0, let value = body.readBytes(length: count) else { throw broken }
                return value
            }
            let value: BSON
            switch type {
            case 0x01: value = .double(Double(bitPattern: UInt64(bitPattern: try int64())))
            case 0x02, 0x0E: value = .string(try string())
            case 0x03: value = .document(try read(&body, depth: depth + 1))
            case 0x04: value = .array(try read(&body, depth: depth + 1).fields.map(\.value))
            case 0x05:
                let count = Int(try int32())
                guard let subtype = body.readInteger(as: UInt8.self) else { throw broken }
                value = .binary(subtype: subtype, bytes: try bytes(count))
            case 0x06, 0x0A: value = .null
            case 0x07: value = .objectID(try bytes(12))
            case 0x08: value = .bool(try bytes(1)[0] != 0)
            case 0x09: value = .date(try int64())
            case 0x0B:
                guard let pattern = body.readCString(), let options = body.readCString() else { throw broken }
                value = .regex(pattern: pattern, options: options)
            case 0x0D: value = .code(try string())
            case 0x10: value = .int32(try int32())
            case 0x11: value = .timestamp(UInt64(bitPattern: try int64()))
            case 0x12: value = .int64(try int64())
            case 0x13:
                let low = UInt64(bitPattern: try int64())
                value = .decimal128(low: low, high: UInt64(bitPattern: try int64()))
            case 0xFF: value = .minKey
            case 0x7F: value = .maxKey
            default: throw DatabaseError(message: "Values of BSON type \(type) are not supported.")
            }
            document.fields.append(Field(name: name, value: value))
        }
        return document
    }
}

private extension ByteBuffer {
    mutating func readCString() -> String? {
        guard let end = readableBytesView.firstIndex(of: 0) else { return nil }
        let value = readString(length: end - readableBytesView.startIndex)
        moveReaderIndex(forwardBy: 1)
        return value
    }
}

private extension FixedWidthInteger {
    var bytes: [UInt8] { withUnsafeBytes(of: littleEndian) { Array($0) } }
}

private extension BSON {
    func encode(name: String, into out: inout [UInt8]) {
        func string(_ value: String) -> [UInt8] { Int32(value.utf8.count + 1).bytes + Array(value.utf8) + [0] }
        func cString(_ value: String) -> [UInt8] { value.utf8.filter { $0 != 0 } + [0] }
        let (type, payload): (UInt8, [UInt8]) = switch self {
        case .double(let value): (0x01, value.bitPattern.bytes)
        case .string(let value): (0x02, string(value))
        case .document(let value): (0x03, value.encoded)
        case .array(let items):
            (0x04, BSONDocument(items.enumerated().map { (String($0.offset), $0.element) }).encoded)
        case .binary(let subtype, let bytes): (0x05, Int32(bytes.count).bytes + [subtype] + bytes)
        case .objectID(let bytes): (0x07, bytes)
        case .bool(let value): (0x08, [value ? 1 : 0])
        case .date(let value): (0x09, value.bytes)
        case .null: (0x0A, [])
        case .regex(let pattern, let options): (0x0B, cString(pattern) + cString(options))
        case .code(let value): (0x0D, string(value))
        case .int32(let value): (0x10, value.bytes)
        case .timestamp(let value): (0x11, value.bytes)
        case .int64(let value): (0x12, value.bytes)
        case .decimal128(let low, let high): (0x13, low.bytes + high.bytes)
        case .minKey: (0xFF, [])
        case .maxKey: (0x7F, [])
        }
        out.append(type)
        out += cString(name) + payload
    }
}

// MARK: Text

extension BSON {
    /// What a cell shows; `nil` for null.
    var cell: String? {
        switch self {
        case .null: nil
        case .string(let value): value
        case .objectID(let bytes): Self.hex(bytes)
        case .date(let value): Self.iso(value)
        default: written(indent: nil)
        }
    }

    /// The value as the shell would write it; `indent` is nil for one line.
    func written(indent: Int?) -> String {
        switch self {
        case .double(let value):
            return value == value.rounded() && abs(value) < 1e15 ? String(format: "%.1f", value) : String(value)
        case .string(let value): return Self.quoted(value)
        case .document(let value):
            let items = value.fields.map {
                "\(Self.quoted($0.name)): \($0.value.written(indent: indent.map { $0 + 1 }))"
            }
            return Self.wrapped("{", items, "}", indent)
        case .array(let items):
            return Self.wrapped("[", items.map { $0.written(indent: indent.map { $0 + 1 }) }, "]", indent)
        case .binary(_, let bytes): return "<blob \(bytes.count) bytes>"
        case .objectID(let bytes): return "ObjectId(\"\(Self.hex(bytes))\")"
        case .bool(let value): return value ? "true" : "false"
        case .date(let value): return "ISODate(\"\(Self.iso(value))\")"
        case .null: return "null"
        case .regex(let pattern, let options): return "/\(pattern)/\(options)"
        case .int32(let value): return String(value)
        case .timestamp(let value): return "Timestamp(\(value >> 32), \(value & 0xFFFF_FFFF))"
        case .int64(let value): return String(value)
        case .decimal128(let low, let high): return Self.decimal(low: low, high: high)
        case .code(let value): return value
        case .minKey: return "MinKey"
        case .maxKey: return "MaxKey"
        }
    }

    private static func wrapped(_ open: String, _ items: [String], _ close: String, _ indent: Int?) -> String {
        if items.isEmpty { return open + close }
        guard let indent else { return open + items.joined(separator: ", ") + close }
        let inner = String(repeating: "  ", count: indent + 1)
        return "\(open)\n\(inner)\(items.joined(separator: ",\n" + inner))\n"
            + String(repeating: "  ", count: indent) + close
    }

    private static func quoted(_ value: String) -> String {
        var result = "\""
        for character in value.unicodeScalars {
            switch character {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if character.value < 32 {
                    result += String(format: "\\u%04x", character.value)
                } else {
                    result.unicodeScalars.append(character)
                }
            }
        }
        return result + "\""
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static func iso(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
            .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// IEEE 754 decimal128 with a binary coefficient, the form BSON uses.
    static func decimal(low: UInt64, high: UInt64) -> String {
        let sign = high >> 63 == 1 ? "-" : ""
        let top = (high >> 58) & 0x1F
        if top == 0x1F { return "NaN" }
        if top == 0x1E { return sign + "Infinity" }
        // The other layout only holds coefficients too large to be valid, which read as zero.
        let isLarge = (high >> 61) & 0x3 == 0x3
        let exponent = Int((high >> (isLarge ? 47 : 49)) & 0x3FFF) - 6176
        let digits = isLarge ? "0" : String(UInt128(high & 0x1_FFFF_FFFF_FFFF) << 64 | UInt128(low))
        let scientific = exponent + digits.count - 1
        if exponent > 0 || scientific < -6 {
            let fraction = digits.dropFirst()
            return sign + digits.prefix(1) + (fraction.isEmpty ? "" : "." + fraction)
                + "E" + (scientific >= 0 ? "+" : "") + String(scientific)
        }
        if exponent == 0 { return sign + digits }
        let padded = String(repeating: "0", count: max(0, 1 - exponent - digits.count)) + digits
        return sign + padded.dropLast(-exponent) + "." + padded.suffix(-exponent)
    }
}
