import Foundation

/// The text of a Neovim buffer as one string: its lines joined by newlines,
/// plus a newline at the end when the file ended with one. Neovim's lines
/// don't say whether the file ended with a newline, so the text keeps that
/// as it was loaded, the way vim's 'eol' option does.
public struct BufferText {
    public var finalNewline: Bool

    public init(finalNewline: Bool) {
        self.finalNewline = finalNewline
    }

    /// The lines of `text` for `nvim_buf_set_lines`, and the `BufferText`
    /// that joins them back into exactly `text`.
    public static func split(_ text: String) -> (lines: [String], buffer: BufferText) {
        var lines = text.components(separatedBy: "\n")
        let finalNewline = text.hasSuffix("\n")
        if finalNewline {
            lines.removeLast()
        }
        return (lines, BufferText(finalNewline: finalNewline))
    }

    /// The replacement in `text` that applies Neovim's
    /// `nvim_buf_lines_event`: lines `first..<last` became `lines`, and a
    /// `last` of -1 means the end of the buffer.
    public func edit(replacingLines first: Int, _ last: Int, with lines: [String], in text: NSString, index: LineIndex)
        -> (range: NSRange, replacement: String)
    {
        let count = index.lineCount
        let last = last < 0 ? count : min(last, count)
        let first = min(first, last)
        let contentEnd = index.contentEnd
        if last < count {
            let range = NSRange(location: index.start(of: first), length: index.start(of: last) - index.start(of: first))
            return (range, lines.map { $0 + "\n" }.joined())
        }
        if first < count {
            if !lines.isEmpty {
                let start = index.start(of: first)
                return (NSRange(location: start, length: contentEnd - start), lines.joined(separator: "\n"))
            }
            // Deleting the last lines also deletes the newline before them.
            let start = first == 0 ? 0 : index.start(of: first) - 1
            return (NSRange(location: start, length: contentEnd - start), "")
        }
        guard !lines.isEmpty else { return (NSRange(location: contentEnd, length: 0), "") }
        return (NSRange(location: contentEnd, length: 0), "\n" + lines.joined(separator: "\n"))
    }
}

/// Where each line of a buffer's text starts, for converting between
/// Neovim's positions, a line and a UTF-8 byte column from 0, and offsets
/// into the text in UTF-16 code units.
public struct LineIndex {
    private let starts: [Int]
    /// The end of the last line, before the final newline if there is one.
    public let contentEnd: Int
    private let text: NSString

    public init(_ text: NSString, buffer: BufferText) {
        self.text = text
        contentEnd = max(text.length - (buffer.finalNewline && text.length > 0 ? 1 : 0), 0)
        var starts = [0]
        let length = contentEnd
        var characters = [unichar](repeating: 0, count: length)
        text.getCharacters(&characters, range: NSRange(location: 0, length: length))
        for (i, c) in characters.enumerated() where c == 0x0A {
            starts.append(i + 1)
        }
        self.starts = starts
    }

    public var lineCount: Int { starts.count }

    public func start(of line: Int) -> Int {
        starts[min(max(line, 0), starts.count - 1)]
    }

    /// The line's text range, without its newline.
    public func range(of line: Int) -> NSRange {
        let line = min(max(line, 0), starts.count - 1)
        let end = line + 1 < starts.count ? starts[line + 1] - 1 : contentEnd
        return NSRange(location: starts[line], length: end - starts[line])
    }

    public func line(containing offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The offset of a byte column on a line. Columns past the end of the
    /// line give its end, and a column inside a character gives its start.
    public func offset(line: Int, byteColumn: Int) -> Int {
        let range = range(of: line)
        var bytes = 0
        var offset = 0
        let content = text.substring(with: range)
        for scalar in content.unicodeScalars {
            let size = UTF8.width(scalar)
            if bytes + size > byteColumn { break }
            bytes += size
            offset += UTF16.width(scalar)
        }
        return range.location + offset
    }

    /// Neovim's line and byte column for an offset.
    public func position(of offset: Int) -> (line: Int, byteColumn: Int) {
        let offset = min(max(offset, 0), text.length)
        let line = line(containing: offset)
        let range = range(of: line)
        let prefix = text.substring(with: NSRange(location: range.location, length: min(offset, NSMaxRange(range)) - range.location))
        return (line, prefix.utf8.count)
    }

    /// The column of an offset on its line, counted in characters as the
    /// user sees them. Visual block mode lines its columns up by these.
    public func characterColumn(of offset: Int) -> Int {
        let range = range(of: line(containing: offset))
        let end = min(max(offset, range.location), NSMaxRange(range))
        return text.substring(with: NSRange(location: range.location, length: end - range.location)).count
    }

    /// The offset of a character column on a line, clamped to the line.
    public func offset(line: Int, characterColumn: Int) -> Int {
        let range = range(of: line)
        let content = text.substring(with: range)
        let index = content.index(content.startIndex, offsetBy: max(characterColumn, 0), limitedBy: content.endIndex)
            ?? content.endIndex
        return range.location + content[..<index].utf16.count
    }
}
