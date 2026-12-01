import Foundation

/// What live preview does with a markdown document: how to style each range,
/// which syntax to conceal, and what to draw around blocks. The text itself
/// never changes. Concealments only apply outside the line or block that holds
/// the cursor, so the syntax shows where you edit.
public struct MarkdownSyntax: Equatable {
    /// Applied in order, so later styles win where they overlap.
    public var styles: [Styled] = []
    public var concealments: [Concealment] = []
    public var blocks: [Block] = []
    public var tables: [Table] = []

    public init() {}

    /// The concealments that apply when `active` holds the cursor or selection.
    public func concealments(revealing active: NSRange, in string: NSString) -> [Concealment] {
        let lines = string.lineRange(for: clamp(active, to: string.length))
        return concealments.filter { !Self.reveals(lines, $0.unit) }
    }

    /// Whether the cursor or selection at `active` shows the syntax of `unit`.
    public static func reveals(_ activeLines: NSRange, _ unit: NSRange) -> Bool {
        NSIntersectionRange(activeLines, unit).length > 0 || activeLines.location == unit.location
    }
}

public struct Styled: Hashable {
    public var range: NSRange
    public var style: Style
}

public enum Style: Hashable {
    case heading(level: Int)
    case strong
    case emphasis
    case strikethrough
    case inlineCode
    case codeBlock
    case link(destination: String)
    case quote(depth: Int)
    case tableHeader
    /// A task list item that is checked.
    case done
    /// Markdown syntax, such as `**` or `#`. Shown dimmed when revealed.
    case marker
    case token(TokenKind)
}

/// Syntax highlighting categories for code blocks.
public enum TokenKind: Hashable, CaseIterable {
    case keyword, string, comment, number, function, type, property, variable, `operator`, punctuation, tag,
        attribute, escape

    /// The category for a highlight query capture name such as `function.method`.
    public init?(captureName: String) {
        let parts = captureName.split(separator: ".")
        switch parts.first ?? "" {
        case "keyword", "conditional", "repeat", "include", "import", "exception", "storageclass", "label":
            self = .keyword
        case "string", "character":
            self = parts.contains("escape") || parts.contains("regexp") ? .escape : .string
        case "comment": self = .comment
        case "number", "float", "boolean", "constant": self = .number
        case "function", "method", "constructor": self = .function
        case "type", "namespace", "module": self = .type
        case "property", "field", "attribute": self = parts.first == "attribute" ? .attribute : .property
        case "variable", "parameter": self = parts.contains("builtin") ? .keyword : .variable
        case "operator": self = .operator
        case "punctuation": self = .punctuation
        case "tag": self = .tag
        case "escape": self = .escape
        default: return nil
        }
    }
}

public struct Concealment: Hashable {
    public var range: NSRange
    public var kind: Kind
    /// The lines or block that reveal this syntax when they hold the cursor.
    public var unit: NSRange

    public enum Kind: Hashable {
        /// Not drawn and takes no space.
        case hide
        /// A list marker such as `-`, drawn as a bullet.
        case bullet
        /// A task marker, `[ ]` or `[x]`, drawn as a checkbox.
        case checkbox(checked: Bool)
        /// A `|` in a table, as wide as it takes to start the next column.
        case tableSeparator(table: Int, row: Int, column: Int)
        /// A thematic break such as `---`, drawn as a line.
        case rule
    }
}

public struct Block: Hashable {
    public var range: NSRange
    public var kind: Kind

    public enum Kind: Hashable {
        case code
        case quote(depth: Int)
        /// An image, drawn below the line that holds its syntax.
        case image(source: String)
        case table(Int)
    }
}

public struct Table: Hashable {
    public var range: NSRange
    /// The first row is the header. The delimiter row is not a row.
    public var rows: [[NSRange]]
    public var alignments: [Alignment]
    public var delimiterRow: NSRange

    public enum Alignment: Hashable {
        case leading, center, trailing
    }
}

func clamp(_ range: NSRange, to length: Int) -> NSRange {
    let start = min(max(range.location, 0), length)
    let end = min(max(NSMaxRange(range), start), length)
    return NSRange(location: start, length: end - start)
}

public final class MarkdownParser {
    private let grammars: Grammars
    private let block: Parser
    private let inline: Parser
    private var codeParsers: [String: Parser] = [:]

    public init?(grammars: Grammars) {
        guard let block = grammars.language("markdown"), let inline = grammars.language("markdown_inline")
        else { return nil }
        self.grammars = grammars
        self.block = Parser(language: block)
        self.inline = Parser(language: inline)
    }

    public func parse(_ string: NSString) -> MarkdownSyntax {
        // The block grammar only closes a code fence that a newline follows.
        let source = SourceText(string.hasSuffix("\n") ? string : string.appending("\n") as NSString)
        guard let tree = block.parse(source) else { return MarkdownSyntax() }
        var builder = SyntaxBuilder(string: string, source: source, parser: self)
        builder.visitBlock(tree.root, quoteDepth: 0)
        return builder.finish()
    }

    fileprivate func parseInline(_ node: Node, source: SourceText) -> Tree? {
        inline.parse(source, ranges: node.ranges(excludingChildrenOfTypes: ["block_continuation"]))
    }

    fileprivate func highlight(_ content: Node, language name: String, source: SourceText) -> [(NSRange, TokenKind)] {
        guard let language = grammars.language(name), let query = grammars.highlightQuery(name) else { return [] }
        let parser = codeParsers[name] ?? Parser(language: language)
        codeParsers[name] = parser
        guard let tree = parser.parse(source, ranges: content.ranges(excludingChildrenOfTypes: ["block_continuation"]))
        else { return [] }
        var seen = Set<NSRange>()
        var tokens: [(NSRange, TokenKind)] = []
        for capture in query.captures(in: tree.root, text: source) {
            let range = capture.node.range
            // For a node several patterns capture, the first pattern wins.
            guard range.length > 0, let kind = TokenKind(captureName: capture.name), seen.insert(range).inserted
            else { continue }
            tokens.append((range, kind))
        }
        return tokens
    }
}

private struct SyntaxBuilder {
    let string: NSString
    let source: SourceText
    let parser: MarkdownParser
    var blockStyles: [Styled] = []
    var inlineStyles: [Styled] = []
    var markers: [Styled] = []
    var syntax = MarkdownSyntax()

    init(string: NSString, source: SourceText, parser: MarkdownParser) {
        self.string = string
        self.source = source
        self.parser = parser
    }

    mutating func finish() -> MarkdownSyntax {
        syntax.styles = blockStyles + inlineStyles + markers
        syntax.concealments.sort { $0.range.location < $1.range.location }
        return syntax
    }

    private func clipped(_ range: NSRange) -> NSRange {
        clamp(range, to: string.length)
    }

    private func lines(_ range: NSRange) -> NSRange {
        string.lineRange(for: clipped(range))
    }

    private mutating func style(_ range: NSRange, _ style: Style, inline: Bool = true) {
        let range = clipped(range)
        guard range.length > 0 else { return }
        if inline {
            inlineStyles.append(Styled(range: range, style: style))
        } else {
            blockStyles.append(Styled(range: range, style: style))
        }
    }

    /// Conceals syntax until the cursor enters `unit`, by default the
    /// syntax's lines. Hidden syntax shows dimmed when revealed.
    private mutating func conceal(_ range: NSRange, _ kind: Concealment.Kind = .hide, unit: NSRange? = nil) {
        let range = clipped(range)
        guard range.length > 0 else { return }
        syntax.concealments.append(Concealment(range: range, kind: kind, unit: unit ?? lines(range)))
        if kind == .hide {
            markers.append(Styled(range: range, style: .marker))
        }
    }

    private func text(_ node: Node) -> String {
        string.substring(with: clipped(node.range))
    }

    /// The range from `start` up to the end of the whitespace that follows.
    private func throughWhitespace(_ start: NSRange) -> NSRange {
        var end = NSMaxRange(start)
        while end < string.length, string.character(at: end) == 0x20 || string.character(at: end) == 0x09 {
            end += 1
        }
        return NSRange(location: start.location, length: end - start.location)
    }

    mutating func visitBlock(_ node: Node, quoteDepth: Int) {
        var quoteDepth = quoteDepth
        switch node.type {
        case "atx_heading":
            if let marker = node.children.first(where: { $0.type.hasPrefix("atx_h") }) {
                let level = Int(marker.type.dropFirst("atx_h".count).prefix(1)) ?? 1
                style(lines(node.range), .heading(level: level), inline: false)
                conceal(throughWhitespace(marker.range))
            }
        case "setext_heading":
            let level = node.child(ofType: "setext_h1_underline") != nil ? 1 : 2
            // CommonMark takes a lone `-` under a paragraph as an H2
            // underline, so starting a list right under a paragraph would turn
            // the paragraph into a heading until the item has text. Take at
            // least two dashes for an underline instead.
            if let underline = node.children.first(where: { $0.type.hasPrefix("setext_h") }),
                level == 1 || text(underline).trimmingCharacters(in: .whitespacesAndNewlines).count > 1
            {
                style(NSRange(location: node.range.location, length: underline.range.location - node.range.location),
                      .heading(level: level), inline: false)
                conceal(lines(underline.range))
            }
        case "fenced_code_block":
            visitFencedCode(node)
        case "indented_code_block":
            style(node.range, .codeBlock, inline: false)
            syntax.blocks.append(Block(range: clipped(node.range), kind: .code))
        case "block_quote":
            quoteDepth += 1
            style(node.range, .quote(depth: quoteDepth), inline: false)
            syntax.blocks.append(Block(range: clipped(node.range), kind: .quote(depth: quoteDepth)))
        case "block_quote_marker", "block_continuation":
            concealQuoteMarker(node)
        case "thematic_break":
            let content = lines(node.range)
            conceal(trimmingNewline(content), .rule)
        case "list_item":
            visitListItem(node)
        case "pipe_table":
            visitTable(node)
            return
        case "inline":
            visitInline(node)
        default:
            break
        }
        for child in node.children {
            visitBlock(child, quoteDepth: quoteDepth)
        }
    }

    private func trimmingNewline(_ range: NSRange) -> NSRange {
        var range = range
        while range.length > 0, [0x0A, 0x0D].contains(string.character(at: NSMaxRange(range) - 1)) {
            range.length -= 1
        }
        return range
    }

    /// Hides `>` and what follows it in a quote's marker or continuation.
    /// Leading spaces stay, since they indent the quote inside a list.
    private mutating func concealQuoteMarker(_ node: Node) {
        let range = clipped(node.range)
        let chevron = string.range(of: ">", range: range)
        guard chevron.location != NSNotFound else { return }
        conceal(NSRange(location: chevron.location, length: NSMaxRange(range) - chevron.location))
    }

    private mutating func visitFencedCode(_ node: Node) {
        let block = lines(node.range)
        style(block, .codeBlock, inline: false)
        syntax.blocks.append(Block(range: block, kind: .code))
        let delimiters = node.children.filter { $0.type == "fenced_code_block_delimiter" }
        for delimiter in delimiters {
            conceal(lines(delimiter.range), unit: block)
        }
        if let content = node.child(ofType: "code_fence_content"),
            let info = node.child(ofType: "info_string"),
            let name = Grammars.grammarName(forInfoString: text(info))
        {
            for (range, kind) in parser.highlight(content, language: name, source: source) {
                style(range, .token(kind))
            }
        }
    }

    private mutating func visitListItem(_ node: Node) {
        guard let marker = node.children.first(where: { $0.type.hasPrefix("list_marker_") }) else { return }
        let bulleted = ["list_marker_minus", "list_marker_plus", "list_marker_star"].contains(marker.type)
        if let task = node.children.first(where: { $0.type.hasPrefix("task_list_marker_") }) {
            let checked = task.type == "task_list_marker_checked"
            if bulleted {
                conceal(marker.range)
            }
            conceal(task.range, .checkbox(checked: checked))
            if checked, let paragraph = node.child(ofType: "paragraph") {
                style(trimmingNewline(paragraph.range), .done)
            }
        } else if bulleted {
            conceal(NSRange(location: marker.range.location, length: 1), .bullet)
        }
    }

    private mutating func visitTable(_ node: Node) {
        let tableRange = lines(node.range)
        let index = syntax.tables.count
        var rows: [[NSRange]] = []
        var alignments: [Table.Alignment] = []
        var delimiterRow = NSRange(location: NSNotFound, length: 0)

        for row in node.children {
            switch row.type {
            case "pipe_table_delimiter_row":
                delimiterRow = lines(row.range)
                conceal(delimiterRow, unit: tableRange)
                alignments = row.children.filter { $0.type == "pipe_table_delimiter_cell" }.map { cell in
                    let left = cell.child(ofType: "pipe_table_align_left") != nil
                    let right = cell.child(ofType: "pipe_table_align_right") != nil
                    return left && right ? .center : right ? .trailing : .leading
                }
            case "pipe_table_header", "pipe_table_row":
                let rowIndex = rows.count
                var cells: [NSRange] = []
                var column = 0
                var previousEnd = row.range.location
                for child in row.children {
                    // Whitespace between a pipe and a cell's content.
                    if child.range.location > previousEnd {
                        conceal(NSRange(location: previousEnd, length: child.range.location - previousEnd), unit: tableRange)
                    }
                    previousEnd = NSMaxRange(child.range)
                    if child.type == "|" {
                        conceal(child.range, .tableSeparator(table: index, row: rowIndex, column: column), unit: tableRange)
                    } else if child.type == "pipe_table_cell" {
                        let content = trimmingTrailingWhitespace(child.range)
                        if NSMaxRange(content) < NSMaxRange(child.range) {
                            conceal(NSRange(location: NSMaxRange(content), length: NSMaxRange(child.range) - NSMaxRange(content)),
                                    unit: tableRange)
                        }
                        cells.append(content)
                        column += 1
                        if let inline = child.child(ofType: "inline") {
                            visitInline(inline)
                        } else {
                            visitInlineCell(child)
                        }
                    }
                }
                if row.type == "pipe_table_header" {
                    style(row.range, .tableHeader)
                }
                rows.append(cells)
            default:
                break
            }
        }
        syntax.tables.append(Table(range: tableRange, rows: rows, alignments: alignments, delimiterRow: delimiterRow))
        syntax.blocks.append(Block(range: tableRange, kind: .table(index)))
    }

    /// Table cells hold their inline content directly.
    private mutating func visitInlineCell(_ cell: Node) {
        guard let tree = parser.parseInline(cell, source: source) else { return }
        visitInlineNode(tree.root)
    }

    private func trimmingTrailingWhitespace(_ range: NSRange) -> NSRange {
        var range = clipped(range)
        while range.length > 0, [0x20, 0x09].contains(string.character(at: NSMaxRange(range) - 1)) {
            range.length -= 1
        }
        return range
    }

    private mutating func visitInline(_ node: Node) {
        guard let tree = parser.parseInline(node, source: source) else { return }
        visitInlineNode(tree.root)
        styleBareURLs(in: clipped(node.range))
    }

    private mutating func visitInlineNode(_ node: Node) {
        switch node.type {
        case "emphasis":
            style(node.range, .emphasis)
        case "strong_emphasis":
            style(node.range, .strong)
        case "strikethrough":
            style(node.range, .strikethrough)
        case "emphasis_delimiter", "code_span_delimiter":
            conceal(node.range)
        case "code_span":
            style(node.range, .inlineCode)
        case "inline_link", "full_reference_link":
            visitLink(node)
        case "image":
            let source = node.child(ofType: "link_destination").map(text) ?? ""
            syntax.blocks.append(Block(range: clipped(node.range), kind: .image(source: source)))
            conceal(node.range)
            return
        case "uri_autolink", "email_autolink":
            let inner = NSRange(location: node.range.location + 1, length: max(node.range.length - 2, 0))
            let destination = string.substring(with: clipped(inner))
            style(inner, .link(destination: node.type == "email_autolink" ? "mailto:" + destination : destination))
            conceal(NSRange(location: node.range.location, length: 1))
            conceal(NSRange(location: NSMaxRange(node.range) - 1, length: 1))
            return
        case "backslash_escape":
            conceal(NSRange(location: node.range.location, length: 1))
        default:
            break
        }
        for child in node.children {
            visitInlineNode(child)
        }
    }

    private mutating func visitLink(_ node: Node) {
        guard let label = node.child(ofType: "link_text") else { return }
        let destination = node.child(ofType: "link_destination").map(text) ?? ""
        style(label.range, .link(destination: destination))
        conceal(NSRange(location: node.range.location, length: label.range.location - node.range.location))
        conceal(NSRange(location: NSMaxRange(label.range), length: NSMaxRange(node.range) - NSMaxRange(label.range)))
    }

    private static let bareURL = try! NSRegularExpression(pattern: #"https?://[^\s<>()\[\]`*]+[^\s<>()\[\]`*.,;:!?'"]"#)

    /// Links for bare URLs that aren't already part of a link or code span.
    private mutating func styleBareURLs(in range: NSRange) {
        let taken = inlineStyles.filter {
            switch $0.style {
            case .link, .inlineCode: return NSIntersectionRange($0.range, range).length > 0
            default: return false
            }
        }
        for match in Self.bareURL.matches(in: string as String, range: range) {
            guard !taken.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }) else { continue }
            style(match.range, .link(destination: string.substring(with: match.range)))
        }
    }
}
