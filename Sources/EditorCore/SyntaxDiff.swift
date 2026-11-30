import Foundation

/// One replacement in a text: `range` is what replaced it in the new text,
/// and `delta` the change in length.
public struct Edit: Equatable, Sendable {
    public var range: NSRange
    public var delta: Int

    public init(range: NSRange, delta: Int) {
        self.range = range
        self.delta = delta
    }

    /// This edit followed by `next`, as one edit.
    public func then(_ next: Edit) -> Edit {
        let range = NSUnionRange(next.covering(self.range), next.range)
        return Edit(range: range, delta: delta + next.delta)
    }

    /// Where the replaced text ended in the old text.
    var oldEnd: Int { NSMaxRange(range) - delta }

    /// `old`, a range in the old text, in the new text. Nil when the edit
    /// touched it, since then it has no single place in the new text.
    public func shifted(_ old: NSRange) -> NSRange? {
        if NSMaxRange(old) <= range.location && !(old.length == 0 && old.location == range.location) {
            return old
        }
        if old.location >= oldEnd {
            return NSRange(location: old.location + delta, length: old.length)
        }
        return nil
    }

    /// The part of the new text that covers `old`, a range in the old text,
    /// including whatever the edit put inside it.
    public func covering(_ old: NSRange) -> NSRange {
        func point(_ p: Int) -> Int {
            p <= range.location ? p : p >= oldEnd ? p + delta : NSMaxRange(range)
        }
        let start = point(old.location)
        return NSRange(location: start, length: max(point(NSMaxRange(old)), start) - start)
    }
}

extension MarkdownSyntax {
    /// The part of the text whose live preview differs between `old`, the
    /// syntax before `edit`, and this syntax, from after it. Restyling this
    /// range brings the whole text up to date. Syntax the edit only moved
    /// counts as unchanged.
    public func changedRange(from old: MarkdownSyntax, by edit: Edit) -> NSRange {
        var changed = edit.range
        func compare<Item: Hashable>(_ new: [Item], _ old: [Item], _ ranges: (Item) -> [NSRange], _ shift: (Item) -> Item?) {
            var moved = Set<Item>()
            for item in old {
                if let shifted = shift(item) {
                    moved.insert(shifted)
                } else {
                    for range in ranges(item) {
                        changed = NSUnionRange(changed, edit.covering(range))
                    }
                }
            }
            let current = Set(new)
            for item in current.symmetricDifference(moved) {
                for range in ranges(item) {
                    changed = NSUnionRange(changed, range)
                }
            }
        }
        compare(styles, old.styles, { [$0.range] }) { item in
            edit.shifted(item.range).map { Styled(range: $0, style: item.style) }
        }
        compare(concealments, old.concealments, { [$0.range, $0.unit] }) { item in
            guard let range = edit.shifted(item.range), let unit = edit.shifted(item.unit) else { return nil }
            return Concealment(range: range, kind: item.kind, unit: unit)
        }
        compare(blocks, old.blocks, { [$0.range] }) { item in
            edit.shifted(item.range).map { Block(range: $0, kind: item.kind) }
        }
        compare(tables, old.tables, { [$0.range] }) { item in
            guard let range = edit.shifted(item.range), let delimiter = edit.shifted(item.delimiterRow) else { return nil }
            var rows: [[NSRange]] = []
            for row in item.rows {
                var cells: [NSRange] = []
                for cell in row {
                    guard let shifted = edit.shifted(cell) else { return nil }
                    cells.append(shifted)
                }
                rows.append(cells)
            }
            return Table(range: range, rows: rows, alignments: item.alignments, delimiterRow: delimiter)
        }
        return changed
    }
}
