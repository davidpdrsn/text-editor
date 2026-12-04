# Text Editor

A macOS plain text editor: one window per file, vim bindings from an embedded
Neovim, and Obsidian-style live preview for markdown files.

## Commands

Use the justfile. Don't call `swift` directly, since the recipes strip the nix
SDK variables and pass the flags AppKit needs.

- `just test` runs the unit tests. `just test VimSession` runs those matching
  a filter.
- `just render <scenario> <out.png> [--dark]` renders a scenario to a PNG
  without showing a window or taking focus. `just renders` renders all of
  them in light and dark mode into `.build/renders`.
- `just screenshots` renders the README's screenshots into `Support`. Run it
  after a change to how the app looks.
- `just install` builds, bundles and signs the app, installs it into
  `~/Applications/Text Editor.app` and launches it in the background.
- `just deps` links the flake's tree-sitter runtime, grammars, highlight
  queries and Neovim into `.deps`. The other recipes run it.

Never test by driving the visible app with synthesized clicks or keystrokes.
Add a render scenario instead, in `Sources/TextEditor/Render.swift`.

## Layout

- `Sources/EditorCore` has the logic without AppKit: the Neovim session,
  markdown parsing into styles and concealments, and the tree-sitter wrapper.
  Unit tests cover it, and the session's tests run the Neovim in `.deps`.
- `Sources/TextEditor` is the AppKit app: `NSDocument`, the window, the text
  view that draws the cursor and the live preview, and the render mode.
- `flake.nix` builds tree-sitter as a static library and collects the grammar
  dylibs and highlight queries. The app bundle carries the grammars in
  `Contents/Resources/TreeSitter`. `TEXT_EDITOR_GRAMMARS` points the app at
  another directory with the same layout.

## Neovim

Each window runs its own `nvim --embed`, from the official release tarball,
which the bundle carries in `Contents/Resources/nvim`. `TEXT_EDITOR_NVIM`
points the app at another binary. Neovim owns the text: keys go to it, and
the text view applies the buffer changes it sends back. Edits AppKit would
make, such as paste or find and replace, go to Neovim instead.
`Sources/EditorCore/NvimSetup.swift` is the Lua the session runs at start.
It hands Neovim's display-line moves, scrolling, `/` and the clipboard to the
app, which knows the layout.
`Sources/EditorCore/NvimCommands.swift` adds commands of the app's own, such
as leap and completion as you type. For completion, Neovim finds, sorts and
inserts the words, and the app draws the menu.

Neovim reads keys as soon as they arrive, but runs requests only when it
isn't in the middle of a command, such as after `g`. So never make keys wait
for a request, and in tests call `VimSession.sync()` between a request and
keys that depend on it.
