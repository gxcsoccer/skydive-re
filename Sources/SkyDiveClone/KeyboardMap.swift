import Foundation
import CoreGraphics

enum KeyboardMap {
    static func modifierFlags(for token: String) -> CGEventFlags? {
        switch token.uppercased() {
        case "CMD", "COMMAND", "META", "SUPER", "WIN", "⌘":
            return .maskCommand
        case "SHIFT", "⇧":
            return .maskShift
        case "OPTION", "ALT", "OPT", "⌥":
            return .maskAlternate
        case "CTRL", "CONTROL", "⌃":
            return .maskControl
        case "FN", "FUNCTION":
            return .maskSecondaryFn
        default:
            return nil
        }
    }

    static func keyCode(for token: String) -> CGKeyCode? {
        let upper = token.uppercased()
        if let special = specialKeys[upper] { return special }
        if token.count == 1, let scalar = token.uppercased().unicodeScalars.first {
            if let code = characterKeys[scalar] { return code }
        }
        return nil
    }

    /// Splits "CMD+SHIFT+T" style strings as well as model arrays already separated into tokens.
    static func flattenKeyTokens(_ keys: [String]) -> [String] {
        var tokens: [String] = []
        for entry in keys {
            if entry.contains("+") && entry.count > 1 {
                let parts = entry.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
                // A literal plus key is encoded as "PLUS" or as a lone "+".
                if entry == "+" {
                    tokens.append("+")
                } else {
                    tokens.append(contentsOf: parts.isEmpty ? [entry] : parts)
                }
            } else {
                tokens.append(entry)
            }
        }
        return tokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func normalize(keys: [String]) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        var flags: CGEventFlags = []
        var resolvedKeyCode: CGKeyCode?
        for token in flattenKeyTokens(keys) {
            if let modifier = modifierFlags(for: token) {
                flags.insert(modifier)
            } else if let code = keyCode(for: token) {
                resolvedKeyCode = code
            }
        }
        guard let resolvedKeyCode else { return nil }
        return (resolvedKeyCode, flags)
    }

    private static let specialKeys: [String: CGKeyCode] = [
        "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9,
        "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "O": 31, "U": 32, "[": 33, "I": 34, "P": 35,
        "L": 37, "J": 38, "'": 39, "K": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "N": 45,
        "M": 46, ".": 47,
        "COMMA": 43, "PERIOD": 47, "DOT": 47, "SLASH": 44, "SEMICOLON": 41,
        "APOSTROPHE": 39, "QUOTE": 39, "BACKSLASH": 42, "MINUS": 27, "EQUAL": 24,
        "LEFTBRACKET": 33, "BRACKETLEFT": 33, "RIGHTBRACKET": 30, "BRACKETRIGHT": 30,
        "GRAVE": 50, "BACKTICK": 50, "GRAVEACCENT": 50, "PLUS": 24,
        "RETURN": 36, "ENTER": 36, "NUMPADENTER": 76,
        "TAB": 48, "SPACE": 49, "SPACEBAR": 49,
        "BACKSPACE": 51, "DELETE": 51, "DEL": 51,
        "ESCAPE": 53, "ESC": 53, "CANCEL": 53,
        "FORWARDDELETE": 117, "FORWARD_DELETE": 117,
        "HOME": 115, "END": 119,
        "PAGEUP": 116, "PAGE_UP": 116, "PGUP": 116,
        "PAGEDOWN": 121, "PAGE_DOWN": 121, "PGDN": 121,
        "ARROWUP": 126, "UP": 126, "ARROWDOWN": 125, "DOWN": 125,
        "ARROWLEFT": 123, "LEFT": 123, "ARROWRIGHT": 124, "RIGHT": 124,
        "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97,
        "F7": 98, "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111,
        "HELP": 114, "INSERT": 114
    ]

    private static let characterKeys: [Unicode.Scalar: CGKeyCode] = {
        var map: [Unicode.Scalar: CGKeyCode] = [:]
        for (name, code) in specialKeys where name.count == 1 {
            if let scalar = name.uppercased().unicodeScalars.first {
                map[scalar] = code
            }
        }
        map["+".unicodeScalars.first!] = 24
        return map
    }()
}
