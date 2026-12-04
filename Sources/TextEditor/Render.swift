import AppKit
import EditorCore

/// A document and keys to type into it, rendered to a PNG with
/// `TextEditor --render <scenario> <out.png> [--light|--dark] [--framed]`.
enum Scenario: String, CaseIterable {
    case overview
    case headingActive = "heading-active"
    case insertCursor = "insert-cursor"
    case visualSelection = "visual-selection"
    case visualBlock = "visual-block"
    case tableActive = "table-active"
    case find
    case code
    case plainText = "plain-text"
    case wrapped
    case large
    case empty
    case emptyInsert = "empty-insert"
    case emptyTyped = "empty-typed"
    case appendLine = "append-line"
    case newLastLine = "new-last-line"
    case openLine = "open-line"
    case leapLines = "leap-lines"
    case uncovered
    case emptySmall = "empty-small"
    case openAbove = "open-above"
    case typeInLine = "type-in-line"
    case yankFlash = "yank-flash"
    case leapPreview = "leap-preview"
    case leapLabels = "leap-labels"
    case completion
    case completionSelected = "completion-selected"
    case completionAbove = "completion-above"
    case typewriterPull = "typewriter-pull"
    case typewriterLatched = "typewriter-latched"
    case typewriter
    case typewriterOff = "typewriter-off"
    case typewriterBounce = "typewriter-bounce"
    /// Every frame of a pull let go early, then one that latches, for
    /// `--frames`.
    case typewriterGesture = "typewriter-gesture"
    case readme

    /// A leap waiting for its next key reads the key that waiting for
    /// Neovim sends, so these scenarios wait a fixed time instead.
    var waitsForVim: Bool {
        self != .leapPreview && self != .leapLabels && self != .leapLines
    }

    var fileName: String {
        switch self {
        case .plainText: "notes.txt"
        case .visualBlock: "columns.txt"
        case .completion, .completionSelected: "apps.toml"
        default: "notes.md"
        }
    }

    var text: String {
        switch self {
        case .overview, .headingActive, .insertCursor, .visualSelection, .tableActive, .find, .leapPreview, .leapLabels,
            .uncovered, .yankFlash, .completionAbove:
            Fixtures.overview
        case .completion, .completionSelected:
            Fixtures.apps
        case .visualBlock:
            Fixtures.columns
        case .readme:
            Fixtures.readme
        case .typewriterPull, .typewriterLatched, .typewriter, .typewriterOff, .typewriterBounce, .typewriterGesture:
            Fixtures.draft
        case .code:
            Fixtures.code
        case .plainText:
            Fixtures.plain
        case .wrapped:
            Fixtures.wrapped
        case .large:
            String(repeating: Fixtures.overview + "\n", count: 60)
        case .empty, .emptyInsert, .emptyTyped, .emptySmall:
            ""
        case .appendLine:
            "First line\nSecond line"
        case .newLastLine:
            "Only line\n"
        case .openAbove, .typeInLine:
            "## Baseline\nDoesn't become less useful as models improve.\nReview tooling is risky since models change.\n\nFocus on solving problems that last."
        case .openLine:
            "hi there\nhi there\nhi there\nfoo"
        case .leapLines:
            "hi there\nhi there, this is the text\nhi there\nhi there\nfoo\nhi there\nhi there with something\nhi there\nhi there\nhi there\nlittle titles in it"
        }
    }

    /// Vim keys typed after opening the document.
    var keys: String {
        switch self {
        case .overview: "3j"
        case .headingActive: ""
        case .insertCursor: "2jA and more"
        case .visualSelection: "2jwvee"
        case .visualBlock: "j<C-v>jjll"
        case .tableActive: "18Gw"
        case .find: "/"
        case .code: "G"
        case .plainText: "2jw"
        case .wrapped: "jjj"
        case .large: "G"
        case .empty, .emptySmall: ""
        case .emptyInsert: "i"
        case .emptyTyped: "iaskdjfk"
        case .appendLine: "jA"
        case .newLastLine: "Go"
        case .openLine: "jo"
        case .leapLines: "lst"
        case .uncovered: "3jw"
        case .openAbove: "jO"
        case .yankFlash: "2jwwyap"
        case .typeInLine: "jjA and more words<Esc>bbhhjk"
        case .leapPreview: "se"
        case .leapLabels: "sen"
        case .readme: "2j4w"
        case .completion: "4Gohi"
        case .completionSelected: "4Gohi<C-n><C-n>"
        case .completionAbove: "GoSh"
        case .typewriterPull, .typewriterLatched, .typewriter, .typewriterOff, .typewriterBounce, .typewriterGesture: "G$"
        }
    }
}

enum Fixtures {
    static let overview = """
        # Weekly notes

        Plain text on disk, rendered as you type. **Bold**, *italic*, ~~struck~~ and `inline code`.
        See the [project page](https://example.com) or https://swift.org.

        ## Today

        - [x] Ship the vim engine
        - [ ] Draw tables as grids
        - Nested list
          - with a second level
        1. First
        2. Second

        > Live preview hides the syntax on every line
        > except the one with the cursor.

        | Language | Typing | Since |
        | :------- | :----: | ----: |
        | Swift    | static | 2014  |
        | Python   | dynamic | 1991 |

        ```swift
        struct Point {
            var x: Double // horizontal
            let label = "origin"
        }
        ```

        ---

        ![A gradient](fixture.png)

        The end.
        """

    /// The screenshot in the README.
    static let readme = """
        # Trip to Japan

        Flights are booked. Pack **light**, bring *good shoes* and read the [guide](https://example.com).

        ## Before we go

        - [x] Book the flights
        - [x] Find a ryokan in Kyoto
        - [ ] Reserve a table at the sushi bar
        - [ ] Buy a 7 day rail pass

        > The Shinkansen leaves on the minute, so be on the
        > platform early.

        | Day      | Plan              | Budget |
        | :------- | :---------------- | -----: |
        | Thursday | Shibuya, Shinjuku | ¥12000 |
        | Friday   | Day trip to Nikko | ¥18000 |
        | Saturday | Kyoto temples     | ¥9000  |

        ```swift
        let budgets = [12000, 18000, 9000]
        let total = budgets.reduce(0, +)
        print(total / budgets.count) // ¥13000 a day
        ```
        """

    /// Prose longer than the window, for typewriter mode.
    static let draft = """
        # Field notes

        The train left the city before sunrise, and for the first hour there was nothing outside the window but fog and the occasional light of a farmhouse. Most of the carriage slept. A man across the aisle kept a thermos between his knees and poured himself coffee every time the train slowed for a station.

        By the time we reached the coast the fog had burned off. The sea was flat and grey, and the fishing boats sat on it as if someone had placed them there by hand. I wrote three pages about the boats and crossed out two of them.

        The guesthouse was at the top of a hill, up a lane too narrow for the taxi. The owner met me halfway with a wheelbarrow for the suitcase. She asked whether I had come for the festival, and when I said I hadn't heard of it she laughed and said that was the right way to arrive.

        In the evening the whole town walked down to the harbour. Children carried paper lanterns on sticks, and the older people brought folding chairs and set them in rows along the sea wall. Nobody seemed to be in charge. When it got dark the lanterns went into the water one at a time, and the tide took them out past the breakwater.

        I stayed on the wall long after the chairs were folded up again. The lanterns were still visible far out, a loose line of small lights that slowly came apart as the current pulled them in different directions.

        On the last day it rained, and the town went back to looking like any other town by the sea. The shops opened late and closed early. I spent the afternoon in a café by the station, reading the pages I had written and trying to decide which of them were worth keeping.

        Most of them weren't. The boats, the lanterns and the woman with the wheelbarrow were all there, but described the way you describe things you expect to forget. The only page I kept whole was about the thermos.

        The next morning I went back to the harbour to see whether any had washed up. A few had, soaked and flattened against the rocks, and a boy was collecting them in a bucket. He said his grandmother dried them out and kept them for next year.

        """

    static let apps = """
        highlight = "line"

        [[apps]]
        name = "Rex"
        hide_cursor = true

        [[apps]]
        name = "Lilo"
        """

    static let columns = """
        name    kind    size
        alpha   file    120
        beta    dir     4
        gamma   file    9001
        """

    static let code = """
        # Code blocks

        ```rust
        fn main() {
            let words = vec!["a", "b"]; // a comment
            println!("{}", words.len());
        }
        ```

        ```typescript
        interface User { name: string; age: number }
        const greet = (u: User): string => `hi ${u.name}`;
        ```

        ```python
        def fib(n: int) -> int:
            return n if n < 2 else fib(n - 1) + fib(n - 2)
        ```

        ```json
        { "name": "editor", "version": 1, "tags": ["vim", true, null] }
        ```

        ```bash
        for f in *.md; do echo "$f"; done
        ```
        """

    static let plain = """
        Plain text files show in one monospaced font, like TextEdit.

        # Not a heading here
        **not bold** and `not code`, since this is a .txt file.
            indented line
        """

    static let wrapped = """
        # Wrapping

        This paragraph is long enough to wrap over several display lines in the window, so j and k move by display line rather than by logical line, the way gj and gk do in vim. Three j presses from the heading land on its second display line.

        Short line.
        """
}

/// Renders a scenario into a PNG without showing a window to the user or
/// taking focus.
@MainActor
enum Render {
    static func run(_ arguments: [String]) {
        guard arguments.count >= 2, let scenario = Scenario(rawValue: arguments[0]) else {
            FileHandle.standardError.write(Data("usage: --render <scenario> <out.png> [--light|--dark] [--framed] [--frames <dir>]\n".utf8))
            exit(2)
        }
        let output = URL(fileURLWithPath: arguments[1])
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: arguments.contains("--dark") ? .darkAqua : .aqua)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("text-editor-render")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        writeFixtureImage(to: directory.appendingPathComponent("fixture.png"))
        let file = directory.appendingPathComponent(scenario.fileName)
        try? scenario.text.write(to: file, atomically: true, encoding: .utf8)

        let storage = NSTextStorage(string: scenario.text)
        let textView = EditorTextView.make(storage: storage)
        textView.alwaysShowsCursor = true
        let window = EditorWindowController.makeWindow(textView: textView, contentSize: NSSize(width: 860, height: 760))
        window.title = scenario.fileName
        window.hidesContentWhenCovered = false
        // A flash would be over before the capture.
        EditorTextView.flashDuration = .infinity
        // On screen, so screencapture can read it, but below the wallpaper.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.ignoresMouseEvents = true

        let started = Date()
        if TextDocument.isMarkdown(type: "", url: file),
            let preview = LivePreview(storage: storage, images: ImageStore(), documentDirectory: directory)
        {
            preview.onImageLoaded = { preview.reparse(active: textView.selectedRange()) }
            textView.preview = preview
        }
        textView.textDidLoad()
        let loaded = Date().timeIntervalSince(started)

        window.orderBack(nil)
        window.makeFirstResponder(textView)
        textView.waitForVim()
        guard let session = textView.session else {
            FileHandle.standardError.write(Data("Neovim didn't start. Set TEXT_EDITOR_NVIM.\n".utf8))
            exit(1)
        }
        let keyStart = Date()
        type(scenario.keys, into: textView)
        if scenario.waitsForVim {
            textView.waitForVim()
        } else {
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            textView.refresh()
        }
        let typed = Date().timeIntervalSince(keyStart)
        if scenario == .uncovered {
            // A window that was covered shows its text again, and keys go
            // to it: the cursor moves after.
            window.showContent(false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            window.showContent(true)
            guard window.firstResponder === textView else {
                FileHandle.standardError.write(Data("The text view lost the focus.\n".utf8))
                exit(1)
            }
            type("w", into: textView)
            textView.waitForVim()
        }
        if scenario == .large {
            print(String(format: "load %.1f ms, keys %.1f ms, %d characters", loaded * 1000, typed * 1000, storage.length))
            // Type on the third line, so every mark after it moves.
            type("ggjjA", into: textView)
            textView.waitForVim()
            // What a typed key ends in, without type's pause.
            let edit = Date()
            textView.insertText("x", replacementRange: textView.selectedRange())
            textView.waitForVim()
            print(String(format: "type and restyle %.1f ms", Date().timeIntervalSince(edit) * 1000))
            session.input("<Esc>G")
            textView.waitForVim()
        }

        if let gesture = GesturePlayer(scenario: scenario, textView: textView, arguments: arguments) {
            gesture.play()
        }

        if scenario == .emptySmall {
            // A window made smaller than it was doesn't scroll a text that
            // fits, nor one made larger again.
            for size in [NSSize(width: 480, height: 400), NSSize(width: 900, height: 900), NSSize(width: 480, height: 400)] {
                window.setContentSize(size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                let clipView = textView.enclosingScrollView!.contentView
                let top = clipView.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: -100_000), size: clipView.bounds.size))
                let bottom = clipView.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: 100_000), size: clipView.bounds.size))
                guard top.minY == bottom.minY, clipView.bounds.minY == top.minY else {
                    FileHandle.standardError.write(Data("An empty \(size) window scrolls.\n".utf8))
                    exit(1)
                }
            }
        }

        // Give images time to load and layout time to settle.
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        textView.refresh()
        textView.display()
        capture(window, to: output, framed: arguments.contains("--framed"))
        exit(0)
    }

    /// Sends key events to the text view, as typing would: `<Esc>`, `<CR>`
    /// and `<C-x>` among plain characters. The view's mode decides how a key
    /// goes, so each key gives Neovim a moment to answer the one before.
    /// Waiting for it properly would break a command in the middle, such
    /// as `gg`.
    static func type(_ keys: String, into textView: EditorTextView) {
        var rest = Substring(keys)
        while let c = rest.first {
            var characters = String(c)
            var bare = String(c)
            var keyCode: UInt16 = 0
            var flags: NSEvent.ModifierFlags = []
            if c == "<", let close = rest.firstIndex(of: ">") {
                let name = rest[rest.index(after: rest.startIndex)..<close]
                switch name {
                case "Esc":
                    (characters, bare, keyCode) = ("\u{1b}", "\u{1b}", 53)
                case "CR":
                    (characters, bare, keyCode) = ("\r", "\r", 36)
                case _ where name.hasPrefix("C-") && name.count == 3:
                    let letter = name.last!
                    let control = Character(UnicodeScalar(letter.asciiValue! & 0x1f))
                    (characters, bare, flags) = (String(control), String(letter), .control)
                default:
                    break
                }
                if characters != "<" {
                    rest = rest[rest.index(after: close)...]
                } else {
                    rest = rest.dropFirst()
                }
            } else {
                rest = rest.dropFirst()
            }
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: textView.window?.windowNumber ?? 0, context: nil, characters: characters,
                    charactersIgnoringModifiers: bare, isARepeat: false, keyCode: keyCode)
            else { continue }
            textView.keyDown(with: event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }

    /// Draws the window's frame view, title bar included, into a PNG.
    /// Unlike screencapture this needs no Screen Recording permission.
    /// Framed, it has rounded corners, a border and a shadow on a clear
    /// margin, as a window on screen does.
    static func capture(_ window: NSWindow, to url: URL, framed: Bool) {
        guard let frameView = window.contentView?.superview else { exit(1) }
        let bounds = frameView.bounds
        guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { exit(1) }
        frameView.cacheDisplay(in: bounds, to: bitmap)
        let image = framed ? frame(bitmap, dark: window.effectiveAppearance.name == .darkAqua) : bitmap
        guard let png = image.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try png.write(to: url)
        } catch {
            FileHandle.standardError.write(Data("writing \(url.path) failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func frame(_ bitmap: NSBitmapImageRep, dark: Bool) -> NSBitmapImageRep {
        let scale = CGFloat(bitmap.pixelsWide) / bitmap.size.width
        let margin = 48 * scale
        let width = bitmap.pixelsWide + Int(2 * margin)
        let height = bitmap.pixelsHigh + Int(2 * margin)
        guard
            let content = bitmap.cgImage,
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { exit(1) }
        let rect = CGRect(x: margin, y: margin, width: CGFloat(bitmap.pixelsWide), height: CGFloat(bitmap.pixelsHigh))
        let path = CGPath(roundedRect: rect, cornerWidth: 16 * scale, cornerHeight: 16 * scale, transform: nil)

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -12 * scale), blur: 32 * scale,
            color: CGColor(gray: 0, alpha: dark ? 0.5 : 0.25))
        context.addPath(path)
        context.setFillColor(CGColor(gray: dark ? 0 : 1, alpha: 1))
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(path)
        context.clip()
        context.draw(content, in: rect)
        context.restoreGState()

        context.addPath(path)
        context.setLineWidth(scale)
        context.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.2 : 0.12))
        context.strokePath()

        guard let framed = context.makeImage() else { exit(1) }
        return NSBitmapImageRep(cgImage: framed)
    }

    private static func writeFixtureImage(to url: URL) {
        let size = NSSize(width: 560, height: 180)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [.systemIndigo, .systemPink, .systemOrange])?.draw(in: rect, angle: 20)
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
            let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: url)
    }
}
