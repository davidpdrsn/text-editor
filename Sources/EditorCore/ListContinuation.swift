import Foundation

/// What a new line after a list item or quote line starts with, as in
/// Obsidian: `- ` continues `- item`, `3. ` follows `2. item`, an unchecked
/// box follows a task, and `> ` continues a quote.
public struct ListContinuation: Equatable {
    /// The length of the line's own prefix, such as `  - [x] `.
    public var prefixLength: Int
    /// What the next line starts with.
    public var next: String
    /// Whether the line has nothing after its prefix. Enter on such a line
    /// ends the list instead of continuing it.
    public var isEmpty: Bool

    private static let pattern = try! NSRegularExpression(
        pattern: #"^([ \t]*)(?:([-*+])|(\d+)([.)]))( +)(\[[ xX]\] +)?|^([ \t]*)(> ?)"#)

    /// The continuation for `line`, without its newline, or nil when the line
    /// isn't a list item or quote.
    public init?(line: String) {
        let ns = line as NSString
        guard let match = Self.pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        func group(_ i: Int) -> String? {
            let range = match.range(at: i)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
        prefixLength = match.range.length
        isEmpty = ns.substring(from: match.range.length).trimmingCharacters(in: .whitespaces).isEmpty
        if let quote = group(8) {
            next = (group(7) ?? "") + quote
            return
        }
        let indent = group(1) ?? ""
        let spacing = group(5) ?? " "
        let task = group(6) == nil ? "" : "[ ] "
        if let bullet = group(2) {
            next = indent + bullet + spacing + task
        } else {
            let number = (Int(group(3) ?? "") ?? 0) + 1
            next = indent + "\(number)" + (group(4) ?? ".") + spacing + task
        }
    }
}
