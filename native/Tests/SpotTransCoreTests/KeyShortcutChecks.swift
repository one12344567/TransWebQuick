import Foundation
import SpotTransCore

func checkKeyShortcuts() throws {
    let sel = ShortcutAction.selectionLookup.defaultShortcut
    let reg = ShortcutAction.regionTranslate.defaultShortcut
    let ptr = ShortcutAction.pointerLookup.defaultShortcut

    precondition(sel.spacedDisplayString == "⌥ ⇧ T" && sel.compactDisplayString == "⌥⇧T")
    precondition(reg.spacedDisplayString == "⌘ ⇧ S" && reg.compactDisplayString == "⌘⇧S")
    precondition(ptr.spacedDisplayString == "⌥ ⇧ P" && ptr.compactDisplayString == "⌥⇧P")
    precondition(sel.menuKeyEquivalent == "t" && reg.menuKeyEquivalent == "s")

    // Bare letter or Shift+letter must be rejected
    precondition(KeyShortcut.validated(keyCode: 17, carbonModifiers: 0) == nil)
    precondition(KeyShortcut.validated(keyCode: 17, carbonModifiers: KeyShortcut.carbonShiftKey) == nil)
    // Modifier-only keyCodes must be rejected
    precondition(KeyShortcut.validated(keyCode: 55, carbonModifiers: KeyShortcut.carbonCmdKey) == nil)
    // Esc / Delete without primary modifiers must be rejected
    precondition(KeyShortcut.validated(keyCode: 53, carbonModifiers: 0) == nil)
    precondition(KeyShortcut.validated(keyCode: 51, carbonModifiers: KeyShortcut.carbonShiftKey) == nil)
    // Function key without modifier is allowed
    let f8 = KeyShortcut.validated(keyCode: 100, carbonModifiers: 0)
    precondition(f8 != nil && f8?.spacedDisplayString == "F8" && f8?.menuKeyEquivalent == nil)
    // Standard Ctrl+Opt+Cmd+K
    let custom = KeyShortcut.validated(
        keyCode: 40,
        carbonModifiers: KeyShortcut.carbonControlKey | KeyShortcut.carbonOptionKey | KeyShortcut.carbonCmdKey
    )
    precondition(custom?.spacedDisplayString == "⌃ ⌥ ⌘ K")

    // Codable round-trip
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(KeyShortcut.self, from: encoded)
    precondition(decoded == custom)

    // Conflict detection respects enabledActions
    let same = KeyShortcut(keyCode: 1, carbonModifiers: KeyShortcut.carbonCmdKey | KeyShortcut.carbonShiftKey)
    let c1 = ShortcutConflictChecker.conflictingActions(
        bindings: [.selectionLookup: same, .regionTranslate: same, .pointerLookup: ptr],
        enabledActions: [.selectionLookup, .regionTranslate]
    )
    precondition(c1 == [.selectionLookup, .regionTranslate])
    let c2 = ShortcutConflictChecker.conflictingActions(
        bindings: [.selectionLookup: sel, .regionTranslate: reg, .pointerLookup: same],
        enabledActions: [.selectionLookup, .regionTranslate]
    )
    precondition(c2.isEmpty)

    print("KeyShortcut checks passed: defaults, validation, Codable, conflict detection")
}
