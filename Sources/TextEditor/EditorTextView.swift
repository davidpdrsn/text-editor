import AppKit
import EditorCore

/// The editor: an `NSTextView` that sends keys to the vim engine, draws a
/// red block cursor in normal and visual mode and a red bar in insert mode,
/// and keeps the markdown live preview up to date.
@MainActor
final class EditorTextView: NSTextView {
    let engine = VimEngine()
    var preview: LivePreview?
    /// Render mode shows the cursor in a window that is never key.
    var alwaysShowsCursor = false
    var onModeChange: ((Mode) -> Void)?

    /// Set while the engine handles a key, so the selection changes it makes
    /// aren't mistaken for clicks.
    private var isEngineDriving = false
    /// Undo groups the engine opened, plus one per event for other edits.
    private var changeDepth = 0
    /// The edits since live preview last restyled, as one.
    private var pendingEdit: Edit?
    private var refreshScheduled = false
    /// The character drawn inverted under the block cursor.
    private var invertedCharacter: NSRange?
    private var lastCursorRect: NSRect?
    /// The find bar moved the selection, so returning to the text collapses it.
    private var selectionMovedByFind = false
    private var lastMode: Mode = .normal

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
        allowsUndo = true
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
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        layoutManager?.delegate = glyphs
        textStorage?.delegate = self
        engine.host = self
    }

    /// Plain text files: one monospaced font, no live preview.
    func usePlainText() {
        preview = nil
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

    /// Starts over after the text was loaded: normal mode at the start, styled.
    func textDidLoad() {
        isEngineDriving = true
        setSelectedRange(NSRange(location: 0, length: 0))
        engine.reset()
        isEngineDriving = false
        if let preview {
            typingAttributes = [.font: Theme.body, .foregroundColor: Theme.text]
            preview.reparse(active: activeRange)
        } else {
            usePlainText()
        }
        updateCursor()
    }

    // MARK: Layout

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A centered column of readable width, like Obsidian's readable line length.
        let margin = max(Theme.minimumMargin, ((newSize.width - Theme.readableWidth) / 2).rounded())
        if abs(textContainerInset.width - margin) > 0.5 {
            textContainerInset = NSSize(width: margin, height: textContainerInset.height)
        }
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        guard !hasMarkedText(), let key = Self.key(for: event) else {
            super.keyDown(with: event)
            refresh()
            return
        }
        let handled = drivingEngine { engine.handle(key) }
        if !handled {
            super.keyDown(with: event)
        }
        refresh()
    }

    static func key(for event: NSEvent) -> Key? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) { return nil }
        switch event.keyCode {
        case 53: return .escape
        case 36, 76: return .enter
        case 51: return .backspace
        case 48: return .tab
        case 123: return .left
        case 124: return .right
        case 125: return .down
        case 126: return .up
        default: break
        }
        if modifiers.contains(.control), let c = event.charactersIgnoringModifiers?.lowercased().first {
            return .ctrl(c)
        }
        return event.characters?.first.map(Key.char)
    }

    private func drivingEngine<T>(_ body: () -> T) -> T {
        let wasDriving = isEngineDriving
        isEngineDriving = true
        defer { isEngineDriving = wasDriving }
        return body()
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
        refresh()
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
        drivingEngine {
            beginChange()
            replace(box.range, with: box.checked ? " " : "x")
            endChange()
        }
        refresh()
        return true
    }

    // MARK: Selection and focus

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard engine.host != nil else { return }
        if window?.firstResponder !== self, !isEngineDriving {
            selectionMovedByFind = true
        }
        if !stillSelectingFlag, !isEngineDriving {
            drivingEngine { engine.selectionDidChange() }
        }
        invalidateRestorableState()
        scheduleRefresh()
    }

    // MARK: Restoration

    private static let cursorKey = "cursor"

    override func encodeRestorableState(with coder: NSCoder) {
        super.encodeRestorableState(with: coder)
        coder.encode(selectedRange().location, forKey: Self.cursorKey)
    }

    /// Puts the cursor back where it was when the app quit.
    override func restoreState(with coder: NSCoder) {
        super.restoreState(with: coder)
        guard coder.containsValue(forKey: Self.cursorKey) else { return }
        let cursor = min(coder.decodeInteger(forKey: Self.cursorKey), textStorage?.length ?? 0)
        drivingEngine {
            setSelectedRange(NSRange(location: cursor, length: 0))
            engine.reset()
        }
        refresh()
        scroll(lineContaining: engine.cursor, to: .center)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, selectionMovedByFind {
            // Back from the find bar: the cursor goes to the match, in normal mode.
            selectionMovedByFind = false
            drivingEngine {
                setSelectedRange(NSRange(location: selectedRange().location, length: 0))
                engine.reset()
            }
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
    }

    @objc private func windowKeyChanged() {
        updateCursor(force: true)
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
        if engine.mode != lastMode {
            lastMode = engine.mode
            onModeChange?(engine.mode)
        }
        updateCursor()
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

    private var isBlockCursor: Bool {
        engine.mode != .insert
    }

    private var cursorIndex: Int {
        if case .visual = engine.mode { return engine.cursor }
        return selectedRange().location
    }

    private func updateCursor(force: Bool = false) {
        guard let layoutManager, let storage = textStorage else { return }
        var inverted: NSRange?
        let index = cursorIndex
        if isBlockCursor, showsCursor, index < storage.length, !isNewline(index) {
            inverted = (storage.string as NSString).rangeOfComposedCharacterSequence(at: index)
        }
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
        guard showsCursor, let layoutManager, let textContainer, let storage = textStorage else { return nil }
        let origin = textContainerOrigin
        let length = storage.length
        let index = min(cursorIndex, length)
        let font: NSFont
        var x: CGFloat
        var baseline: CGFloat
        var width: CGFloat?

        if index < length {
            font = storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont ?? Theme.body
            let glyph = layoutManager.glyphIndexForCharacter(at: index)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = layoutManager.location(forGlyphAt: glyph)
            x = line.minX + location.x
            baseline = line.minY + location.y
            if !isNewline(index) {
                let characters = (storage.string as NSString).rangeOfComposedCharacterSequence(at: index)
                let glyphs = layoutManager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
                let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                width = bounds.width
            }
        } else if layoutManager.extraLineFragmentRect != .zero {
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
        let cursorWidth = isBlockCursor ? max(width ?? font.pointSize * 0.55, 2) : 2
        return NSRect(x: origin.x + x, y: origin.y + top, width: cursorWidth, height: height)
    }

    /// Called by the layout manager between the selection and the glyphs.
    func drawCursor() {
        guard let rect = cursorRect() else { return }
        Theme.cursor.setFill()
        rect.fill()
    }

    // MARK: Undo

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        // The undo manager groups only what this view groups. An edit outside
        // an engine change gets a group that ends with the current event.
        if changeDepth == 0 {
            beginChange()
            RunLoop.main.perform { [weak self] in
                MainActor.assumeIsolated { self?.endChange() }
            }
        }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    @objc func undo(_ sender: Any?) {
        menuUndo { undoChange() }
    }

    @objc func redo(_ sender: Any?) {
        menuUndo { redoChange() }
    }

    private func menuUndo(_ body: () -> Void) {
        drivingEngine {
            if engine.mode == .insert {
                engine.handle(.escape)
            }
            body()
            engine.reset()
        }
        refresh()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            (item as? NSMenuItem)?.title = undoManager?.undoMenuItemTitle ?? "Undo"
            return undoManager?.canUndo ?? false
        case #selector(redo(_:)):
            (item as? NSMenuItem)?.title = undoManager?.redoMenuItemTitle ?? "Redo"
            return undoManager?.canRedo ?? false
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
}

extension EditorTextView: NSTextStorageDelegate {
    nonisolated func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            engine.textDidChange(in: editedRange, changeInLength: delta)
            let edit = Edit(range: editedRange, delta: delta)
            pendingEdit = pendingEdit.map { $0.then(edit) } ?? edit
            if changeDepth > 0 {
                // Typing inside an open undo group still counts as a change for
                // autosave, before the group closes.
                (window?.windowController?.document as? NSDocument)?.updateChangeCount(.changeDone)
            }
            scheduleRefresh()
        }
    }
}

extension EditorTextView: @MainActor VimHost {
    var text: NSString {
        textStorage?.mutableString ?? ""
    }

    var selection: NSRange {
        selectedRange()
    }

    func setSelection(_ ranges: [NSRange]) {
        let values = ranges.map { NSValue(range: $0) }
        drivingEngine {
            setSelectedRanges(values, affinity: .downstream, stillSelecting: false)
        }
        if let first = ranges.first {
            let index = engine.mode == .insert ? first.location : cursorIndex
            scrollRangeToVisible(NSRange(location: min(index, textStorage?.length ?? 0), length: 0))
        }
    }

    func replace(_ range: NSRange, with string: String) {
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: string) else { return }
        storage.replaceCharacters(in: range, with: string)
        didChangeText()
    }

    func beginChange() {
        if changeDepth == 0 {
            breakUndoCoalescing()
            undoManager?.beginUndoGrouping()
        }
        changeDepth += 1
    }

    func endChange() {
        guard changeDepth > 0 else { return }
        changeDepth -= 1
        if changeDepth == 0 {
            breakUndoCoalescing()
            undoManager?.endUndoGrouping()
        }
    }

    func undoChange() {
        guard changeDepth == 0, let undoManager, undoManager.canUndo else { return }
        undoManager.undo()
    }

    func redoChange() {
        guard changeDepth == 0, let undoManager, undoManager.canRedo else { return }
        undoManager.redo()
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

    var searchString: String? {
        get { NSPasteboard(name: .find).string(forType: .string) }
        set {
            let pasteboard = NSPasteboard(name: .find)
            pasteboard.clearContents()
            if let newValue {
                pasteboard.setString(newValue, forType: .string)
            }
        }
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

    var visibleLineCount: Int {
        max(Int(visibleRect.height / (Theme.bodySize + Theme.lineSpacing + 4)), 2)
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
        scroll(NSPoint(x: visible.minX, y: max(y, 0)))
    }

    func showFind() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(item)
    }
}
