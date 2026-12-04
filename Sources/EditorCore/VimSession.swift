import Foundation

/// Neovim's mode, as far as the editor draws it.
public enum VimMode: Equatable, Sendable {
    case normal
    case operatorPending
    case insert
    case replace
    case visual(Visual)
    /// Neovim's command line, which the editor doesn't show. Insert mode's
    /// Ctrl-O can still get there.
    case other

    public enum Visual: Equatable, Sendable {
        case character, line, block
    }

    init(neovim mode: String) {
        switch mode.first {
        case "n": self = mode.hasPrefix("no") ? .operatorPending : .normal
        case "i": self = .insert
        case "R": self = .replace
        case "v", "s": self = .visual(.character)
        case "V", "S": self = .visual(.line)
        case "\u{16}", "\u{13}": self = .visual(.block)
        default: self = .other
        }
    }
}

/// What the session needs from the editor that shows its text.
@MainActor
public protocol VimSessionHost: AnyObject {
    /// The text, which mirrors Neovim's buffer.
    var text: NSString { get }
    /// Applies a change Neovim made to its buffer.
    func applyChange(in range: NSRange, with string: String)
    /// The mode, cursor or selection changed.
    func vimStateDidChange()
    /// The character `count` display lines below `index`, or above for a
    /// negative count, nearest to `x`.
    func displayLineMove(from index: Int, by count: Int, x: Double) -> Int
    /// Where `index` is drawn, from the left edge of the text.
    func x(of index: Int) -> Double
    /// Scrolls the view. Returns where the cursor goes, or nil to leave it.
    func scroll(_ command: ScrollCommand, count: Int, cursor: Int) -> Int?
    /// Opens the find bar, for / and ?.
    func showFind(backward: Bool)
    /// The characters in view.
    var visibleRange: NSRange { get }
    /// Shows leap's labels over the text, or none.
    func showLeapLabels(_ labels: [LeapLabel])
    /// Flashes text that was yanked or put.
    func flash(_ ranges: [NSRange])
    /// Shows the completion menu, or hides it.
    func showCompletion(_ menu: CompletionMenu?)
    /// Whether Enter continues markdown lists.
    var continuesLists: Bool { get }
    var clipboard: String? { get set }
}

/// A target of a leap jump, labeled with the key that jumps there, or
/// without a label when it's in another group of targets.
public struct LeapLabel: Equatable, Sendable {
    public let offset: Int
    public let label: Character?

    public init(offset: Int, label: Character?) {
        self.offset = offset
        self.label = label
    }
}

/// The words insert mode offers to complete the word being typed, as
/// Neovim finds and sorts them.
public struct CompletionMenu: Equatable, Sendable {
    /// Where the word being completed starts.
    public let start: Int
    public let items: [Item]
    /// The selected item, which is in the text in place of what was typed,
    /// or nil while the text has what was typed.
    public let selected: Int?

    public init(start: Int, items: [Item], selected: Int?) {
        self.start = start
        self.items = items
        self.selected = selected
    }

    public struct Item: Equatable, Sendable {
        public let word: String
        /// The characters of `word` that match what was typed, as UTF-16
        /// offsets of their starts.
        public let matched: [Int]

        public init(word: String, matched: [Int]) {
            self.word = word
            self.matched = matched
        }

        /// Neovim gives the matched characters as indices of code points.
        init(word: String, matchedCodePoints: [Int]) {
            var offsets: [Int] = []
            var offset = 0
            for scalar in word.unicodeScalars {
                offsets.append(offset)
                offset += scalar.utf16.count
            }
            self.init(word: word, matched: matchedCodePoints.filter(offsets.indices.contains).map { offsets[$0] })
        }
    }
}

public enum ScrollCommand: String, Sendable {
    case halfPageDown, halfPageUp, pageDown, pageUp, lineDown, lineUp
    case center, top, bottom
    case screenTop, screenMiddle, screenBottom
}

/// Runs the vim bindings in an embedded Neovim. Neovim owns the text: keys
/// go to it, and its buffer changes come back and are applied to the host's
/// text. Edits made outside vim, such as a click on a checkbox, also go to
/// Neovim, which sends them back as changes. So the host's text and the
/// buffer never disagree.
@MainActor
public final class VimSession {
    public private(set) var mode: VimMode = .normal
    /// Where the cursor is, as an offset into the text.
    public private(set) var cursor = 0
    /// The selected ranges in visual mode, one per line in visual block mode.
    public private(set) var selection: [NSRange] = []
    /// Neovim exited, so keys do nothing.
    public private(set) var hasExited = false

    private let client: NvimClient
    private weak var host: VimSessionHost?
    private var buffer: BufferText
    private var cachedIndex: LineIndex?
    /// The last display line move, so moving on keeps the column.
    private var goal: (index: Int, x: Double)?

    /// The clipboard's text and register type the last time vim set it, so
    /// a line yanked with `yy` pastes as a line.
    private static var clipboardType: (text: String, type: String)?

    public init(executable: URL, host: VimSessionHost) throws {
        self.host = host
        let (lines, buffer) = BufferText.split(host.text as String)
        self.buffer = buffer
        client = try NvimClient(executable: executable, queue: .main)
        client.onNotification = { [weak self] method, params in
            MainActor.assumeIsolated { self?.notification(method, params) }
        }
        client.onRequest = { [weak self] method, params in
            MainActor.assumeIsolated { self?.request(method, params) ?? .null }
        }
        client.onExit = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hasExited = true
                for ping in self.pings.values { ping.resume() }
                self.pings = [:]
            }
        }
        send("nvim_exec_lua", [.string(nvimSetup), .array([.array(lines.map(MessagePackValue.string))])])
        send("nvim_exec_lua", [.string(nvimCommands), []]) { [weak self] in self?.setupDidFinish() }
    }

    /// Neovim reads keys as soon as they arrive, before it runs requests
    /// sent earlier. So keys wait until the setup has run.
    private var keysBeforeSetup: String? = ""

    private func setupDidFinish() {
        guard let keys = keysBeforeSetup else { return }
        keysBeforeSetup = nil
        if !keys.isEmpty {
            input(keys)
        }
    }

    public func stop() {
        client.stop()
    }

    /// The host changed its text without Neovim, such as while composing
    /// a character, and changes it back before Neovim sends more.
    public func hostTextDidChange() {
        cachedIndex = nil
    }

    /// Waits until Neovim has handled everything sent so far and the
    /// session has applied what it sent back. Not in the middle of a
    /// command, such as after `g`, where Neovim waits for the next key.
    public func sync() async {
        while unanswered > 0, !hasExited {
            try? await Task.sleep(for: .milliseconds(1))
        }
        // A request isn't enough: Neovim answers requests while a mapping
        // waits on the app, and before keys that mappings feed. A key goes
        // after all of them, and <Cmd> runs it without changing the mode.
        guard !hasExited else { return }
        pingCount += 1
        let id = pingCount
        await withCheckedContinuation { continuation in
            pings[id] = continuation
            client.notify("nvim_input", [.string("<Cmd>lua TextEditor.ping(\(id))<CR>")])
        }
    }

    private var pingCount = 0
    private var pings: [Int: CheckedContinuation<Void, Never>] = [:]

    // MARK: Input

    /// Sends keys in Neovim's notation, such as `dw` or `<Esc>`.
    public func input(_ keys: String) {
        guard !hasExited else { return }
        if keysBeforeSetup != nil {
            keysBeforeSetup! += keys
            return
        }
        client.notify("nvim_input", [.string(keys)])
    }

    /// Types text literally.
    public func type(_ text: String) {
        input(VimKeys.escape(text))
    }

    /// Pastes text the way Neovim pastes from a terminal: at the cursor in
    /// insert mode, after it in normal mode, over the selection in visual.
    public func paste(_ text: String) {
        send("nvim_paste", [.string(text), false, -1])
        send("nvim_exec_lua", ["TextEditor.flash('v')", []])
    }

    /// Moves the cursor, leaving visual mode.
    public func moveCursor(to offset: Int) {
        let (line, column) = index.position(of: offset)
        send("nvim_exec_lua", ["TextEditor.select(...)", [.int(Int64(line)), .int(Int64(column))]])
    }

    /// Selects `range` in visual mode, or moves the cursor when it's empty.
    public func select(_ range: NSRange) {
        guard range.length > 0 else { return moveCursor(to: range.location) }
        guard let text = host?.text, NSMaxRange(range) <= text.length else { return }
        let start = index.position(of: range.location)
        // Visual mode includes the character under the cursor.
        let last = text.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1).location
        let end = index.position(of: last)
        send("nvim_exec_lua", [
            "TextEditor.select(...)",
            [.int(Int64(start.line)), .int(Int64(start.byteColumn)), .int(Int64(end.line)), .int(Int64(end.byteColumn))],
        ])
    }

    /// Replaces text in the buffer, for edits made outside vim, such as
    /// find and replace. The ranges are in the text as it is now and must
    /// not overlap. The edits undo together.
    public func replace(_ edits: [(range: NSRange, string: String)]) {
        // Last first, so each range is still where it was.
        let edits = edits.sorted { $0.range.location > $1.range.location }.map { edit -> MessagePackValue in
            let start = index.position(of: edit.range.location)
            let end = index.position(of: NSMaxRange(edit.range))
            let lines = edit.string.components(separatedBy: "\n").map(MessagePackValue.string)
            return [
                .int(Int64(start.line)), .int(Int64(start.byteColumn)), .int(Int64(end.line)),
                .int(Int64(end.byteColumn)), .array(lines),
            ]
        }
        guard !edits.isEmpty else { return }
        send("nvim_exec_lua", [
            """
            for _, e in ipairs(...) do
              vim.api.nvim_buf_set_text(0, e[1], e[2], e[3], e[4], e[5])
            end
            """,
            [.array(edits)],
        ])
    }

    public func replace(_ range: NSRange, with string: String) {
        replace([(range, string)])
    }

    /// Makes `string` the search that n and N repeat, matched literally.
    public func setSearch(_ string: String, forward: Bool) {
        let escaped = string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
        send("nvim_exec_lua", ["TextEditor.search(...)", [.string("\\V" + escaped), .bool(forward)]])
    }

    /// Requests Neovim hasn't answered yet. In the middle of a command,
    /// such as after `g`, Neovim answers none until the next key, so keys
    /// never wait for requests.
    private var unanswered = 0

    /// Sends a request now, after everything sent before it, and logs a
    /// failure.
    private func send(_ method: String, _ params: [MessagePackValue], then: (@MainActor () -> Void)? = nil) {
        guard !hasExited else { return }
        unanswered += 1
        client.send(method, params) { [weak self] result in
            if case .failure(let error) = result {
                NSLog("Text Editor: %@ failed: %@", method, "\(error)")
            }
            MainActor.assumeIsolated {
                self?.unanswered -= 1
                then?()
            }
        }
    }

    // MARK: From Neovim

    private var index: LineIndex {
        if let cachedIndex { return cachedIndex }
        let index = LineIndex(host?.text ?? "", buffer: buffer)
        cachedIndex = index
        return index
    }

    private func notification(_ method: String, _ params: [MessagePackValue]) {
        switch method {
        case "state":
            // The changes and the cursor after them come together, so the
            // host never shows the new text with the old cursor.
            applyChanges(params.first?.arrayValue ?? [])
            updateState(Array(params.dropFirst()))
        case "ping":
            if let id = params.first?.intValue {
                pings.removeValue(forKey: id)?.resume()
            }
        case "find":
            host?.showFind(backward: params.first?.boolValue ?? false)
        case "flash":
            let ranges = (params.first?.arrayValue ?? []).compactMap { item -> NSRange? in
                guard let item = item.arrayValue?.compactMap(\.intValue), item.count == 3 else { return nil }
                let start = index.offset(line: item[0], byteColumn: item[1])
                return NSRange(location: start, length: index.offset(line: item[0], byteColumn: item[2]) - start)
            }
            host?.flash(ranges)
        case "leap":
            let labels = (params.first?.arrayValue ?? []).compactMap { item -> LeapLabel? in
                guard let item = item.arrayValue, item.count == 3, let row = item[0].intValue,
                    let column = item[1].intValue, let label = item[2].stringValue
                else { return nil }
                return LeapLabel(offset: index.offset(line: row, byteColumn: column), label: label.first)
            }
            host?.showLeapLabels(labels)
        case "completion":
            host?.showCompletion(completionMenu(params))
        case "clipboard_set":
            let lines = params.first?.arrayValue?.compactMap(\.stringValue) ?? []
            let type = params.count > 1 ? params[1].stringValue ?? "v" : "v"
            // Neovim ends a linewise register's lines with an empty one, so
            // the text ends with a newline.
            let text = lines.joined(separator: "\n")
            host?.clipboard = text
            Self.clipboardType = (text, type)
        default:
            break
        }
    }

    private func request(_ method: String, _ params: [MessagePackValue]) -> MessagePackValue {
        guard let host else { return .null }
        let ints = params.compactMap(\.intValue)
        switch method {
        case "display_line":
            guard ints.count == 3 else { return .null }
            let from = index.offset(line: ints[0], byteColumn: ints[1])
            let x = goal?.index == from ? goal!.x : host.x(of: from)
            let target = host.displayLineMove(from: from, by: ints[2], x: x)
            goal = (target, x)
            return position(target)
        case "scroll":
            guard let command = params.first?.stringValue.flatMap(ScrollCommand.init), ints.count == 3 else {
                return .null
            }
            let from = index.offset(line: ints[1], byteColumn: ints[2])
            return host.scroll(command, count: ints[0], cursor: from).map(position) ?? .null
        case "visible_lines":
            let range = host.visibleRange
            let first = index.position(of: range.location).line
            let last = index.position(of: max(NSMaxRange(range) - 1, range.location)).line
            return [.int(Int64(first)), .int(Int64(last))]
        case "list_continuation":
            guard host.continuesLists, let line = params.first?.stringValue, ints.count == 1,
                let list = ListContinuation(line: line)
            else { return .null }
            let before = String(decoding: line.utf8.prefix(ints[0]), as: UTF8.self)
            guard before.utf16.count >= list.prefixLength else { return .null }
            let prefix = (line as NSString).substring(to: list.prefixLength)
            return .map([
                ("empty", .bool(list.isEmpty)), ("prefix", .int(Int64(prefix.utf8.count))), ("text", .string(list.next)),
            ])
        case "clipboard_get":
            let text = host.clipboard ?? ""
            let type = Self.clipboardType?.text == text ? Self.clipboardType!.type : "v"
            var lines = text.components(separatedBy: "\n")
            if type == "V", lines.last == "" {
                lines.removeLast()
            }
            return .array([.array(lines.map(MessagePackValue.string)), .string(type)])
        default:
            return .null
        }
    }

    /// The menu from the start's line and byte column, the items as each
    /// word and its matched characters, and the selected item's index, or
    /// nil when there is no menu.
    private func completionMenu(_ params: [MessagePackValue]) -> CompletionMenu? {
        guard params.count == 4, let line = params[0].intValue, let column = params[1].intValue,
            let items = params[2].arrayValue, let selected = params[3].intValue
        else { return nil }
        return CompletionMenu(
            start: index.offset(line: line, byteColumn: column),
            items: items.compactMap { item in
                guard let item = item.arrayValue, item.count == 2, let word = item[0].stringValue else { return nil }
                return CompletionMenu.Item(word: word, matchedCodePoints: item[1].arrayValue?.compactMap(\.intValue) ?? [])
            },
            selected: selected >= 0 ? selected : nil)
    }

    private func position(_ offset: Int) -> MessagePackValue {
        let (line, column) = index.position(of: offset)
        return [.int(Int64(line)), .int(Int64(column))]
    }

    /// Each change is the lines first..<last that became new lines.
    private func applyChanges(_ changes: [MessagePackValue]) {
        for change in changes {
            guard let change = change.arrayValue, change.count == 3, let first = change[0].intValue,
                let last = change[1].intValue, let lines = change[2].arrayValue, let host
            else { continue }
            let edit = buffer.edit(
                replacingLines: first, last, with: lines.compactMap(\.stringValue), in: host.text, index: index)
            cachedIndex = nil
            host.applyChange(in: edit.range, with: edit.replacement)
        }
    }

    private func updateState(_ params: [MessagePackValue]) {
        guard params.count >= 6, let name = params[0].stringValue else { return }
        let ints = params[1...4].compactMap(\.intValue)
        guard ints.count == 4, let host else { return }
        let toLineEnd = params[5].boolValue ?? false
        let index = index
        mode = VimMode(neovim: name)
        cursor = index.offset(line: ints[0], byteColumn: ints[1])
        let anchor = index.offset(line: ints[2], byteColumn: ints[3])
        if goal?.index != cursor {
            goal = nil
        }
        let text = host.text
        switch mode {
        case .visual(.character):
            let start = min(cursor, anchor)
            let last = max(cursor, anchor)
            // The selection includes the last character, or the newline
            // when it's at the end of a line.
            let end = last < text.length ? NSMaxRange(text.rangeOfComposedCharacterSequence(at: last)) : last
            selection = [NSRange(location: start, length: end - start)]
        case .visual(.line):
            let first = min(ints[0], ints[2])
            let last = max(ints[0], ints[2])
            let start = index.start(of: first)
            let end = last + 1 < index.lineCount ? index.start(of: last + 1) : text.length
            selection = [NSRange(location: start, length: end - start)]
        case .visual(.block):
            let left = min(index.characterColumn(of: cursor), index.characterColumn(of: anchor))
            let right = max(index.characterColumn(of: cursor), index.characterColumn(of: anchor))
            selection = (min(ints[0], ints[2])...max(ints[0], ints[2])).map { line in
                let start = index.offset(line: line, characterColumn: left)
                let end = toLineEnd ? NSMaxRange(index.range(of: line)) : index.offset(line: line, characterColumn: right + 1)
                return NSRange(location: start, length: max(end - start, 0))
            }
        default:
            selection = []
        }
        host.vimStateDidChange()
    }
}
