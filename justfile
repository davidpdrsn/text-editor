# A nix dev shell points SDKROOT and DEVELOPER_DIR at nix's SDK, which breaks
# Apple's swift. Strip them for every recipe.
set shell := ["/usr/bin/env", "-u", "DEVELOPER_DIR", "-u", "SDKROOT", "zsh", "-euo", "pipefail", "-c"]

app_name := "Text Editor"
binary := "TextEditor"
app := home_directory() / "Applications" / app_name + ".app"
bundle := ".build" / app_name + ".app"
lsregister := "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# SwiftPM passes the SDK to clang as --sysroot, so without -isysroot the binary
# records the deployment target as its SDK version and AppKit draws old-style
# windows.
sdk_flags := "-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc " + `/usr/bin/env -u SDKROOT -u DEVELOPER_DIR /usr/bin/xcrun --show-sdk-path`

default:
    @just --list

# Link the flake's tree-sitter runtime, grammars and queries into .deps
deps:
    nix build -o .deps .#default

# Build a release binary
build: deps
    swift build -c release {{ sdk_flags }}

# Run the unit tests, or those matching a filter, such as `just test VimSession`
test *filter: deps
    #!/usr/bin/env -u DEVELOPER_DIR -u SDKROOT zsh
    set -euo pipefail
    flags=()
    # The Command Line Tools have no XCTest. Swift Testing needs these paths.
    developer_dir="$(xcode-select -p)"
    if [[ "$developer_dir" == *CommandLineTools* ]]; then
      frameworks="$developer_dir/Library/Developer/Frameworks"
      flags=(
        -Xswiftc -F -Xswiftc "$frameworks"
        -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
        -Xlinker -F -Xlinker "$frameworks"
        -Xlinker -rpath -Xlinker "$frameworks"
      )
    fi
    filter=({{ if filter == "" { "" } else { "--filter " + filter } }})
    swift test "${flags[@]}" "${filter[@]}"

# Render a scenario to a PNG without showing a window, such as `just render markdown /tmp/a.png`
render scenario out *flags: build
    TEXT_EDITOR_GRAMMARS="$PWD/.deps" TEXT_EDITOR_NVIM="$PWD/.deps/nvim/bin/nvim" "$(swift build -c release --show-bin-path)/{{ binary }}" --render {{ scenario }} {{ out }} {{ flags }}

# Render every scenario in light and dark mode into .build/renders
renders: build
    #!/usr/bin/env -u DEVELOPER_DIR -u SDKROOT zsh
    set -euo pipefail
    bin="$(swift build -c release --show-bin-path)/{{ binary }}"
    rm -rf .build/renders && mkdir -p .build/renders
    for scenario in $("$bin" --list-scenarios); do
      for appearance in light dark; do
        TEXT_EDITOR_GRAMMARS="$PWD/.deps" TEXT_EDITOR_NVIM="$PWD/.deps/nvim/bin/nvim" "$bin" --render "$scenario" ".build/renders/$scenario-$appearance.png" --$appearance
      done
    done
    ls .build/renders

# Render the README's screenshots into Support
screenshots: build
    #!/usr/bin/env -u DEVELOPER_DIR -u SDKROOT zsh
    set -euo pipefail
    bin="$(swift build -c release --show-bin-path)/{{ binary }}"
    for appearance in light dark; do
      TEXT_EDITOR_GRAMMARS="$PWD/.deps" TEXT_EDITOR_NVIM="$PWD/.deps/nvim/bin/nvim" "$bin" --render readme "Support/screenshot-$appearance.png" --$appearance --framed
    done

# Render Support/AppIcon.svg into Support/AppIcon.icns
icon:
    #!/usr/bin/env -u DEVELOPER_DIR -u SDKROOT zsh
    set -euo pipefail
    iconset="$(mktemp -d)/AppIcon.iconset"
    mkdir "$iconset"
    for size in 16 32 128 256 512; do
      nix shell --inputs-from . nixpkgs#resvg -c resvg -w $size -h $size Support/AppIcon.svg "$iconset/icon_${size}x${size}.png"
      nix shell --inputs-from . nixpkgs#resvg -c resvg -w $((size * 2)) -h $((size * 2)) Support/AppIcon.svg "$iconset/icon_${size}x${size}@2x.png"
    done
    iconutil -c icns "$iconset" -o Support/AppIcon.icns

# Assemble and sign .build/Text Editor.app
bundle: build
    rm -rf "{{ bundle }}"
    mkdir -p "{{ bundle }}/Contents/MacOS" "{{ bundle }}/Contents/Resources/TreeSitter"
    cp "$(swift build -c release --show-bin-path)/{{ binary }}" "{{ bundle }}/Contents/MacOS/"
    cp Support/Info.plist "{{ bundle }}/Contents/"
    cp Support/AppIcon.icns "{{ bundle }}/Contents/Resources/"
    cp -RL .deps/grammars .deps/queries "{{ bundle }}/Contents/Resources/TreeSitter/"
    cp -RL .deps/nvim "{{ bundle }}/Contents/Resources/"
    chmod -R u+w "{{ bundle }}"
    codesign --force --sign - "{{ bundle }}/Contents/Resources/TreeSitter/grammars/"*.dylib
    codesign --force --sign - "{{ bundle }}/Contents/Resources/nvim/bin/nvim"
    codesign --force --sign - "{{ bundle }}"

# Install into ~/Applications and launch it in the background
install: bundle
    pkill -x {{ binary }} || true
    rm -rf "{{ app }}"
    mkdir -p "$(dirname "{{ app }}")"
    cp -R "{{ bundle }}" "{{ app }}"
    "{{ lsregister }}" -u "{{ bundle }}" 2>/dev/null || true
    "{{ lsregister }}" -f "{{ app }}"
    open -g "{{ app }}"
    sleep 3
    pgrep -x {{ binary }} >/dev/null && echo "Installed and running {{ app }}"
