import Foundation

/// Keys in Neovim's notation, as `nvim_input` takes them.
public enum VimKeys {
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 1)
        public static let control = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
    }

    /// Names of keys without a character, by macOS virtual key code.
    private static let named: [UInt16: String] = [
        53: "Esc", 36: "CR", 76: "CR", 51: "BS", 117: "Del", 48: "Tab",
        123: "Left", 124: "Right", 125: "Down", 126: "Up",
        115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
        109: "F10", 103: "F11", 111: "F12",
    ]

    /// The notation for a key press. `characters` is what the key typed,
    /// with Option applied, and `bareCharacters` what it typed without
    /// modifiers other than Shift.
    public static func notation(keyCode: UInt16, characters: String?, bareCharacters: String?, modifiers: Modifiers)
        -> String?
    {
        if let name = named[keyCode] {
            var prefix = ""
            if modifiers.contains(.control) { prefix += "C-" }
            if modifiers.contains(.option) { prefix += "M-" }
            if modifiers.contains(.shift) { prefix += "S-" }
            return "<\(prefix)\(name)>"
        }
        if modifiers.contains(.control), let bare = bareCharacters, !bare.isEmpty {
            return "<C-\(bare == "<" ? "lt" : bare.lowercased())>"
        }
        guard let characters, !characters.isEmpty else { return nil }
        return escape(characters)
    }

    /// Text that types itself: `<` is the only character with a meaning.
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "<lt>")
    }
}
