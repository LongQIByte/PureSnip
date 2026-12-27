import AppKit
import Carbon.HIToolbox
import Foundation

/// Serializable global hotkey configuration using Carbon virtual keyCode and validated modifier masks.
public struct HotKeyConfig: Codable, Equatable, Hashable, Sendable {
    // Carbon modifier bit constants (from Carbon.HIToolbox Events.h)
    public static let cmdMask: UInt32 = 256      // cmdKey (1 << 8)
    public static let shiftMask: UInt32 = 512    // shiftKey (1 << 9)
    public static let optionMask: UInt32 = 2048  // optionKey (1 << 11)
    public static let controlMask: UInt32 = 4096 // controlKey (1 << 12)
    public static let allowedModifierMask: UInt32 = cmdMask | shiftMask | optionMask | controlMask

    /// Default region/window capture shortcut: ⌘⇧X.
    public static let defaultCapture = HotKeyConfig(
        keyCode: 7, // kVK_ANSI_X
        carbonModifiers: cmdMask | shiftMask
    )

    /// Default direct scrolling capture shortcut: ⌘⇧L.
    public static let defaultScrollCapture = HotKeyConfig(
        keyCode: 37, // kVK_ANSI_L
        carbonModifiers: cmdMask | shiftMask
    )

    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    private enum CodingKeys: String, CodingKey {
        case keyCode
        case carbonModifiers
    }

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers & Self.allowedModifierMask
    }

    /// Custom Codable decoding enforces the exact modifier whitelist so tampered JSON cannot bypass validation.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKey = try container.decode(UInt32.self, forKey: .keyCode)
        let decodedMods = try container.decode(UInt32.self, forKey: .carbonModifiers)
        let sanitizedMods = decodedMods & Self.allowedModifierMask
        guard decodedMods == sanitizedMods else {
            throw DecodingError.dataCorruptedError(
                forKey: .carbonModifiers,
                in: container,
                debugDescription: "HotKeyConfig contains unsupported modifier bits."
            )
        }
        self.keyCode = decodedKey
        self.carbonModifiers = sanitizedMods
    }

    private static let functionKeyCodes: Set<UInt32> = [
        96, 97, 98, 99, 100, 101, 103, 105, 107, 109, 111, 113, 118, 120, 122
    ]

    /// Rejects modifier-less keys, bare `Shift + letter/digit` (which breaks normal typing!),
    /// and destructive system-reserved combinations (`⌘Q`, `⌘W`, `⌘H`, `⌘Tab`, `⌘Space`).
    public var isValid: Bool {
        guard (carbonModifiers & ~Self.allowedModifierMask) == 0 else { return false }
        guard carbonModifiers != 0 else { return false }
        guard Self.fallbackANSIKeyString(keyCode) != nil else { return false }

        // Non-function keys MUST include at least Command, Control, or Option (never bare Shift+A).
        let primaryMask = Self.cmdMask | Self.controlMask | Self.optionMask
        if !Self.functionKeyCodes.contains(keyCode) && (carbonModifiers & primaryMask) == 0 {
            return false
        }

        // Disallow destructive single-Command system shortcuts
        if carbonModifiers == Self.cmdMask {
            let forbiddenCmdKeys: Set<UInt32> = [
                UInt32(kVK_ANSI_Q), // ⌘Q
                UInt32(kVK_ANSI_W), // ⌘W
                UInt32(kVK_ANSI_H), // ⌘H
                UInt32(kVK_Tab),    // ⌘Tab
                UInt32(kVK_Space)   // ⌘Space
            ]
            if forbiddenCmdKeys.contains(keyCode) {
                return false
            }
        }
        return true
    }

    /// Converts AppKit `NSEvent.ModifierFlags` to Carbon modifier bitmask, ignoring CapsLock / NumericPad / Function noise.
    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        let relevant = flags.intersection([.command, .shift, .option, .control])
        var mask: UInt32 = 0
        if relevant.contains(.command) { mask |= cmdMask }
        if relevant.contains(.shift) { mask |= shiftMask }
        if relevant.contains(.option) { mask |= optionMask }
        if relevant.contains(.control) { mask |= controlMask }
        return mask
    }

    public var cocoaModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (carbonModifiers & Self.cmdMask) != 0 { flags.insert(.command) }
        if (carbonModifiers & Self.shiftMask) != 0 { flags.insert(.shift) }
        if (carbonModifiers & Self.optionMask) != 0 { flags.insert(.option) }
        if (carbonModifiers & Self.controlMask) != 0 { flags.insert(.control) }
        return flags
    }

    /// Human-readable macOS shortcut representation using live TIS keyboard layout when available.
    public var displayString: String {
        var result = ""
        if (carbonModifiers & Self.controlMask) != 0 { result += "⌃" }
        if (carbonModifiers & Self.optionMask) != 0 { result += "⌥" }
        if (carbonModifiers & Self.cmdMask) != 0 { result += "⌘" }
        if (carbonModifiers & Self.shiftMask) != 0 { result += "⇧" }
        result += Self.keyCodeToString(keyCode) ?? "Key(\(keyCode))"
        return result
    }

    /// Translates virtual key code using current ASCII-capable TIS keyboard layout (`UCKeyTranslate`),
    /// falling back gracefully to standard US-ANSI physical key labels.
    public static func keyCodeToString(_ keyCode: UInt32) -> String? {
        if let special = specialKeyString(keyCode) {
            return special
        }
        if let translated = translateWithCurrentKeyboardLayout(keyCode: UInt16(keyCode)), !translated.isEmpty {
            return translated
        }
        return fallbackANSIKeyString(keyCode)
    }

    private static func specialKeyString(_ keyCode: UInt32) -> String? {
        switch keyCode {
        case 49: return "Space"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 105: return "F13"
        case 107: return "F14"
        case 109: return "F10"
        case 111: return "F12"
        case 113: return "F15"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        default: return nil
        }
    }

    private static func translateWithCurrentKeyboardLayout(keyCode: UInt16) -> String? {
        // TIS APIs require main thread on macOS; fall back cleanly on background threads.
        guard Thread.isMainThread else { return nil }
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(rawPtr, to: CFData.self)
        guard let bytePtr = CFDataGetBytePtr(layoutData) else { return nil }
        let keyboardLayout = UnsafeRawPointer(bytePtr).assumingMemoryBound(to: UCKeyboardLayout.self)

        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var actualLen: Int = 0
        let status = UCKeyTranslate(
            keyboardLayout,
            keyCode,
            UInt16(kUCKeyActionDisplay),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            chars.count,
            &actualLen,
            &chars
        )
        guard status == noErr, actualLen > 0 else { return nil }
        let str = String(utf16CodeUnits: chars, count: actualLen).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return nil }
        return str.uppercased()
    }

    private static func fallbackANSIKeyString(_ keyCode: UInt32) -> String? {
        if let special = specialKeyString(keyCode) { return special }
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 50: return "`"
        default: return nil
        }
    }
}
