import Foundation

/// Suggestions while typing SQL: keywords, tables, columns and aliases, without parsing any dialect in full.
public struct Completion: Equatable, Sendable {
    public enum Kind: Sendable { case column, alias, table, keyword }

    public struct Item: Equatable, Sendable, Identifiable {
        public var id: String { "\(kind) \(label) \(detail)" }
        public let kind: Kind
        public let label: String
        /// What goes into the text; quoted when the name needs it.
        public let insert: String
        /// The type of a column, the table behind an alias.
        public let detail: String
    }

    /// The part of the word before the cursor, to be replaced. UTF-16, ready for NSTextView.
    public let range: NSRange
    public let items: [Item]

    static let limit = 50

    /// `nil` when there is nothing to offer. `requested` means the user asked, so an empty word is enough.
    public static func suggest(in text: String, cursor: Int, tables: [TableInfo], engine: Engine,
                               requested: Bool = false) -> Completion? {
        let language = ConsoleLanguage(engine)
        let source = text as NSString
        guard language == .sql, cursor >= 0, cursor <= source.length else { return nil }
        // Nothing inside a string, a quoted name or a comment.
        let code = blank(text, language: language)
        if language.tokens(in: text).contains(where: { token in
            (token.kind == .string || token.kind == .comment)
                && cursor > token.range.location
                && (cursor < NSMaxRange(token.range) || (cursor == NSMaxRange(token.range) && isOpen(token, source)))
        }) { return nil }

        var start = cursor
        while start > 0, isWord(source.character(at: start - 1)) { start -= 1 }
        let prefix = source.substring(with: NSRange(location: start, length: cursor - start))
        if prefix.first?.isNumber == true { return nil }
        let range = NSRange(location: start, length: cursor - start)

        let statement = statement(around: cursor, in: code)
        let references = references(in: statement, tables: tables)
        let items: [Item]
        if start > 0, source.character(at: start - 1) == 46 /* . */ {
            items = members(of: name(before: start - 1, in: source), references: references, tables: tables,
                            engine: engine)
        } else {
            if prefix.isEmpty && !requested { return nil }
            let before = (code as NSString).substring(to: start)
            if expectsTable(before) {
                items = tables.map { table($0, engine: engine) }
            } else {
                var all: [Item] = []
                for reference in references {
                    all += reference.table.columns.map { column($0, engine: engine) }
                    if let alias = reference.alias {
                        all.append(Item(kind: .alias, label: alias, insert: alias, detail: reference.table.name))
                    }
                }
                all += tables.map { table($0, engine: engine) }
                // Keywords follow the case the user types in.
                let lower = !prefix.isEmpty && prefix == prefix.lowercased()
                all += language.keywords(for: engine).sorted().map {
                    let word = lower ? $0 : $0.uppercased()
                    return Item(kind: .keyword, label: word, insert: word, detail: "")
                }
                items = all
            }
        }

        let found = matching(items, prefix)
        // A word already typed in full needs no list: Return after `or` must not turn it into `orders`.
        if found.isEmpty || (!requested && found.contains { $0.label.lowercased() == prefix.lowercased() }) {
            return nil
        }
        return Completion(range: range, items: Array(found.prefix(limit)))
    }

    // MARK: Items

    private static func table(_ table: TableInfo, engine: Engine) -> Item {
        Item(kind: .table, label: table.name, insert: table.sqlName.flatMap { isPlain(table.name, engine) ? nil : $0 }
             ?? quoted(table.name, engine), detail: "")
    }

    private static func column(_ column: Column, engine: Engine) -> Item {
        Item(kind: .column, label: column.name, insert: quoted(column.name, engine), detail: column.type)
    }

    /// What may follow `qualifier.`: the columns of a table or an alias, or the tables of a schema.
    private static func members(of qualifier: String, references: [Reference], tables: [TableInfo],
                                engine: Engine) -> [Item] {
        let wanted = qualifier.lowercased()
        if wanted.isEmpty { return [] }
        let table = references.first { $0.alias?.lowercased() == wanted }?.table ?? find(wanted, in: tables)
        if let table { return table.columns.map { column($0, engine: engine) } }
        return tables.filter { $0.name.lowercased().hasPrefix(wanted + ".") }.map {
            let short = String($0.name.dropFirst(wanted.count + 1))
            return Item(kind: .table, label: short, insert: quoted(short, engine), detail: "")
        }
    }

    /// Names that start with the word come before names that only contain it; duplicates are dropped.
    private static func matching(_ items: [Item], _ prefix: String) -> [Item] {
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.label.lowercased()).inserted }
        let wanted = prefix.lowercased()
        if wanted.isEmpty { return unique }
        let starting = unique.filter { $0.label.lowercased().hasPrefix(wanted) }
        let containing = unique.filter {
            $0.kind != .keyword && !$0.label.lowercased().hasPrefix(wanted) && $0.label.lowercased().contains(wanted)
        }
        return starting + containing
    }

    // MARK: Reading the statement

    private struct Reference {
        let table: TableInfo
        let alias: String?
    }

    private static func isWord(_ character: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(character) else { return false }
        return character == 95 || CharacterSet.alphanumerics.contains(scalar)
    }

    private static func isOpen(_ token: ConsoleLanguage.Token, _ source: NSString) -> Bool {
        let text = source.substring(with: token.range)
        if token.kind == .comment { return !text.hasSuffix("*/") }
        return text.count < 2 || text.first != text.last
    }

    /// Comments and string literals replaced by spaces, so that positions stay. Quoted names are kept.
    private static func blank(_ text: String, language: ConsoleLanguage) -> String {
        let result = NSMutableString(string: text)
        for token in language.tokens(in: text) where token.kind == .comment || token.kind == .string {
            if token.kind == .string && result.substring(with: token.range).hasPrefix("\"") { continue }
            result.replaceCharacters(in: token.range, with: String(repeating: " ", count: token.range.length))
        }
        return result as String
    }

    private static func statement(around cursor: Int, in code: String) -> String {
        let source = code as NSString
        let before = source.range(of: ";", options: .backwards, range: NSRange(location: 0, length: cursor))
        let after = source.range(of: ";", range: NSRange(location: cursor, length: source.length - cursor))
        let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
        let end = after.location == NSNotFound ? source.length : after.location
        return source.substring(with: NSRange(location: start, length: end - start))
    }

    private static let identifier = #"(?:"[^"]*"|`[^`]*`|[\p{L}_][\p{L}\p{N}_]*)"#

    private static func captures(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            (0..<match.numberOfRanges).map {
                match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0))
            }
        }
    }

    /// Tables named after FROM, JOIN, UPDATE or INTO, including comma lists, with their aliases.
    private static func references(in statement: String, tables: [TableInfo]) -> [Reference] {
        let name = "\(identifier)(?:\\.\(identifier))?"
        let one = "\(name)(?:\\s+(?:as\\s+)?\(identifier))?"
        let lists = captures("\\b(?:from|join|update|into)\\s+(\(one)(?:\\s*,\\s*\(one))*)", in: statement)
        let reserved = ConsoleLanguage.sql.keywords.union(["using", "natural", "cross", "full", "returning"])
        return lists.flatMap { list in
            list[1].split(separator: ",").compactMap { part -> Reference? in
                let pieces = captures("^\\s*(\(name))(?:\\s+(?:as\\s+)?(\(identifier)))?", in: String(part))
                guard let piece = pieces.first, let table = find(unquoted(piece[1]).lowercased(), in: tables)
                else { return nil }
                let alias = unquoted(piece[2])
                return Reference(table: table,
                                 alias: alias.isEmpty || reserved.contains(alias.lowercased()) ? nil : alias)
            }
        }
    }

    private static func find(_ name: String, in tables: [TableInfo]) -> TableInfo? {
        tables.first { $0.name.lowercased() == name }
            ?? tables.first { $0.name.lowercased() == "public." + name || "public." + $0.name.lowercased() == name }
    }

    private static func unquoted(_ name: String) -> String {
        name.filter { $0 != "\"" && $0 != "`" }
    }

    /// The identifier that ends just before `dot`, quotes removed.
    private static func name(before dot: Int, in source: NSString) -> String {
        let pattern = "(\(identifier))$"
        return unquoted(captures(pattern, in: source.substring(to: dot)).first?[1] ?? "")
    }

    private static func expectsTable(_ before: String) -> Bool {
        !captures(#"\b(?:from|join|update|into|table)\s+$"#, in: before).isEmpty
    }

    // MARK: Quoting

    private static func isPlain(_ name: String, _ engine: Engine) -> Bool {
        // PostgreSQL folds unquoted names to lower case.
        name.first?.isNumber != true && !["order", "group", "user", "table", "select"].contains(name.lowercased())
            && name.allSatisfy {
                ($0.isLetter && (engine != .postgres || $0.isLowercase)) || $0.isNumber || $0 == "_"
            }
    }

    private static func quoted(_ name: String, _ engine: Engine) -> String {
        if isPlain(name, engine) { return name }
        return engine == .mysql || engine == .clickhouse
            ? "`" + name.replacingOccurrences(of: "`", with: "``") + "`" : SQLiteDriver.quote(name)
    }
}
