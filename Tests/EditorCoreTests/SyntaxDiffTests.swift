@testable import EditorCore
import Foundation
import Testing

/// Replaces `range` of `text` with `replacement` and returns the text the
/// changed range covers, with `[` and `]` around it.
private func changed(_ text: String, replacing range: NSRange, with replacement: String) throws -> String {
    let parser = try #require(MarkdownParser(grammars: testGrammars))
    let before = parser.parse(text as NSString)
    let after = NSMutableString(string: text)
    after.replaceCharacters(in: range, with: replacement)
    let length = (replacement as NSString).length
    let edit = Edit(range: NSRange(location: range.location, length: length), delta: length - range.length)
    let changed = parser.parse(after).changedRange(from: before, by: edit)
    after.insert("]", at: NSMaxRange(changed))
    after.insert("[", at: changed.location)
    return after as String
}

private func insert(_ string: String, after marker: String, in text: String) throws -> String {
    let at = NSMaxRange((text as NSString).range(of: marker))
    return try changed(text, replacing: NSRange(location: at, length: 0), with: string)
}

private let document = """
    # Title

    Some **bold** text.

    ```swift
    let x = 1
    ```

    Last line.
    """

@Test func typingInAParagraphChangesOnlyItsLine() throws {
    #expect(try insert("e", after: "Som", in: document) == """
        # Title

        [Somee **bold** text.
        ]
        ```swift
        let x = 1
        ```

        Last line.
        """)
}

@Test func editsBeforeSyntaxOnlyMoveIt() throws {
    #expect(try insert("Long ", after: "# ", in: document).hasPrefix("[# Long Title\n]\nSome"))
}

@Test func typingInCodeChangesTheWholeCodeBlock() throws {
    #expect(try insert("0", after: "= 1", in: document).contains("\n[```swift\nlet x = 10\n```\n]\n"))
}

@Test func openingAnUnclosedFenceChangesEverythingAfterIt() throws {
    let result = try insert("~~~\n", after: "# Title\n\n", in: document)
    #expect(result.hasPrefix("# Title\n\n[~~~\nSome"))
    #expect(result.hasSuffix("Last line.]"))
}

@Test func deletingSyntaxChangesWhatItStyled() throws {
    let bold = (document as NSString).range(of: "**bold**")
    let result = try changed(document, replacing: NSRange(location: bold.location, length: 2), with: "")
    #expect(result.contains("[Some bold** text.\n]"))
}

@Test func editsMergeIntoOne() {
    // "hello world": insert "big " at 6, then delete "hel" at 0.
    let first = Edit(range: NSRange(location: 6, length: 4), delta: 4)
    let second = Edit(range: NSRange(location: 0, length: 0), delta: -3)
    let merged = first.then(second)
    #expect(merged.range == NSRange(location: 0, length: 7))
    #expect(merged.delta == 1)
    // Text after both edits moves by their total.
    #expect(merged.shifted(NSRange(location: 8, length: 3)) == NSRange(location: 9, length: 3))
}
