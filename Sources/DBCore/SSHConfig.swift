import Foundation

public enum SSHConfig {
    /// Names from `Host` lines, without patterns. Enough to offer them in a menu; `ssh` itself reads the file.
    public static func hosts(in text: String) -> [String] {
        var seen: Set<String> = []
        return text.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard words.first?.lowercased() == "host" else { return [] }
            return words.dropFirst().filter { !$0.contains(where: { "*?!#\"".contains($0) }) && seen.insert($0).inserted }
        }
    }
}
