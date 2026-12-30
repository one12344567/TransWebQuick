import AppKit
import ApplicationServices
import SwiftUI

private final class SelectionActionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Optional local-only "译" floating button shown after a non-editable text selection settles.
/// Never uploads text on selection, never polls the clipboard, and never steals focus.
@MainActor final class SelectionButtonController {
    var onTranslate: (() -> Void)?
    private var panel: SelectionActionPanel?
    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var mouseDragMonitor: Any?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var appObserver: NSObjectProtocol?
    private var evaluateTask: Task<Void, Never>?
    private var isDragging = false

    func syncEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func hide() {
        evaluateTask?.cancel()
        evaluateTask = nil
        panel?.orderOut(nil)
    }

    private func start() {
        guard mouseUpMonitor == nil else { return }
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isDragging = false
                self?.hide()
            }
        }
        mouseDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isDragging = true
                self?.hide()
            }
        }
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasDragOrMulti = self.isDragging || event.clickCount >= 2
                self.isDragging = false
                if wasDragOrMulti {
                    self.scheduleEvaluate(delayMs: 140)
                }
            }
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = event.modifierFlags
                // Support keyboard selection expansion (Shift+Arrow / Cmd+A).
                if flags.contains(.shift) || (flags.contains(.command) && event.keyCode == 0) {
                    self.scheduleEvaluate(delayMs: 180)
                } else if event.keyCode == 53 {
                    self.hide()
                }
            }
        }
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    func stop() {
        hide()
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor); self.mouseDownMonitor = nil }
        if let mouseDragMonitor { NSEvent.removeMonitor(mouseDragMonitor); self.mouseDragMonitor = nil }
        if let mouseUpMonitor { NSEvent.removeMonitor(mouseUpMonitor); self.mouseUpMonitor = nil }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor); self.scrollMonitor = nil }
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver); self.appObserver = nil }
    }

    private func scheduleEvaluate(delayMs: UInt64) {
        evaluateTask?.cancel()
        evaluateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled else { return }
            await self?.evaluateCurrentSelection()
        }
    }

    private func evaluateCurrentSelection() async {
        guard ServicePreferences.selectionButtonEnabled,
              AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier else {
            hide()
            return
        }
        if let bundleID = front.bundleIdentifier,
           ServicePreferences.pausedSelectionBundleIDs.contains(bundleID) {
            hide()
            return
        }

        let pid = front.processIdentifier
        let probe: (valid: Bool, anchor: CGRect?) = await Task.detached(priority: .utility) {
            Self.checkLocalNonEditableSelection(pid: pid)
        }.value

        guard !Task.isCancelled, probe.valid else {
            hide()
            return
        }
        showButton(near: probe.anchor)
    }

    private nonisolated static func checkLocalNonEditableSelection(pid: pid_t) -> (Bool, CGRect?) {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.2)
        guard let focusedRaw = TextCapture.value(root, kAXFocusedUIElementAttribute),
              CFGetTypeID(focusedRaw) == AXUIElementGetTypeID() else {
            return (false, nil)
        }
        let element = focusedRaw as! AXUIElement
        if (TextCapture.value(element, kAXSubroleAttribute) as? String) == kAXSecureTextFieldSubrole {
            return (false, nil)
        }
        let role = TextCapture.value(element, kAXRoleAttribute) as? String
        if role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole {
            return (false, nil)
        }
        if let editable = TextCapture.value(element, "AXEditable") as? NSNumber, editable.boolValue {
            return (false, nil)
        }
        if let rangeVal = TextCapture.value(element, "AXSelectedTextMarkerRange"),
           var count: CFTypeRef? = nil,
           AXUIElementCopyParameterizedAttributeValue(element, "AXLengthForTextMarkerRange" as CFString, rangeVal, &count) == .success,
           let num = count as? NSNumber, num.intValue > 0 {
            var boundsVal: CFTypeRef?
            var rect: CGRect?
            if AXUIElementCopyParameterizedAttributeValue(element, "AXBoundsForTextMarkerRange" as CFString, rangeVal, &boundsVal) == .success,
               let bv = boundsVal, CFGetTypeID(bv) == AXValueGetTypeID() {
                var r = CGRect.zero
                if AXValueGetValue(bv as! AXValue, .cgRect, &r), r.width > 0, r.height > 0 {
                    rect = r
                }
            }
            return (true, rect)
        }
        if let selected = TextCapture.value(element, kAXSelectedTextAttribute) as? String,
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (true, nil)
        }
        return (false, nil)
    }

    private func showButton(near axRect: CGRect?) {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        let point: CGPoint
        if let axRect {
            let appKit = CGRect(
                x: axRect.minX,
                y: primary.frame.maxY - axRect.maxY,
                width: axRect.width,
                height: axRect.height
            )
            point = CGPoint(x: appKit.maxX + 6, y: appKit.minY - 32)
        } else {
            let mouse = NSEvent.mouseLocation
            point = CGPoint(x: mouse.x + 12, y: mouse.y - 34)
        }

        let screen = screens.first { $0.frame.contains(point) } ?? primary
        let visible = screen.visibleFrame
        let size = CGSize(width: 34, height: 28)
        let clampedX = min(max(point.x, visible.minX + 6), visible.maxX - size.width - 6)
        let clampedY = min(max(point.y, visible.minY + 6), visible.maxY - size.height - 6)
        let frame = CGRect(origin: CGPoint(x: clampedX, y: clampedY), size: size)

        if panel == nil {
            let p = SelectionActionPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: Button(action: { [weak self] in
                self?.hide()
                self?.onTranslate?()
            }) {
                Text("译")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 34, height: 28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
                    }
            }.buttonStyle(.plain))
            panel = p
        }
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }
}
