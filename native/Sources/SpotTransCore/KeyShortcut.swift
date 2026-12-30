import Foundation

public enum ShortcutAction: String, CaseIterable, Codable, Sendable {
    case selectionLookup = "selection_lookup"
    case regionTranslate = "region_translate"
    case pointerLookup = "pointer_lookup"

    public var hotKeyID: UInt32 {
        switch self {
        case .selectionLookup: return 1
        case .pointerLookup: return 2
        case .regionTranslate: return 3
        }
    }

    public var defaultShortcut: KeyShortcut {
        switch self {
        case .selectionLookup:
            return KeyShortcut(keyCode: 17, carbonModifiers: KeyShortcut.carbonOptionKey | KeyShortcut.carbonShiftKey)
        case .regionTranslate:
            return KeyShortcut(keyCode: 1, carbonModifiers: KeyShortcut.carbonCmdKey | KeyShortcut.carbonShiftKey)
        case .pointerLookup:
            return KeyShortcut(keyCode: 35, carbonModifiers: KeyShortcut.carbonOptionKey | KeyShortcut.carbonShiftKey)
        }
    }
}

public struct KeyShortcut: Codable, Equatable, Hashable, Sendable {
    public static let carbonCmdKey: UInt32 = 0x0100
    public static let carbonShiftKey: UInt32 = 0x0200
    public static let carbonOptionKey: UInt32 = 0x0800
    public static let carbonControlKey: UInt32 = 0x1000
    public static let supportedModifiersMask: UInt32 = carbonCmdKey | carbonShiftKey | carbonOptionKey | carbonControlKey

    public let keyCode: UInt32
    public let carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers & Self.supportedModifiersMask
    }

    public static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        functionKeyCodes.contains(keyCode)
    }

    public static func isModifierOnlyKey(_ keyCode: UInt32) -> Bool {
        (54...63).contains(keyCode)
    }

    public static func validated(keyCode: UInt32, carbonModifiers: UInt32) -> KeyShortcut? {
        guard !isModifierOnlyKey(keyCode) else { return nil }
        let mods = carbonModifiers & supportedModifiersMask
        let hasPrimaryMod = (mods & (carbonCmdKey | carbonOptionKey | carbonControlKey)) != 0
        if [53, 51, 117].contains(keyCode) && !hasPrimaryMod {
            return nil
        }
        guard hasPrimaryMod || isFunctionKey(keyCode) else { return nil }
        guard keyName(for: keyCode) != nil else { return nil }
        return KeyShortcut(keyCode: keyCode, carbonModifiers: mods)
    }

    public var spacedDisplayString: String {
        var parts: [String] = []
        if (carbonModifiers & Self.carbonControlKey) != 0 { parts.append("⌃") }
        if (carbonModifiers & Self.carbonOptionKey) != 0 { parts.append("⌥") }
        if (carbonModifiers & Self.carbonCmdKey) != 0 { parts.append("⌘") }
        if (carbonModifiers & Self.carbonShiftKey) != 0 { parts.append("⇧") }
        parts.append(Self.keyName(for: keyCode) ?? "Key\(keyCode)")
        return parts.joined(separator: " ")
    }

    public var compactDisplayString: String {
        var out = ""
        if (carbonModifiers & Self.carbonControlKey) != 0 { out += "⌃" }
        if (carbonModifiers & Self.carbonOptionKey) != 0 { out += "⌥" }
        if (carbonModifiers & Self.carbonCmdKey) != 0 { out += "⌘" }
        if (carbonModifiers & Self.carbonShiftKey) != 0 { out += "⇧" }
        out += Self.keyName(for: keyCode) ?? "Key\(keyCode)"
        return out
    }

    public var menuKeyEquivalent: String? {
        Self.menuEquivalentByKeyCode[keyCode]
    }

    public static func keyName(for keyCode: UInt32) -> String? {
        keyNames[keyCode]
    }

    private static let functionKeyCodes: Set<UInt32> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90
    ]

    private static let keyNames: [UInt32: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I",
        38: "J", 40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R",
        1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 33: "[", 30: "]", 42: "\\", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 50: "`",
        49: "Space", 36: "↩", 48: "⇥",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"
    ]

    private static let menuEquivalentByKeyCode: [UInt32: String] = [
        0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h", 34: "i",
        38: "j", 40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p", 12: "q", 15: "r",
        1: "s", 17: "t", 32: "u", 9: "v", 13: "w", 7: "x", 16: "y", 6: "z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 33: "[", 30: "]", 42: "\\", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 50: "`"
    ]
}

public enum ShortcutConflictChecker {
    public static func conflictingActions(
        bindings: [ShortcutAction: KeyShortcut?],
        enabledActions: Set<ShortcutAction>
    ) -> Set<ShortcutAction> {
        var byShortcut: [KeyShortcut: [ShortcutAction]] = [:]
        for action in enabledActions {
            if let shortcut = bindings[action] ?? nil {
                byShortcut[shortcut, default: []].append(action)
            }
        }
        var conflicts = Set<ShortcutAction>()
        for (_, actions) in byShortcut where actions.count > 1 {
            conflicts.formUnion(actions)
        }
        return conflicts
    }
}
