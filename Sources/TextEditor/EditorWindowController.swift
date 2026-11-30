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
        shouldCascadeWindows = true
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
            textDidLoad()
        } else {
            textView.preview?.documentDirectory = document.fileURL?.deletingLastPathComponent()
        }
    }
}
