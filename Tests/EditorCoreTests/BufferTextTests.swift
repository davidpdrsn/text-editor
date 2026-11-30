@testable import EditorCore
import Foundation
import Testing

/// Applies a lines event both to Neovim's view, an array of lines, and to the
/// joined text, and checks that they agree.
private func check(_ text: String, first: Int, last: Int, lines replacement: [String]) {
    var lines = BufferText.split(text).lines
    let buffer = BufferText.split(text).buffer
    let ns = NSMutableString(string: text)
    let edit = buffer.edit(
        replacingLines: first, last, with: replacement, in: ns, index: LineIndex(ns, buffer: buffer))
    ns.replaceCharacters(in: edit.range, with: edit.replacement)
    let end = last < 0 ? lines.count : last
    lines.replaceSubrange(first..<end, with: replacement)
    let expected = lines.joined(separator: "\n") + (buffer.finalNewline ? "\n" : "")
    #expect(ns as String == expected, "\(text.debugDescription) [\(first), \(last)) -> \(replacement)")
}

@Test func splittingAndJoiningKeepsTheText() {
    for text in ["", "\n", "a", "a\n", "a\nb", "a\nb\n", "a\n\n", "\n\n"] {
        let (lines, buffer) = BufferText.split(text)
        #expect(lines.joined(separator: "\n") + (buffer.finalNewline ? "\n" : "") == text)
        #expect(!lines.isEmpty)
    }
}

@Test func linesEventsMatchNeovimsLines() {
    let texts = ["a", "a\n", "a\nb\nc", "a\nb\nc\n", "", "\n", "x\n\ny"]
    let replacements: [[String]] = [[], [""], ["new"], ["one", "two"]]
    for text in texts {
        let count = BufferText.split(text).lines.count
        for first in 0...count {
            for last in first...count {
                for replacement in replacements {
                    // Neovim never leaves a buffer without lines.
                    if first == 0 && last == count && replacement.isEmpty { continue }
                    check(text, first: first, last: last, lines: replacement)
                }
            }
        }
        check(text, first: 0, last: -1, lines: ["whole"])
    }
}

@Test func positionsConvertBetweenBytesAndUTF16() {
    let text = "héllo 🎉 x\nb" as NSString
    let index = LineIndex(text, buffer: BufferText(finalNewline: false))
    // "h" 1 byte, "é" 2 bytes, "🎉" 4 bytes and 2 UTF-16 units.
    #expect(index.offset(line: 0, byteColumn: 0) == 0)
    #expect(index.offset(line: 0, byteColumn: 3) == 2)
    #expect(index.offset(line: 0, byteColumn: 7) == 6)
    #expect(index.offset(line: 0, byteColumn: 11) == 8)
    #expect(index.offset(line: 0, byteColumn: 12) == 9)
    #expect(index.offset(line: 0, byteColumn: 99) == 10)
    #expect(index.offset(line: 1, byteColumn: 0) == 11)
    #expect(index.position(of: 8) == (0, 11))
    #expect(index.position(of: 11) == (1, 0))
    #expect(index.position(of: 2) == (0, 3))
    #expect(index.characterColumn(of: 9) == 8)
    #expect(index.offset(line: 0, characterColumn: 8) == 9)
}

@Test func theFinalNewlineEndsTheLastLine() {
    let text = "a\nb\n" as NSString
    let index = LineIndex(text, buffer: BufferText(finalNewline: true))
    #expect(index.lineCount == 2)
    #expect(index.range(of: 1) == NSRange(location: 2, length: 1))
    #expect(index.line(containing: 4) == 1)
}
