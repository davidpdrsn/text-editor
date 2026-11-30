import EditorCore
import Foundation
import Testing

/// A host over a plain string. Display lines are logical lines and a
/// character's x is its column.
final class FakeHost: VimHost {
    let string: NSMutableString
    var selection: [NSRange]
    var clipboard: String?
    var searchString: String?
    var findShown = false
    weak var engine: VimEngine?

    private var undoStack: [(String, NSRange)] = []
    private var redoStack: [(String, NSRange)] = []
    private var depth = 0
    private var groupStart: (String, NSRange)?

    init(_ text: String, cursor: Int) {
        string = NSMutableString(string: text)
        selection = [NSRange(location: cursor, length: 0)]
    }

    var text: NSString { string }
    var selectedRange: NSRange { selection[0] }

    func select(_ ranges: [NSRange]) {
        selection = ranges
    }

    func replace(_ range: NSRange, with replacement: String) {
        if depth == 0 {
            undoStack.append((string as String, selectedRange))
            redoStack = []
        }
        string.replaceCharacters(in: range, with: replacement)
        engine?.textDidChange(
            in: NSRange(location: range.location, length: (replacement as NSString).length),
            changeInLength: (replacement as NSString).length - range.length)
    }

    func beginChange() {
        if depth == 0 { groupStart = (string as String, selectedRange) }
        depth += 1
    }

    func endChange() {
        depth -= 1
        if depth == 0, let start = groupStart, start.0 != string as String {
            undoStack.append(start)
            redoStack = []
        }
    }

    func undo() {
        guard let (text, selection) = undoStack.popLast() else { return }
        redoStack.append((string as String, selectedRange))
        string.setString(text)
        self.selection = [selection]
    }

    func redo() {
        guard let (text, selection) = redoStack.popLast() else { return }
        undoStack.append((string as String, selectedRange))
        string.setString(text)
        self.selection = [selection]
    }

    func displayLineMove(from index: Int, by count: Int, x: Double) -> Int {
        let lines = (string as String).components(separatedBy: "\n")
        var line = 0
        var start = 0
        while line < lines.count - 1, start + (lines[line] as NSString).length < index {
            start += (lines[line] as NSString).length + 1
            line += 1
        }
        var target = min(max(line + count, 0), lines.count - 1)
        if target == lines.count - 1, lines[target].isEmpty, target > 0, string.hasSuffix("\n") {
            target -= 1
        }
        let targetStart = lines[0..<target].reduce(0) { $0 + ($1 as NSString).length + 1 }
        let length = (lines[target] as NSString).length
        return targetStart + min(Int(min(x, 1e9)), max(length, 0))
    }

    func x(of index: Int) -> Double {
        let lineStart = string.lineRange(for: NSRange(location: index, length: 0)).location
        return Double(index - lineStart)
    }

    var visibleLineCount: Int { 10 }
    func scroll(_ index: Int, to position: ScrollPosition) {}
    func showFind() { findShown = true }

    /// Types like the text view does in insert mode.
    func type(_ key: Key) {
        switch key {
        case .char(let c):
            replace(selectedRange, with: String(c))
            selection = [NSRange(location: selectedRange.location + (String(c) as NSString).length, length: 0)]
        case .backspace:
            guard selectedRange.location > 0 else { return }
            replace(NSRange(location: selectedRange.location - 1, length: 1), with: "")
            selection = [NSRange(location: selectedRange.location - 1, length: 0)]
        default:
            break
        }
    }
}

/// Parses `<esc>`, `<cr>`, `<bs>` and `<c-x>` among plain characters.
func keys(_ input: String) -> [Key] {
    var result: [Key] = []
    var rest = Substring(input)
    while let c = rest.first {
        if c == "<", let close = rest.firstIndex(of: ">") {
            let name = rest[rest.index(after: rest.startIndex)..<close]
            switch name {
            case "esc": result.append(.escape)
            case "cr": result.append(.enter)
            case "bs": result.append(.backspace)
            case _ where name.hasPrefix("c-"): result.append(.ctrl(name.last!))
            default: result.append(.char("<"))
                rest = rest.dropFirst()
                continue
            }
            rest = rest[rest.index(after: close)...]
        } else {
            result.append(.char(c))
            rest = rest.dropFirst()
        }
    }
    return result
}

/// Runs `input` on `text`, where `|` marks the cursor, and returns the text
/// with `|` at the cursor afterwards.
@discardableResult
func vim(_ text: String, _ input: String, clipboard: String? = nil, host existing: ((FakeHost) -> Void)? = nil)
    -> String
{
    let cursor = (text as NSString).range(of: "|").location
    let host = FakeHost(text.replacingOccurrences(of: "|", with: ""), cursor: cursor)
    host.clipboard = clipboard
    let engine = VimEngine()
    engine.host = host
    host.engine = engine
    engine.reset()
    for key in keys(input) where !engine.handle(key) {
        host.type(key)
    }
    existing?(host)
    let position = engine.mode == .insert ? host.selectedRange.location : engine.cursor
    let result = NSMutableString(string: host.string)
    result.insert("|", at: position)
    return result as String
}

@Test func basicMotions() {
    #expect(vim("|hello world", "w") == "hello |world")
    #expect(vim("|hello world", "e") == "hell|o world")
    #expect(vim("hello |world", "b") == "|hello world")
    #expect(vim("|foo.bar baz", "W") == "foo.bar |baz")
    #expect(vim("|foo.bar baz", "w") == "foo|.bar baz")
    #expect(vim("  |abc def", "$") == "  abc de|f")
    #expect(vim("  abc |def", "^") == "  |abc def")
    #expect(vim("  abc |def", "0") == "|  abc def")
    #expect(vim("|abc", "l l l l") == "ab|c")
    #expect(vim("|a\nb\nc", "G") == "a\nb\n|c")
    #expect(vim("a\nb\n|c", "gg") == "|a\nb\nc")
    #expect(vim("|a\nb\nc", "2G") == "a\n|b\nc")
    #expect(vim("|one\n\ntwo", "w") == "one\n|\ntwo")
}

@Test func verticalMotionsKeepTheColumn() {
    #expect(vim("abc|def\nx\nabcdef", "jj") == "abcdef\nx\nabc|def")
    #expect(vim("ab|c\nabcdef", "$j") == "abc\nabcde|f")
}

@Test func findMotions() {
    #expect(vim("|a,b,c", "f,") == "a|,b,c")
    #expect(vim("|a,b,c", "f,;") == "a,b|,c")
    #expect(vim("|a,b,c", "t,") == "|a,b,c")
    #expect(vim("|a,b,c", "t,;") == "a,|b,c")
    #expect(vim("a,b,|c", "F,") == "a,b|,c")
    #expect(vim("|a(b)c", "%") == "a(b|)c")
}

@Test func deleteOperator() {
    #expect(vim("|hello world", "dw") == "|world")
    #expect(vim("hello |world", "dw") == "hello| ")
    #expect(vim("|one two three", "2dw") == "|three")
    #expect(vim("|one two three", "d2w") == "|three")
    #expect(vim("ab|cdef", "d$") == "a|b")
    #expect(vim("ab|cdef", "D") == "a|b")
    #expect(vim("|abc", "x") == "|bc")
    #expect(vim("|abc", "3x") == "|")
    #expect(vim("a|bc", "X") == "|bc")
    #expect(vim("|a,b,c", "dt,") == "|,b,c")
    #expect(vim("|a,b,c", "df,") == "|b,c")
}

@Test func deleteLines() {
    #expect(vim("a\n|b\nc", "dd") == "a\n|c")
    #expect(vim("a\nb\n|c", "dd") == "a\n|b")
    #expect(vim("a\nb\n|c\n", "dd") == "a\n|b\n")
    #expect(vim("|a\nb\nc", "2dd") == "|c")
    #expect(vim("|a\nb\nc", "dj") == "|c")
    #expect(vim("a\nb\n|c", "dk") == "|a")
    #expect(vim("|  a\n  b", "dd") == "  |b")
}

@Test func yankAndPaste() {
    var clip: String?
    vim("|hello world", "yw") { clip = $0.clipboard }
    #expect(clip == "hello ")
    vim("a\n|b\nc", "yy") { clip = $0.clipboard }
    #expect(clip == "b\n")
    #expect(vim("|a\nc", "p", clipboard: "b\n") == "a\n|b\nc")
    #expect(vim("a\n|c", "P", clipboard: "b\n") == "a\n|b\nc")
    #expect(vim("a\n|c", "p", clipboard: "b\n") == "a\nc\n|b")
    #expect(vim("|ac", "p", clipboard: "b") == "a|bc")
    #expect(vim("|ac", "P", clipboard: "b") == "|bac")
    #expect(vim("a\n|b\nc", "ddp") == "a\nc\n|b")
    #expect(vim("|ab", "xp") == "b|a")
}

@Test func changeOperator() {
    #expect(vim("|hello world", "cwbye<esc>") == "by|e world")
    #expect(vim("|a b", "cwx<esc>") == "|x b")
    #expect(vim("hel|lo world", "ciwbye<esc>") == "by|e world")
    #expect(vim("  |abc\nx", "ccz<esc>") == "  |z\nx")
    #expect(vim("ab|cdef", "Cx<esc>") == "ab|x")
    #expect(vim("|abc", "sx<esc>") == "|xbc")
}

@Test func textObjects() {
    #expect(vim("say \"he|llo\" now", "di\"") == "say \"|\" now")
    #expect(vim("say \"he|llo\" now", "da\"") == "say |now")
    #expect(vim("f(a, |b)", "di(") == "f(|)")
    #expect(vim("f(a, |b)", "da(") == "|f")
    #expect(vim("x = [1, |2]", "ci]9<esc>") == "x = [|9]")
    #expect(vim("one |two three", "daw") == "one |three")
    #expect(vim("a\n\n|b\nc\n\nd", "dap") == "a\n\n|d")
    #expect(vim("a\n\n|b\nc\n\nd", "dip") == "a\n\n|\nd")
    #expect(vim("fn {\n    |x\n}", "di{") == "fn {\n|}")
}

@Test func insertCommands() {
    #expect(vim("|bc", "ia<esc>") == "|abc")
    #expect(vim("|ac", "ab<esc>") == "a|bc")
    #expect(vim("  |b", "Ia<esc>") == "  |ab")
    #expect(vim("|a", "Ab<esc>") == "a|b")
    #expect(vim("|a\nc", "ob<esc>") == "a\n|b\nc")
    #expect(vim("a\n|c", "Ob<esc>") == "a\n|b\nc")
    #expect(vim("|x", "3ia<esc>") == "aa|ax")
}

@Test func listContinuation() {
    #expect(vim("|- one", "o") == "- one\n- |")
    #expect(vim("|1. one", "o") == "1. one\n2. |")
    #expect(vim("|- [x] done", "o") == "- [x] done\n- [ ] |")
    #expect(vim("- one|", "a<cr>") == "- one\n- |")
    #expect(vim("- one\n- |", "a<cr>") == "- one\n|")
    #expect(vim("|> quote", "A<cr>") == "> quote\n> |")
    #expect(vim("  |code", "A<cr>") == "  code\n  |")
}

@Test func dotRepeat() {
    #expect(vim("|a b c d", "dw.") == "|c d")
    #expect(vim("|a b c", "cwx<esc>w.") == "x |x c")
    #expect(vim("|abcd", "x2.") == "|d")
    #expect(vim("|a\nb\nc", "Ax<esc>j.") == "ax\nb|x\nc")
    #expect(vim("|a\nb", "ddu.") == "|b")
}

@Test func undoAndRedo() {
    #expect(vim("|hello world", "dwu") == "|hello world")
    #expect(vim("|hello world", "dwu<c-r>") == "|world")
    #expect(vim("|a", "cwxyz<esc>u") == "|a")
    #expect(vim("|abc", "xxuu") == "|abc")
}

@Test func joinAndReplace() {
    #expect(vim("|a\n  b", "J") == "a| b")
    #expect(vim("|a\nb\nc", "3J") == "a b| c")
    #expect(vim("|abc", "rx") == "|xbc")
    #expect(vim("|abc", "2rx") == "x|xc")
    #expect(vim("|aBc", "~~~") == "Ab|C")
    #expect(vim("|abc def", "gUiw") == "|ABC def")
}

@Test func indent() {
    #expect(vim("|a\nb", ">>") == "    |a\nb")
    #expect(vim("|a\nb", ">j") == "    |a\n    b")
    #expect(vim("    |a", "<<") == "|a")
}

@Test func visualMode() {
    #expect(vim("|hello world", "vlld") == "|lo world")
    #expect(vim("hello |world", "vbd") == "|orld")
    #expect(vim("a\n|b\nc", "Vjd") == "|a")
    #expect(vim("|one two", "viwy$p") == "one twoon|e")
    #expect(vim("|abc", "vlU") == "|ABc")
    #expect(vim("|a\nb\nc", "VjJ") == "a| b\nc")
    #expect(vim("|abc", "vlcx<esc>") == "|xc")
    #expect(vim("|abc", "vlrx") == "|xxc")
    #expect(vim("|ab", "vlp", clipboard: "z") == "|z")
}

@Test func visualBlock() {
    #expect(vim("|abc\nabc\nabc", "<c-v>jjld") == "|c\nc\nc")
    #expect(vim("|abc\nabc", "<c-v>jI- <esc>") == "|- abc\n- abc")
    #expect(vim("|ab\na", "<c-v>j$A!<esc>") == "ab|!\na!")
    #expect(vim("|abc\nabc", "<c-v>jlcX<esc>") == "|Xc\nXc")
}

@Test func marks() {
    #expect(vim("|a\nb\nc", "majj'a") == "|a\nb\nc")
    #expect(vim("a|bc\nd", "mbj`b") == "a|bc\nd")
    #expect(vim("|x\na\nb\nc", "jmaggdd'a") == "|a\nb\nc")
    #expect(vim("|a\nb\nc\nd", "jjmaggd'a") == "|d")
}

@Test func search() {
    #expect(vim("|foo bar foo baz", "*") == "foo bar |foo baz")
    #expect(vim("|foo bar foo baz", "**") == "|foo bar foo baz")
    #expect(vim("foo bar |foo baz", "#") == "|foo bar foo baz")
    #expect(vim("|food foo", "*") == "|food foo")
    var shown = false
    vim("|a", "/") { shown = $0.findShown }
    #expect(shown)
    #expect(vim("|abc abc", "n") { _ in } == "|abc abc")
}

@Test func searchUsesTheFindBarText() {
    let host = FakeHost("one Two two", cursor: 0)
    let engine = VimEngine()
    engine.host = host
    host.searchString = "two"
    engine.handle(.char("n"))
    #expect(engine.cursor == 4)
    engine.handle(.char("n"))
    #expect(engine.cursor == 8)
    host.searchString = "Two"
    engine.handle(.char("n"))
    #expect(engine.cursor == 4)
}

@Test func clicksEnterVisualAndClampToTheLine() {
    let host = FakeHost("abc\ndef", cursor: 0)
    let engine = VimEngine()
    engine.host = host
    host.selection = [NSRange(location: 3, length: 0)]
    engine.selectionDidChange()
    #expect(engine.cursor == 2)
    host.selection = [NSRange(location: 4, length: 2)]
    engine.selectionDidChange()
    #expect(engine.mode == .visual(.character))
    #expect(engine.cursor == 5)
}

@Test func insertModeKeysPassThrough() {
    let engine = VimEngine()
    let host = FakeHost("", cursor: 0)
    engine.host = host
    engine.handle(.char("i"))
    #expect(engine.mode == .insert)
    #expect(!engine.handle(.char("x")))
    #expect(engine.handle(.escape))
    #expect(engine.mode == .normal)
}

@Test func ctrlWInInsertMode() {
    #expect(vim("|", "afoo bar<c-w><esc>") == "foo| ")
}
