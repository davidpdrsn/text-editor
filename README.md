# Text Editor

A plain text editor for macOS. One window per file, vim bindings from an
embedded Neovim, and live preview for markdown that shows the syntax only on
the line with the cursor.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Support/screenshot-dark.png">
  <img alt="A markdown note in Text Editor" src="Support/screenshot-light.png">
</picture>

## Install

Needs Nix, [just](https://github.com/casey/just) and Xcode or the Command Line
Tools.

```sh
just install
```

This builds the app into `~/Applications/Text Editor.app` and launches it.

## Develop

- `just test` runs the unit tests.
- `just renders` renders every UI scenario into `.build/renders`.
- `just screenshots` renders the screenshots above.
