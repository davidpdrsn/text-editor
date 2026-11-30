import CTreeSitter
import Foundation

/// Text as tree-sitter reads it: UTF-16 code units, so byte offsets divided by
/// two are `NSString` offsets.
public final class SourceText {
    public let string: NSString
    let units: [UInt16]

    public init(_ string: NSString) {
        self.string = string
        var units = [UInt16](repeating: 0, count: string.length)
        string.getCharacters(&units, range: NSRange(location: 0, length: string.length))
        self.units = units
    }

    public convenience init(_ string: String) {
        self.init(string as NSString)
    }

    public func substring(_ range: NSRange) -> String {
        string.substring(with: range)
    }
}

/// A grammar loaded from a dylib.
public final class Language {
    let pointer: OpaquePointer
    public let name: String

    init(pointer: OpaquePointer, name: String) {
        self.pointer = pointer
        self.name = name
    }
}

public final class Tree {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        ts_tree_delete(pointer)
    }

    public var root: Node {
        Node(raw: ts_tree_root_node(pointer), tree: self)
    }
}

public struct Node {
    let raw: TSNode
    /// Keeps the tree alive as long as one of its nodes is.
    let tree: Tree

    public var type: String { String(cString: ts_node_type(raw)) }
    public var isNamed: Bool { ts_node_is_named(raw) }

    public var range: NSRange { Self.range(of: raw) }

    static func range(of raw: TSNode) -> NSRange {
        let start = Int(ts_node_start_byte(raw)) / 2
        let end = Int(ts_node_end_byte(raw)) / 2
        return NSRange(location: start, length: end - start)
    }

    var tsRange: TSRange {
        TSRange(
            start_point: ts_node_start_point(raw),
            end_point: ts_node_end_point(raw),
            start_byte: ts_node_start_byte(raw),
            end_byte: ts_node_end_byte(raw)
        )
    }

    public var children: [Node] {
        (0..<ts_node_child_count(raw)).map { Node(raw: ts_node_child(raw, $0), tree: tree) }
    }

    public var namedChildren: [Node] {
        (0..<ts_node_named_child_count(raw)).map { Node(raw: ts_node_named_child(raw, $0), tree: tree) }
    }

    public var parent: Node? {
        let parent = ts_node_parent(raw)
        return ts_node_is_null(parent) ? nil : Node(raw: parent, tree: tree)
    }

    public func child(ofType type: String) -> Node? {
        children.first { $0.type == type }
    }

    /// The node as an S-expression, for debugging.
    public var sExpression: String {
        guard let cString = ts_node_string(raw) else { return "" }
        defer { free(cString) }
        return String(cString: cString)
    }

    /// The node's range minus its children of the given types, as included
    /// ranges for parsing the node's content with another grammar.
    func ranges(excludingChildrenOfTypes excluded: Set<String>) -> [TSRange] {
        var result: [TSRange] = []
        var current = tsRange
        for child in children where excluded.contains(child.type) {
            let childRange = child.tsRange
            if childRange.start_byte > current.start_byte {
                result.append(
                    TSRange(
                        start_point: current.start_point, end_point: childRange.start_point,
                        start_byte: current.start_byte, end_byte: childRange.start_byte))
            }
            current.start_point = childRange.end_point
            current.start_byte = childRange.end_byte
        }
        if current.end_byte > current.start_byte {
            result.append(current)
        }
        return result
    }
}

public final class Parser {
    let pointer: OpaquePointer

    public init(language: Language) {
        pointer = ts_parser_new()
        ts_parser_set_language(pointer, language.pointer)
    }

    deinit {
        ts_parser_delete(pointer)
    }

    /// Parses all of `text`, or only `ranges` of it.
    func parse(_ text: SourceText, ranges: [TSRange] = []) -> Tree? {
        _ = ranges.withUnsafeBufferPointer {
            ts_parser_set_included_ranges(pointer, $0.baseAddress, UInt32($0.count))
        }
        let tree: OpaquePointer? = text.units.withUnsafeBytes { bytes in
            // Tree-sitter needs a pointer even for empty text.
            let empty: [UInt16] = [0]
            return empty.withUnsafeBytes { emptyBytes in
                let base = (bytes.baseAddress ?? emptyBytes.baseAddress!).assumingMemoryBound(to: CChar.self)
                return ts_parser_parse_string_encoding(
                    pointer, nil, base, UInt32(bytes.count), TSInputEncodingUTF16LE)
            }
        }
        return tree.map(Tree.init)
    }

    public func parse(_ text: SourceText) -> Tree? {
        parse(text, ranges: [])
    }
}

public enum QueryError: Error {
    case invalid(offset: Int, kind: String)
}

/// A query with its `#eq?` and `#match?` predicates. Other predicates, such as
/// `#is-not? local`, are ignored.
public final class Query {
    let pointer: OpaquePointer
    let captureNames: [String]
    private let predicates: [[Predicate]]

    private enum Predicate {
        case eq(capture: UInt32, other: Operand, negated: Bool)
        case match(capture: UInt32, regex: NSRegularExpression, negated: Bool)
    }

    private enum Operand {
        case capture(UInt32)
        case string(String)
    }

    public init(language: Language, source: String) throws {
        var errorOffset: UInt32 = 0
        var errorType = TSQueryErrorNone
        let utf8 = Array(source.utf8)
        let created = utf8.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                ts_query_new(language.pointer, $0, UInt32(buffer.count), &errorOffset, &errorType)
            }
        }
        guard let created else {
            throw QueryError.invalid(offset: Int(errorOffset), kind: "\(errorType)")
        }
        pointer = created

        captureNames = (0..<ts_query_capture_count(created)).map { index in
            var length: UInt32 = 0
            return String(cString: ts_query_capture_name_for_id(created, index, &length))
        }

        func string(_ id: UInt32) -> String {
            var length: UInt32 = 0
            return String(cString: ts_query_string_value_for_id(created, id, &length))
        }

        predicates = (0..<ts_query_pattern_count(created)).map { pattern in
            var count: UInt32 = 0
            guard let steps = ts_query_predicates_for_pattern(created, pattern, &count) else { return [] }
            var result: [Predicate] = []
            var current: [TSQueryPredicateStep] = []
            for step in UnsafeBufferPointer(start: steps, count: Int(count)) {
                guard step.type != TSQueryPredicateStepTypeDone else {
                    if let predicate = Self.predicate(from: current, string: string) {
                        result.append(predicate)
                    }
                    current = []
                    continue
                }
                current.append(step)
            }
            return result
        }
    }

    private static func predicate(
        from steps: [TSQueryPredicateStep], string: (UInt32) -> String
    ) -> Predicate? {
        guard steps.count == 3, steps[0].type == TSQueryPredicateStepTypeString,
            steps[1].type == TSQueryPredicateStepTypeCapture
        else { return nil }
        let name = string(steps[0].value_id)
        let capture = steps[1].value_id
        let operand: Operand =
            steps[2].type == TSQueryPredicateStepTypeCapture
            ? .capture(steps[2].value_id) : .string(string(steps[2].value_id))
        switch (name, operand) {
        case ("eq?", _), ("not-eq?", _):
            return .eq(capture: capture, other: operand, negated: name.hasPrefix("not-"))
        case ("match?", .string(let pattern)), ("not-match?", .string(let pattern)):
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return .match(capture: capture, regex: regex, negated: name.hasPrefix("not-"))
        default:
            return nil
        }
    }

    deinit {
        ts_query_delete(pointer)
    }

    public struct Capture {
        public let name: String
        public let node: Node
    }

    /// Every capture in `node`, in document order. For one node captured by
    /// several patterns, the earlier pattern comes first.
    public func captures(in node: Node, text: SourceText) -> [Capture] {
        let cursor = ts_query_cursor_new()
        defer { ts_query_cursor_delete(cursor) }
        ts_query_cursor_exec(cursor, pointer, node.raw)

        var result: [Capture] = []
        var match = TSQueryMatch()
        var captureIndex: UInt32 = 0
        while ts_query_cursor_next_capture(cursor, &match, &captureIndex) {
            let captures = UnsafeBufferPointer(start: match.captures, count: Int(match.capture_count))
            guard satisfies(pattern: Int(match.pattern_index), captures: captures, text: text) else { continue }
            let capture = captures[Int(captureIndex)]
            result.append(
                Capture(name: captureNames[Int(capture.index)], node: Node(raw: capture.node, tree: node.tree)))
        }
        return result
    }

    private func satisfies(
        pattern: Int, captures: UnsafeBufferPointer<TSQueryCapture>, text: SourceText
    ) -> Bool {
        func value(of capture: UInt32) -> String? {
            captures.first { $0.index == capture }.map { text.substring(Node.range(of: $0.node)) }
        }
        for predicate in predicates[pattern] {
            switch predicate {
            case .eq(let capture, let other, let negated):
                guard let left = value(of: capture) else { continue }
                let right: String?
                switch other {
                case .capture(let id): right = value(of: id)
                case .string(let string): right = string
                }
                if (left == right) == negated { return false }
            case .match(let capture, let regex, let negated):
                guard let string = value(of: capture) else { continue }
                let found =
                    regex.firstMatch(in: string, range: NSRange(location: 0, length: (string as NSString).length))
                    != nil
                if found == negated { return false }
            }
        }
        return true
    }
}
