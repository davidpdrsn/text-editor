import Foundation

public enum Mode: Equatable, Sendable {
    case normal
    case insert
    case visual(VisualKind)
}

public enum VisualKind: Equatable, Sendable {
    case character, line, block
}

public enum Key: Equatable, Sendable {
    case char(Character)
    case ctrl(Character)
    case escape, enter, backspace, tab, left, right, up, down
}

public enum ScrollPosition: Sendable {
    case center, top, bottom
}

/// What the engine reads and edits. The text view implements it, and tests
/// use a fake.
public protocol VimHost: AnyObject {
    var text: NSString { get }
    /// The primary selection.
    var selection: NSRange { get }
    /// Shows these ranges selected. A single empty range is a cursor.
    func setSelection(_ ranges: [NSRange])
    func replace(_ range: NSRange, with string: String)
    /// Makes the edits until the matching `endChange` one undo step. Calls nest.
    func beginChange()
    func endChange()
    func undoChange()
    func redoChange()
    var clipboard: String? { get set }
    /// The offset `count` display lines below (or above) `index`, nearest to `x`.
    func displayLineMove(from index: Int, by count: Int, x: Double) -> Int
    /// The horizontal position of `index` on its display line.
    func x(of index: Int) -> Double
    var visibleLineCount: Int { get }
    func scroll(lineContaining index: Int, to position: ScrollPosition)
    func showFind()
    /// The search text, shared with the find bar.
    var searchString: String? { get set }
}

/// Vim's normal, visual and insert modes over a `VimHost`. In insert mode
/// the host handles typing itself, and the engine only takes the keys it
/// returns true for.
public final class VimEngine {
    public private(set) var mode: Mode = .normal
    /// Where normal and visual mode draw the block cursor.
    public private(set) var cursor = 0
    public weak var host: VimHost?

    private var anchor = 0
    private var goal: Goal?
    private var pending = Pending()
    private var lastFind: (kind: FindKind, char: Character)?
    private var marks: [Character: Int] = [:]
    private var lastChange: Recording?
    private var recording: Recording?
    private var insertSession: InsertSession?
    private var replaying = false
    private var searchBackward = false
    /// The word `*` or `#` searched for, which `n` matches as a whole word.
    private var wholeWordSearch: String?
    /// `$` in visual block mode extends every line to its end.
    private var blockToLineEnd = false

    private static let shiftWidth = "    "

    public init() {}

    private enum Goal: Equatable {
        case x(Double)
        case lineEnd
    }

    private struct Pending {
        var count: Int?
        var op: Operator?
        var opCount: Int?
        var prefix: Prefix?
        var keys: [Key] = []

        /// The count before and after the operator, multiplied, if either was given.
        var total: Int? {
            count == nil && opCount == nil ? nil : (count ?? 1) * (opCount ?? 1)
        }
    }

    private enum Operator: Equatable {
        case delete, change, yank, indent, outdent, toggleCase, lowercase, uppercase

        /// `dd`, `cc`, `yy`, `>>`, `g~~`, `guu` and `gUU` act on whole lines.
        var doubledKey: Character {
            switch self {
            case .delete: "d"
            case .change: "c"
            case .yank: "y"
            case .indent: ">"
            case .outdent: "<"
            case .toggleCase: "~"
            case .lowercase: "u"
            case .uppercase: "U"
            }
        }
    }

    private enum Prefix: Equatable {
        case g, z, find(FindKind), replace, setMark, mark(exact: Bool), textObject(around: Bool)
    }

    private enum FindKind: Equatable {
        case f, t, F, T

        var forward: Bool { self == .f || self == .t }

        var reversed: FindKind {
            switch self {
            case .f: .F
            case .F: .f
            case .t: .T
            case .T: .t
            }
        }
    }

    private enum Motion: Equatable {
        case left, right, up, down
        case wordForward(big: Bool), wordEnd(big: Bool), wordBackward(big: Bool), wordEndBackward(big: Bool)
        case lineStart, firstNonBlank, lineEnd
        case firstLine, lastLine
        case find(FindKind, Character), repeatFind(reversed: Bool)
        case matchBracket
        case paragraphForward, paragraphBackward
        case searchNext(reversed: Bool), searchWord(backward: Bool)
        case mark(Character, exact: Bool)
        case nextLine, previousLine
        case halfPageDown, halfPageUp, pageDown, pageUp

        var isVertical: Bool {
            switch self {
            case .up, .down, .halfPageDown, .halfPageUp, .pageDown, .pageUp: true
            default: false
            }
        }
    }

    private enum MotionKind {
        case exclusive, inclusive, linewise
    }

    private struct Target {
        var position: Int
        var kind: MotionKind
    }

    /// A change that `.` repeats: its keys, and the text it inserted.
    private struct Recording {
        var keys: [Key]
        var inserted: String?
    }

    private struct InsertSession {
        var start: Int
        var count: Int
        var block: BlockInsert?
    }

    /// Visual block `I`, `A` and `c` repeat the inserted text on the block's
    /// other lines when insert mode ends.
    private struct BlockInsert {
        /// Line numbers, below the line typed on.
        var lines: [Int]
        var column: Column

        enum Column {
            /// At a column, padding shorter lines with spaces if `pad`.
            case at(Int, pad: Bool)
            /// At the end of each line, for `$A`.
            case lineEnd
        }
    }

    private var buffer: TextBuffer {
        TextBuffer(string: host?.text ?? "")
    }

    // MARK: Input

    /// Handles `key`. Returns false for a key insert mode leaves to the host.
    @discardableResult
    public func handle(_ key: Key) -> Bool {
        guard host != nil else { return false }
        switch mode {
        case .insert:
            return insertKey(key)
        case .normal:
            normalKey(key)
        case .visual(let kind):
            visualKey(key, kind: kind)
        }
        return true
    }

    /// Call when the selection changed outside the engine, such as by a click.
    public func selectionDidChange() {
        guard let host else { return }
        let selection = host.selection
        switch mode {
        case .insert:
            return
        case .normal, .visual:
            if selection.length > 0 {
                if case .visual = mode {} else { mode = .visual(.character) }
                anchor = selection.location
                cursor = buffer.previousCharStart(NSMaxRange(selection))
            } else {
                mode = .normal
                cursor = clampedToLine(selection.location)
            }
        }
        pending = Pending()
        showSelection()
    }

    /// Call after every edit, from the engine or not, so marks keep their place.
    public func textDidChange(in range: NSRange, changeInLength delta: Int) {
        let oldEnd = NSMaxRange(range) - delta
        for (name, position) in marks where position >= range.location {
            marks[name] = position >= oldEnd ? position + delta : range.location
        }
    }

    /// Normal mode at the host's cursor, as after opening a file.
    public func reset() {
        mode = .normal
        pending = Pending()
        insertSession = nil
        cursor = clampedToLine(host?.selection.location ?? 0)
        showSelection()
    }

    // MARK: Insert mode

    private func insertKey(_ key: Key) -> Bool {
        guard let host else { return false }
        switch key {
        case .escape, .ctrl("["), .ctrl("c"):
            leaveInsert()
            return true
        case .enter:
            insertNewline()
            return true
        case .ctrl("w"):
            let position = host.selection.location
            let start = buffer.wordBackward(from: position, big: false)
            let lineStart = buffer.lineStart(at: position)
            let from = position > lineStart ? max(start, lineStart) : start
            host.replace(NSRange(location: from, length: position - from), with: "")
            host.setSelection([NSRange(location: from, length: 0)])
            return true
        case .ctrl("u"):
            let position = host.selection.location
            let indentEnd = buffer.firstNonBlank(at: position)
            let from = position > indentEnd ? indentEnd : buffer.lineStart(at: position)
            host.replace(NSRange(location: from, length: position - from), with: "")
            host.setSelection([NSRange(location: from, length: 0)])
            return true
        default:
            return false
        }
    }

    /// Enter continues a list or quote, ends a list on an empty item, and
    /// keeps the line's indentation otherwise.
    private func insertNewline() {
        guard let host else { return }
        let selection = host.selection
        let b = buffer
        let lineStart = b.lineStart(at: selection.location)
        let line = b.substring(NSRange(location: lineStart, length: b.lineContentEnd(at: selection.location) - lineStart))
        if let list = ListContinuation(line: line), selection.location >= lineStart + list.prefixLength {
            if list.isEmpty {
                host.replace(NSRange(location: lineStart, length: list.prefixLength), with: "")
                host.setSelection([NSRange(location: lineStart, length: 0)])
            } else {
                host.replace(selection, with: "\n" + list.next)
                host.setSelection([NSRange(location: selection.location + 1 + (list.next as NSString).length, length: 0)])
            }
            return
        }
        let indent = b.substring(NSRange(location: lineStart, length: b.firstNonBlank(at: lineStart) - lineStart))
        let indentation = selection.location > lineStart ? indent : ""
        host.replace(selection, with: "\n" + indentation)
        host.setSelection([NSRange(location: selection.location + 1 + (indentation as NSString).length, length: 0)])
    }

    private func enterInsert(at position: Int, count: Int = 1, block: BlockInsert? = nil) {
        guard let host else { return }
        if insertSession == nil {
            host.beginChange()
        }
        insertSession = InsertSession(start: position, count: count, block: block)
        mode = .insert
        if recording == nil, !replaying {
            recording = Recording(keys: pending.keys)
        }
        host.setSelection([NSRange(location: position, length: 0)])
    }

    private func leaveInsert() {
        guard let host else { return }
        var position = host.selection.location
        // Leaving insert mode steps back onto the last inserted character,
        // except after a block insert.
        var resting: Int?
        if let session = insertSession {
            let inserted =
                position >= session.start
                ? buffer.substring(NSRange(location: session.start, length: position - session.start)) : ""
            if session.count > 1, !inserted.isEmpty {
                let repeated = String(repeating: inserted, count: session.count - 1)
                host.replace(NSRange(location: position, length: 0), with: repeated)
                position += (repeated as NSString).length
            }
            if let block = session.block {
                if !inserted.isEmpty, !inserted.contains("\n") {
                    insertOnBlockLines(inserted, block: block)
                }
                // After a block insert the cursor goes back to the block's corner.
                resting = session.start
            }
            if var recording, !replaying {
                recording.inserted = inserted
                lastChange = recording
            }
            recording = nil
            insertSession = nil
            host.endChange()
        }
        mode = .normal
        let lineStart = buffer.lineStart(at: position)
        cursor = clampedToLine(resting ?? (position > lineStart ? buffer.previousCharStart(position) : position))
        showSelection()
    }

    private func insertOnBlockLines(_ text: String, block: BlockInsert) {
        guard let host else { return }
        for line in block.lines.reversed() {
            let b = buffer
            let start = b.lineStart(number: line)
            let length = b.lineContentEnd(at: start) - start
            switch block.column {
            case .lineEnd:
                host.replace(NSRange(location: start + length, length: 0), with: text)
            case .at(let column, _) where length >= column:
                host.replace(NSRange(location: start + column, length: 0), with: text)
            case .at(let column, pad: true):
                let padding = String(repeating: " ", count: column - length)
                host.replace(NSRange(location: start + length, length: 0), with: padding + text)
            case .at:
                break
            }
        }
    }

    // MARK: Normal mode

    private func normalKey(_ key: Key) {
        pending.keys.append(key)
        if let prefix = pending.prefix {
            pending.prefix = nil
            prefixed(prefix, key)
            return
        }
        if case .char(let c) = key, c.isASCII, let digit = c.wholeNumberValue {
            let current = pending.op == nil ? pending.count : pending.opCount
            if digit > 0 || current != nil {
                let value = min((current ?? 0) * 10 + digit, 99_999)
                if pending.op == nil { pending.count = value } else { pending.opCount = value }
                return
            }
        }
        if let op = pending.op, case .char(let c) = key {
            if c == op.doubledKey {
                applyToLines(op)
                return
            }
            if c == "i" || c == "a" {
                pending.prefix = .textObject(around: c == "a")
                return
            }
        }
        if let motion = motion(for: key) {
            run(motion)
            return
        }
        if pending.prefix != nil {
            return
        }
        if pending.op != nil {
            // Only a motion or text object can follow an operator.
            pending = Pending()
            return
        }
        command(key)
    }

    /// The motion `key` stands for, or nil. Sets a prefix for keys that wait
    /// for another one, such as `f`.
    private func motion(for key: Key) -> Motion? {
        switch key {
        case .char("h"), .left, .backspace: return .left
        case .char("l"), .right, .char(" "): return .right
        case .char("j"), .down, .ctrl("n"), .ctrl("j"): return .down
        case .char("k"), .up, .ctrl("p"): return .up
        case .char("w"): return .wordForward(big: false)
        case .char("W"): return .wordForward(big: true)
        case .char("e"): return .wordEnd(big: false)
        case .char("E"): return .wordEnd(big: true)
        case .char("b"): return .wordBackward(big: false)
        case .char("B"): return .wordBackward(big: true)
        case .char("0"): return .lineStart
        case .char("^"), .char("_"): return .firstNonBlank
        case .char("$"): return .lineEnd
        case .char("G"): return .lastLine
        case .char(";"): return .repeatFind(reversed: false)
        case .char(","): return .repeatFind(reversed: true)
        case .char("%"): return .matchBracket
        case .char("}"): return .paragraphForward
        case .char("{"): return .paragraphBackward
        case .char("n"): return .searchNext(reversed: false)
        case .char("N"): return .searchNext(reversed: true)
        case .char("*"): return .searchWord(backward: false)
        case .char("#"): return .searchWord(backward: true)
        case .char("+"), .enter: return .nextLine
        case .char("-"): return .previousLine
        case .ctrl("d"): return .halfPageDown
        case .ctrl("u"): return .halfPageUp
        case .ctrl("f"): return .pageDown
        case .ctrl("b"): return .pageUp
        case .char("f"): pending.prefix = .find(.f)
        case .char("t"): pending.prefix = .find(.t)
        case .char("F"): pending.prefix = .find(.F)
        case .char("T"): pending.prefix = .find(.T)
        case .char("'"): pending.prefix = .mark(exact: false)
        case .char("`"): pending.prefix = .mark(exact: true)
        case .char("g"): pending.prefix = .g
        default: break
        }
        return nil
    }

    private func prefixed(_ prefix: Prefix, _ key: Key) {
        guard case .char(let c) = key else {
            pending = Pending()
            return
        }
        switch prefix {
        case .find(let kind):
            run(.find(kind, c))
        case .mark(let exact):
            run(.mark(c, exact: exact))
        case .textObject(let around):
            guard let range = textObject(c, around: around) else {
                pending = Pending()
                return
            }
            if case .visual = mode {
                selectObject(range, linewise: c == "p")
            } else if let op = pending.op {
                apply(op, to: range.range, linewise: range.linewise)
            }
        case .g:
            switch c {
            case "g": run(.firstLine)
            case "j": run(.down)
            case "k": run(.up)
            case "e": run(.wordEndBackward(big: false))
            case "E": run(.wordEndBackward(big: true))
            case "_": run(.lineEnd)
            case "~", "u", "U":
                let op: Operator = c == "~" ? .toggleCase : c == "u" ? .lowercase : .uppercase
                if case .visual = mode {
                    applyToSelection(op)
                } else if pending.op == op {
                    applyToLines(op)
                } else {
                    pending.op = op
                }
            default:
                pending = Pending()
            }
        case .z:
            switch c {
            case "z": host?.scroll(lineContaining: cursor, to: .center)
            case "t": host?.scroll(lineContaining: cursor, to: .top)
            case "b": host?.scroll(lineContaining: cursor, to: .bottom)
            default: break
            }
            pending = Pending()
        case .replace:
            replaceChars(with: c)
        case .setMark:
            marks[c] = cursor
            pending = Pending()
        }
    }

    /// Commands that aren't motions or operators.
    private func command(_ key: Key) {
        guard let host else { return }
        let count = pending.total ?? 1
        let b = buffer
        switch key {
        case .char("d"): pending.op = .delete
        case .char("c"): pending.op = .change
        case .char("y"): pending.op = .yank
        case .char(">"): pending.op = .indent
        case .char("<"): pending.op = .outdent
        case .char("x"), .char("X"), .char("s"), .char("D"), .char("C"):
            let (op, motion): (Operator, Motion) =
                switch key {
                case .char("x"): (.delete, .right)
                case .char("X"): (.delete, .left)
                case .char("s"): (.change, .right)
                case .char("D"): (.delete, .lineEnd)
                default: (.change, .lineEnd)
                }
            if (key == .char("x") || key == .char("s")), b.isEmptyLine(at: cursor) {
                if key == .char("s") { change(NSRange(location: cursor, length: 0), linewise: false) } else { pending = Pending() }
                return
            }
            pending.op = op
            run(motion)
        case .char("S"):
            pending.op = .change
            applyToLines(.change)
        case .char("Y"):
            pending.op = .yank
            applyToLines(.yank)
        case .char("i"):
            enterInsert(at: cursor, count: count)
        case .char("a"):
            enterInsert(at: b.isEmptyLine(at: cursor) ? cursor : b.nextCharStart(cursor), count: count)
        case .char("I"):
            enterInsert(at: b.firstNonBlank(at: cursor), count: count)
        case .char("A"):
            enterInsert(at: b.lineContentEnd(at: cursor), count: count)
        case .char("o"), .char("O"):
            openLine(below: key == .char("o"))
        case .char("p"), .char("P"):
            change { paste(after: key == .char("p"), count: count) }
        case .char("J"):
            change { join(lines: max(count, 2)) }
        case .char("r"):
            pending.prefix = .replace
            return
        case .char("~"):
            change {
                let end = min(cursor + count, b.lineContentEnd(at: cursor))
                let range = NSRange(location: cursor, length: end - cursor)
                host.replace(range, with: toggledCase(b.substring(range)))
                cursor = clampedToLine(end)
            }
        case .char("u"):
            for _ in 0..<count { host.undoChange() }
            cursor = clampedToLine(host.selection.location)
            pending = Pending()
            showSelection()
        case .ctrl("r"):
            for _ in 0..<count { host.redoChange() }
            cursor = clampedToLine(host.selection.location)
            pending = Pending()
            showSelection()
        case .char("."):
            repeatLastChange(count: pending.total)
        case .char("v"):
            startVisual(.character)
        case .char("V"):
            startVisual(.line)
        case .ctrl("v"):
            startVisual(.block)
        case .char("m"):
            pending.prefix = .setMark
            return
        case .char("z"):
            pending.prefix = .z
            return
        case .char("/"), .char("?"):
            searchBackward = key == .char("?")
            wholeWordSearch = nil
            pending = Pending()
            host.showFind()
        default:
            pending = Pending()
        }
    }

    /// Runs `body` as one undoable change that `.` repeats.
    private func change(_ body: () -> Void) {
        guard let host else { return }
        host.beginChange()
        body()
        host.endChange()
        if !replaying {
            lastChange = Recording(keys: pending.keys)
        }
        pending = Pending()
        showSelection()
    }

    private func openLine(below: Bool) {
        guard let host else { return }
        let b = buffer
        let lineStart = b.lineStart(at: cursor)
        let lineEnd = b.lineContentEnd(at: cursor)
        let line = b.substring(NSRange(location: lineStart, length: lineEnd - lineStart))
        let indent = b.substring(NSRange(location: lineStart, length: b.firstNonBlank(at: cursor) - lineStart))
        host.beginChange()
        if below {
            let prefix = ListContinuation(line: line).map { $0.isEmpty ? indent : $0.next } ?? indent
            host.replace(NSRange(location: lineEnd, length: 0), with: "\n" + prefix)
            enterInsert(at: lineEnd + 1 + (prefix as NSString).length)
        } else {
            host.replace(NSRange(location: lineStart, length: 0), with: indent + "\n")
            enterInsert(at: lineStart + (indent as NSString).length)
        }
        host.endChange()
    }

    private func paste(after: Bool, count: Int) {
        guard let host, let clip = host.clipboard, !clip.isEmpty else { return }
        let b = buffer
        let text = String(repeating: clip, count: count)
        if clip.hasSuffix("\n") {
            let line = b.lineRange(at: cursor)
            if after {
                let at = NSMaxRange(line)
                if at == b.length, !(line.length > 0 && b.isNewline(at - 1)) {
                    host.replace(NSRange(location: at, length: 0), with: "\n" + String(text.dropLast()))
                    cursor = buffer.firstNonBlank(at: at + 1)
                } else {
                    host.replace(NSRange(location: at, length: 0), with: text)
                    cursor = buffer.firstNonBlank(at: at)
                }
            } else {
                host.replace(NSRange(location: line.location, length: 0), with: text)
                cursor = buffer.firstNonBlank(at: line.location)
            }
        } else {
            let at = after && !b.isEmptyLine(at: cursor) ? b.nextCharStart(cursor) : cursor
            host.replace(NSRange(location: at, length: 0), with: text)
            cursor = clampedToLine(buffer.previousCharStart(at + (text as NSString).length))
        }
    }

    private func join(lines: Int) {
        guard let host else { return }
        for _ in 1..<lines {
            let b = buffer
            let end = b.lineContentEnd(at: cursor)
            guard NSMaxRange(b.lineRange(at: cursor)) < b.length else { break }
            let nextStart = NSMaxRange(b.lineRange(at: cursor))
            let nextContent = b.firstNonBlank(at: nextStart)
            let nextIsEmpty = nextContent == b.lineContentEnd(at: nextStart)
            let endsWithBlank = end > b.lineStart(at: cursor) && b.isBlank(end - 1)
            let startsWithParen = nextContent < b.length && b.unit(nextContent) == 0x29
            let separator = nextIsEmpty || endsWithBlank || startsWithParen ? "" : " "
            host.replace(NSRange(location: end, length: nextContent - end), with: separator)
            cursor = separator.isEmpty ? max(end - (endsWithBlank ? 1 : 0), b.lineStart(at: cursor)) : end
        }
        cursor = clampedToLine(cursor)
    }

    private func replaceChars(with c: Character) {
        guard let host else { return }
        let count = pending.total ?? 1
        if case .visual = mode {
            change {
                for range in selectionRanges().reversed() {
                    let text = buffer.substring(range)
                    let replaced = String(text.map { $0.isNewline ? $0 : c })
                    host.replace(range, with: replaced)
                }
                cursor = selectionRanges().first?.location ?? cursor
                mode = .normal
            }
            return
        }
        let b = buffer
        var end = cursor
        for _ in 0..<count {
            guard end < b.lineContentEnd(at: cursor) else {
                pending = Pending()
                return
            }
            end = b.nextCharStart(end)
        }
        change {
            let range = NSRange(location: cursor, length: end - cursor)
            if c == "\n" || c == "\r" {
                host.replace(range, with: "\n")
                cursor = cursor + 1
            } else {
                let replacement = String(repeating: c, count: count)
                host.replace(range, with: replacement)
                cursor = buffer.previousCharStart(cursor + (replacement as NSString).length)
            }
        }
    }

    private func repeatLastChange(count: Int?) {
        guard let host, var change = lastChange else {
            pending = Pending()
            return
        }
        if let count {
            let digits = change.keys.prefix { if case .char(let c) = $0 { c.isASCII && c.isNumber } else { false } }
            change.keys = String(count).map { Key.char($0) } + change.keys.dropFirst(digits.count)
        }
        pending = Pending()
        replaying = true
        host.beginChange()
        for key in change.keys {
            handle(key)
        }
        if mode == .insert {
            if let inserted = change.inserted, !inserted.isEmpty {
                let at = host.selection.location
                host.replace(NSRange(location: at, length: 0), with: inserted)
                host.setSelection([NSRange(location: at + (inserted as NSString).length, length: 0)])
            }
            leaveInsert()
        }
        host.endChange()
        replaying = false
    }

    // MARK: Motions

    private func run(_ motion: Motion) {
        guard host != nil else { return }
        if let op = pending.op {
            // `cw` on a word changes to the word's end, like `ce`.
            if op == .change, case .wordForward(let big) = motion, cursor < buffer.length,
                ![.blank, .newline].contains(buffer.charClass(cursor))
            {
                apply(op, from: cursor, to: changeWordTarget(big: big))
                return
            }
            guard let target = target(of: motion, operating: true) else {
                pending = Pending()
                return
            }
            apply(op, from: cursor, to: target)
            return
        }
        guard let target = target(of: motion, operating: false) else {
            pending = Pending()
            return
        }
        if !motion.isVertical {
            goal = motion == .lineEnd ? .lineEnd : nil
        }
        if case .visual(.block) = mode {
            blockToLineEnd = motion == .lineEnd
        }
        cursor = target.position
        if mode == .normal {
            cursor = clampedToLine(cursor)
        } else {
            cursor = min(cursor, max(buffer.length - 1, 0))
        }
        pending = Pending()
        if motion.isVertical, [.halfPageDown, .halfPageUp, .pageDown, .pageUp].contains(motion) {
            host?.scroll(lineContaining: cursor, to: .center)
        }
        showSelection()
    }

    /// The end of the word under the cursor, or of the `count - 1`th word after it.
    private func changeWordTarget(big: Bool) -> Target {
        let b = buffer
        var i = cursor
        let next = b.nextCharStart(i)
        let onLastChar = next >= b.length || b.charClass(next, big: big) != b.charClass(i, big: big)
        let count = pending.total ?? 1
        for _ in 0..<(onLastChar ? count - 1 : count) {
            i = b.wordEnd(from: i, big: big)
        }
        return Target(position: i, kind: .inclusive)
    }

    private func target(of motion: Motion, operating: Bool) -> Target? {
        guard let host else { return nil }
        let b = buffer
        let count = pending.total ?? 1
        var i = cursor
        switch motion {
        case .left:
            let start = b.lineStart(at: i)
            for _ in 0..<count where i > start {
                i = b.previousCharStart(i)
            }
            return i == cursor && !operating ? nil : Target(position: i, kind: .exclusive)
        case .right:
            let end = operating ? b.lineContentEnd(at: i) : b.lastCharStart(at: i)
            for _ in 0..<count where i < end {
                i = b.nextCharStart(i)
            }
            return Target(position: min(i, end), kind: .exclusive)
        case .up, .down:
            let delta = motion == .down ? count : -count
            if operating {
                return Target(position: b.lineStart(at: i, offset: delta), kind: .linewise)
            }
            return Target(position: verticalMove(by: delta), kind: .exclusive)
        case .halfPageDown, .halfPageUp, .pageDown, .pageUp:
            let page = max(host.visibleLineCount, 2)
            let lines = (motion == .halfPageDown || motion == .halfPageUp ? page / 2 : page - 2) * count
            let delta = motion == .halfPageDown || motion == .pageDown ? lines : -lines
            if operating {
                return Target(position: b.lineStart(at: i, offset: delta), kind: .linewise)
            }
            return Target(position: verticalMove(by: delta), kind: .exclusive)
        case .wordForward(let big):
            let startLine = b.lineStart(at: i)
            for _ in 0..<count {
                i = b.wordForward(from: i, big: big)
            }
            if operating, i > startLine, b.lineStart(at: i) == i, b.lineStart(at: i) > b.lineStart(at: cursor),
                !(i == b.length && b.length > 0 && !b.isNewline(b.length - 1))
            {
                // A word motion that ends at the start of a later line stops
                // at the end of the line before, so `dw` doesn't join lines.
                i = b.lineContentEnd(at: i - 1)
            }
            return Target(position: i, kind: .exclusive)
        case .wordEnd(let big):
            for _ in 0..<count {
                i = b.wordEnd(from: i, big: big)
            }
            return Target(position: i, kind: .inclusive)
        case .wordBackward(let big):
            for _ in 0..<count {
                i = b.wordBackward(from: i, big: big)
            }
            return Target(position: i, kind: .exclusive)
        case .wordEndBackward(let big):
            for _ in 0..<count {
                i = b.wordEndBackward(from: i, big: big)
            }
            return Target(position: i, kind: .inclusive)
        case .lineStart:
            return Target(position: b.lineStart(at: i), kind: .exclusive)
        case .firstNonBlank:
            return Target(position: b.firstNonBlank(at: i), kind: .exclusive)
        case .lineEnd:
            let line = b.lineStart(at: i, offset: count - 1)
            if b.isEmptyLine(at: line) {
                return Target(position: line, kind: .exclusive)
            }
            return Target(position: b.lastCharStart(at: line), kind: .inclusive)
        case .firstLine, .lastLine:
            let number = pending.total.map { $0 - 1 } ?? (motion == .firstLine ? 0 : b.lineCount - 1)
            return Target(position: b.firstNonBlank(at: b.lineStart(number: number)), kind: .linewise)
        case .nextLine, .previousLine:
            let line = b.lineStart(at: i, offset: motion == .nextLine ? count : -count)
            return Target(position: b.firstNonBlank(at: line), kind: .linewise)
        case .find(let kind, let char):
            lastFind = (kind, char)
            return find(kind, char, count: count, repeating: false)
        case .repeatFind(let reversed):
            guard let lastFind else { return nil }
            return find(reversed ? lastFind.kind.reversed : lastFind.kind, lastFind.char, count: count, repeating: true)
        case .matchBracket:
            return b.matchingBracket(from: i).map { Target(position: $0, kind: .inclusive) }
        case .paragraphForward:
            for _ in 0..<count {
                i = b.paragraphForward(from: i)
            }
            return Target(position: i, kind: .exclusive)
        case .paragraphBackward:
            for _ in 0..<count {
                i = b.paragraphBackward(from: i)
            }
            return Target(position: i, kind: .exclusive)
        case .searchNext(let reversed):
            guard let pattern = host.searchString, !pattern.isEmpty else { return nil }
            let backward = searchBackward != reversed
            let whole = wholeWordSearch == pattern
            for _ in 0..<count {
                guard let found = search(pattern, from: i, backward: backward, wholeWord: whole) else { return nil }
                i = found
            }
            return Target(position: i, kind: .exclusive)
        case .searchWord(let backward):
            guard let word = b.wordObject(at: i, around: false, big: false),
                b.charClass(word.location) == .word
            else { return nil }
            let text = b.substring(word)
            host.searchString = text
            wholeWordSearch = text
            searchBackward = backward
            i = backward ? word.location : i
            for _ in 0..<count {
                guard let found = search(text, from: i, backward: backward, wholeWord: true) else { return nil }
                i = found
            }
            return Target(position: i, kind: .exclusive)
        case .mark(let name, let exact):
            guard let position = marks[name], position <= b.length else { return nil }
            return exact
                ? Target(position: position, kind: .exclusive)
                : Target(position: b.firstNonBlank(at: position), kind: .linewise)
        }
    }

    private func verticalMove(by delta: Int) -> Int {
        guard let host else { return cursor }
        let x: Double
        switch goal {
        case .x(let value):
            x = value
        case .lineEnd:
            x = .greatestFiniteMagnitude
        case nil:
            x = host.x(of: cursor)
            goal = .x(x)
        }
        let moved = host.displayLineMove(from: cursor, by: delta, x: x)
        return goal == .lineEnd ? buffer.lastCharStart(at: moved) : moved
    }

    private func find(_ kind: FindKind, _ char: Character, count: Int, repeating: Bool) -> Target? {
        let b = buffer
        var i = cursor
        for n in 0..<count {
            // Repeating `t` skips the match right next to the cursor.
            let skip = repeating && n == 0 && (kind == .t || kind == .T)
            let from = skip ? (kind.forward ? i + 1 : i - 1) : i
            guard from >= 0, let found = b.find(char, from: from, forward: kind.forward) else { return nil }
            i = found
        }
        switch kind {
        case .f: return Target(position: i, kind: .inclusive)
        case .F: return Target(position: i, kind: .exclusive)
        case .t: return Target(position: b.previousCharStart(i), kind: .inclusive)
        case .T: return Target(position: b.nextCharStart(i), kind: .exclusive)
        }
    }

    private func search(_ pattern: String, from: Int, backward: Bool, wholeWord: Bool) -> Int? {
        let b = buffer
        let length = b.length
        var options: NSString.CompareOptions = pattern == pattern.lowercased() ? [.caseInsensitive] : []
        if backward { options.insert(.backwards) }
        let ranges: [NSRange] =
            backward
            ? [NSRange(location: 0, length: from), NSRange(location: from, length: length - from)]
            : [NSRange(location: min(from + 1, length), length: length - min(from + 1, length)),
               NSRange(location: 0, length: min(from + 1, length))]
        for var range in ranges {
            while range.length > 0 {
                let found = b.string.range(of: pattern, options: options, range: range)
                guard found.location != NSNotFound else { break }
                if !wholeWord || isWholeWord(found) {
                    return found.location
                }
                range =
                    backward
                    ? NSRange(location: range.location, length: found.location - range.location)
                    : NSRange(location: found.location + 1, length: NSMaxRange(range) - found.location - 1)
            }
        }
        return nil
    }

    private func isWholeWord(_ range: NSRange) -> Bool {
        let b = buffer
        let before = range.location == 0 || b.charClass(range.location - 1) != .word
        let after = NSMaxRange(range) >= b.length || b.charClass(NSMaxRange(range)) != .word
        return before && after
    }

    // MARK: Text objects

    private func textObject(_ c: Character, around: Bool) -> (range: NSRange, linewise: Bool)? {
        let b = buffer
        let position = cursor
        let range: NSRange?
        switch c {
        case "w": range = b.wordObject(at: position, around: around, big: false)
        case "W": range = b.wordObject(at: position, around: around, big: true)
        case "\"": range = b.quoteObject(0x22, at: position, around: around)
        case "'": range = b.quoteObject(0x27, at: position, around: around)
        case "`": range = b.quoteObject(0x60, at: position, around: around)
        case "(", ")", "b": range = b.bracketObject(open: 0x28, close: 0x29, at: position, around: around)
        case "[", "]": range = b.bracketObject(open: 0x5B, close: 0x5D, at: position, around: around)
        case "{", "}", "B": range = b.bracketObject(open: 0x7B, close: 0x7D, at: position, around: around)
        case "<", ">": range = b.bracketObject(open: 0x3C, close: 0x3E, at: position, around: around)
        case "p": return (b.paragraphObject(at: position, around: around), true)
        default: range = nil
        }
        return range.map { ($0, false) }
    }

    private func selectObject(_ object: (range: NSRange, linewise: Bool), linewise: Bool) {
        let range = object.range
        guard range.length > 0 else {
            pending = Pending()
            return
        }
        anchor = range.location
        cursor = buffer.previousCharStart(NSMaxRange(range))
        if linewise {
            mode = .visual(.line)
        }
        pending = Pending()
        showSelection()
    }

    // MARK: Operators

    private func apply(_ op: Operator, from start: Int, to target: Target) {
        let b = buffer
        let low = min(start, target.position)
        let high = max(start, target.position)
        switch target.kind {
        case .exclusive:
            apply(op, to: NSRange(location: low, length: high - low), linewise: false)
        case .inclusive:
            let end = high < b.length ? b.nextCharStart(high) : high
            apply(op, to: NSRange(location: low, length: end - low), linewise: false)
        case .linewise:
            apply(op, to: b.linesRange(low, high), linewise: true)
        }
    }

    private func applyToLines(_ op: Operator) {
        let b = buffer
        let count = pending.total ?? 1
        let last = b.lineStart(at: cursor, offset: count - 1)
        apply(op, to: b.linesRange(cursor, last), linewise: true)
    }

    private func apply(_ op: Operator, to range: NSRange, linewise: Bool) {
        guard let host else { return }
        let b = buffer
        switch op {
        case .yank:
            yank(range, linewise: linewise)
            // The cursor moves to the start of what it yanked, keeping its
            // column for whole lines.
            if !linewise {
                cursor = range.location
            } else if range.location < b.lineStart(at: cursor) {
                cursor = min(range.location + b.column(of: cursor), b.lastCharStart(at: range.location))
            }
            pending = Pending()
            showSelection()
        case .delete:
            change {
                yank(range, linewise: linewise)
                delete(range, linewise: linewise)
            }
        case .change:
            self.change(range, linewise: linewise)
        case .indent, .outdent:
            change {
                shift(b.linesRange(range.location, max(range.location, NSMaxRange(range) - 1)), right: op == .indent)
                cursor = buffer.firstNonBlank(at: range.location)
            }
        case .toggleCase, .lowercase, .uppercase:
            change {
                let text = b.substring(range)
                let changed =
                    op == .toggleCase ? toggledCase(text) : op == .lowercase ? text.lowercased() : text.uppercased()
                host.replace(range, with: changed)
                cursor = clampedToLine(linewise ? cursor : range.location)
            }
        }
    }

    private func yank(_ range: NSRange, linewise: Bool) {
        var text = buffer.substring(range)
        if linewise, !text.hasSuffix("\n") {
            text += "\n"
        }
        host?.clipboard = text
    }

    private func delete(_ range: NSRange, linewise: Bool) {
        guard let host else { return }
        let b = buffer
        var range = range
        if linewise, NSMaxRange(range) == b.length, range.location > 0, !(range.length > 0 && b.isNewline(NSMaxRange(range) - 1)) {
            // Deleting the last line takes the newline before it.
            range = NSRange(location: range.location - 1, length: range.length + 1)
        }
        host.replace(range, with: "")
        let after = buffer
        if !linewise {
            cursor = clampedToLine(range.location)
        } else if range.location < after.length {
            cursor = after.firstNonBlank(at: range.location)
        } else {
            // Deleted the last lines: land on the new last line.
            cursor = after.firstNonBlank(at: after.lineStart(at: max(after.length - 1, 0)))
        }
    }

    private func change(_ range: NSRange, linewise: Bool) {
        guard let host else { return }
        let b = buffer
        host.beginChange()
        if linewise {
            yank(range, linewise: true)
            let contentEnd = b.lineContentEnd(at: max(range.location, NSMaxRange(range) - 1))
            let indentEnd = b.firstNonBlank(at: range.location)
            let indent = b.substring(NSRange(location: range.location, length: indentEnd - range.location))
            host.replace(NSRange(location: range.location, length: contentEnd - range.location), with: indent)
            enterInsert(at: range.location + (indent as NSString).length)
        } else {
            if range.length > 0 { yank(range, linewise: false) }
            host.replace(range, with: "")
            enterInsert(at: range.location)
        }
        host.endChange()
        pending = Pending()
    }

    private func shift(_ lines: NSRange, right: Bool) {
        guard let host else { return }
        var starts: [Int] = []
        var start = lines.location
        while start < NSMaxRange(lines) {
            starts.append(start)
            start = NSMaxRange(buffer.lineRange(at: start))
            if start == buffer.length { break }
        }
        for start in starts.reversed() {
            let b = buffer
            if right {
                if !b.isEmptyLine(at: start) {
                    host.replace(NSRange(location: start, length: 0), with: Self.shiftWidth)
                }
            } else {
                var end = start
                if end < b.length, b.unit(end) == 0x09 {
                    end += 1
                } else {
                    while end < b.length, b.unit(end) == 0x20, end - start < Self.shiftWidth.count {
                        end += 1
                    }
                }
                host.replace(NSRange(location: start, length: end - start), with: "")
            }
        }
    }

    private func toggledCase(_ text: String) -> String {
        String(text.map { $0.isUppercase ? Character($0.lowercased()) : Character($0.uppercased()) })
    }

    // MARK: Visual mode

    private func startVisual(_ kind: VisualKind) {
        anchor = cursor
        mode = .visual(kind)
        blockToLineEnd = false
        pending = Pending()
        showSelection()
    }

    private func visualKey(_ key: Key, kind: VisualKind) {
        guard let host else { return }
        pending.keys.append(key)
        if let prefix = pending.prefix {
            pending.prefix = nil
            prefixed(prefix, key)
            return
        }
        if case .char(let c) = key, c.isASCII, let digit = c.wholeNumberValue, digit > 0 || pending.count != nil {
            pending.count = min((pending.count ?? 0) * 10 + digit, 99_999)
            return
        }
        switch key {
        case .escape, .ctrl("["), .ctrl("c"):
            exitVisual()
            return
        case .char("v"), .char("V"), .ctrl("v"):
            let next: VisualKind = key == .char("v") ? .character : key == .char("V") ? .line : .block
            if next == kind { exitVisual() } else { startVisualKeepingAnchor(next) }
            return
        case .char("o"), .char("O"):
            swap(&anchor, &cursor)
            pending = Pending()
            showSelection()
            return
        case .char("i"), .char("a"):
            pending.prefix = .textObject(around: key == .char("a"))
            return
        default:
            break
        }
        if let motion = motion(for: key) {
            run(motion)
            return
        }
        if pending.prefix != nil { return }
        let linewise = kind == .line
        switch key {
        case .char("d"), .char("x"), .char("X"), .char("D"):
            let lines = key == .char("X") || key == .char("D")
            change {
                let ranges = lines ? [visualLinesRange()] : selectionRanges()
                yankSelection(ranges, linewise: linewise || lines)
                deleteSelection(ranges, linewise: linewise || lines)
                mode = .normal
            }
        case .char("y"), .char("Y"):
            let lines = key == .char("Y")
            let ranges = lines ? [visualLinesRange()] : selectionRanges()
            yankSelection(ranges, linewise: linewise || lines)
            cursor = ranges.first?.location ?? cursor
            mode = .normal
            pending = Pending()
            showSelection()
        case .char("c"), .char("s"):
            let ranges = selectionRanges()
            if kind == .block {
                blockChange(ranges)
            } else {
                mode = .normal
                change(ranges[0], linewise: linewise)
            }
        case .char("C"), .char("S"), .char("R"):
            mode = .normal
            change(visualLinesRange(), linewise: true)
        case .char("I"), .char("A"):
            visualInsert(append: key == .char("A"), kind: kind)
        case .char("r"):
            pending.prefix = .replace
        case .char("~"), .char("u"), .char("U"):
            applyToSelection(key == .char("~") ? .toggleCase : key == .char("u") ? .lowercase : .uppercase)
        case .char(">"), .char("<"):
            let lines = visualLinesRange()
            let count = pending.count ?? 1
            change {
                for _ in 0..<count {
                    shift(lines, right: key == .char(">"))
                }
                cursor = buffer.firstNonBlank(at: lines.location)
                mode = .normal
            }
        case .char("J"):
            let b = buffer
            let lines = b.lineNumber(of: max(anchor, cursor)) - b.lineNumber(of: min(anchor, cursor)) + 1
            cursor = min(anchor, cursor)
            change {
                join(lines: max(lines, 2))
                mode = .normal
            }
        case .char("p"), .char("P"):
            guard let clip = host.clipboard else { return }
            let range = kind == .line ? visualLinesRange() : selectionRanges()[0]
            change {
                var text = clip
                if kind == .line, !text.hasSuffix("\n") { text += "\n" }
                if kind != .line, text.hasSuffix("\n") { text = String(text.dropLast()) }
                host.replace(range, with: text)
                cursor = clampedToLine(range.location)
                mode = .normal
            }
        case .char("z"):
            pending.prefix = .z
        default:
            pending = Pending()
        }
    }

    private func startVisualKeepingAnchor(_ kind: VisualKind) {
        mode = .visual(kind)
        pending = Pending()
        showSelection()
    }

    private func exitVisual() {
        mode = .normal
        cursor = clampedToLine(cursor)
        pending = Pending()
        showSelection()
    }

    private func applyToSelection(_ op: Operator) {
        guard let host else { return }
        change {
            for range in selectionRanges().reversed() {
                let text = buffer.substring(range)
                host.replace(
                    range,
                    with: op == .toggleCase ? toggledCase(text) : op == .lowercase ? text.lowercased() : text.uppercased())
            }
            cursor = selectionRanges().first?.location ?? cursor
            mode = .normal
        }
    }

    private func visualLinesRange() -> NSRange {
        buffer.linesRange(anchor, cursor)
    }

    /// The selected text: one range, or one per line in block mode.
    private func selectionRanges() -> [NSRange] {
        let b = buffer
        guard case .visual(let kind) = mode else { return [NSRange(location: cursor, length: 0)] }
        switch kind {
        case .character:
            let low = min(anchor, cursor)
            let high = max(anchor, cursor)
            let end = high < b.length ? b.nextCharStart(high) : high
            return [NSRange(location: low, length: end - low)]
        case .line:
            return [visualLinesRange()]
        case .block:
            let left = min(b.column(of: anchor), b.column(of: cursor))
            let right = max(b.column(of: anchor), b.column(of: cursor)) + 1
            var ranges: [NSRange] = []
            var start = b.lineStart(at: min(anchor, cursor))
            let last = b.lineStart(at: max(anchor, cursor))
            while true {
                let end = b.lineContentEnd(at: start)
                let from = min(start + left, end)
                let to = blockToLineEnd ? end : min(start + right, end)
                ranges.append(NSRange(location: from, length: max(to - from, 0)))
                if start >= last { break }
                start = NSMaxRange(b.lineRange(at: start))
            }
            return ranges
        }
    }

    private func yankSelection(_ ranges: [NSRange], linewise: Bool) {
        let text = ranges.map(buffer.substring).joined(separator: "\n")
        host?.clipboard = linewise && !text.hasSuffix("\n") ? text + "\n" : text
    }

    private func deleteSelection(_ ranges: [NSRange], linewise: Bool) {
        guard let host else { return }
        if linewise, let range = ranges.first {
            delete(range, linewise: true)
            return
        }
        for range in ranges.reversed() {
            host.replace(range, with: "")
        }
        cursor = clampedToLine(ranges.first?.location ?? cursor)
    }

    private func blockChange(_ ranges: [NSRange]) {
        guard let host, let first = ranges.first else { return }
        let b = buffer
        let column = b.column(of: first.location)
        let lines = ranges.dropFirst().map { b.lineNumber(of: $0.location) }
        host.beginChange()
        yankSelection(ranges, linewise: false)
        for range in ranges.reversed() {
            host.replace(range, with: "")
        }
        mode = .normal
        enterInsert(at: first.location, block: BlockInsert(lines: lines, column: .at(column, pad: false)))
        host.endChange()
        pending = Pending()
    }

    private func visualInsert(append: Bool, kind: VisualKind) {
        let b = buffer
        let ranges = selectionRanges()
        guard let first = ranges.first else { return }
        mode = .normal
        pending = Pending()
        switch kind {
        case .block:
            let column = append ? b.column(of: NSMaxRange(first)) : b.column(of: first.location)
            let lines = ranges.dropFirst().map { b.lineNumber(of: $0.location) }
            if blockToLineEnd && append {
                enterInsert(at: b.lineContentEnd(at: first.location), block: BlockInsert(lines: lines, column: .lineEnd))
            } else {
                let at = append ? NSMaxRange(first) : first.location
                enterInsert(at: at, block: BlockInsert(lines: lines, column: .at(column, pad: append)))
            }
        case .character, .line:
            let range = kind == .line ? visualLinesRange() : first
            enterInsert(at: append ? (kind == .line ? b.lineContentEnd(at: max(range.location, NSMaxRange(range) - 1)) : NSMaxRange(range)) : range.location)
        }
    }

    // MARK: Showing the selection

    private func clampedToLine(_ position: Int) -> Int {
        let b = buffer
        let position = min(max(position, 0), b.length)
        let last = b.lastCharStart(at: position)
        return min(position, last)
    }

    private func showSelection() {
        guard let host else { return }
        switch mode {
        case .normal, .insert:
            host.setSelection([NSRange(location: cursor, length: 0)])
        case .visual:
            let ranges = selectionRanges().filter { $0.length > 0 }
            host.setSelection(ranges.isEmpty ? [NSRange(location: cursor, length: 0)] : ranges)
        }
    }
}
