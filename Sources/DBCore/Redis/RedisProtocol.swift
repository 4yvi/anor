import Foundation
import NIOCore

/// A reply in RESP2, the protocol every Redis and Valkey speaks without being asked.
enum RedisReply: Sendable, Equatable {
    case status(String)
    case error(String)
    case integer(Int)
    /// `nil` is the absence of a value.
    case bytes([UInt8]?)
    case array([RedisReply]?)

    /// Reads one reply; `nil` while it has not arrived in full, leaving the buffer where it was.
    static func read(_ buffer: inout ByteBuffer, depth: Int = 0) throws -> RedisReply? {
        let start = buffer.readerIndex
        func wait() -> RedisReply? {
            buffer.moveReaderIndex(to: start)
            return nil
        }
        guard depth < 32 else { throw DatabaseError(message: "The server sent a reply nested too deeply.") }
        guard let type = buffer.readInteger(as: UInt8.self), let line = line(&buffer) else { return wait() }
        let malformed = DatabaseError(message: "The server sent a malformed reply.")
        switch type {
        case UInt8(ascii: "+"): return .status(line)
        case UInt8(ascii: "-"): return .error(line)
        case UInt8(ascii: ":"):
            guard let value = Int(line) else { throw malformed }
            return .integer(value)
        case UInt8(ascii: "$"):
            // The server itself allows no value over 512 MB.
            guard let length = Int(line), length >= -1, length <= 512 << 20 else { throw malformed }
            if length < 0 { return .bytes(nil) }
            guard buffer.readableBytes >= length + 2 else { return wait() }
            let value = buffer.readBytes(length: length) ?? []
            buffer.moveReaderIndex(forwardBy: 2)
            return .bytes(value)
        case UInt8(ascii: "*"):
            guard let count = Int(line), count >= -1 else { throw malformed }
            if count < 0 { return .array(nil) }
            var items: [RedisReply] = []
            for _ in 0..<count {
                guard let item = try read(&buffer, depth: depth + 1) else { return wait() }
                items.append(item)
            }
            return .array(items)
        default:
            throw malformed
        }
    }

    private static func line(_ buffer: inout ByteBuffer) -> String? {
        let bytes = buffer.readableBytesView
        guard let end = bytes.firstIndex(of: 13), end + 1 < bytes.endIndex else { return nil }
        let value = buffer.readString(length: end - bytes.startIndex) ?? ""
        buffer.moveReaderIndex(forwardBy: 2)
        return value
    }

    /// A command as the server reads it: an array of byte strings, so nothing needs quoting.
    static func command(_ arguments: [[UInt8]]) -> [UInt8] {
        var message = Array("*\(arguments.count)\r\n".utf8)
        for argument in arguments {
            message += Array("$\(argument.count)\r\n".utf8) + argument + [13, 10]
        }
        return message
    }

    /// Text when it is readable, otherwise the size.
    static func show(_ bytes: [UInt8]) -> String {
        if let text = String(bytes: bytes, encoding: .utf8),
           !text.unicodeScalars.contains(where: { $0.value < 32 && !"\t\n\r".unicodeScalars.contains($0) }) {
            return text
        }
        return "<blob \(bytes.count) bytes>"
    }

    /// `nil` for an absent value; lists are written on one line.
    var text: String? {
        switch self {
        case .status(let value), .error(let value): value
        case .integer(let value): String(value)
        case .bytes(let value): value.map(Self.show)
        case .array(let items): items.map { "[" + $0.map { $0.text ?? "nil" }.joined(separator: ", ") + "]" }
        }
    }

    var items: [RedisReply] { if case .array(let items?) = self { items } else { [] } }
    var data: [UInt8]? { if case .bytes(let value) = self { value } else { nil } }
    var number: Int? { if case .integer(let value) = self { value } else { nil } }
}
