// swift-tools-version: 6.2
import PackageDescription

// `just deps` links the flake's output here: the static tree-sitter runtime,
// grammar dylibs and highlight queries.
let deps = Context.packageDirectory + "/.deps"

let package = Package(
    name: "TextEditor",
    platforms: [.macOS(.v26)],
    targets: [
        .systemLibrary(name: "CTreeSitter"),
        .target(
            name: "EditorCore",
            dependencies: ["CTreeSitter"],
            linkerSettings: [.unsafeFlags(["-L", deps + "/lib"])]
        ),
        .executableTarget(name: "TextEditor", dependencies: ["EditorCore"]),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
    ]
)
