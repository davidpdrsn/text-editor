@testable import EditorCore
import Foundation
import Testing

/// A host whose display lines are the text's lines, with a fake clipboard.
@MainActor
private final class FakeHost: VimSessionHost {
    let storage: NSMutableString
    var continuesLists = true
    var clipboard: String?
    var finds: [Bool] = []
    var changes = 0
    /// Every set of leap labels shown, in order.
    var leapLabels: [[LeapLabel]] = []

    init(_ text: String) {
        storage = NSMutableString(string: text)
    }

    var text: NSString { storage }

    func applyChange(in range: NSRange, with string: String) {
        storage.replaceCharacters(in: range, with: string)
        changes += 1
        events.append("change")
    }

    weak var session: VimSession?
    /// The cursor at each state change.
    var cursors: [Int] = []

    func vimStateDidChange() {
        if let session { cursors.append(session.cursor) }
    }

    func displayLineMove(from index: Int, by count: Int, x: Double) -> Int {
        let lines = storage.components(separatedBy: "\n")
        var line = storage.substring(to: index).components(separatedBy: "\n").count - 1
        line = min(max(line + count, 0), lines.count - 1)
        let start = lines.prefix(line).reduce(0) { $0 + ($1 as NSString).length + 1 }
        return start + min(Int(x), max((lines[line] as NSString).length - 1, 0))
    }

    func x(of index: Int) -> Double {
        let lineStart = storage.substring(to: index).components(separatedBy: "\n").last ?? ""
        return Double((lineStart as NSString).length)
    }

    func scroll(_ command: ScrollCommand, count: Int, cursor: Int) -> Int? { nil }

    func showFind(backward: Bool) { finds.append(backward) }

    var visibleRange: NSRange { NSRange(location: 0, length: storage.length) }

    func showLeapLabels(_ labels: [LeapLabel]) { leapLabels.append(labels) }

    /// Every flash, as the flashed text.
    var flashes: [[String]] = []

    /// Changes and flashes, in the order they came.
    var events: [String] = []

    func flash(_ ranges: [NSRange]) {
        flashes.append(ranges.map { storage.substring(with: $0) })
        events.append("flash")
    }

    /// Every completion menu shown, or nil when it was hidden, in order.
    var menus: [CompletionMenu?] = []

    func showCompletion(_ menu: CompletionMenu?) { menus.append(menu) }
}

private let nvim = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".deps/nvim/bin/nvim")

/// Starts a session on `text`, sends `keys` and returns the host after
/// Neovim is done.
@MainActor
private func run(_ text: String, _ keys: String...) async throws -> (FakeHost, VimSession) {
    try await run(FakeHost(text), keys)
}

/// Like `run`, with text on the clipboard.
@MainActor
private func clipboardRun(_ text: String, _ clipboard: String, _ keys: String...) async throws -> (FakeHost, VimSession) {
    let host = FakeHost(text)
    host.clipboard = clipboard
    return try await run(host, keys)
}

@MainActor
private func run(_ host: FakeHost, _ keys: [String]) async throws -> (FakeHost, VimSession) {
    let session = try VimSession(executable: nvim, host: host)
    for key in keys {
        session.input(key)
        await session.sync()
    }
    return (host, session)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct VimSessionTests {
    @Test func editsComeBackAsText() async throws {
        let (host, session) = try await run("hello world\nsecond line\n", "dw", "jx")
        #expect(host.storage == "world\necond line\n")
        #expect(session.mode == .normal)
        #expect(session.cursor == 6)
        session.stop()
    }

    @Test func dotRepeatsAChange() async throws {
        let (host, session) = try await run("one two three", "ciwONE<Esc>", "w.", "w.")
        #expect(host.storage == "ONE ONE ONE")
        session.stop()
    }

    @Test func undoAndRedo() async throws {
        let (host, session) = try await run("abc", "x", "x", "u")
        #expect(host.storage == "c" || host.storage == "bc")
        session.input("u")
        await session.sync()
        #expect(host.storage == "abc")
        session.input("<C-r>")
        await session.sync()
        #expect(host.storage == "bc")
        session.stop()
    }

    @Test func loadingIsNotUndoable() async throws {
        let (host, session) = try await run("keep me", "u")
        #expect(host.storage == "keep me")
        session.stop()
    }

    @Test func typingInInsertMode() async throws {
        let (host, session) = try await run("ab", "a")
        #expect(session.mode == .insert)
        session.type("<x>")
        await session.sync()
        #expect(host.storage == "a<x>b")
        #expect(session.cursor == 4)
        session.input("<Esc>")
        await session.sync()
        #expect(session.mode == .normal)
        #expect(session.cursor == 3)
        session.stop()
    }

    @Test func typingIntoAnEmptyText() async throws {
        let (host, session) = try await run("", "i", "askdjfk")
        #expect(host.storage == "askdjfk")
        #expect(session.cursor == 7)
        session.stop()
    }

    @Test func multibyteTextKeepsOffsetsRight() async throws {
        let (host, session) = try await run("héllo 🎉 wörld\nnext", "$")
        #expect(session.cursor == 13)
        session.input("bx")
        await session.sync()
        #expect(host.storage == "héllo 🎉 örld\nnext")
        session.input("0f🎉x")
        await session.sync()
        #expect(host.storage == "héllo  örld\nnext")
        #expect(session.cursor == 6)
        session.stop()
    }

    @Test func theFinalNewlineStays() async throws {
        let (host, session) = try await run("a\nb\n", "Gdd")
        #expect(host.storage == "a\n")
        session.input("ggdd")
        await session.sync()
        #expect(host.storage == "\n")
        session.stop()
        let (plain, other) = try await run("a\nb", "Gdd")
        #expect(plain.storage == "a")
        other.stop()
    }

    @Test func linewiseYankPastesALine() async throws {
        let (host, session) = try await run("first\nsecond", "yyjp")
        #expect(host.storage == "first\nsecond\nfirst")
        session.stop()
    }

    @Test func yanksAndDeletesLeaveTheClipboard() async throws {
        let (host, session) = try await run("one two", "yiwdw")
        #expect(host.clipboard == nil)
        session.stop()
    }

    @Test func thePlusRegisterIsTheClipboard() async throws {
        let (host, session) = try await clipboardRun("ab", "XY", "\"+p")
        #expect(host.storage == "aXYb")
        session.input("w\"+yiw")
        await session.sync()
        #expect(host.clipboard == "aXYb")
        session.stop()
    }

    @Test func cpCopiesAMotionToTheClipboard() async throws {
        let (host, session) = try await run("one two three", "yiwwcpiw")
        #expect(host.clipboard == "two")
        #expect(session.cursor == 4)
        // The unnamed register still has the yank.
        session.input("$p")
        await session.sync()
        #expect(host.storage == "one two threeone")
        session.stop()
    }

    @Test func cpLeavesDotRepeatingTheLastChange() async throws {
        let (host, session) = try await run("a b c", "xwcpiw.")
        #expect(host.clipboard == "b")
        #expect(host.storage == "  c")
        session.stop()
    }

    @Test func cpCopiesTheSelection() async throws {
        let (host, session) = try await run("one\ntwo\nthree", "jVjcp")
        #expect(host.clipboard == "two\nthree\n")
        #expect(session.mode == .normal)
        session.stop()
    }

    @Test func cPCopiesLines() async throws {
        let (host, session) = try await run("one\ntwo\nthree", "j2cP")
        #expect(host.clipboard == "two\nthree\n")
        session.stop()
    }

    @Test func cvReplacesAMotionWithTheClipboard() async throws {
        let (host, session) = try await clipboardRun("one two three", "XY", "wcviw")
        #expect(host.storage == "one XY three")
        session.input("w.")
        await session.sync()
        #expect(host.storage == "one XY XY")
        session.input("u")
        await session.sync()
        #expect(host.storage == "one XY three")
        session.stop()
    }

    @Test func cvReplacesLinesAndSelections() async throws {
        let (lines, linesSession) = try await clipboardRun("one\ntwo\nthree", "A\nB\n", "jcvj")
        #expect(lines.storage == "one\nA\nB")
        linesSession.stop()
        let (multibyte, multibyteSession) = try await clipboardRun("æøå tæ", "x\ny", "wvlcv")
        #expect(multibyte.storage == "æøå x\ny")
        multibyteSession.stop()
    }

    @Test func cVPutsTheClipboardOnANewLine() async throws {
        let (host, session) = try await clipboardRun("one\ntwo", "X\nY", "cV")
        #expect(host.storage == "one\nX\nY\ntwo")
        session.stop()
    }

    /// Runs `keys` on `text` and returns the text after.
    private func edited(_ text: String, _ keys: String) async throws -> String {
        let (host, session) = try await run(text, keys)
        session.stop()
        return host.storage as String
    }

    @Test func ysAddsSurroundings() async throws {
        #expect(try await edited("one two", "wysiw)") == "one (two)")
        #expect(try await edited("one two", "wysiw(") == "one ( two )")
        #expect(try await edited("one two", "ysiwb") == "(one) two")
        #expect(try await edited("one two", "ysiw*") == "*one* two")
        #expect(try await edited("one two", "ys$\"") == "\"one two\"")
        #expect(try await edited("one two", "ysiwa") == "<one> two")
        #expect(try await edited("one two", "ysiws") == " one two")
        // Letters and tags need what isn't there, so nothing happens.
        #expect(try await edited("one two", "ysiwx") == "one two")
        #expect(try await edited("one two", "ysiw<Esc>") == "one two")
        #expect(try await edited("æø å", "ysiw`") == "`æø` å")
    }

    @Test func ysRepeatsAndUndoes() async throws {
        let (host, session) = try await run("one two", "ysiw*W.")
        #expect(host.storage == "*one* *two*")
        session.input("u")
        await session.sync()
        #expect(host.storage == "*one* two")
        session.input("u")
        await session.sync()
        #expect(host.storage == "one two")
        session.stop()
    }

    @Test func yssAndSSurroundLinesAndSelections() async throws {
        #expect(try await edited("  one two  ", "yss]") == "  [one two]  ")
        #expect(try await edited("one\ntwo", "vjS)") == "(one\nt)wo")
        #expect(try await edited("  one\n  two\nend", "Vj$S{") == "  {\n  one\n  two\n  }\nend")
        #expect(try await edited("abc\nabc", "l<C-v>jS*") == "a*b*c\na*b*c")
    }

    @Test func dsDeletesSurroundings() async throws {
        #expect(try await edited("f(a, (b))", "fbds)") == "f(a, b)")
        #expect(try await edited("f(a, (b))", "fb2ds)") == "fa, (b)")
        #expect(try await edited("x ( a ) y", "fads(") == "x a y")
        #expect(try await edited("x ( a ) y", "fads)") == "x  a  y")
        #expect(try await edited("say \"hi there\" now", "fhds\"") == "say hi there now")
        #expect(try await edited("**bold** text", "fbds*") == "*bold* text")
        #expect(try await edited("<b>bold</b>", "fods(") == "<b>bold</b>")
        #expect(try await edited("<b>bold</b>", "fodst") == "bold")
        #expect(try await edited("{\n  a\n}", "jds}") == "\n  a\n")
    }

    @Test func dsRepeats() async throws {
        let (host, session) = try await run("**bold** text", "fbds*.")
        #expect(host.storage == "bold text")
        session.stop()
    }

    @Test func csChangesSurroundings() async throws {
        #expect(try await edited("say \"hi\" now", "fhcs\"'") == "say 'hi' now")
        #expect(try await edited("(a)", "lcs)]") == "[a]")
        #expect(try await edited("( a )", "facs()") == "(a)")
        #expect(try await edited("(a)", "lcs)[") == "[ a ]")
        #expect(try await edited("<em>a</em>", "facst*") == "*a*")
        // An unknown replacement changes nothing.
        #expect(try await edited("(a)", "lcs)x") == "(a)")
        let (host, session) = try await run("'a' 'b'", "lcs'\"fb.")
        #expect(host.storage == "\"a\" \"b\"")
        session.stop()
    }

    @Test func gDotRepeatsOnEachLine() async throws {
        #expect(try await edited("a1\nb2\nc3\nd4", "xjg.j") == "1\n2\n3\nd4")
        #expect(try await edited("a1\nb2\nc3\nd4", "A;<Esc>jVj.") == "a1;\nb2;\nc3;\nd4")
        // Esc instead of a motion does nothing, and the registers stay.
        let (host, session) = try await run("a1\nb2", "yiwjxg.<Esc>p")
        #expect(host.storage == "a1\n2b")
        session.stop()
    }

    // "ab x ab y ab z ab": the pairs start at 0, 5, 10 and 15.
    private let pairs = "ab x ab y ab z ab"

    @Test func leapJumpsToTheNearestAndLabelsTheRest() async throws {
        // A leap waiting for a label would read the keys sync sends, so
        // every leap here ends before a sync.
        let (host, session) = try await run(pairs, "sab<Esc>")
        #expect(session.cursor == 5)
        #expect(host.leapLabels.dropLast().last == [LeapLabel(offset: 10, label: "s"), LeapLabel(offset: 15, label: "f")])
        #expect(host.leapLabels.last == [])
        session.stop()
        let (labeled, other) = try await run(pairs, "sabf")
        #expect(other.cursor == 15)
        #expect(labeled.leapLabels.last == [])
        other.stop()
    }

    @Test func aKeyAfterTheJumpIsACommand() async throws {
        let (host, session) = try await run(pairs, "sabx")
        #expect(host.storage == "ab x b y ab z ab")
        session.stop()
        let (_, escaped) = try await run(pairs, "sab<Esc>")
        #expect(escaped.cursor == 5)
        escaped.stop()
    }

    @Test func leapBackwardAndBothWays() async throws {
        let (_, backward) = try await run(pairs, "$Sab<Esc>")
        #expect(backward.cursor == 15)
        backward.stop()
        let (_, both) = try await run(pairs, "fygsab<Esc>")
        #expect(both.cursor == 10)
        both.stop()
    }

    @Test func enterMovesOnAndRepeatsTheSearch() async throws {
        let (host, session) = try await run(pairs, "sab<CR><Esc>")
        defer { withExtendedLifetime(host) {} }
        #expect(session.cursor == 10)
        session.input("s<CR>")
        await session.sync()
        #expect(session.cursor == 15)
        session.stop()
        let (_, shortcut) = try await run("one two", "st<CR>")
        #expect(shortcut.cursor == 4)
        shortcut.stop()
    }

    @Test func leapMatchesTheEndOfALineAndIgnoresCase() async throws {
        let (_, end) = try await run("one\ntwo", "se ")
        #expect(end.cursor == 2)
        end.stop()
        let (_, lower) = try await run("x AB", "sab")
        #expect(lower.cursor == 2)
        lower.stop()
        let (_, upper) = try await run("x ab", "sAb")
        #expect(upper.cursor == 0)
        upper.stop()
    }

    @Test func leapPreviewsLabelsAfterTheFirstCharacter() async throws {
        let (host, session) = try await run("ab ac ab ac", "sa<Esc>")
        // The ac pairs: the nearest gets no label, since leap would jump
        // there. The single ab after the cursor needs none.
        #expect(host.leapLabels.first == [LeapLabel(offset: 9, label: "s")])
        #expect(session.cursor == 0)
        session.stop()
    }

    @Test func leapSwitchesGroups() async throws {
        let text = String(repeating: "ab ", count: 60)
        let (host, session) = try await run(text, "sab s")
        // More targets than safe labels: no jump, and labels in groups.
        let first = host.leapLabels[host.leapLabels.count - 3]
        #expect(first.count == 59)
        #expect(first.filter { $0.label == nil }.count == 5)
        #expect(session.cursor == 165)
        session.stop()
    }

    @Test func leapIsAnInclusiveMotionThatRepeats() async throws {
        let (host, session) = try await run(pairs, "gUsabs")
        #expect(host.storage == "AB X Ab y ab z ab")
        session.input("fy.")
        await session.sync()
        #expect(host.storage == "AB X Ab Y Ab z ab")
        session.stop()
    }

    @Test func yanksFlashAndLeaveTheCursor() async throws {
        let (host, session) = try await run("one two three\nfour five", "wlyiw")
        #expect(host.flashes == [["two"]])
        #expect(session.cursor == 5)
        session.input("yy")
        await session.sync()
        #expect(host.flashes.last == ["one two three"])
        session.input("vjy")
        await session.sync()
        #expect(host.flashes.last == ["wo three", "four f"])
        #expect(session.cursor == 19)
        #expect(session.mode == .normal)
        session.input("gg0<C-v>jly")
        await session.sync()
        #expect(host.flashes.last == ["on", "fo"])
        session.input("gg\"a2yy")
        await session.sync()
        #expect(host.flashes.last == ["one two three", "four five"])
        session.stop()
    }

    @Test func yanksAndCopiesKeepTheCursor() async throws {
        let text = "one\n\nalpha beta gamma\ndelta epsilon\nzeta eta\n\nlast line"
        // 3G6| puts the cursor at offset 10, on line 3.
        for keys in [
            "yiw", "yap", "yb", "ygg", "yG", "y{", "yk", "yae", "yie", "\"ayb", "\"+yap",
            "cpiw", "cpap", "cpb", "cpgg", "cpae", "2cP", "cp<Esc>", "y<Esc>",
        ] {
            let (host, session) = try await run(text, "3G6|", keys)
            #expect(session.cursor == 10, "\(keys)")
            withExtendedLifetime(host) { session.stop() }
        }
    }

    @Test func yanksSendOnlyTheCursorTheyEndWith() async throws {
        // A cursor from the middle of a yank, such as the start of the
        // text in yae, would scroll the view there.
        let text = "one\n\nalpha beta gamma\ndelta epsilon\nzeta eta\n\nlast line"
        for keys in ["yae", "yap", "cpae", "y<Esc>"] {
            let (host, session) = try await run(text, "3G6|")
            host.session = session
            host.cursors = []
            session.input(keys)
            await session.sync()
            #expect(host.cursors.allSatisfy { $0 == 10 }, "\(keys): \(host.cursors)")
            session.stop()
        }
    }

    @Test func cpFlashesAndChangesDoNot() async throws {
        let (host, session) = try await run("æø two\nthree\nfour", "cpiwdwx")
        #expect(host.flashes == [["æø"]])
        session.input("jA!<Esc>jg.k")
        await session.sync()
        #expect(host.flashes.count == 1)
        session.stop()
    }

    @Test func putsFlashAndRepeat() async throws {
        let (host, session) = try await run("one two\nthree", "yiwP")
        // The text comes before the flash of it.
        #expect(host.events == ["flash", "change", "flash"])
        #expect(host.flashes.last == ["one"])
        #expect(host.storage == "oneone two\nthree")
        session.input("jyy2p")
        await session.sync()
        #expect(host.flashes.last == ["three", "three"])
        session.input(".")
        await session.sync()
        #expect(host.storage == "oneone two\nthree\nthree\nthree\nthree\nthree")
        session.input("ggwviwp")
        await session.sync()
        #expect(host.flashes.last == ["three"])
        session.stop()
    }

    @Test func clipboardPutsFlash() async throws {
        let (host, session) = try await clipboardRun("one two", "XY", "wcviw")
        #expect(host.flashes.last == ["XY"])
        session.input("cV")
        await session.sync()
        #expect(host.flashes.last == ["XY"])
        #expect(host.storage == "one XY\nXY")
        session.paste("ab")
        await session.sync()
        #expect(host.flashes.last == ["ab"])
        session.stop()
    }

    @Test func entireTextObjects() async throws {
        let (host, session) = try await run("\none\n\ntwo\n\n", "jjcpie")
        #expect(host.clipboard == "one\n\ntwo\n")
        session.input("dae")
        await session.sync()
        #expect(host.storage == "\n")
        session.input("u")
        await session.sync()
        session.input("vjjaecp")
        await session.sync()
        #expect(host.clipboard == "\none\n\ntwo\n\n")
        session.stop()
    }

    @Test func visualModesSelect() async throws {
        let (host, session) = try await run("abc def\nghi jkl\nmno", "lvl")
        #expect(session.mode == .visual(.character))
        #expect(session.selection == [NSRange(location: 1, length: 2)])
        session.input("<Esc>Vj")
        await session.sync()
        #expect(session.selection == [NSRange(location: 0, length: 16)])
        session.input("<Esc>gg0l<C-v>jl")
        await session.sync()
        #expect(session.mode == .visual(.block))
        #expect(session.selection == [NSRange(location: 1, length: 2), NSRange(location: 9, length: 2)])
        session.input("d")
        await session.sync()
        #expect(host.storage == "a def\ng jkl\nmno")
        session.stop()
    }

    @Test func jAndKAskTheHostForDisplayLines() async throws {
        let (host, session) = try await run("abcdef\nab\nabcdef", "$j")
        #expect(session.cursor == 8)
        // The column carries over the short line.
        session.input("j")
        await session.sync()
        #expect(session.cursor == 15)
        #expect(host.storage == "abcdef\nab\nabcdef")
        session.stop()
    }

    @Test func enterContinuesLists() async throws {
        let (host, session) = try await run("- item", "A<CR>next<Esc>")
        #expect(host.storage == "- item\n- next")
        session.input("A<CR><CR>")
        await session.sync()
        #expect(host.storage == "- item\n- next\n")
        session.stop()
        let (numbered, other) = try await run("  1. one\n", "A<CR>two<Esc>")
        #expect(numbered.storage == "  1. one\n  2. two\n")
        other.input("o<Esc>")
        await other.sync()
        other.stop()
        let (tasks, third) = try await run("- [x] done", "A<CR>todo<Esc>")
        #expect(tasks.storage == "- [x] done\n- [ ] todo")
        third.stop()
    }

    @Test func enterKeepsIndentationOutsideLists() async throws {
        let (host, session) = try await run("    code", "A<CR>more<Esc>")
        #expect(host.storage == "    code\n    more")
        session.stop()
    }

    @Test func dotRepeatsAListContinuation() async throws {
        let (host, session) = try await run("- a", "A<CR>b<Esc>", ".")
        #expect(host.storage == "- a\n- b\n- b")
        session.stop()
    }

    @Test func editsFromOutsideGoThroughNeovim() async throws {
        let (host, session) = try await run("- [ ] task\nnext")
        session.replace(NSRange(location: 3, length: 1), with: "x")
        await session.sync()
        #expect(host.storage == "- [x] task\nnext")
        session.input("u")
        await session.sync()
        #expect(host.storage == "- [ ] task\nnext")
        session.stop()
    }

    @Test func replacingSeveralRangesUndoesAsOne() async throws {
        let (host, session) = try await run("a cat, a cat\nand a cat")
        session.replace([
            (NSRange(location: 2, length: 3), "dog"), (NSRange(location: 19, length: 3), "dog"),
            (NSRange(location: 9, length: 3), "dog"),
        ])
        await session.sync()
        #expect(host.storage == "a dog, a dog\nand a dog")
        session.input("u")
        await session.sync()
        #expect(host.storage == "a cat, a cat\nand a cat")
        session.stop()
    }

    @Test func clicksMoveTheCursorAndSelect() async throws {
        let (host, session) = try await run("abc def\nghi")
        defer { withExtendedLifetime(host) {} }
        session.moveCursor(to: 9)
        await session.sync()
        #expect(session.cursor == 9)
        session.select(NSRange(location: 4, length: 3))
        await session.sync()
        #expect(session.mode == .visual(.character))
        #expect(session.selection == [NSRange(location: 4, length: 3)])
        session.moveCursor(to: 1)
        await session.sync()
        #expect(session.mode == .normal)
        #expect(session.cursor == 1)
        session.stop()
    }

    @Test func aClickInTheMiddleOfACommandWaitsForIt() async throws {
        let (host, session) = try await run("one\ntwo\nthree", "G")
        // After g, Neovim answers no requests until the next key.
        session.input("g")
        session.moveCursor(to: 5)
        session.input("g")
        await session.sync()
        #expect(session.cursor == 5)
        #expect(host.storage == "one\ntwo\nthree")
        session.stop()
    }

    @Test func slashOpensFindAndTheSearchRepeats() async throws {
        let (host, session) = try await run("a cat, a cat, a dog", "/")
        #expect(host.finds == [false])
        session.setSearch("cat", forward: true)
        // Neovim reads keys before requests sent earlier. A person leaves the
        // find bar before pressing n.
        await session.sync()
        session.input("n")
        await session.sync()
        #expect(session.cursor == 2)
        session.input("n")
        await session.sync()
        #expect(session.cursor == 9)
        session.input("N")
        await session.sync()
        #expect(session.cursor == 2)
        session.stop()
    }

    @Test func colonDoesNothing() async throws {
        let (host, session) = try await run("text", ":", "x")
        #expect(session.mode == .normal)
        #expect(host.storage == "ext")
        session.stop()
    }

    @Test func typingShowsMatchingWords() async throws {
        let text = "highlight = 1\nhide_cursor = true\n"
        let (host, session) = try await run(text, "Gohi")
        let menu = try #require(host.menus.last ?? nil)
        #expect(menu.start == (text as NSString).length)
        #expect(menu.items.map(\.word) == ["highlight", "hide_cursor"])
        #expect(menu.items.map(\.matched) == [[0, 1], [0, 1]])
        #expect(menu.selected == nil)
        session.stop()
    }

    @Test func fuzzyMatchesSkipCharacters() async throws {
        let (host, session) = try await run("hide_cursor highlight\n", "Gohdc")
        let menu = try #require(host.menus.last ?? nil)
        #expect(menu.items.map(\.word) == ["hide_cursor"])
        #expect(menu.items.first?.matched == [0, 2, 5])
        session.stop()
    }

    @Test func controlNSelectsAndControlYAccepts() async throws {
        let (host, session) = try await run("highlight = 1\nhide_cursor = true\n", "Gohi", "<C-n>")
        let menu = try #require(host.menus.last ?? nil)
        #expect(menu.selected == 0)
        // What was typed still matches, though the text has the selection.
        #expect(menu.items.map(\.matched) == [[0, 1], [0, 1]])
        #expect(host.storage == "highlight = 1\nhide_cursor = true\nhighlight\n")
        session.input("<C-n>")
        await session.sync()
        #expect((host.menus.last ?? nil)?.selected == 1)
        session.input("<C-p>")
        await session.sync()
        #expect((host.menus.last ?? nil)?.selected == 0)
        session.input("<C-y>")
        await session.sync()
        #expect(host.menus.last == .some(nil))
        #expect(host.storage == "highlight = 1\nhide_cursor = true\nhighlight\n")
        #expect(session.mode == .insert)
        session.stop()
    }

    @Test func escapeHidesTheMenu() async throws {
        let (host, session) = try await run("highlight\n", "Gohi", "<Esc>")
        #expect(host.menus.last == .some(nil))
        #expect(host.storage == "highlight\nhi\n")
        session.stop()
    }

    @Test func aClickEndsCompletion() async throws {
        let (host, session) = try await run("highlight\n", "Gohi", "<C-n>")
        session.moveCursor(to: 0)
        await session.sync()
        #expect(host.menus.last == .some(nil))
        #expect(host.storage == "highlight\nhighlight\n")
        #expect(session.cursor == 0)
        #expect(session.mode == .insert)
        session.stop()
    }

    @Test func controlNWithoutAMenuMovesByDisplayLine() async throws {
        let (host, session) = try await run("abc\ndef\nghi", "a<C-n>")
        #expect(session.cursor == 5)
        session.input("<C-p>")
        await session.sync()
        #expect(session.cursor == 1)
        session.input("<Down>")
        await session.sync()
        #expect(session.cursor == 5)
        #expect(host.menus.isEmpty)
        session.stop()
    }

    @Test func pasteInsertsInInsertMode() async throws {
        let (host, session) = try await run("ab", "a")
        session.paste("XY\nZ")
        await session.sync()
        #expect(host.storage == "aXY\nZb")
        #expect(session.mode == .insert)
        session.stop()
    }
}

@Test func keysTranslateToNeovimNotation() {
    #expect(VimKeys.notation(keyCode: 0, characters: "a", bareCharacters: "a", modifiers: []) == "a")
    #expect(VimKeys.notation(keyCode: 0, characters: "<", bareCharacters: "<", modifiers: [.shift]) == "<lt>")
    #expect(VimKeys.notation(keyCode: 53, characters: "\u{1b}", bareCharacters: "\u{1b}", modifiers: []) == "<Esc>")
    #expect(VimKeys.notation(keyCode: 9, characters: "\u{16}", bareCharacters: "v", modifiers: [.control]) == "<C-v>")
    #expect(VimKeys.notation(keyCode: 48, characters: "\t", bareCharacters: "\t", modifiers: [.shift]) == "<S-Tab>")
    #expect(VimKeys.notation(keyCode: 0, characters: "å", bareCharacters: "a", modifiers: [.option]) == "å")
}
