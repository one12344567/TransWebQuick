import AppKit
import SwiftUI
import SpotTransCore

extension Notification.Name {
    static let shortcutsDidChange = Notification.Name("SpotTransShortcutsDidChange")
    static let shortcutRecordingChanged = Notification.Name("SpotTransShortcutRecordingChanged")
}

enum ShortcutPreferences {
    private struct StoredBinding: Codable {
        var isCleared: Bool
        var shortcut: KeyShortcut?
    }

    private static func key(for action: ShortcutAction) -> String {
        "shortcutBinding.\(action.rawValue)"
    }

    static func shortcut(for action: ShortcutAction) -> KeyShortcut? {
        guard let data = UserDefaults.standard.data(forKey: key(for: action)),
              let stored = try? JSONDecoder().decode(StoredBinding.self, from: data) else {
            return action.defaultShortcut
        }
        if stored.isCleared { return nil }
        return stored.shortcut ?? action.defaultShortcut
    }

    static func setShortcut(_ shortcut: KeyShortcut?, for action: ShortcutAction) {
        let stored = StoredBinding(isCleared: shortcut == nil, shortcut: shortcut)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: key(for: action))
        }
        NotificationCenter.default.post(name: .shortcutsDidChange, object: action)
    }

    static func reset(_ action: ShortcutAction) {
        UserDefaults.standard.removeObject(forKey: key(for: action))
        NotificationCenter.default.post(name: .shortcutsDidChange, object: action)
    }

    static func resetAll() {
        for action in ShortcutAction.allCases {
            UserDefaults.standard.removeObject(forKey: key(for: action))
        }
        NotificationCenter.default.post(name: .shortcutsDidChange, object: nil)
    }

    static func isCustomized(_ action: ShortcutAction) -> Bool {
        UserDefaults.standard.data(forKey: key(for: action)) != nil && shortcut(for: action) != action.defaultShortcut
    }

    static var hasAnyCustomization: Bool {
        ShortcutAction.allCases.contains { isCustomized($0) }
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= KeyShortcut.carbonCmdKey }
        if flags.contains(.shift) { mods |= KeyShortcut.carbonShiftKey }
        if flags.contains(.option) { mods |= KeyShortcut.carbonOptionKey }
        if flags.contains(.control) { mods |= KeyShortcut.carbonControlKey }
        return mods
    }

    static func nsModifierFlags(from carbon: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (carbon & KeyShortcut.carbonCmdKey) != 0 { flags.insert(.command) }
        if (carbon & KeyShortcut.carbonShiftKey) != 0 { flags.insert(.shift) }
        if (carbon & KeyShortcut.carbonOptionKey) != 0 { flags.insert(.option) }
        if (carbon & KeyShortcut.carbonControlKey) != 0 { flags.insert(.control) }
        return flags
    }
}

@MainActor private final class ShortcutRecorderModel: ObservableObject {
    @Published var currentShortcut: KeyShortcut? = nil
    @Published var isRecording = false
    @Published var invalidHint: String? = nil
    private var monitor: Any? = nil

    func sync(action: ShortcutAction) {
        currentShortcut = ShortcutPreferences.shortcut(for: action)
    }

    func startRecording(action: ShortcutAction, onChanged: (() -> Void)?) {
        stopRecording()
        isRecording = true
        invalidHint = nil
        NotificationCenter.default.post(name: .shortcutRecordingChanged, object: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            let code = UInt32(event.keyCode)
            let carbonMods = ShortcutPreferences.carbonModifiers(from: event.modifierFlags)
            let hasPrimaryMod = (carbonMods & (KeyShortcut.carbonCmdKey | KeyShortcut.carbonOptionKey | KeyShortcut.carbonControlKey)) != 0

            if code == 53 && !hasPrimaryMod {
                self.stopRecording()
                return nil
            }
            if (code == 51 || code == 117) && !hasPrimaryMod {
                ShortcutPreferences.setShortcut(nil, for: action)
                self.currentShortcut = nil
                self.stopRecording()
                onChanged?()
                return nil
            }
            if let valid = KeyShortcut.validated(keyCode: code, carbonModifiers: carbonMods) {
                ShortcutPreferences.setShortcut(valid, for: action)
                self.currentShortcut = valid
                self.stopRecording()
                onChanged?()
                return nil
            }
            if !KeyShortcut.isModifierOnlyKey(code) {
                self.invalidHint = L("需包含 ⌘、⌥ 或 ⌃")
            }
            return nil
        }
    }

    func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if isRecording {
            isRecording = false
            invalidHint = nil
            NotificationCenter.default.post(name: .shortcutRecordingChanged, object: false)
        }
    }
}

@MainActor struct ShortcutRecorderButton: View {
    let action: ShortcutAction
    var onChanged: (() -> Void)? = nil

    @StateObject private var recorder = ShortcutRecorderModel()

    private var customized: Bool {
        recorder.currentShortcut != action.defaultShortcut
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if recorder.isRecording {
                    recorder.stopRecording()
                } else {
                    recorder.startRecording(action: action, onChanged: onChanged)
                }
            } label: {
                HStack(spacing: 6) {
                    if recorder.isRecording {
                        Text(recorder.invalidHint ?? L("按下快捷键…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(recorder.invalidHint != nil ? Color.orange : Color.accentColor)
                            .lineLimit(1)
                    } else if let currentShortcut = recorder.currentShortcut {
                        Text(currentShortcut.spacedDisplayString)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else {
                        Text(L("点击设置快捷键"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minWidth: 132, minHeight: 30)
                .readableControlGlass()
                .overlay {
                    if recorder.isRecording {
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(recorder.invalidHint != nil ? Color.orange : Color.accentColor, lineWidth: 1.4)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(recorder.isRecording ? L("按 Esc 取消，按 Delete 清除") : L("点击录制新快捷键"))

            if recorder.currentShortcut != nil && !recorder.isRecording {
                Button {
                    ShortcutPreferences.setShortcut(nil, for: action)
                    recorder.currentShortcut = nil
                    onChanged?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("清除快捷键"))
                .accessibilityLabel(L("清除快捷键"))
            }

            if customized && !recorder.isRecording {
                Button(L("恢复默认")) {
                    ShortcutPreferences.reset(action)
                    recorder.sync(action: action)
                    onChanged?()
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
        }
        .onAppear {
            recorder.sync(action: action)
        }
        .onReceive(NotificationCenter.default.publisher(for: .shortcutsDidChange)) { _ in
            recorder.sync(action: action)
        }
        .onDisappear {
            recorder.stopRecording()
        }
    }
}
