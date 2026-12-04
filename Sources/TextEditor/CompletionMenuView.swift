import AppKit
import EditorCore

/// The completion menu: a list under the word being typed, one row per
/// word, with the characters that match what was typed in bold and the
/// selected word's row tinted. It shows `maxRows` rows at most and scrolls
/// to keep the selected row in view.
@MainActor
final class CompletionMenuView: NSView {
    static let maxRows = 10
    /// Between the menu's edge and the words.
    static let padding = NSSize(width: 6, height: 3)
    private static let cornerRadius: CGFloat = 5

    private(set) var completion: CompletionMenu
    private let font: NSFont
    private let boldFont: NSFont
    /// The first row in view.
    private var firstRow = 0

    init(menu: CompletionMenu, font: NSFont) {
        self.completion = menu
        self.font = font
        boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        super.init(frame: .zero)
        // A shadow sets the menu apart from the text under it.
        wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 6
        self.shadow = shadow
        update(menu)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    /// Clicks go to the text under the menu.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows another state of the same menu, keeping the rows in view
    /// where it can.
    func update(_ menu: CompletionMenu) {
        self.completion = menu
        let rows = visibleRows
        if let selected = completion.selected {
            if selected < firstRow {
                firstRow = selected
            } else if selected >= firstRow + rows {
                firstRow = selected - rows + 1
            }
        }
        firstRow = min(firstRow, max(completion.items.count - rows, 0))
        setFrameSize(NSSize(width: width, height: CGFloat(rows) * rowHeight + 2 * Self.padding.height))
        needsDisplay = true
    }

    private var visibleRows: Int {
        min(completion.items.count, Self.maxRows)
    }

    var rowHeight: CGFloat {
        (font.ascender - font.descender + font.leading).rounded(.up) + 4
    }

    /// Wide enough for the widest word in bold.
    private var width: CGFloat {
        let widest = completion.items.map { (($0.word as NSString).size(withAttributes: [.font: boldFont])).width }.max() ?? 0
        return (widest + 2 * Self.padding.width).rounded(.up)
    }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        Theme.completionBackground.setFill()
        outline.fill()
        Theme.completionBorder.setStroke()
        outline.stroke()
        for row in firstRow..<firstRow + visibleRows {
            let item = completion.items[row]
            let rect = NSRect(
                x: 0, y: Self.padding.height + CGFloat(row - firstRow) * rowHeight, width: bounds.width,
                height: rowHeight)
            if row == completion.selected {
                Theme.completionSelection.setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 3, dy: 0), xRadius: 3, yRadius: 3).fill()
            }
            let text = NSMutableAttributedString(
                string: item.word, attributes: [.font: font, .foregroundColor: Theme.text])
            let word = item.word as NSString
            for offset in item.matched where offset < word.length {
                text.addAttribute(.font, value: boldFont, range: word.rangeOfComposedCharacterSequence(at: offset))
            }
            let height = font.ascender - font.descender
            text.draw(at: NSPoint(x: Self.padding.width, y: rect.minY + (rect.height - height) / 2))
        }
    }
}
