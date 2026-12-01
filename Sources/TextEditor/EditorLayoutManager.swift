import AppKit
import EditorCore

/// Draws what live preview adds around the text: code block backgrounds,
/// quote bars, table grids, rules, inline code backgrounds, checkboxes and
/// images. Also draws a block cursor, between the selection and the glyphs.
@MainActor
final class EditorLayoutManager: NSLayoutManager {
    nonisolated override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        onMain { $0.drawBlocks(glyphsToShow, origin: origin) }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        onMain { ($0.firstTextView as? EditorTextView)?.drawCursorUnderGlyphs() }
    }

    nonisolated override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        onMain { $0.drawOverlays(glyphsToShow, origin: origin) }
    }

    /// AppKit draws on the main thread, but NSLayoutManager's drawing methods
    /// aren't marked as main actor isolated. This checks it at runtime.
    nonisolated private func onMain(_ body: @MainActor (EditorLayoutManager) -> Void) {
        nonisolated(unsafe) let manager = self
        MainActor.assumeIsolated { body(manager) }
    }

    // MARK: Geometry

    private var storageLength: Int { textStorage?.length ?? 0 }

    /// The union of the line fragments that hold `range`, in view coordinates.
    private func lineRect(for range: NSRange, origin: NSPoint) -> NSRect? {
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: storageLength))
        guard clamped.length > 0 else { return nil }
        let glyphs = glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
        var union: NSRect?
        enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, _ in
            union = union.map { $0.union(rect) } ?? rect
        }
        return union?.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func lineFragment(at index: Int, origin: NSPoint) -> NSRect {
        let glyph = glyphIndexForCharacter(at: index)
        return lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: origin.x, dy: origin.y)
    }

    private var containerWidth: CGFloat {
        textContainers.first?.size.width ?? 0
    }

    private var padding: CGFloat {
        textContainers.first?.lineFragmentPadding ?? 0
    }

    // MARK: Behind the text

    private func drawBlocks(_ glyphs: NSRange, origin: NSPoint) {
        guard let storage = textStorage, glyphs.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var seen = Set<ObjectIdentifier>()
        storage.enumerateAttribute(.block, in: characters) { value, _, _ in
            guard let mark = value as? BlockMark, seen.insert(ObjectIdentifier(mark)).inserted else { return }
            switch mark.block.kind {
            case .code:
                guard let rect = lineRect(for: mark.block.range, origin: origin) else { return }
                Theme.codeBackground.setFill()
                let box = NSRect(x: origin.x, y: rect.minY, width: containerWidth, height: rect.height)
                NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            case .quote(let depth):
                guard let rect = lineRect(for: mark.block.range, origin: origin) else { return }
                Theme.quoteBar.setFill()
                let x = origin.x + padding + CGFloat(depth - 1) * LivePreview.quoteIndent + 2
                let bar = NSRect(x: x, y: rect.minY, width: 3, height: rect.height - Theme.lineSpacing)
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
            case .table:
                if let layout = mark.table {
                    drawTable(layout, origin: origin)
                }
            case .image:
                break
            }
        }
        storage.enumerateAttribute(.inlineCode, in: characters) { value, range, _ in
            guard value != nil else { return }
            drawInlineCodeBackground(range, origin: origin)
        }
        storage.enumerateAttribute(.conceal, in: characters) { value, range, _ in
            guard let mark = value as? ConcealMark, mark.kind == .rule else { return }
            let line = lineFragment(at: range.location, origin: origin)
            Theme.rule.setFill()
            let y = (line.minY + (line.height - Theme.lineSpacing) / 2).rounded()
            NSRect(x: origin.x + padding, y: y, width: containerWidth - 2 * padding, height: 1).fill()
        }
    }

    private func drawInlineCodeBackground(_ range: NSRange, origin: NSPoint) {
        guard let container = textContainers.first else { return }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        Theme.codeBackground.setFill()
        enumerateEnclosingRects(
            forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
        ) { rect, _ in
            var box = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -3, dy: 0)
            box.size.height -= Theme.lineSpacing
            box = box.insetBy(dx: 0, dy: 1)
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        }
    }

    private func drawTable(_ layout: TableLayout, origin: NSPoint) {
        let rows = layout.table.rows.compactMap { $0.first.map { lineFragment(at: $0.location, origin: origin) } }
        guard let first = rows.first, let last = rows.last else { return }
        let left = origin.x + padding
        let frame = NSRect(x: left, y: first.minY, width: layout.width, height: last.maxY - first.minY)

        Theme.tableHeader.setFill()
        let header = NSBezierPath(roundedRect: NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: first.height), xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).addClip()
        header.fill()
        NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: first.height).fill()
        NSGraphicsContext.restoreGraphicsState()

        Theme.tableBorder.setStroke()
        let border = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        border.lineWidth = 1
        border.stroke()
        Theme.tableBorder.setFill()
        for row in rows.dropLast() {
            NSRect(x: frame.minX, y: (row.maxY - 1).rounded(), width: frame.width, height: 1).fill()
        }
        for column in 1..<max(layout.columnWidths.count, 1) {
            NSRect(x: (left + layout.boundary(column)).rounded(), y: frame.minY, width: 1, height: frame.height).fill()
        }
    }

    // MARK: Over the text

    private func drawOverlays(_ glyphs: NSRange, origin: NSPoint) {
        guard let storage = textStorage, glyphs.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(.conceal, in: characters) { value, range, _ in
            guard let mark = value as? ConcealMark, case .checkbox(let checked) = mark.kind,
                NSLocationInRange(mark.concealment.range.location, range)
            else { return }
            if let rect = checkboxRect(at: mark.concealment.range.location, origin: origin) {
                drawCheckbox(in: rect, checked: checked)
            }
        }
        var seen = Set<ObjectIdentifier>()
        storage.enumerateAttribute(.block, in: characters) { value, _, _ in
            guard let mark = value as? BlockMark, seen.insert(ObjectIdentifier(mark)).inserted,
                case .image = mark.block.kind, let image = mark.image,
                mark.block.range.location < storageLength
            else { return }
            let glyph = glyphIndexForCharacter(at: mark.block.range.location)
            let used = lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            let size = LivePreview.imageSize(image)
            let rect = NSRect(x: origin.x + padding, y: origin.y + used.maxY + 6, width: size.width, height: size.height)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).addClip()
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Where the checkbox for the task marker at `index` is drawn.
    func checkboxRect(at index: Int, origin: NSPoint) -> NSRect? {
        guard index < storageLength else { return nil }
        let glyph = glyphIndexForCharacter(at: index)
        let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = location(forGlyphAt: glyph)
        let size = Theme.bodySize + 1
        let baseline = origin.y + line.minY + location.y
        return NSRect(x: origin.x + line.minX + location.x + 1, y: baseline - size * 0.82, width: size, height: size)
    }

    private func drawCheckbox(in rect: NSRect, checked: Bool) {
        let name = checked ? "checkmark.square.fill" : "square"
        let colors: [NSColor] = checked ? [.white, Theme.checkbox] : [Theme.secondary]
        let configuration = NSImage.SymbolConfiguration(pointSize: rect.height * 0.9, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: colors))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return }
        let size = image.size
        let target = NSRect(
            x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        image.draw(in: target)
    }
}
