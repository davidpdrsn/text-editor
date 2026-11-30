import AppKit
import EditorCore

/// A document and keys to type into it, rendered to a PNG with
/// `TextEditor --render <scenario> <out.png> [--light|--dark]`.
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

    var fileName: String {
        switch self {
        case .plainText: "notes.txt"
        case .visualBlock: "columns.txt"
        default: "notes.md"
        }
    }

    var text: String {
        switch self {
        case .overview, .headingActive, .insertCursor, .visualSelection, .tableActive, .find:
            Fixtures.overview
        case .visualBlock:
            Fixtures.columns
        case .code:
            Fixtures.code
        case .plainText:
            Fixtures.plain
        case .wrapped:
            Fixtures.wrapped
        case .large:
            String(repeating: Fixtures.overview + "\n", count: 60)
        }
    }

    /// Vim keys typed after opening the document.
    var keys: String {
        switch self {
        case .overview: "3j"
        case .headingActive: ""
        case .insertCursor: "2jA and more"
        case .visualSelection: "2jwvee"
        case .visualBlock: "j<c-v>jjll"
        case .tableActive: "18Gw"
        case .find: "/"
        case .code: "G"
        case .plainText: "2jw"
        case .wrapped: "jjj"
        case .large: "G"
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
            FileHandle.standardError.write(Data("usage: --render <scenario> <out.png> [--light|--dark]\n".utf8))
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
        let window = EditorWindowController.makeWindow(textView: textView)
        window.title = scenario.fileName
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
        let keyStart = Date()
        for key in parseKeys(scenario.keys) {
            if !textView.engine.handle(key), case .char(let c) = key {
                textView.insertText(String(c), replacementRange: textView.selectedRange())
            }
            textView.refresh()
        }
        let typed = Date().timeIntervalSince(keyStart)
        if scenario == .large {
            print(String(format: "load %.1f ms, keys %.1f ms, %d characters", loaded * 1000, typed * 1000, storage.length))
            // Type on the third line, so every mark after it moves.
            for key in parseKeys("ggjjA") {
                textView.engine.handle(key)
            }
            textView.refresh()
            let edit = Date()
            textView.insertText("x", replacementRange: textView.selectedRange())
            textView.refresh()
            print(String(format: "type and restyle %.1f ms", Date().timeIntervalSince(edit) * 1000))
            textView.engine.handle(.escape)
            textView.engine.handle(.char("G"))
            textView.refresh()
        }

        // Give images time to load and layout time to settle.
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        textView.refresh()
        textView.display()
        capture(window, to: output)
        exit(0)
    }

    /// Draws the window's frame view, title bar included, into a PNG.
    /// Unlike screencapture this needs no Screen Recording permission.
    private static func capture(_ window: NSWindow, to url: URL) {
        guard let frameView = window.contentView?.superview else { exit(1) }
        let bounds = frameView.bounds
        guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { exit(1) }
        frameView.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try png.write(to: url)
        } catch {
            FileHandle.standardError.write(Data("writing \(url.path) failed: \(error)\n".utf8))
            exit(1)
        }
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

    /// `<esc>`, `<cr>` and `<c-x>` among plain characters.
    static func parseKeys(_ input: String) -> [Key] {
        var keys: [Key] = []
        var rest = Substring(input)
        while let c = rest.first {
            if c == "<", let close = rest.firstIndex(of: ">") {
                let name = rest[rest.index(after: rest.startIndex)..<close]
                let key: Key? =
                    switch name {
                    case "esc": .escape
                    case "cr": .enter
                    case _ where name.hasPrefix("c-"): name.last.map(Key.ctrl)
                    default: nil
                    }
                if let key {
                    keys.append(key)
                    rest = rest[rest.index(after: close)...]
                    continue
                }
            }
            keys.append(.char(c))
            rest = rest.dropFirst()
        }
        return keys
    }
}
