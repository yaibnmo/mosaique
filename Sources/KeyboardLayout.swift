import Carbon
import Foundation

/// Shortcuts follow the characters printed on the keys, so ⌃⌥Z means the Z key on AZERTY too.
/// Keys a layout cannot type without modifiers keep their US position.
enum KeyboardLayout {
    /// Keypad keys print the same characters as the main keys (=, -, 0…) but most laptops have none:
    /// a shortcut must never land on them.
    private static let keypad: Set<Int> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
    /// What each key prints without modifiers, per input source; rebuilt when the layout changes.
    private static var cache: (source: String, table: [Int: String])?

    /// The current layout, or the ASCII-capable one behind an input method that has no key layout data
    /// (Japanese, Chinese, Korean IMEs…).
    private static func layoutSource() -> (id: String, data: Data)? {
        for copy in [TISCopyCurrentKeyboardLayoutInputSource, TISCopyCurrentASCIICapableKeyboardLayoutInputSource] {
            guard let source = copy()?.takeRetainedValue(),
                  let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { continue }
            let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
            let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
            return (id, data)
        }
        return nil
    }

    private static func table() -> [Int: String] {
        guard let source = layoutSource() else { return [:] }
        // The physical keyboard type (ANSI, ISO, JIS) changes some keys too.
        let key = source.id + "#\(LMGetKbdType())"
        if let cache, cache.source == key, !source.id.isEmpty { return cache.table }
        var table: [Int: String] = [:]
        source.data.withUnsafeBytes { raw in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for code in 0..<128 { if let text = translate(layout, code) { table[code] = text } }
        }
        cache = (key, table)
        return table
    }

    private static func translate(_ layout: UnsafePointer<UCKeyboardLayout>, _ keyCode: Int) -> String? {
        var dead: UInt32 = 0, length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                    0, &dead, chars.count, &length, &chars)
        // A dead key (` or ^ on French keyboards) prints its accent when followed by a space.
        if status == noErr, length == 0, dead != 0 {
            status = UCKeyTranslate(layout, UInt16(kVK_Space), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                    0, &dead, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    static func character(for keyCode: Int) -> String? { table()[keyCode] }

    static func keyCode(for character: String) -> Int? {
        let wanted = character.lowercased(), table = table()
        return (0..<128).first { !keypad.contains($0) && table[$0]?.lowercased() == wanted }
    }
    /// The key code to register for a shortcut written with `character`, falling back to the US position.
    static func resolve(_ character: String?, fallback: Int) -> Int {
        guard let character, !character.isEmpty else { return fallback }
        return keyCode(for: character) ?? fallback
    }
    /// What the key at `keyCode` prints, for labels ("^" for the US "[" position on French keyboards).
    static func label(for keyCode: Int, default value: String) -> String {
        guard let text = character(for: keyCode)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return value }
        return text.uppercased()
    }

    // MARK: Labels in texts

    /// The punctuation keys of Mosaïque's shortcuts with their US key codes, taken from the engine's hotkey table
    /// (so a text always names the key really registered). "−" (minus sign) in texts stands for "-".
    private static let punctuation: [Character: (char: String, code: Int)] = {
        var table: [Character: (char: String, code: Int)] = [:]
        for key in WindowEngine.typedKeys where key.char.count == 1 {
            if let c = key.char.first, !c.isLetter, !c.isNumber { table[c] = key }
        }
        if let minus = table["-"] { table["−"] = minus }
        return table
    }()
    private static func printed(_ key: Character) -> String {
        guard let entry = punctuation[key] else { return String(key) }
        let label = Self.label(for: resolve(entry.char, fallback: entry.code), default: entry.char)
        return label == entry.char ? String(key) : label
    }
    /// A keycap as printed on this keyboard: "`" becomes "@" or "<" where the shortcut really sits elsewhere.
    static func keycap(_ key: String) -> String {
        key.contains(where: { punctuation[$0] != nil }) ? String(key.flatMap { printed($0) }) : key
    }
    /// Rewrites the punctuation of "⌃⌥`"-style shortcuts inside a sentence for this keyboard.
    static func localized(_ text: String) -> String {
        guard text.contains("⌃⌥"), text.contains(where: { punctuation[$0] != nil }) else { return text }
        var out = "", previous: [Character] = []
        for c in text {
            let after = previous.suffix(2).elementsEqual(["⌃", "⌥"]) || previous.suffix(3).elementsEqual(["⌃", "⌥", "⇧"])
            out += after ? printed(c) : String(c)
            previous.append(c)
        }
        return out
    }
}
