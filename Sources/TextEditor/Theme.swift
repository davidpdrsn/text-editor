import AppKit
import EditorCore

/// The 26 colors of a Catppuccin flavor, as 0xRRGGBB.
struct Palette: Sendable {
    var rosewater, flamingo, pink, mauve, red, maroon, peach, yellow, green, teal, sky, sapphire, blue,
        lavender: UInt32
    var text, subtext1, subtext0, overlay2, overlay1, overlay0, surface2, surface1, surface0, base, mantle,
        crust: UInt32

    static let latte = Palette(
        rosewater: 0xdc8a78, flamingo: 0xdd7878, pink: 0xea76cb, mauve: 0x8839ef, red: 0xd20f39,
        maroon: 0xe64553, peach: 0xfe640b, yellow: 0xdf8e1d, green: 0x40a02b, teal: 0x179299,
        sky: 0x04a5e5, sapphire: 0x209fb5, blue: 0x1e66f5, lavender: 0x7287fd,
        text: 0x4c4f69, subtext1: 0x5c5f77, subtext0: 0x6c6f85, overlay2: 0x7c7f93, overlay1: 0x8c8fa1,
        overlay0: 0x9ca0b0, surface2: 0xacb0be, surface1: 0xbcc0cc, surface0: 0xccd0da,
        base: 0xeff1f5, mantle: 0xe6e9ef, crust: 0xdce0e8)

    static let mocha = Palette(
        rosewater: 0xf5e0dc, flamingo: 0xf2cdcd, pink: 0xf5c2e7, mauve: 0xcba6f7, red: 0xf38ba8,
        maroon: 0xeba0ac, peach: 0xfab387, yellow: 0xf9e2af, green: 0xa6e3a1, teal: 0x94e2d5,
        sky: 0x89dceb, sapphire: 0x74c7ec, blue: 0x89b4fa, lavender: 0xb4befe,
        text: 0xcdd6f4, subtext1: 0xbac2de, subtext0: 0xa6adc8, overlay2: 0x9399b2, overlay1: 0x7f849c,
        overlay0: 0x6c7086, surface2: 0x585b70, surface1: 0x45475a, surface0: 0x313244,
        base: 0x1e1e2e, mantle: 0x181825, crust: 0x11111b)
}

/// Fonts and colors. The editor uses the system's colors, and code uses
/// Catppuccin: Latte in light mode and Mocha in dark mode. Every color is
/// dynamic, so the text follows the appearance without restyling.
@MainActor
enum Theme {
    static let bodySize: CGFloat = 15
    static let body = NSFont.systemFont(ofSize: bodySize)
    static let code = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    /// Plain text files, as TextEdit shows them.
    static let plain = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
    /// Hidden syntax takes no space, and a line of only hidden syntax is thin.
    static let hidden = NSFont.systemFont(ofSize: 0.5)

    static let lineSpacing: CGFloat = 5
    static let readableWidth: CGFloat = 720
    static let minimumMargin: CGFloat = 32

    static func heading(_ level: Int) -> NSFont {
        let scale: [CGFloat] = [1.85, 1.5, 1.28, 1.12, 1.0, 0.92]
        let weight: NSFont.Weight = level <= 2 ? .bold : .semibold
        return NSFont.systemFont(ofSize: bodySize * scale[min(max(level, 1), 6) - 1], weight: weight)
    }

    static let text = NSColor.textColor
    static let background = NSColor.textBackgroundColor
    static let marker = NSColor.tertiaryLabelColor
    static let secondary = NSColor.secondaryLabelColor
    static let link = NSColor.linkColor
    static let cursor = NSColor.systemRed
    static let leapLabel = NSColor.systemRed
    static let leapLabelText = NSColor.white
    static let flash = NSColor.magenta.withAlphaComponent(0.3)
    static let leapMatch = NSColor.systemRed.withAlphaComponent(0.25)
    static let leapOtherGroup = NSColor.tertiaryLabelColor
    static let rule = NSColor.separatorColor
    static let quoteBar = NSColor.quaternaryLabelColor
    static let checkbox = NSColor.controlAccentColor
    static let codeBackground = dynamic(light: NSColor(white: 0, alpha: 0.045), dark: NSColor(white: 1, alpha: 0.07))
    static let tableBorder = dynamic(light: NSColor(white: 0, alpha: 0.14), dark: NSColor(white: 1, alpha: 0.16))
    static let tableHeader = dynamic(light: NSColor(white: 0, alpha: 0.035), dark: NSColor(white: 1, alpha: 0.05))
    static let completionBackground = dynamic(light: NSColor(white: 0.955, alpha: 1), dark: NSColor(white: 0.19, alpha: 1))
    static let completionBorder = tableBorder
    static let completionSelection = dynamic(light: NSColor(white: 0, alpha: 0.1), dark: NSColor(white: 1, alpha: 0.13))

    private static let tokenColors: [TokenKind: NSColor] = [
        .keyword: color(\.mauve),
        .string: color(\.green),
        .comment: color(\.overlay2),
        .number: color(\.peach),
        .function: color(\.blue),
        .type: color(\.yellow),
        .property: color(\.lavender),
        .tag: color(\.blue),
        .attribute: color(\.yellow),
        .escape: color(\.pink),
        .operator: color(\.sky),
        .punctuation: color(\.overlay2),
    ]

    /// Nil for tokens drawn in the text color, such as variables.
    static func token(_ kind: TokenKind) -> NSColor? {
        tokenColors[kind]
    }

    /// A Catppuccin color: from Latte in light mode and Mocha in dark mode.
    private static func color(_ name: KeyPath<Palette, UInt32>) -> NSColor {
        dynamic(light: rgb(Palette.latte[keyPath: name]), dark: rgb(Palette.mocha[keyPath: name]))
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}
