import Foundation
import Testing
@testable import DBCore

private func words(_ language: ConsoleLanguage, _ text: String) -> [String] {
    language.tokens(in: text).map { "\($0.kind):\((text as NSString).substring(with: $0.range))" }
}

@Test func sqlHighlighting() {
    #expect(words(.sql, "Select a1 FROM t WHERE x = 'from' AND y > 10 -- select")
        == ["keyword:Select", "keyword:FROM", "keyword:WHERE", "string:'from'", "keyword:AND", "number:10",
            "comment:-- select"])
}

@Test func redisMarksOnlyTheCommandAndKeepsKeysWhole() {
    #expect(words(.redis, "get session:1000\n  SET set 5") == ["keyword:get", "keyword:SET", "number:5"])
}

@Test func mongoOperatorsAndUnfinishedInput() {
    #expect(words(.mongo, "db.a.find({ $gt: \"x") == ["keyword:db", "keyword:find", "keyword:$gt", "string:\"x"])
    #expect(words(.sql, "/* open") == ["comment:/* open"])
}

@Test func everyLanguageHasHelpAndSample() {
    for language in [ConsoleLanguage.sql, .mongo, .redis] {
        #expect(!language.cheatSheet(for: .sqlite).isEmpty)
        #expect(!language.tokens(in: language.sample(object: "orders")).isEmpty)
    }
}
