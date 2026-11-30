# Text Editor

A macOS plain text editor: one window per file, vim bindings, and Obsidian-style
live preview for markdown files.

## Commands

Use the justfile. Don't call `swift` directly, since the recipes strip the nix
SDK variables and pass the flags AppKit needs.

- `just test` runs the unit tests.
- `just render <scenario> <out.png> [--dark]` renders a scenario to a PNG
  without showing a window or taking focus. `just renders` renders all of
  them in light and dark mode into `.build/renders`.
- `just install` builds, bundles and signs the app, installs it into
  `~/Applications/Text Editor.app` and launches it in the background.
- `just deps` links the flake's tree-sitter runtime, grammars and highlight
  queries into `.deps`. The other recipes run it.

Never test by driving the visible app with synthesized clicks or keystrokes.
Add a render scenario instead, in `Sources/TextEditor/Render.swift`.

## Layout

- `Sources/EditorCore` has the logic without AppKit: the vim engine, text
  motions, markdown parsing into styles and concealments, and the tree-sitter
  wrapper. Unit tests cover it.
- `Sources/TextEditor` is the AppKit app: `NSDocument`, the window, the text
  view that draws the cursor and the live preview, and the render mode.
- `flake.nix` builds tree-sitter as a static library and collects the grammar
  dylibs and highlight queries. The app bundle carries the grammars in
  `Contents/Resources/TreeSitter`. `TEXT_EDITOR_GRAMMARS` points the app at
  another directory with the same layout.
