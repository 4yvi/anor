import Foundation

/// What a console line means, and whether it may run without writes.
public enum RedisCommands {
    /// Splits a line the way `redis-cli` does: spaces separate, quotes group, `"\n"` escapes.
    public static func arguments(of line: String) throws -> [String] {
        var arguments: [String] = []
        var current: String?
        var quote: Character?
        var isEscaped = false
        for character in line {
            if isEscaped {
                let plain: Character = switch character {
                case "n": "\n"
                case "t": "\t"
                case "r": "\r"
                default: character
                }
                current?.append(plain)
                isEscaped = false
            } else if let open = quote {
                if character == "\\" && open == "\"" {
                    isEscaped = true
                } else if character == open {
                    quote = nil
                } else {
                    current?.append(character)
                }
            } else if character == "\"" || character == "'" {
                quote = character
                current = current ?? ""
            } else if character.isWhitespace {
                if let word = current { arguments.append(word) }
                current = nil
            } else {
                current = (current ?? "") + String(character)
            }
        }
        if quote != nil { throw DatabaseError(message: "A quote is not closed: \(line)") }
        if let word = current { arguments.append(word) }
        return arguments
    }

    /// Commands that only read. Anything not listed counts as a write.
    private static let reading: Set<String> = [
        "bitcount", "bitpos", "dbsize", "dump", "echo", "exists", "expiretime", "geodist", "geohash", "geopos",
        "geosearch", "get", "getbit", "getrange", "hexists", "hget", "hgetall", "hkeys", "hlen", "hmget",
        "hrandfield", "hscan", "hstrlen", "hvals", "info", "keys", "lastsave", "lindex", "llen", "lpos", "lrange",
        "mget", "pexpiretime", "pfcount", "ping", "pttl", "randomkey", "role", "scan", "scard", "sdiff", "sinter",
        "sintercard", "sismember", "smembers", "smismember", "sort_ro", "srandmember", "sscan", "strlen", "substr",
        "sunion", "time", "ttl", "type", "xinfo", "xlen", "xpending", "xrange", "xrevrange", "zcard", "zcount",
        "zdiff", "zinter", "zintercard", "zlexcount", "zmscore", "zrandmember", "zrange", "zrangebylex",
        "zrangebyscore", "zrank", "zrevrange", "zrevrangebylex", "zrevrangebyscore", "zrevrank", "zscan", "zscore",
        "zunion"
    ]

    private static let readingSubcommands: [String: Set<String>] = [
        "acl": ["whoami", "cat"], "client": ["getname", "id", "info", "list"], "cluster": ["info", "nodes", "slots"],
        "command": ["count", "info", "docs", "list"], "config": ["get"], "latency": ["latest", "history"],
        "memory": ["usage", "stats", "doctor"], "object": ["encoding", "freq", "idletime", "refcount"],
        "pubsub": ["channels", "numsub", "numpat"], "slowlog": ["get", "len"]
    ]

    /// These leave the request and reply rhythm, or change what the whole connection looks at.
    private static let refused: Set<String> = [
        "auth", "hello", "monitor", "psubscribe", "reset", "select", "ssubscribe", "subscribe", "sync", "psync"
    ]

    /// `nil` when the command may run, otherwise why not.
    public static func obstacle(to arguments: [String], writable: Bool) -> String? {
        guard let name = arguments.first?.lowercased() else { return nil }
        if refused.contains(name) {
            return name == "select" ? "Choose the database number in the connection settings instead of SELECT."
                : "\(name.uppercased()) is not supported in this console."
        }
        if writable || reading.contains(name) { return nil }
        if let allowed = readingSubcommands[name], arguments.count > 1, allowed.contains(arguments[1].lowercased()) {
            return nil
        }
        return "\(name.uppercased()) may change data. Turn writes on to run it."
    }
}
