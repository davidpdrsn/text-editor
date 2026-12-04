# Text Editor

A plain text editor for macOS. One window per file, vim bindings from an
embedded Neovim, and live preview for markdown that shows the syntax only on
the line with the cursor.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Support/screenshot-dark.png">
  <img alt="A markdown note in Text Editor" src="Support/screenshot-light.png">
</picture>

## Typewriter mode

To keep the line you're writing in the middle of the window, scroll past the
end of the text with the trackpad until it clicks and the last line moves to
the middle, and let go. The line with the cursor then stays there while you type and move the
cursor. Scrolling again turns it off.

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
