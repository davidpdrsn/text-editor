@testable import EditorCore
import Foundation
import Testing

private func parse(_ text: String) throws -> MarkdownSyntax {
    try #require(MarkdownParser(grammars: testGrammars)).parse(text as NSString)
}

/// The text left visible with the cursor at `cursor`, with `•` for bullets,
/// `☐`/`☑` for checkboxes, `¦` for table separators and `—` for rules.
private func rendered(_ text: String, cursor: Int) throws -> String {
    let string = text as NSString
    let concealments = try parse(text).concealments(revealing: NSRange(location: cursor, length: 0), in: string)
    var out = ""
    var index = 0
    while index < string.length {
        if let c = concealments.first(where: { NSLocationInRange(index, $0.range) }) {
            switch c.kind {
            case .hide: break
            case .bullet: out += "•"
            case .checkbox(let checked): out += checked ? "☑" : "☐"
            case .tableSeparator: out += "¦"
            case .rule: out += "—"
            }
            index = NSMaxRange(c.range)
        } else {
            out += string.substring(with: NSRange(location: index, length: 1))
            index += 1
        }
    }
    return out
}

@Test func hidesInlineSyntaxOutsideTheCursorLine() throws {
    let text = "Some **bold**, *it*, `code` and [a link](http://x.y).\nsecond line"
    #expect(try rendered(text, cursor: 60) == "Some bold, it, code and a link.\nsecond line")
    #expect(try rendered(text, cursor: 0) == text)
}

@Test func hidesHeadingMarkers() throws {
    let text = "# Title\n\n## Sub *x*\nbody"
    #expect(try rendered(text, cursor: 22) == "Title\n\nSub x\nbody")
    #expect(try rendered(text, cursor: 2) == "# Title\n\nSub x\nbody")
}

@Test func headingStyles() throws {
    let syntax = try parse("# One\n### Three\n")
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 0, length: 6), style: .heading(level: 1))))
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 6, length: 10), style: .heading(level: 3))))
}

@Test func setextHeadings() throws {
    let syntax = try parse("One\n===\nTwo\n--\n")
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 0, length: 4), style: .heading(level: 1))))
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 8, length: 4), style: .heading(level: 2))))
    #expect(try rendered("One\n===\nTwo\n--\n", cursor: 0) == "One\nTwo\n")
}

/// A lone dash under a paragraph is where a list starts, not an underline.
@Test func loneDashIsNotAnUnderline() throws {
    for text in ["Some text:\n-", "Some text:\n- ", "Some text:\n-\n"] {
        let syntax = try parse(text)
        #expect(!syntax.styles.contains { if case .heading = $0.style { true } else { false } })
        #expect(try rendered(text, cursor: 0) == text)
    }
}

@Test func listsAndTasks() throws {
    let text = "- item\n- [ ] todo\n- [x] done\n1. one\n\nend"
    #expect(try rendered(text, cursor: 40) == "• item\n☐ todo\n☑ done\n1. one\n\nend")
    let syntax = try parse(text)
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 24, length: 4), style: .done)))
}

@Test func quotes() throws {
    let text = "> quote\n> more\n\nend"
    #expect(try rendered(text, cursor: 17) == "quote\nmore\n\nend")
    #expect(try rendered(text, cursor: 2) == "> quote\nmore\n\nend")
}

@Test func fencedCodeHidesFencesForTheWholeBlock() throws {
    let text = "```swift\nlet x = 1\n```\nend"
    #expect(try rendered(text, cursor: 24) == "let x = 1\nend")
    // The cursor anywhere in the block reveals both fences.
    #expect(try rendered(text, cursor: 10) == text)
}

@Test func fenceAtEndOfFileWithoutNewline() throws {
    let text = "a\n\n```\ncode\n```"
    #expect(try rendered(text, cursor: 0) == "a\n\ncode\n")
}

@Test func highlightsCode() throws {
    let text = "```swift\nlet x = \"s\" // c\n```\n"
    let tokens = try parse(text).styles.compactMap { styled -> (String, TokenKind)? in
        guard case .token(let kind) = styled.style else { return nil }
        return ((text as NSString).substring(with: styled.range), kind)
    }
    #expect(tokens.contains { $0 == ("let", .keyword) })
    #expect(tokens.contains { $0 == ("s", .string) })
    #expect(tokens.contains { $0 == ("// c", .comment) })
}

@Test func tables() throws {
    let text = "| a | bb |\n|---|:-:|\n| 1 | 2 |\n\nend"
    #expect(try rendered(text, cursor: 32) == "¦a¦bb¦\n¦1¦2¦\n\nend")
    #expect(try rendered(text, cursor: 0) == text)
    let syntax = try parse(text)
    #expect(syntax.tables.count == 1)
    #expect(syntax.tables[0].rows.count == 2)
    #expect(syntax.tables[0].alignments == [.leading, .center])
    #expect((text as NSString).substring(with: syntax.tables[0].rows[0][1]) == "bb")
}

@Test func rulesAndImages() throws {
    let text = "a\n\n---\n\n![alt](pic.png)\n"
    #expect(try rendered(text, cursor: 0) == "a\n\n—\n\n\n")
    let syntax = try parse(text)
    #expect(syntax.blocks.contains(Block(range: NSRange(location: 8, length: 15), kind: .image(source: "pic.png"))))
}

@Test func bareURLsAreLinks() throws {
    let syntax = try parse("see https://example.com/a.")
    #expect(syntax.styles.contains(Styled(range: NSRange(location: 4, length: 21), style: .link(destination: "https://example.com/a"))))
}
