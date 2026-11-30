import AppKit
import EditorCore

/// One window per document: a full-size text view with no toolbar.
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    let textView: EditorTextView
    private let images = ImageStore()

    init(document: TextDocument) {
        textView = EditorTextView.make(storage: document.storage)
        let window = Self.makeWindow(textView: textView)
        super.init(window: window)
        window.delegate = self
        configurePreview(for: document)
        textView.textDidLoad()
        window.makeFirstResponder(textView)
        Self.cascade(window)
    }

    /// Puts a new window below and to the right of the frontmost editor
    /// window, as TextEdit does. The first window stays centered. Window
    /// restoration sets the frame again afterwards for reopened windows.
    private static func cascade(_ window: NSWindow) {
        let editors = NSApp.orderedWindows.filter { $0 !== window && $0.windowController is EditorWindowController }
        guard let previous = editors.first(where: { $0.isMainWindow }) ?? editors.first else { return }
        // From the zero point, the previous window stays where it is and
        // returns the point one step down and to the right of its corner.
        window.cascadeTopLeft(from: previous.cascadeTopLeft(from: .zero))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The window, also for render mode.
    static func makeWindow(textView: EditorTextView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.background
        window.minSize = NSSize(width: 360, height: 240)
        window.tabbingMode = .disallowed

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.background
        scrollView.documentView = textView
        window.contentView = scrollView
        textView.frame = NSRect(origin: .zero, size: scrollView.contentSize)
        window.center()
        return window
    }

    private func configurePreview(for document: TextDocument) {
        let directory = document.fileURL?.deletingLastPathComponent()
        guard document.isMarkdown,
            let preview = LivePreview(storage: document.storage, images: images, documentDirectory: directory)
        else {
            textView.preview = nil
            return
        }
        preview.onImageLoaded = { [weak textView] in
            guard let textView else { return }
            textView.preview?.reparse(active: textView.selectedRange())
        }
        textView.preview = preview
    }

    func windowWillClose(_ notification: Notification) {
        textView.stopVim()
    }

    func textDidLoad() {
        guard let document = document as? TextDocument else { return }
        configurePreview(for: document)
        textView.textDidLoad()
    }

    /// NSDocument calls this when the file is renamed or saved under a new
    /// name, which can turn live preview on or off.
    override func synchronizeWindowTitleWithDocumentName() {
        super.synchronizeWindowTitleWithDocumentName()
        guard let document = document as? TextDocument else { return }
        if document.isMarkdown != (textView.preview != nil) {
            configurePreview(for: document)
            textView.restyle()
        } else {
            textView.preview?.documentDirectory = document.fileURL?.deletingLastPathComponent()
        }
    }
}
