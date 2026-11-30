import Foundation

/// Read-only helpers for moving around text, in `NSString` (UTF-16) offsets.
/// Moves by one character step over whole composed character sequences, so an
/// emoji is one character.
struct TextBuffer {
    let string: NSString

    var length: Int { string.length }

    func unit(_ index: Int) -> unichar {
        string.character(at: index)
    }

    func isNewline(_ index: Int) -> Bool {
        index < length && (unit(index) == 0x0A || unit(index) == 0x0D)
    }

    func isBlank(_ index: Int) -> Bool {
        index < length && (unit(index) == 0x20 || unit(index) == 0x09)
    }

    func substring(_ range: NSRange) -> String {
        string.substring(with: range)
    }

    // MARK: Characters

    func nextCharStart(_ index: Int) -> Int {
        guard index < length else { return length }
        return NSMaxRange(string.rangeOfComposedCharacterSequence(at: index))
    }

    func previousCharStart(_ index: Int) -> Int {
        guard index > 0 else { return 0 }
        return string.rangeOfComposedCharacterSequence(at: index - 1).location
    }

    func charRange(at index: Int) -> NSRange {
        guard index < length else { return NSRange(location: length, length: 0) }
        return string.rangeOfComposedCharacterSequence(at: index)
    }

    enum CharClass: Equatable {
        case blank, newline, word, punctuation
    }

    func charClass(_ index: Int, big: Bool = false) -> CharClass {
        let c = unit(index)
        if c == 0x0A || c == 0x0D { return .newline }
        if c == 0x20 || c == 0x09 { return .blank }
        if big { return .word }
        if c == 0x5F || UTF16.isLeadSurrogate(c) || UTF16.isTrailSurrogate(c) { return .word }
        if let scalar = Unicode.Scalar(c), CharacterSet.alphanumerics.contains(scalar) { return .word }
        return .punctuation
    }

    // MARK: Lines

    func lineRange(at index: Int) -> NSRange {
        string.lineRange(for: NSRange(location: min(index, length), length: 0))
    }

    func lineStart(at index: Int) -> Int {
        lineRange(at: index).location
    }

    /// The offset of the line's newline, or the end of the text.
    func lineContentEnd(at index: Int) -> Int {
        var end = NSMaxRange(lineRange(at: index))
        while end > lineStart(at: index), isNewline(end - 1) {
            end -= 1
        }
        return end
    }

    func lineContentRange(at index: Int) -> NSRange {
        let start = lineStart(at: index)
        return NSRange(location: start, length: lineContentEnd(at: index) - start)
    }

    func isEmptyLine(at index: Int) -> Bool {
        lineContentRange(at: index).length == 0
    }

    func isBlankLine(at index: Int) -> Bool {
        let range = lineContentRange(at: index)
        return (range.location..<NSMaxRange(range)).allSatisfy(isBlank)
    }

    /// The last place the cursor can rest on the line in normal mode.
    func lastCharStart(at index: Int) -> Int {
        let start = lineStart(at: index)
        let end = lineContentEnd(at: index)
        return end > start ? previousCharStart(end) : start
    }

    func firstNonBlank(at index: Int) -> Int {
        var i = lineStart(at: index)
        let end = lineContentEnd(at: index)
        while i < end, isBlank(i) {
            i += 1
        }
        return i
    }

    func column(of index: Int) -> Int {
        index - lineStart(at: index)
    }

    /// Whether the text ends without a final newline, which leaves an empty
    /// last line in the count otherwise.
    private var hasTrailingNewline: Bool {
        length > 0 && isNewline(length - 1)
    }

    var lineCount: Int {
        var count = 1
        for i in 0..<length where unit(i) == 0x0A {
            count += 1
        }
        if hasTrailingNewline { count -= 1 }
        return max(count, 1)
    }

    /// The zero-based line number of `index`.
    func lineNumber(of index: Int) -> Int {
        var count = 0
        for i in 0..<min(index, length) where unit(i) == 0x0A {
            count += 1
        }
        return count
    }

    /// The start of zero-based line `number`, clamped to the last line.
    func lineStart(number: Int) -> Int {
        var remaining = min(max(number, 0), lineCount - 1)
        var i = 0
        while remaining > 0, i < length {
            if unit(i) == 0x0A { remaining -= 1 }
            i += 1
        }
        return i
    }

    /// The line `count` lines below (or above, when negative) the line of `index`.
    func lineStart(at index: Int, offset count: Int) -> Int {
        var start = lineStart(at: index)
        if count > 0 {
            for _ in 0..<count {
                // A final newline ends the last line rather than starting another.
                let next = NSMaxRange(lineRange(at: start))
                guard next < length else { break }
                start = next
            }
        } else {
            for _ in 0..<(-count) where start > 0 {
                start = lineStart(at: start - 1)
            }
        }
        return start
    }

    /// The range of whole lines from the line of `a` through the line of `b`.
    func linesRange(_ a: Int, _ b: Int) -> NSRange {
        let start = lineStart(at: min(a, b))
        let end = NSMaxRange(lineRange(at: max(a, b)))
        return NSRange(location: start, length: end - start)
    }

    // MARK: Words

    /// An empty line counts as a word for `w` and `b`.
    private func isEmptyLineStart(_ index: Int) -> Bool {
        isNewline(index) && (index == 0 || unit(index - 1) == 0x0A)
    }

    func wordForward(from index: Int, big: Bool) -> Int {
        guard index < length else { return length }
        var i = index
        let start = charClass(i, big: big)
        if start == .word || start == .punctuation {
            while i < length, charClass(i, big: big) == start {
                i += 1
            }
        }
        while i < length {
            let c = charClass(i, big: big)
            if c == .blank || (c == .newline && !(isEmptyLineStart(i) && i != index)) {
                i += 1
            } else {
                break
            }
        }
        return i
    }

    func wordEnd(from index: Int, big: Bool) -> Int {
        var i = index + 1
        while i < length, charClass(i, big: big) == .blank || charClass(i, big: big) == .newline {
            i += 1
        }
        guard i < length else { return max(length - 1, 0) }
        let c = charClass(i, big: big)
        while i + 1 < length, charClass(i + 1, big: big) == c {
            i += 1
        }
        return i
    }

    func wordBackward(from index: Int, big: Bool) -> Int {
        var i = index - 1
        while i > 0 {
            let c = charClass(i, big: big)
            if c == .blank || (c == .newline && !isEmptyLineStart(i)) {
                i -= 1
            } else {
                break
            }
        }
        guard i > 0 else { return 0 }
        if isEmptyLineStart(i) { return i }
        let c = charClass(i, big: big)
        while i > 0, charClass(i - 1, big: big) == c {
            i -= 1
        }
        return i
    }

    func wordEndBackward(from index: Int, big: Bool) -> Int {
        guard index > 0 else { return 0 }
        var i = index
        let c = charClass(i, big: big)
        if c == .word || c == .punctuation {
            while i > 0, charClass(i - 1, big: big) == c {
                i -= 1
            }
        }
        i -= 1
        while i > 0 {
            let c = charClass(i, big: big)
            if c == .blank || (c == .newline && !isEmptyLineStart(i)) {
                i -= 1
            } else {
                break
            }
        }
        return max(i, 0)
    }

    // MARK: Finding

    /// The next (or previous) `char` on the line of `index`, not counting `index`.
    func find(_ char: Character, from index: Int, forward: Bool) -> Int? {
        let line = lineContentRange(at: index)
        let target = String(char) as NSString
        if forward {
            let start = index + 1
            guard start < NSMaxRange(line) else { return nil }
            let found = string.range(of: target as String, range: NSRange(location: start, length: NSMaxRange(line) - start))
            return found.location == NSNotFound ? nil : found.location
        } else {
            guard index > line.location else { return nil }
            let found = string.range(
                of: target as String, options: .backwards,
                range: NSRange(location: line.location, length: index - line.location))
            return found.location == NSNotFound ? nil : found.location
        }
    }

    private static let pairs: [unichar: (unichar, Bool)] = [
        0x28: (0x29, true), 0x29: (0x28, false),  // ( )
        0x5B: (0x5D, true), 0x5D: (0x5B, false),  // [ ]
        0x7B: (0x7D, true), 0x7D: (0x7B, false),  // { }
    ]

    /// `%`: the bracket matching the first bracket at or after `index` on its line.
    func matchingBracket(from index: Int) -> Int? {
        var i = index
        let end = lineContentEnd(at: index)
        while i < end, Self.pairs[unit(i)] == nil {
            i += 1
        }
        guard i < end, let (match, forward) = Self.pairs[unit(i)] else { return nil }
        let open = unit(i)
        var depth = 0
        var j = i
        while j >= 0, j < length {
            if unit(j) == open { depth += 1 }
            if unit(j) == match { depth -= 1 }
            if depth == 0 { return j }
            j += forward ? 1 : -1
        }
        return nil
    }

    /// `}`: the next empty line after the paragraph at `index`, or the end.
    func paragraphForward(from index: Int) -> Int {
        var start = lineStart(at: index)
        while isEmptyLine(at: start), NSMaxRange(lineRange(at: start)) < length {
            start = NSMaxRange(lineRange(at: start))
        }
        while NSMaxRange(lineRange(at: start)) < length {
            start = NSMaxRange(lineRange(at: start))
            if isEmptyLine(at: start) { return start }
        }
        return length
    }

    /// `{`: the previous empty line before the paragraph at `index`, or the start.
    func paragraphBackward(from index: Int) -> Int {
        var start = lineStart(at: index)
        while start > 0, isEmptyLine(at: start) {
            start = lineStart(at: start - 1)
        }
        while start > 0 {
            start = lineStart(at: start - 1)
            if isEmptyLine(at: start) { return start }
        }
        return 0
    }

    // MARK: Text objects

    /// `iw`/`aw`: the run of same-class characters at `index`, and for `aw`
    /// the blanks after it, or before it when there are none after.
    func wordObject(at index: Int, around: Bool, big: Bool) -> NSRange? {
        guard index < length, !isNewline(index) else { return nil }
        let c = charClass(index, big: big)
        var start = index
        var end = index + 1
        let lineStart = lineStart(at: index)
        let lineEnd = lineContentEnd(at: index)
        while start > lineStart, charClass(start - 1, big: big) == c {
            start -= 1
        }
        while end < lineEnd, charClass(end, big: big) == c {
            end += 1
        }
        if around {
            if c == .blank {
                // On blanks, `aw` takes the blanks and the word after them.
                if end < lineEnd {
                    let next = charClass(end, big: big)
                    while end < lineEnd, charClass(end, big: big) == next {
                        end += 1
                    }
                }
            } else if end < lineEnd, isBlank(end) {
                while end < lineEnd, isBlank(end) {
                    end += 1
                }
            } else {
                while start > lineStart, isBlank(start - 1) {
                    start -= 1
                }
            }
        }
        return NSRange(location: start, length: end - start)
    }

    /// `i"`/`a"`: the quoted string on the line around or after `index`.
    func quoteObject(_ quote: unichar, at index: Int, around: Bool) -> NSRange? {
        let line = lineContentRange(at: index)
        var quotes: [Int] = []
        var i = line.location
        while i < NSMaxRange(line) {
            if unit(i) == 0x5C {
                i += 2
                continue
            }
            if unit(i) == quote { quotes.append(i) }
            i += 1
        }
        var pair: (Int, Int)?
        var k = 0
        while k + 1 < quotes.count {
            let (open, close) = (quotes[k], quotes[k + 1])
            if index >= open && index <= close {
                pair = (open, close)
                break
            }
            if open > index, pair == nil {
                pair = (open, close)
                break
            }
            k += 2
        }
        guard let (open, close) = pair else { return nil }
        if !around {
            return NSRange(location: open + 1, length: close - open - 1)
        }
        var end = close + 1
        var start = open
        if end < NSMaxRange(line), isBlank(end) {
            while end < NSMaxRange(line), isBlank(end) {
                end += 1
            }
        } else {
            while start > line.location, isBlank(start - 1) {
                start -= 1
            }
        }
        return NSRange(location: start, length: end - start)
    }

    /// `i(`/`a(` and friends: the innermost pair of brackets around `index`.
    /// For a block whose brackets sit on their own lines, `i{` takes the
    /// lines between them.
    func bracketObject(open: unichar, close: unichar, at index: Int, around: Bool) -> NSRange? {
        guard index < length else { return nil }
        var start = index
        var depth = 0
        if unit(index) != open {
            if unit(index) == close {
                depth = 1
                start = index - 1
            } else {
                start = index - 1
            }
            while start >= 0 {
                let c = unit(start)
                if c == close { depth += 1 }
                if c == open {
                    if depth == 0 { break }
                    depth -= 1
                }
                start -= 1
            }
            guard start >= 0 else { return nil }
        }
        var end = start + 1
        depth = 0
        while end < length {
            let c = unit(end)
            if c == open { depth += 1 }
            if c == close {
                if depth == 0 { break }
                depth -= 1
            }
            end += 1
        }
        guard end < length else { return nil }
        if around {
            return NSRange(location: start, length: end - start + 1)
        }
        var innerStart = start + 1
        var innerEnd = end
        if isNewline(innerStart) {
            innerStart += 1
            // The closing bracket's indentation isn't part of the block.
            let closeLineStart = lineStart(at: end)
            if (closeLineStart..<end).allSatisfy(isBlank), closeLineStart >= innerStart {
                innerEnd = closeLineStart
            }
        }
        return NSRange(location: innerStart, length: max(innerEnd - innerStart, 0))
    }

    /// `ip`/`ap`: the lines of the paragraph (or run of blank lines) at
    /// `index`, and for `ap` the blank lines after it.
    func paragraphObject(at index: Int, around: Bool) -> NSRange {
        let blank = isBlankLine(at: index)
        var start = lineStart(at: index)
        while start > 0, isBlankLine(at: start - 1) == blank {
            start = lineStart(at: start - 1)
        }
        var end = NSMaxRange(lineRange(at: index))
        while end < length, isBlankLine(at: end) == blank {
            end = NSMaxRange(lineRange(at: end))
        }
        if around {
            while end < length, isBlankLine(at: end) != blank {
                end = NSMaxRange(lineRange(at: end))
            }
        }
        return NSRange(location: start, length: end - start)
    }
}
