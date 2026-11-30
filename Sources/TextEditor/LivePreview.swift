import AppKit
import EditorCore

extension NSAttributedString.Key {
    /// A `ConcealMark` on syntax that live preview hides or draws differently.
    static let conceal = NSAttributedString.Key("TextEditor.conceal")
    /// A `BlockMark` on every character of a block to draw around.
    static let block = NSAttributedString.Key("TextEditor.block")
    /// The destination of a link, which Command-click opens.
    static let linkTarget = NSAttributedString.Key("TextEditor.linkTarget")
    /// Inline code, which gets a rounded background.
    static let inlineCode = NSAttributedString.Key("TextEditor.inlineCode")
}

final class ConcealMark: NSObject {
    /// Moves with the text when an edit before it doesn't restyle it.
    var concealment: Concealment
    let table: TableLayout?

    init(_ concealment: Concealment, table: TableLayout?) {
        self.concealment = concealment
        self.table = table
    }

    var kind: Concealment.Kind { concealment.kind }
}

final class BlockMark: NSObject {
    /// Moves with the text when an edit before it doesn't restyle it.
    var block: Block
    /// Set for a table that live preview draws as a grid, that is, one the
    /// cursor isn't in.
    var table: TableLayout?
    var image: NSImage?

    init(_ block: Block) {
        self.block = block
    }
}

/// Column widths of a table drawn as a grid. Each `|` takes the width that
/// moves the next cell to its column.
final class TableLayout {
    static let padding: CGFloat = 10

    /// Moves with the text when an edit before it doesn't restyle it.
    var table: Table
    /// The width of each cell's content, by row and column.
    let cellWidths: [[CGFloat]]
    let columnWidths: [CGFloat]

    init(table: Table, cellWidths: [[CGFloat]]) {
        self.table = table
        self.cellWidths = cellWidths
        let columns = max(cellWidths.map(\.count).max() ?? 0, table.alignments.count)
        columnWidths = (0..<columns).map { column in
            cellWidths.map { column < $0.count ? $0[column] : 0 }.max() ?? 0
        }
    }

    /// Where column `column` starts, from the table's left edge.
    func boundary(_ column: Int) -> CGFloat {
        columnWidths.prefix(column).reduce(0) { $0 + $1 + 2 * Self.padding }
    }

    var width: CGFloat { boundary(columnWidths.count) }

    /// Where the content of a cell starts, from the table's left edge.
    func contentX(row: Int, column: Int) -> CGFloat {
        let start = boundary(column) + Self.padding
        guard row < cellWidths.count, column < cellWidths[row].count, column < columnWidths.count else { return start }
        let slack = columnWidths[column] - cellWidths[row][column]
        let alignment = column < table.alignments.count ? table.alignments[column] : .leading
        switch alignment {
        case .leading: return start
        case .center: return start + slack / 2
        case .trailing: return start + slack
        }
    }
}

/// Styles a markdown document's text storage from its `MarkdownSyntax` and
/// keeps the syntax around the cursor revealed.
@MainActor
final class LivePreview {
    static let checkboxWidth: CGFloat = Theme.bodySize * 1.45
    static let quoteIndent: CGFloat = 20

    private let parser: MarkdownParser
    private let storage: NSTextStorage
    private let images: ImageStore
    var documentDirectory: URL?

    private(set) var syntax = MarkdownSyntax()
    private var active = NSRange(location: 0, length: 0)
    private var concealed: [Concealment] = []
    private var blockMarks: [BlockMark] = []
    private var tableLayouts: [Int: TableLayout] = [:]
    /// Heading levels by the offset of the heading's line.
    private var headingLevels: [Int: Int] = [:]

    /// Called when an image finishes loading and the text needs layout again.
    var onImageLoaded: (() -> Void)?

    /// Nil when the markdown grammars can't be found.
    init?(storage: NSTextStorage, images: ImageStore, documentDirectory: URL?) {
        guard let grammars = Grammars.locate(), let parser = MarkdownParser(grammars: grammars) else { return nil }
        self.parser = parser
        self.storage = storage
        self.images = images
        self.documentDirectory = documentDirectory
    }

    private var string: NSString { storage.mutableString }

    /// Parses the whole text again and restyles it.
    func reparse(active: NSRange) {
        syntax = parser.parse(string)
        self.active = active
        concealed = syntax.concealments(revealing: active, in: string)
        blockMarks = syntax.blocks.map(BlockMark.init)
        tableLayouts = [:]
        indexHeadings()
        apply(in: NSRange(location: 0, length: string.length))
    }

    /// Parses the text again after `edit` and restyles the lines whose
    /// preview changed: the edited ones, syntax the edit made or broke, and
    /// syntax the cursor revealed or concealed by moving.
    func update(after edit: Edit, active: NSRange) {
        let old = syntax
        syntax = parser.parse(string)
        var dirty = syntax.changedRange(from: old, by: edit)

        let oldLines = string.lineRange(for: clampRange(edit.covering(self.active)))
        let lines = string.lineRange(for: clampRange(active))
        self.active = active
        for concealment in syntax.concealments
        where MarkdownSyntax.reveals(lines, concealment.unit) != MarkdownSyntax.reveals(oldLines, concealment.unit) {
            dirty = NSUnionRange(dirty, concealment.unit)
        }
        concealed = syntax.concealments(revealing: active, in: string)

        shiftMarks(after: edit)
        // Blocks that only moved keep their mark, and with it a loaded
        // image and a table's measured columns.
        var moved: [Block: BlockMark] = [:]
        for mark in blockMarks {
            moved[mark.block] = mark
        }
        blockMarks = syntax.blocks.map { moved[$0] ?? BlockMark($0) }
        tableLayouts = [:]
        for mark in blockMarks {
            if case .table(let index) = mark.block.kind, let layout = mark.table {
                tableLayouts[index] = layout
            }
        }
        indexHeadings()
        apply(in: string.lineRange(for: clampRange(dirty)))
    }

    /// The text storage moved the attributes after an edit along with the
    /// text, but the marks among them still hold the ranges from before it.
    /// Marks the edit touched get replaced when their lines are restyled.
    private func shiftMarks(after edit: Edit) {
        guard edit.delta != 0, NSMaxRange(edit.range) < string.length else { return }
        let after = NSRange(location: NSMaxRange(edit.range), length: string.length - NSMaxRange(edit.range))
        var tables = Set<ObjectIdentifier>()
        func shift(_ layout: TableLayout?) {
            guard let layout, tables.insert(ObjectIdentifier(layout)).inserted else { return }
            layout.table.range.location += edit.delta
            layout.table.delimiterRow.location += edit.delta
            layout.table.rows = layout.table.rows.map { $0.map { NSRange(location: $0.location + edit.delta, length: $0.length) } }
        }
        var previous: AnyObject?
        storage.enumerateAttribute(.conceal, in: after) { value, _, _ in
            guard let mark = value as? ConcealMark, mark !== previous else { return }
            previous = mark
            if let range = edit.shifted(mark.concealment.range), let unit = edit.shifted(mark.concealment.unit) {
                mark.concealment.range = range
                mark.concealment.unit = unit
                shift(mark.table)
            }
        }
        storage.enumerateAttribute(.block, in: after) { value, _, _ in
            guard let mark = value as? BlockMark, mark !== previous else { return }
            previous = mark
            if let range = edit.shifted(mark.block.range) {
                mark.block.range = range
                shift(mark.table)
            }
        }
    }

    private func indexHeadings() {
        headingLevels = [:]
        for styled in syntax.styles {
            if case .heading(let level) = styled.style {
                headingLevels[styled.range.location] = level
            }
        }
    }

    /// Reveals the syntax around `range` and conceals it where the cursor left.
    func setActive(_ range: NSRange) {
        guard range != active else { return }
        let lines = string.lineRange(for: clampRange(range))
        let oldLines = string.lineRange(for: clampRange(active))
        active = range
        guard lines != oldLines else { return }
        let changed = syntax.concealments.filter {
            MarkdownSyntax.reveals(lines, $0.unit) != MarkdownSyntax.reveals(oldLines, $0.unit)
        }
        guard !changed.isEmpty else { return }
        concealed = syntax.concealments(revealing: range, in: string)
        var dirty = changed[0].unit
        for concealment in changed.dropFirst() {
            dirty = NSUnionRange(dirty, concealment.unit)
        }
        apply(in: string.lineRange(for: dirty))
    }

    private func clampRange(_ range: NSRange) -> NSRange {
        let start = min(range.location, string.length)
        return NSRange(location: start, length: min(range.length, string.length - start))
    }

    // MARK: Applying attributes

    private func apply(in range: NSRange) {
        guard range.length > 0 || string.length == 0 else { return }
        storage.beginEditing()
        storage.setAttributes([.font: Theme.body, .foregroundColor: Theme.text], range: range)
        for styled in syntax.styles {
            let clipped = NSIntersectionRange(styled.range, range)
            guard clipped.length > 0 else { continue }
            apply(styled.style, to: clipped)
        }
        let blocks = blockMarks.filter { NSIntersectionRange($0.block.range, range).length > 0 }
        layOutTables(blocks)
        for concealment in concealed {
            let clipped = NSIntersectionRange(concealment.range, range)
            guard clipped.length > 0 else { continue }
            conceal(concealment, clipped)
        }
        for mark in blocks {
            storage.addAttribute(.block, value: mark, range: NSIntersectionRange(mark.block.range, range))
            if case .image(let source) = mark.block.kind {
                mark.image = images.image(for: source, relativeTo: documentDirectory) { [weak self] in
                    self?.onImageLoaded?()
                }
            }
        }
        applyParagraphStyles(in: range, blocks: blocks)
        storage.endEditing()
    }

    private func apply(_ style: Style, to range: NSRange) {
        switch style {
        case .heading(let level):
            storage.addAttribute(.font, value: Theme.heading(level), range: range)
        case .strong, .tableHeader:
            addTrait(.boldFontMask, to: range)
        case .emphasis:
            addTrait(.italicFontMask, to: range)
        case .strikethrough:
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        case .inlineCode:
            storage.enumerateAttribute(.font, in: range) { value, run, _ in
                let size = ((value as? NSFont)?.pointSize ?? Theme.bodySize) * 0.88
                storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), range: run)
            }
            storage.addAttribute(.inlineCode, value: true, range: range)
        case .codeBlock:
            storage.addAttribute(.font, value: Theme.code, range: range)
        case .link(let destination):
            storage.addAttributes([.foregroundColor: Theme.link, .linkTarget: destination], range: range)
        case .quote:
            break
        case .done:
            storage.addAttributes(
                [.foregroundColor: Theme.secondary, .strikethroughStyle: NSUnderlineStyle.single.rawValue], range: range)
        case .marker:
            storage.addAttribute(.foregroundColor, value: Theme.marker, range: range)
        case .token(let kind):
            if let color = Theme.token(kind) {
                storage.addAttribute(.foregroundColor, value: color, range: range)
            }
            if kind == .comment {
                addTrait(.italicFontMask, to: range)
            }
        }
    }

    private func addTrait(_ trait: NSFontTraitMask, to range: NSRange) {
        storage.enumerateAttribute(.font, in: range) { value, run, _ in
            let font = value as? NSFont ?? Theme.body
            storage.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: trait), range: run)
        }
    }

    private func conceal(_ concealment: Concealment, _ range: NSRange) {
        var table: TableLayout?
        if case .tableSeparator(let index, _, _) = concealment.kind {
            table = tableLayouts[index]
        }
        storage.addAttribute(.conceal, value: ConcealMark(concealment, table: table), range: range)
        if concealment.kind == .hide {
            storage.addAttribute(.font, value: Theme.hidden, range: range)
        }
    }

    /// Measures the cells of tables the cursor isn't in, so their pipes can
    /// line the columns up.
    private func layOutTables(_ blocks: [BlockMark]) {
        for mark in blocks {
            guard case .table(let index) = mark.block.kind else { continue }
            let table = syntax.tables[index]
            let lines = string.lineRange(for: clampRange(active))
            guard !MarkdownSyntax.reveals(lines, table.range) else {
                mark.table = nil
                tableLayouts[index] = nil
                continue
            }
            let hidden = concealed.filter { $0.kind == .hide && NSIntersectionRange($0.range, table.range).length > 0 }
            let widths = table.rows.map { row in row.map { visibleWidth($0, hidden: hidden) } }
            let layout = TableLayout(table: table, cellWidths: widths)
            mark.table = layout
            tableLayouts[index] = layout
        }
    }

    /// The width of `range` as drawn, leaving out the `hidden` syntax in it.
    private func visibleWidth(_ range: NSRange, hidden: [Concealment]) -> CGFloat {
        let hidden = hidden.filter { NSIntersectionRange($0.range, range).length > 0 }
        let visible = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        for concealment in hidden.reversed() {
            let local = NSIntersectionRange(concealment.range, range)
            visible.deleteCharacters(in: NSRange(location: local.location - range.location, length: local.length))
        }
        return ceil(visible.size().width)
    }

    // MARK: Paragraph styles

    private func applyParagraphStyles(in range: NSRange, blocks: [BlockMark]) {
        var lineStart = range.location
        repeat {
            let line = string.lineRange(for: NSRange(location: lineStart, length: 0))
            storage.addAttribute(.paragraphStyle, value: paragraphStyle(for: line, blocks: blocks), range: line)
            lineStart = NSMaxRange(line)
        } while lineStart < NSMaxRange(range)
    }

    private func paragraphStyle(for line: NSRange, blocks: [BlockMark]) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = Theme.lineSpacing
        let start = line.location
        var inCode = false
        for mark in blocks where NSLocationInRange(start, mark.block.range) || mark.block.range.location == start {
            switch mark.block.kind {
            case .code:
                // The background covers the block's line fragments, so the
                // spacing before the first line and after the last pads it.
                inCode = true
                let range = mark.block.range
                if start == range.location { style.paragraphSpacingBefore = 10 }
                if NSMaxRange(line) >= NSMaxRange(range) {
                    style.paragraphSpacing = 10
                    style.lineSpacing = 0
                }
                // Keeps the code off the edges of its background.
                style.firstLineHeadIndent += 12
                style.headIndent += 12
                style.tailIndent = -12
            case .quote(let depth):
                let indent = CGFloat(depth) * Self.quoteIndent
                style.headIndent = max(style.headIndent, indent)
                style.firstLineHeadIndent = max(style.firstLineHeadIndent, indent)
            case .table(let index):
                // A grid row centers its text between the lines drawn around it.
                if mark.table != nil, !NSLocationInRange(start, syntax.tables[index].delimiterRow) {
                    style.lineSpacing = 0
                    style.paragraphSpacingBefore = 6
                    style.paragraphSpacing = 6
                }
            case .image:
                break
            }
        }
        for mark in blocks {
            guard case .image = mark.block.kind, let image = mark.image,
                NSLocationInRange(mark.block.range.location, line)
            else { continue }
            style.paragraphSpacing += Self.imageSize(image).height + 10
        }
        if let level = headingLevels[start] {
            style.paragraphSpacingBefore = level <= 2 ? 14 : 8
            style.paragraphSpacing = 4
        }
        if !inCode, let indent = hangingIndent(for: line) {
            style.headIndent += indent
        }
        if isHidden(line) {
            // Nothing on the line shows, such as a code fence or an image's
            // syntax, so it takes almost no height.
            style.lineSpacing = 0
            style.maximumLineHeight = 1
        }
        return style
    }

    private func isHidden(_ line: NSRange) -> Bool {
        let content = NSRange(location: line.location, length: line.length - (lineEndsWithNewline(line) ? 1 : 0))
        guard content.length > 0 else { return false }
        var hidden = true
        storage.enumerateAttribute(.conceal, in: content) { value, _, stop in
            if (value as? ConcealMark)?.kind != .hide {
                hidden = false
                stop.pointee = true
            }
        }
        return hidden
    }

    /// Wrapped lines of a list item line up with the item's text.
    private func hangingIndent(for line: NSRange) -> CGFloat? {
        let content = NSRange(location: line.location, length: max(line.length - (lineEndsWithNewline(line) ? 1 : 0), 0))
        let text = string.substring(with: content)
        guard let list = ListContinuation(line: text), !text.trimmingCharacters(in: .whitespaces).hasPrefix(">") else {
            return nil
        }
        var width: CGFloat = 0
        var index = line.location
        let end = line.location + list.prefixLength
        while index < end {
            var effective = NSRange()
            let attributes = storage.attributes(at: index, effectiveRange: &effective)
            let run = NSIntersectionRange(effective, NSRange(location: index, length: end - index))
            if let mark = attributes[.conceal] as? ConcealMark {
                switch mark.kind {
                case .hide, .tableSeparator, .rule: break
                case .bullet: width += NSAttributedString(string: "•", attributes: attributes).size().width
                case .checkbox: width += Self.checkboxWidth
                }
                if case .checkbox = mark.kind {
                    index = NSMaxRange(mark.concealment.range)
                    continue
                }
            } else {
                width += NSAttributedString(string: string.substring(with: run), attributes: attributes).size().width
            }
            index = NSMaxRange(run)
        }
        return width
    }

    private func lineEndsWithNewline(_ line: NSRange) -> Bool {
        line.length > 0 && string.character(at: NSMaxRange(line) - 1) == 0x0A
    }

    static func imageSize(_ image: NSImage) -> NSSize {
        let maxWidth = Theme.readableWidth
        let maxHeight: CGFloat = 420
        var size = image.size
        if size.width > maxWidth {
            size = NSSize(width: maxWidth, height: size.height * maxWidth / size.width)
        }
        if size.height > maxHeight {
            size = NSSize(width: size.width * maxHeight / size.height, height: maxHeight)
        }
        return size
    }
}

/// Applies concealments while the layout manager generates glyphs, and sizes
/// the control glyphs that stand in for checkboxes and table pipes.
final class PreviewGlyphs: NSObject, NSLayoutManagerDelegate {
    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>,
        characterIndexes: UnsafePointer<Int>,
        font: NSFont,
        forGlyphRange glyphRange: NSRange
    ) -> Int {
        guard let storage = layoutManager.textStorage else { return 0 }
        let count = glyphRange.length
        guard count > 0 else { return 0 }
        let first = characterIndexes[0]
        let last = characterIndexes[count - 1]
        var anyConcealed = false
        storage.enumerateAttribute(.conceal, in: NSRange(location: first, length: last - first + 1)) { value, _, stop in
            if value != nil {
                anyConcealed = true
                stop.pointee = true
            }
        }
        guard anyConcealed else { return 0 }

        var newGlyphs = Array(UnsafeBufferPointer(start: glyphs, count: count))
        var newProperties = Array(UnsafeBufferPointer(start: properties, count: count))
        let string = storage.string as NSString
        for i in 0..<count {
            let index = characterIndexes[i]
            guard let mark = storage.attribute(.conceal, at: index, effectiveRange: nil) as? ConcealMark else { continue }
            let character = string.character(at: index)
            switch mark.kind {
            case .hide, .rule:
                // A newline keeps its glyph, so the line still ends. The rest
                // become control glyphs without width. Null glyphs would be
                // laid out at the end of the line before, which makes the
                // visible text start a continuation line with its headIndent.
                if character != 0x0A && character != 0x0D {
                    newProperties[i] = .controlCharacter
                }
            case .bullet:
                var bullet: CGGlyph = 0
                var unit: UniChar = 0x2022
                if CTFontGetGlyphsForCharacters(font, &unit, &bullet, 1) {
                    newGlyphs[i] = bullet
                }
            case .checkbox:
                newProperties[i] = index == mark.concealment.range.location ? .controlCharacter : .null
            case .tableSeparator:
                newProperties[i] = .controlCharacter
            }
        }
        layoutManager.setGlyphs(
            newGlyphs, properties: newProperties, characterIndexes: characterIndexes, font: font,
            forGlyphRange: glyphRange)
        return count
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt charIndex: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        guard let storage = layoutManager.textStorage,
            let mark = storage.attribute(.conceal, at: charIndex, effectiveRange: nil) as? ConcealMark
        else { return action }
        switch mark.kind {
        case .checkbox, .tableSeparator:
            return .whitespace
        case .hide, .rule:
            // A hidden newline still ends its line.
            let character = (storage.string as NSString).character(at: charIndex)
            return character == 0x0A || character == 0x0D ? action : .zeroAdvancement
        case .bullet:
            return action
        }
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        boundingBoxForControlGlyphAt glyphIndex: Int,
        for textContainer: NSTextContainer,
        proposedLineFragment proposedRect: NSRect,
        glyphPosition: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        guard let mark = layoutManager.textStorage?.attribute(.conceal, at: charIndex, effectiveRange: nil) as? ConcealMark
        else { return .zero }
        var width: CGFloat = 0
        switch mark.kind {
        case .checkbox:
            width = MainActor.assumeIsolated { LivePreview.checkboxWidth }
        case .tableSeparator(_, let row, let column):
            if let table = mark.table {
                // The table's left edge is where the line's text starts.
                let x = column < table.columnWidths.count ? table.contentX(row: row, column: column) : table.width
                width = max(textContainer.lineFragmentPadding + x - glyphPosition.x, 0)
            }
        default:
            break
        }
        return NSRect(x: glyphPosition.x, y: glyphPosition.y, width: width, height: proposedRect.height)
    }
}
