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

    /// The size of a new window. Render mode passes a larger one, so its
    /// scenarios have room to show their text.
    static let defaultContentSize = NSSize(width: 420, height: 384)

    /// The window, also for render mode.
    static func makeWindow(textView: EditorTextView, contentSize: NSSize = defaultContentSize) -> EditorWindow {
        // A full size content view, so the transparent titlebar shows the
        // content view's background instead of a material of its own.
        let window: EditorWindow = EditorWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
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
        // The scroll view starts below the titlebar, so scrolled text
        // doesn't show through the title.
        let content = BackgroundView()
        window.contentView = content
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)
        let layout = window.contentLayoutGuide as! NSLayoutGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: layout.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        content.layoutSubtreeIfNeeded()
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

/// Fills the titlebar with the text's background. The window's own
/// background shows tinted there.
private final class BackgroundView: NSView {
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Theme.background.setFill()
        dirtyRect.fill()
    }
}

/// An editor window. While nothing of it can be seen, because other
/// windows cover it, it's minimized or it's on another Space, its text is
/// hidden. Core Animation then lets go of the pixels the text drew, which
/// take a buffer the size of the window once the text has any color.
final class EditorWindow: NSWindow {
    /// What had the keyboard focus before the text was hidden, which
    /// hiding takes away.
    private var focusWhileHidden: NSResponder?
    /// Off in render mode, where windows sit below the desktop.
    var hidesContentWhenCovered = true

    override init(
        contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        NotificationCenter.default.addObserver(
            self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: self)
    }

    @objc private func occlusionChanged() {
        guard hidesContentWhenCovered else { return }
        showContent(occlusionState.contains(.visible))
    }

    func showContent(_ visible: Bool) {
        guard let content = contentView, content.isHidden == visible else { return }
        if visible {
            content.isHidden = false
            makeFirstResponder(focusWhileHidden)
            focusWhileHidden = nil
        } else {
            // The find bar's field has its focus through the field editor.
            var focus = firstResponder
            if let editor = focus as? NSTextView, editor.isFieldEditor {
                focus = editor.delegate as? NSResponder
            }
            focusWhileHidden = (focus as? NSView)?.isDescendant(of: content) == true ? focus : nil
            content.isHidden = true
        }
    }
}

