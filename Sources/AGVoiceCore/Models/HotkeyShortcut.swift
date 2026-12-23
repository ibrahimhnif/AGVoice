import CoreGraphics
import Foundation

public struct HotkeyShortcut: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    /// Raw value of relevant CGEventFlags (command, option, control, shift, or secondaryFn for solo Fn)
    public var modifierRawValue: UInt64
    /// True when triggered by pressing a standalone modifier key (e.g. Right Control, Right Option, Fn)
    public var isSoloModifier: Bool

    public static let relevantModifierMask: CGEventFlags = [
        .maskCommand,
        .maskAlternate,
        .maskControl,
        .maskShift
    ]

    public static let soloModifierKeyCodes: [UInt16: CGEventFlags] = [
        62: .maskControl,      // Right Control
        59: .maskControl,      // Left Control
        61: .maskAlternate,    // Right Option
        58: .maskAlternate,    // Left Option
        54: .maskCommand,      // Right Command
        55: .maskCommand,      // Left Command
        60: .maskShift,        // Right Shift
        56: .maskShift,        // Left Shift
        63: .maskSecondaryFn   // Fn / Globe
    ]

    public static let rightControl = HotkeyShortcut(
        keyCode: 62,
        modifierRawValue: CGEventFlags.maskControl.rawValue,
        isSoloModifier: true
    )

    public static let rightOption = HotkeyShortcut(
        keyCode: 61,
        modifierRawValue: CGEventFlags.maskAlternate.rawValue,
        isSoloModifier: true
    )

    public static let optionSpace = HotkeyShortcut(
        keyCode: 49,
        modifierRawValue: CGEventFlags.maskAlternate.rawValue,
        isSoloModifier: false
    )

    public static let fnKey = HotkeyShortcut(
        keyCode: 63,
        modifierRawValue: CGEventFlags.maskSecondaryFn.rawValue,
        isSoloModifier: true
    )

    public static let defaultShortcut = rightControl

    public init(keyCode: UInt16, modifierRawValue: UInt64, isSoloModifier: Bool = false) {
        self.keyCode = keyCode
        self.isSoloModifier = isSoloModifier
        if isSoloModifier {
            let allowedMask = Self.relevantModifierMask.union(.maskSecondaryFn)
            self.modifierRawValue = modifierRawValue & allowedMask.rawValue
        } else {
            self.modifierRawValue = modifierRawValue & Self.relevantModifierMask.rawValue
        }
    }

    public init(keyCode: UInt16, modifiers: CGEventFlags, isSoloModifier: Bool = false) {
        self.init(keyCode: keyCode, modifierRawValue: modifiers.rawValue, isSoloModifier: isSoloModifier)
    }

    public static func soloModifier(keyCode: UInt16) -> HotkeyShortcut? {
        guard let flag = soloModifierKeyCodes[keyCode] else { return nil }
        return HotkeyShortcut(keyCode: keyCode, modifierRawValue: flag.rawValue, isSoloModifier: true)
    }

    private enum CodingKeys: String, CodingKey {
        case keyCode
        case modifierRawValue
        case isSoloModifier
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let keyCode = try container.decode(UInt16.self, forKey: .keyCode)
        let modifierRawValue = try container.decode(UInt64.self, forKey: .modifierRawValue)
        let isSolo = try container.decodeIfPresent(Bool.self, forKey: .isSoloModifier) ?? false
        self.init(keyCode: keyCode, modifierRawValue: modifierRawValue, isSoloModifier: isSolo)
    }

    public var modifiers: CGEventFlags {
        let mask = isSoloModifier
            ? Self.relevantModifierMask.union(.maskSecondaryFn)
            : Self.relevantModifierMask
        return CGEventFlags(rawValue: modifierRawValue).intersection(mask)
    }

    public var soloModifierFlag: CGEventFlags? {
        guard isSoloModifier else { return nil }
        return Self.soloModifierKeyCodes[keyCode]
    }

    public func matches(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard !isSoloModifier, keyCode == self.keyCode else { return false }
        let normalized = flags.intersection(Self.relevantModifierMask)
        return normalized == self.modifiers
    }

    public func matchesSoloModifierDown(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard isSoloModifier,
              keyCode == self.keyCode,
              let flag = Self.soloModifierKeyCodes[keyCode] else {
            return false
        }
        guard flags.contains(flag) else { return false }
        let otherModifiers = flags.intersection(Self.relevantModifierMask).subtracting(flag)
        return otherModifiers.isEmpty
    }

    public func matchesSoloModifierUp(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard isSoloModifier,
              keyCode == self.keyCode,
              let flag = Self.soloModifierKeyCodes[keyCode] else {
            return false
        }
        return !flags.contains(flag)
    }

    public var displayString: String {
        if isSoloModifier {
            return Self.soloModifierDisplayName(for: keyCode)
        }
        var parts: [String] = []
        let mods = modifiers
        if mods.contains(.maskControl) { parts.append("⌃") }
        if mods.contains(.maskAlternate) { parts.append("⌥") }
        if mods.contains(.maskShift) { parts.append("⇧") }
        if mods.contains(.maskCommand) { parts.append("⌘") }
        parts.append(Self.keyName(for: keyCode))
        return parts.joined()
    }

    public static func soloModifierDisplayName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 62: return "Right ⌃"
        case 59: return "Left ⌃"
        case 61: return "Right ⌥"
        case 58: return "Left ⌥"
        case 54: return "Right ⌘"
        case 55: return "Left ⌘"
        case 60: return "Right ⇧"
        case 56: return "Left ⇧"
        case 63: return "Fn"
        default: return keyName(for: keyCode)
        }
    }

    public static func keyName(for keyCode: UInt16) -> String {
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
        case 36: return "Return"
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
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "Delete"
        case 53: return "Esc"
        case 54: return "Right ⌘"
        case 55: return "Left ⌘"
        case 56: return "Left ⇧"
        case 58: return "Left ⌥"
        case 59: return "Left ⌃"
        case 60: return "Right ⇧"
        case 61: return "Right ⌥"
        case 62: return "Right ⌃"
        case 63: return "Fn"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key(\(keyCode))"
        }
    }
}
