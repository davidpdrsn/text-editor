import AppKit
import EditorCore

enum ScrollPosition {
    case center, top, bottom
}

/// The editor: an `NSTextView` whose keys go to an embedded Neovim. It shows
/// Neovim's text, cursor and selection, draws a red block cursor in normal
/// and visual mode and a red bar in insert mode, and keeps the markdown live
/// preview up to date.
///
/// Neovim owns the text. The view applies the changes Neovim sends, and
/// sends Neovim every edit AppKit would make itself, such as a paste or a
/// find and replace, instead of making it.
@MainActor
final class EditorTextView: NSTextView {
    var preview: LivePreview?
    /// Render mode shows the cursor in a window that is never key.
    var alwaysShowsCursor = false
    /// Nil when Neovim can't start. The view is then an ordinary text view.
    private(set) var session: VimSession?

    /// Set while the view changes its text or selection itself, for Neovim
    /// or for marked text, so the change isn't sent to Neovim.
    private var isApplyingVim = false
    /// The edits since live preview last restyled, as one.
    private var pendingEdit: Edit?
    private var refreshScheduled = false
    /// The character drawn inverted under the block cursor.
    private var invertedCharacter: NSRange?
    private var lastCursorRect: NSRect?
    /// The find bar moved the selection, so returning to the text puts the
    /// cursor on the match.
    private var selectionMovedByFind = false
    private var findsBackward = false
    private var leapLabels: [LeapLabel] = []
    private var completionView: CompletionMenuView?
    /// The text that flashes after a yank or a put, and how long.
    private var flashed: [NSRange] = []
    private var flashGeneration = 0
    static var flashDuration: TimeInterval = 0.2
    private(set) lazy var typewriter = Typewriter(view: self)

    static func make(storage: NSTextStorage) -> EditorTextView {
        let layoutManager = EditorLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        let view = EditorTextView(frame: .zero, textContainer: container)
        // An identifier makes the view part of window restoration.
        view.identifier = NSUserInterfaceItemIdentifier("editor")
        view.configure()
        return view
    }

    private let glyphs = PreviewGlyphs()

    private func configure() {
        isRichText = false
        importsGraphics = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        smartInsertDeleteEnabled = false
        insertionPointColor = .clear
        drawsBackground = true
        backgroundColor = Theme.background
        textContainerInset = NSSize(width: Theme.minimumMargin, height: 24)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        layoutManager?.delegate = glyphs
        textStorage?.delegate = self
    }

    /// Plain text files: one monospaced font, no live preview.
    private func usePlainText() {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.plain, .foregroundColor: Theme.text, .paragraphStyle: Self.plainParagraph,
        ]
        typingAttributes = attributes
        if let storage = textStorage {
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
        }
    }

    private static let plainParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }()

    /// Starts over after the text was loaded: a new Neovim on the text, in
    /// normal mode at the start.
    func textDidLoad() {
        session?.stop()
        applyingVim { setSelectedRange(NSRange(location: 0, length: 0)) }
        do {
            session = try VimSession(executable: try Self.neovim(), host: self)
            allowsUndo = false
        } catch {
            NSLog("Text Editor: vim bindings are off, since Neovim didn't start: %@", "\(error)")
            session = nil
            allowsUndo = true
        }
        restyle()
    }

    /// Styles the whole text again, after live preview was turned on or off.
    func restyle() {
        if let preview {
            typingAttributes = [.font: Theme.body, .foregroundColor: Theme.text]
            preview.reparse(active: activeRange)
        } else {
            usePlainText()
        }
        pendingEdit = nil
        updateCursor()
    }

    func stopVim() {
        session?.stop()
    }

    /// The bundled Neovim, or `TEXT_EDITOR_NVIM` when it's set.
    private static func neovim() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["TEXT_EDITOR_NVIM"] {
            return URL(fileURLWithPath: path)
        }
        // Neovim finds its runtime files in ../share/nvim/runtime.
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("nvim/bin/nvim"),
            FileManager.default.isExecutableFile(atPath: url.path)
        else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    /// Waits until Neovim has handled every key sent so far and the view
    /// shows the result. For render mode, which has no other way to know.
    func waitForVim() {
        guard let session else { return }
        var done = false
        Task {
            await session.sync()
            done = true
        }
        while !done {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        refresh()
    }

    // MARK: Layout

    /// AppKit sets the minimum size to the first frame the text view had
    /// and never lowers it, so a window made smaller than that scrolled
    /// even when empty. setFrameSize fills the visible height instead.
    override var minSize: NSSize {
        get { .zero }
        set {}
    }

    /// The height the clip view shows the text in. Its insets keep the
    /// text clear of the window's rounded corners.
    var visibleHeight: CGFloat {
        guard let clipView = superview as? NSClipView else { return 0 }
        let insets = clipView.contentInsets
        return max(clipView.bounds.height - insets.top - insets.bottom, 0)
    }

    override func setFrameSize(_ newSize: NSSize) {
        var newSize = newSize
        newSize.height = fullHeight
        super.setFrameSize(newSize)
        // A centered column of readable width, like Obsidian's readable line length.
        let margin = max(Theme.minimumMargin, ((newSize.width - Theme.readableWidth) / 2).rounded())
        if abs(textContainerInset.width - margin) > 0.5 {
            textContainerInset = NSSize(width: margin, height: textContainerInset.height)
        }
        placeCompletionMenu()
    }

    /// At least as tall as the visible area, so a click below a short
    /// text lands in the text view, and no taller, so it doesn't scroll,
    /// except into typewriter mode's room below the text. The text's
    /// height comes from the layout, as NSTextView's own does, since
    /// AppKit also passes the current height, room included.
    private var fullHeight: CGFloat {
        guard let layoutManager, let textContainer else { return visibleHeight }
        let text = layoutManager.usedRect(for: textContainer).height + 2 * textContainerInset.height
        return max(text, visibleHeight) + typewriter.room
    }

    /// Takes typewriter mode's room below the text.
    func typewriterRoomChanged() {
        super.setFrameSize(NSSize(width: frame.width, height: fullHeight))
    }

    /// The middle of the visible text, in view coordinates.
    var visibleMiddle: CGFloat {
        visibleRect.minY + visibleHeight / 2
    }

    /// How far the view scrolls down at most.
    var scrollBottom: CGFloat {
        max(frame.height - visibleHeight, 0)
    }

    /// Scrolls to `gap` points above the bottom, where a pull shows the
    /// end of the text.
    func typewriterScroll(belowBottom gap: CGFloat) {
        scroll(NSPoint(x: visibleRect.minX, y: min(max(scrollBottom - gap, 0), scrollBottom)))
    }

    override func scrollWheel(with event: NSEvent) {
        if !typewriter.scrollWheel(event) {
            super.scrollWheel(with: event)
        }
    }

    // MARK: Keys

    private var mode: VimMode {
        session?.mode ?? .insert
    }

    private var isInserting: Bool {
        mode == .insert || mode == .replace
    }

    /// Control keys macOS gives Emacs bindings, which insert mode keeps.
    /// Other control keys go to Neovim, such as Ctrl-W and Ctrl-O. Ctrl-N
    /// and Ctrl-P go to Neovim too, which moves through the completion
    /// menu with them, or by display line as Emacs does when there is none.
    private static let macControlKeys: Set<String> = ["a", "e", "b", "f", "d", "h", "k"]

    override func keyDown(with event: NSEvent) {
        guard let session, !session.hasExited else { return super.keyDown(with: event) }
        if hasMarkedText() {
            // Composing a character, such as with a dead key or an input method.
            return interpretKeyEvents([event])
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let bare = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let macControl = !modifiers.contains(.control) || Self.macControlKeys.contains(bare)
        // Command keys no menu item took, such as Cmd-Left, and keys typed
        // in insert mode go through the standard text bindings.
        if modifiers.contains(.command) || (isInserting && event.keyCode != 53 && macControl) {
            // Through the input system, so dead keys, input methods and the
            // standard text bindings work. insertText and doCommand get the result.
            return interpretKeyEvents([event])
        }
        if let keys = Self.notation(for: event) {
            session.input(keys)
        }
    }

    private static func notation(for event: NSEvent) -> String? {
        let flags = event.modifierFlags
        var modifiers: VimKeys.Modifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        return VimKeys.notation(
            keyCode: event.keyCode, characters: event.characters, bareCharacters: event.charactersIgnoringModifiers,
            modifiers: modifiers)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let session else { return super.insertText(string, replacementRange: replacementRange) }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        removeMarkedText()
        if isInserting {
            session.type(text)
        } else {
            // Text that didn't come from typing, such as from the emoji
            // picker, isn't a command.
            session.paste(text)
        }
    }

    /// Insert mode's text commands, from the standard key bindings, in
    /// Neovim's terms.
    private static let commands: [Selector: String] = [
        #selector(deleteBackward(_:)): "<BS>",
        #selector(deleteBackwardByDecomposingPreviousCharacter(_:)): "<BS>",
        #selector(deleteForward(_:)): "<Del>",
        #selector(deleteWordBackward(_:)): "<C-w>",
        #selector(deleteToBeginningOfLine(_:)): "<C-u>",
        #selector(deleteToEndOfParagraph(_:)): "<C-o>D",
        #selector(deleteToEndOfLine(_:)): "<C-o>D",
        #selector(insertNewline(_:)): "<CR>",
        #selector(insertNewlineIgnoringFieldEditor(_:)): "<CR>",
        #selector(insertTab(_:)): "<Tab>",
        #selector(insertBacktab(_:)): "<C-d>",
        #selector(cancelOperation(_:)): "<Esc>",
        #selector(moveLeft(_:)): "<Left>",
        #selector(moveRight(_:)): "<Right>",
        #selector(moveBackward(_:)): "<Left>",
        #selector(moveForward(_:)): "<Right>",
        #selector(moveUp(_:)): "<Up>",
        #selector(moveDown(_:)): "<Down>",
        #selector(moveWordLeft(_:)): "<S-Left>",
        #selector(moveWordRight(_:)): "<S-Right>",
        #selector(moveToBeginningOfLine(_:)): "<Home>",
        #selector(moveToLeftEndOfLine(_:)): "<Home>",
        #selector(moveToBeginningOfParagraph(_:)): "<Home>",
        #selector(moveToEndOfLine(_:)): "<End>",
        #selector(moveToRightEndOfLine(_:)): "<End>",
        #selector(moveToEndOfParagraph(_:)): "<End>",
        #selector(moveToBeginningOfDocument(_:)): "<C-Home>",
        #selector(moveToEndOfDocument(_:)): "<C-End>",
        #selector(pageUp(_:)): "<PageUp>",
        #selector(pageDown(_:)): "<PageDown>",
    ]

    override func doCommand(by selector: Selector) {
        guard let session else { return super.doCommand(by: selector) }
        if let keys = Self.commands[selector] {
            session.input(keys)
        } else if let event = NSApp.currentEvent, event.type == .keyDown,
            event.modifierFlags.contains(.control), let keys = Self.notation(for: event)
        {
            session.input(keys)
        }
    }

    // MARK: Marked text

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        applyingVim { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
        session?.hostTextDidChange()
    }

    /// The input system ended composing without inserting, such as when the
    /// window lost focus. The composed text goes to Neovim.
    override func unmarkText() {
        guard let session, hasMarkedText(), let storage = textStorage else { return super.unmarkText() }
        let text = storage.attributedSubstring(from: markedRange()).string
        removeMarkedText()
        session.type(text)
    }

    /// Takes the text being composed out of the view, since it isn't in
    /// Neovim's buffer.
    private func removeMarkedText() {
        guard hasMarkedText(), let storage = textStorage else { return }
        let range = markedRange()
        applyingVim {
            super.unmarkText()
            storage.replaceCharacters(in: range, with: "")
        }
        session?.hostTextDidChange()
    }

    // MARK: Edits from AppKit

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let session, !isApplyingVim else {
            return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        }
        session.replace(affectedCharRange, with: replacementString ?? "")
        return false
    }

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard let session, !isApplyingVim else {
            return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        }
        let strings = replacementStrings ?? affectedRanges.map { _ in "" }
        session.replace(zip(affectedRanges, strings).map { ($0.rangeValue, $1) })
        return false
    }

    override func paste(_ sender: Any?) {
        guard let session, let text = NSPasteboard.general.string(forType: .string) else {
            return super.paste(sender)
        }
        session.paste(text)
    }

    override func copy(_ sender: Any?) {
        super.copy(sender)
        if session != nil {
            flash(selectedRanges.map(\.rangeValue))
        }
    }

    override func cut(_ sender: Any?) {
        guard let session, case .visual = mode else { return super.cut(sender) }
        session.input("\"+d")
    }

    @objc func undo(_ sender: Any?) {
        session?.input("<Esc>u")
    }

    @objc func redo(_ sender: Any?) {
        session?.input("<Esc><C-r>")
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)), #selector(redo(_:)):
            return session != nil
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if toggleCheckbox(at: point) {
            return
        }
        if event.modifierFlags.contains(.command), openLink(at: point) {
            return
        }
        super.mouseDown(with: event)
    }

    private func characterIndex(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard rect.contains(local) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    private func openLink(at point: NSPoint) -> Bool {
        guard let index = characterIndex(at: point),
            let target = textStorage?.attribute(.linkTarget, at: index, effectiveRange: nil) as? String
        else { return false }
        let url: URL?
        if let parsed = URL(string: target), parsed.scheme != nil {
            url = parsed
        } else {
            url = ImageStore.url(for: target, relativeTo: preview?.documentDirectory)
        }
        guard let url else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    private func toggleCheckbox(at point: NSPoint) -> Bool {
        guard let storage = textStorage, storage.length > 0, let textContainer,
            let layoutManager = layoutManager as? EditorLayoutManager
        else { return false }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        let index = min(layoutManager.characterIndexForGlyph(at: glyph), storage.length - 1)
        let line = (storage.string as NSString).lineRange(for: NSRange(location: index, length: 0))
        var box: (range: NSRange, checked: Bool)?
        storage.enumerateAttribute(.conceal, in: line) { value, _, stop in
            guard let mark = value as? ConcealMark, case .checkbox(let checked) = mark.kind,
                let rect = layoutManager.checkboxRect(at: mark.concealment.range.location, origin: textContainerOrigin),
                rect.insetBy(dx: -3, dy: -3).contains(point)
            else { return }
            // The character between the brackets.
            box = (NSRange(location: mark.concealment.range.location + 1, length: 1), checked)
            stop.pointee = true
        }
        guard let box else { return false }
        if let session {
            session.replace(box.range, with: box.checked ? " " : "x")
        } else if shouldChangeText(in: box.range, replacementString: box.checked ? " " : "x") {
            storage.replaceCharacters(in: box.range, with: box.checked ? " " : "x")
            didChangeText()
        }
        return true
    }

    // MARK: Selection and focus

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        invalidateRestorableState()
        scheduleRefresh()
        guard let session, !isApplyingVim, !stillSelectingFlag else { return }
        if window?.firstResponder !== self {
            selectionMovedByFind = true
        } else {
            // A click, a drag or Select All.
            session.select(selectedRange())
        }
    }

    // MARK: Restoration

    private static let cursorKey = "cursor"

    override func encodeRestorableState(with coder: NSCoder) {
        super.encodeRestorableState(with: coder)
        coder.encode(cursorIndex, forKey: Self.cursorKey)
    }

    /// Puts the cursor back where it was when the app quit.
    override func restoreState(with coder: NSCoder) {
        super.restoreState(with: coder)
        guard coder.containsValue(forKey: Self.cursorKey) else { return }
        let cursor = min(coder.decodeInteger(forKey: Self.cursorKey), textStorage?.length ?? 0)
        session?.moveCursor(to: cursor)
        applyingVim { setSelectedRange(NSRange(location: cursor, length: 0)) }
        refresh()
        scroll(lineContaining: cursor, to: .center)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, selectionMovedByFind {
            // Back from the find bar: the cursor goes to the match, and n
            // and N repeat the search.
            selectionMovedByFind = false
            if let search = NSPasteboard(name: .find).string(forType: .string), !search.isEmpty {
                session?.setSearch(search, forward: !findsBackward)
            }
            session?.moveCursor(to: selectedRange().location)
        }
        refresh()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        updateCursor(force: true)
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowKeyChanged), name: name, object: window)
        }
        // The height follows the clip view's, as setFrameSize says.
        if let clipView = superview as? NSClipView {
            clipView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipViewFrameChanged), name: NSView.frameDidChangeNotification, object: clipView)
            clipView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipViewScrolled), name: NSView.boundsDidChangeNotification, object: clipView)
        }
        if let scrollView = enclosingScrollView {
            typewriter.attach(to: scrollView)
        }
        sizeToFit()
    }

    @objc private func clipViewFrameChanged() {
        sizeToFit()
        typewriter.sizeGuide()
        if typewriter.isOn {
            centerCursorLine()
        }
    }

    @objc private func clipViewScrolled() {
        typewriter.didScroll()
    }

    @objc private func windowKeyChanged() {
        updateCursor(force: true)
    }

    private func applyingVim(_ body: () -> Void) {
        let was = isApplyingVim
        isApplyingVim = true
        defer { isApplyingVim = was }
        body()
    }

    // MARK: Refreshing

    private var activeRange: NSRange {
        let ranges = selectedRanges.map(\.rangeValue)
        guard var union = ranges.first else { return NSRange(location: 0, length: 0) }
        for range in ranges.dropFirst() {
            union = NSUnionRange(union, range)
        }
        return union
    }

    /// Restyles after edits and cursor moves, and redraws the cursor.
    func refresh() {
        if let preview, !hasMarkedText() {
            if let edit = pendingEdit {
                pendingEdit = nil
                preview.update(after: edit, active: activeRange)
            } else {
                preview.setActive(activeRange)
            }
        }
        if typewriter.isOn {
            centerCursorLine()
        }
        updateCursor()
        placeCompletionMenu()
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshScheduled = false
                self?.refresh()
            }
        }
    }

    // MARK: Cursor

    private var showsCursor: Bool {
        alwaysShowsCursor || (window?.isKeyWindow == true && window?.firstResponder === self)
    }

    private enum CursorShape {
        case block, bar, underline
    }

    private var cursorShape: CursorShape {
        switch mode {
        case .insert, .other: .bar
        case .replace: .underline
        default: .block
        }
    }

    private var cursorIndex: Int {
        min(session?.cursor ?? selectedRange().location, textStorage?.length ?? 0)
    }

    /// The character a block cursor covers. It goes between the selection
    /// and the glyphs, and the character shows on top in the background
    /// color. Any other cursor covers no glyph and goes over everything,
    /// since AppKit draws no glyphs, and so doesn't call the layout
    /// manager, where there are none: in an empty text, or on the empty
    /// last line.
    private var cursorCharacter: NSRange? {
        guard let storage = textStorage else { return nil }
        let index = cursorIndex
        guard cursorShape == .block, showsCursor, index < storage.length, !isNewline(index) else { return nil }
        return (storage.string as NSString).rangeOfComposedCharacterSequence(at: index)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if cursorCharacter == nil {
            drawCursor()
        }
        drawLeapLabels()
    }

    /// Called by the layout manager between the selection and the glyphs.
    func drawCursorUnderGlyphs() {
        if cursorCharacter != nil {
            drawCursor()
        }
    }

    private func updateCursor(force: Bool = false) {
        guard let layoutManager, let storage = textStorage else { return }
        let inverted = cursorCharacter
        if inverted != invertedCharacter || force {
            if let old = invertedCharacter, NSMaxRange(old) <= storage.length {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: old)
            }
            if let inverted {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: Theme.background, forCharacterRange: inverted)
            }
            invertedCharacter = inverted
        }
        let rect = cursorRect()
        if rect != lastCursorRect || force {
            if let old = lastCursorRect { setNeedsDisplay(old.insetBy(dx: -2, dy: -2)) }
            if let rect { setNeedsDisplay(rect.insetBy(dx: -2, dy: -2)) }
            lastCursorRect = rect
        }
    }

    private func isNewline(_ index: Int) -> Bool {
        guard let storage = textStorage, index < storage.length else { return false }
        let c = (storage.string as NSString).character(at: index)
        return c == 0x0A || c == 0x0D
    }

    /// The cursor's rectangle in view coordinates.
    func cursorRect() -> NSRect? {
        guard showsCursor, let box = characterBox(at: cursorIndex) else { return nil }
        let rect = box.rect
        switch cursorShape {
        case .block:
            return rect
        case .bar:
            return NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height)
        case .underline:
            return NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2)
        }
    }

    /// The box a block cursor at `index` covers, in view coordinates, and
    /// the font there. At a newline or the end of the text it's as wide as
    /// a typical character.
    private func characterBox(at index: Int) -> (rect: NSRect, font: NSFont)? {
        guard let layoutManager, let textContainer, let storage = textStorage else { return nil }
        let origin = textContainerOrigin
        let length = storage.length
        let index = min(index, length)
        let font: NSFont
        var x: CGFloat
        var baseline: CGFloat
        var width: CGFloat?

        if index < length {
            font = storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont ?? Theme.body
            let glyph = layoutManager.glyphIndexForCharacter(at: index)
            var lineGlyphs = NSRange()
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
            let location = layoutManager.location(forGlyphAt: glyph)
            x = line.minX + location.x
            // The newline of an empty line sits at the bottom of its line
            // instead of on the baseline, so its baseline is where the
            // font puts it, as on the extra line fragment.
            baseline = lineGlyphs.location == glyph && isNewline(index)
                ? line.minY + font.ascender : line.minY + location.y
            if !isNewline(index) {
                let characters = (storage.string as NSString).rangeOfComposedCharacterSequence(at: index)
                let glyphs = layoutManager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
                let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                width = bounds.width
            }
        } else if length == 0 || isNewline(length - 1) {
            // AppKit lays out the empty line after a final newline, or an
            // empty text, as the extra line fragment, once layout reaches
            // the end.
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: max(length - 1, 0), length: min(length, 1)))
            font = typingAttributes[.font] as? NSFont ?? Theme.body
            let line = layoutManager.extraLineFragmentRect
            x = line.minX + textContainer.lineFragmentPadding
            baseline = line.minY + font.ascender
        } else {
            let glyph = max(layoutManager.numberOfGlyphs - 1, 0)
            font = storage.attribute(.font, at: max(length - 1, 0), effectiveRange: nil) as? NSFont ?? Theme.body
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let bounds = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
            x = bounds.maxX
            baseline = line.minY + layoutManager.location(forGlyphAt: glyph).y
        }
        let top = baseline - font.ascender
        let height = font.ascender - font.descender
        let characterWidth = max(width ?? font.pointSize * 0.55, 2)
        return (NSRect(x: origin.x + x, y: origin.y + top, width: characterWidth, height: height), font)
    }

    private func drawCursor() {
        guard let rect = cursorRect() else { return }
        Theme.cursor.setFill()
        rect.fill()
    }

    // MARK: Moving and scrolling

    /// Scrolls the cursor's line to the middle of the window, as far as
    /// the text goes, for typewriter mode.
    func centerCursorLine() {
        guard let line = cursorLineRect() else { return }
        let visible = visibleRect
        let y = min(max(line.midY - visibleHeight / 2, 0), scrollBottom)
        if abs(y - visible.minY) > 0.5 {
            scroll(NSPoint(x: visible.minX, y: y))
        }
    }

    /// The cursor's line, as tall as its font, in view coordinates.
    func cursorLineRect() -> NSRect? {
        characterBox(at: cursorIndex)?.rect
    }

    /// The end of the last line, before the file's final newline. Neovim
    /// keeps that newline as the file's end of line, so the cursor can't go
    /// past it, onto the empty line NSTextView shows after it.
    private var lastLineEnd: Int {
        guard let storage = textStorage else { return 0 }
        return storage.string.hasSuffix("\n") ? storage.length - 1 : storage.length
    }

    /// The last line the cursor can be on, as tall as its font, in view
    /// coordinates.
    func lastLineRect() -> NSRect? {
        characterBox(at: lastLineEnd)?.rect
    }

    /// Moves the cursor to the end of the last line, unless it's on that
    /// line already.
    func moveCursorToLastLine() {
        guard let last = lastLineRect(), let line = cursorLineRect(), abs(last.midY - line.midY) > 0.5 else { return }
        if let session {
            session.moveCursor(to: lastLineEnd)
        } else {
            setSelectedRange(NSRange(location: lastLineEnd, length: 0))
        }
    }

    func scroll(lineContaining index: Int, to position: ScrollPosition) {
        guard let layoutManager, let storage = textStorage, storage.length > 0 else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(index, storage.length - 1))
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            .offsetBy(dx: 0, dy: textContainerOrigin.y)
        let visible = visibleRect
        let y: CGFloat
        switch position {
        case .center: y = line.midY - visible.height / 2
        case .top: y = line.minY - textContainerInset.height
        case .bottom: y = line.maxY - visible.height + textContainerInset.height
        }
        scroll(NSPoint(x: visible.minX, y: min(max(y, 0), max(frame.height - visible.height, 0))))
    }

    /// The character nearest a point in view coordinates, on the line there.
    private func index(nearest point: NSPoint) -> Int {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return 0 }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        return min(layoutManager.characterIndexForGlyph(at: glyph), storage.length)
    }

    private func lineRect(at index: Int) -> NSRect {
        guard let layoutManager, let storage = textStorage, storage.length > 0 else { return .zero }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(index, storage.length - 1))
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }
}

extension EditorTextView: NSTextStorageDelegate {
    nonisolated func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            let edit = Edit(range: editedRange, delta: delta)
            pendingEdit = pendingEdit.map { $0.then(edit) } ?? edit
            scheduleRefresh()
        }
    }
}

extension EditorTextView: @MainActor VimSessionHost {
    var text: NSString {
        textStorage?.mutableString ?? ""
    }

    func applyChange(in range: NSRange, with string: String) {
        guard let storage = textStorage else { return }
        // AppKit moves temporary attributes along with the text, so the
        // character the block cursor showed inverted could move away from
        // where updateCursor looks for it.
        if let inverted = invertedCharacter {
            layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: inverted)
            invertedCharacter = nil
        }
        endFlash()
        applyingVim { storage.replaceCharacters(in: range, with: string) }
        (window?.windowController?.document as? NSDocument)?.updateChangeCount(.changeDone)
    }

    func vimStateDidChange() {
        guard let session else { return }
        let length = textStorage?.length ?? 0
        let ranges = session.selection.isEmpty
            ? [NSRange(location: min(session.cursor, length), length: 0)] : session.selection
        applyingVim {
            setSelectedRanges(ranges.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
        }
        // Typewriter mode centers the cursor's line in refresh instead.
        if !typewriter.isOn {
            scrollRangeToVisible(NSRange(location: cursorIndex, length: 0))
        }
        refresh()
    }

    var continuesLists: Bool {
        preview != nil
    }

    var clipboard: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue {
                NSPasteboard.general.setString(newValue, forType: .string)
            }
        }
    }

    var visibleRange: NSRange {
        guard let layoutManager, let textContainer else { return NSRange() }
        let rect = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    func showLeapLabels(_ labels: [LeapLabel]) {
        guard labels != leapLabels else { return }
        leapLabels = labels
        setNeedsDisplay(visibleRect)
    }

    private func nextCharacter(after offset: Int) -> Int {
        guard let storage = textStorage, offset < storage.length else { return offset }
        return NSMaxRange((storage.string as NSString).rangeOfComposedCharacterSequence(at: offset))
    }

    /// As leap's offset_labels: each match's two characters get a tint, and
    /// its label covers the character after them, so the second character
    /// stays readable while you type it. A match whose pair ends the line
    /// has its label on the line's end, and a match on an empty line on
    /// the line itself. A target in another group gets an empty tag.
    private func drawLeapLabels() {
        for target in leapLabels {
            guard let first = characterBox(at: target.offset) else { continue }
            var after = nextCharacter(after: target.offset)
            if !isNewline(after) {
                after = nextCharacter(after: after)
            }
            var rect = first.rect
            if let end = characterBox(at: after), end.rect.minY == first.rect.minY {
                Theme.leapMatch.setFill()
                NSRect(x: rect.minX, y: rect.minY, width: end.rect.minX - rect.minX, height: rect.height).fill()
                rect = end.rect
            }
            guard let label = target.label else {
                Theme.leapOtherGroup.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
                continue
            }
            let text = NSAttributedString(
                string: String(label),
                attributes: [
                    .font: NSFontManager.shared.convert(first.font, toHaveTrait: .boldFontMask),
                    .foregroundColor: Theme.leapLabelText,
                ])
            let size = text.size()
            rect.size.width = max(rect.width, size.width + 4)
            Theme.leapLabel.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.minY + (rect.height - size.height) / 2))
        }
    }

    func showCompletion(_ menu: CompletionMenu?) {
        guard let menu, !menu.items.isEmpty else {
            completionView?.removeFromSuperview()
            completionView = nil
            return
        }
        if let view = completionView, view.completion.start == menu.start {
            view.update(menu)
        } else {
            completionView?.removeFromSuperview()
            let view = CompletionMenuView(menu: menu, font: characterBox(at: menu.start)?.font ?? Theme.body)
            addSubview(view)
            completionView = view
        }
        placeCompletionMenu()
    }

    /// Puts the menu's words under the word being completed, or over it
    /// when there's no room under it, and inside the view.
    private func placeCompletionMenu() {
        guard let view = completionView, let word = characterBox(at: view.completion.start)?.rect else { return }
        let visible = visibleRect
        let size = view.frame.size
        let gap: CGFloat = 4
        let x = max(min(word.minX - CompletionMenuView.padding.width, visible.maxX - size.width - gap), visible.minX + gap)
        var y = word.maxY + gap
        if y + size.height > visible.maxY, word.minY - gap - size.height >= visible.minY {
            y = word.minY - gap - size.height
        }
        view.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func flash(_ ranges: [NSRange]) {
        guard let layoutManager, let length = textStorage?.length else { return }
        endFlash()
        flashed = ranges.filter { NSMaxRange($0) <= length }
        for range in flashed {
            layoutManager.addTemporaryAttribute(.backgroundColor, value: Theme.flash, forCharacterRange: range)
        }
        flashGeneration += 1
        let generation = flashGeneration
        guard Self.flashDuration.isFinite else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flashDuration) { [weak self] in
            guard let self, self.flashGeneration == generation else { return }
            self.endFlash()
        }
    }

    private func endFlash() {
        for range in flashed {
            layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        }
        flashed = []
    }

    func showFind(backward: Bool) {
        findsBackward = backward
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(item)
    }

    func displayLineMove(from index: Int, by count: Int, x: Double) -> Int {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return index }
        let glyphCount = layoutManager.numberOfGlyphs
        var glyph = min(layoutManager.glyphIndexForCharacter(at: min(index, storage.length)), glyphCount - 1)
        var lineGlyphs = NSRange()
        var line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        for _ in 0..<abs(count) {
            if count > 0 {
                guard NSMaxRange(lineGlyphs) < glyphCount else { break }
                glyph = NSMaxRange(lineGlyphs)
            } else {
                guard lineGlyphs.location > 0 else { break }
                glyph = lineGlyphs.location - 1
            }
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        }
        let point = NSPoint(x: min(x, Double(line.maxX)), y: line.midY)
        var fraction: CGFloat = 0
        var target = layoutManager.glyphIndex(for: point, in: textContainer, fractionOfDistanceThroughGlyph: &fraction)
        target = min(max(target, lineGlyphs.location), max(NSMaxRange(lineGlyphs) - 1, lineGlyphs.location))
        return layoutManager.characterIndexForGlyph(at: target)
    }

    func x(of index: Int) -> Double {
        guard let layoutManager, let storage = textStorage, index < storage.length else { return 0 }
        let glyph = layoutManager.glyphIndexForCharacter(at: index)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return Double(line.minX + layoutManager.location(forGlyphAt: glyph).x)
    }

    func scroll(_ command: ScrollCommand, count: Int, cursor: Int) -> Int? {
        let visible = visibleRect
        let lineHeight = Theme.bodySize + Theme.lineSpacing + 4
        let cursorLine = lineRect(at: cursor)
        let cursorX = x(of: cursor) + Double(textContainerOrigin.x)
        // Scrolls by `delta` and moves the cursor as far, as vim's Ctrl-D does.
        func scrollAndMove(by delta: CGFloat) -> Int {
            let top = min(max(visible.minY + delta, 0), max(frame.height - visible.height, 0))
            scroll(NSPoint(x: visible.minX, y: top))
            return index(nearest: NSPoint(x: cursorX, y: cursorLine.midY + delta))
        }
        // Keeps the cursor on screen after scrolling by lines.
        func keepVisible() -> Int? {
            let now = visibleRect
            if cursorLine.minY < now.minY {
                return index(nearest: NSPoint(x: cursorX, y: now.minY + lineHeight))
            }
            if cursorLine.maxY > now.maxY {
                return index(nearest: NSPoint(x: cursorX, y: now.maxY - lineHeight))
            }
            return nil
        }
        let lines = CGFloat(count)
        // Typewriter mode keeps the cursor's line in the middle, so the
        // commands that move the text and not the cursor turn it off.
        switch command {
        case .center:
            scroll(lineContaining: cursor, to: .center)
            return nil
        case .top:
            typewriter.turnOff()
            scroll(lineContaining: cursor, to: .top)
            return nil
        case .bottom:
            typewriter.turnOff()
            scroll(lineContaining: cursor, to: .bottom)
            return nil
        case .halfPageDown: return scrollAndMove(by: visible.height / 2 * lines)
        case .halfPageUp: return scrollAndMove(by: -visible.height / 2 * lines)
        case .pageDown: return scrollAndMove(by: (visible.height - 2 * lineHeight) * lines)
        case .pageUp: return scrollAndMove(by: -(visible.height - 2 * lineHeight) * lines)
        case .lineDown:
            typewriter.turnOff()
            scroll(NSPoint(x: visible.minX, y: min(visible.minY + lineHeight * lines, max(frame.height - visible.height, 0))))
            return keepVisible()
        case .lineUp:
            typewriter.turnOff()
            scroll(NSPoint(x: visible.minX, y: max(visible.minY - lineHeight * lines, 0)))
            return keepVisible()
        case .screenTop:
            return index(nearest: NSPoint(x: textContainerOrigin.x, y: visible.minY + textContainerInset.height + lineHeight * (lines - 0.5)))
        case .screenMiddle:
            return index(nearest: NSPoint(x: textContainerOrigin.x, y: visible.midY))
        case .screenBottom:
            return index(nearest: NSPoint(x: textContainerOrigin.x, y: visible.maxY - lineHeight * (lines - 0.5)))
        }
    }
}
