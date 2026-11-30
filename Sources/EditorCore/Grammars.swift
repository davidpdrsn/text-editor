import Foundation

/// The grammars and highlight queries in a directory laid out like the flake's
/// output: `grammars/<name>.dylib` and `queries/<name>.scm`.
public final class Grammars {
    public let directory: URL
    private var languages: [String: Language?] = [:]
    private var queries: [String: Query?] = [:]

    public init(directory: URL) {
        self.directory = directory
    }

    /// Where the app finds its grammars: `TEXT_EDITOR_GRAMMARS`, else the app
    /// bundle's resources.
    public static func locate(bundle: Bundle = .main) -> Grammars? {
        if let path = ProcessInfo.processInfo.environment["TEXT_EDITOR_GRAMMARS"] {
            return Grammars(directory: URL(fileURLWithPath: path))
        }
        guard let resources = bundle.resourceURL else { return nil }
        let directory = resources.appendingPathComponent("TreeSitter")
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return Grammars(directory: directory)
    }

    public func language(_ name: String) -> Language? {
        if let cached = languages[name] { return cached }
        let language = load(name)
        languages[name] = language
        return language
    }

    /// The highlight query for a code block's language, if it has one.
    public func highlightQuery(_ name: String) -> Query? {
        if let cached = queries[name] { return cached }
        let url = directory.appendingPathComponent("queries/\(name).scm")
        let query = language(name).flatMap { language in
            (try? String(contentsOf: url, encoding: .utf8)).flatMap { try? Query(language: language, source: $0) }
        }
        queries[name] = query
        return query
    }

    private func load(_ name: String) -> Language? {
        let path = directory.appendingPathComponent("grammars/\(name).dylib").path
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
            let symbol = dlsym(handle, "tree_sitter_\(name)")
        else { return nil }
        typealias Entry = @convention(c) () -> OpaquePointer
        let pointer = unsafeBitCast(symbol, to: Entry.self)()
        return Language(pointer: pointer, name: name)
    }

    /// The grammar for a fenced code block's info string, such as `ts` or `sh`.
    public static func grammarName(forInfoString info: String) -> String? {
        let word = info.split(whereSeparator: { $0.isWhitespace || $0 == "{" }).first.map(String.init) ?? ""
        return aliases[word.lowercased()]
    }

    private static let aliases: [String: String] = [
        "swift": "swift",
        "rust": "rust", "rs": "rust",
        "typescript": "typescript", "ts": "typescript", "mts": "typescript", "cts": "typescript",
        "tsx": "tsx",
        "javascript": "javascript", "js": "javascript", "jsx": "javascript", "mjs": "javascript", "cjs": "javascript",
        "python": "python", "py": "python",
        "go": "go", "golang": "go",
        "bash": "bash", "sh": "bash", "shell": "bash", "zsh": "bash", "console": "bash",
        "json": "json", "jsonc": "json",
        "yaml": "yaml", "yml": "yaml",
        "toml": "toml",
        "html": "html", "xml": "html",
        "css": "css",
        "sql": "sql",
    ]
}
