import CoreGraphics
import Foundation

/// Virtual key codes for the US keyboard layout.
///
/// Only needed for *chords* — `cmd+shift+p`, `return`, arrow keys. Ordinary text is typed by
/// handing Unicode directly to `CGEvent`, which sidesteps layout entirely and is why this table
/// does not need to cover every character or every layout.
public enum KeyCodeMap {

    /// Named keys with no printable character.
    public static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "enter": 76, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "forwarddelete": 117, "escape": 53, "esc": 53, "capslock": 57, "help": 114,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
        "f16": 106, "f17": 64, "f18": 79, "f19": 80,
    ]

    /// Printable characters reachable without a modifier on a US layout.
    public static let characterKeys: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "`": 50,
    ]

    /// Resolve a key name from a `KeyStroke` to a virtual key code.
    public static func keyCode(for key: String) -> CGKeyCode? {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "")
        if let named = namedKeys[normalized] { return named }
        if normalized.count == 1, let character = normalized.first {
            return characterKeys[character]
        }
        return nil
    }
}
