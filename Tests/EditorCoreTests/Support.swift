import EditorCore
import Foundation

/// The flake's grammars, which `just deps` links into `.deps`.
var testGrammars: Grammars {
    Grammars(
        directory: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".deps"))
}
