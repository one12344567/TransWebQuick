import AppKit
import SwiftUI

private final class RegionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onDismiss: (() -> Void)?
    var onToggleCompare: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { // Space
            onToggleCompare?()
            return
        }
        if event.keyCode == 53 { // Esc
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class RegionHostingView: NSHostingView<RegionOverlayView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Manages the 1:1 anchored floating NSPanel shell, drag-to-pin, snap-back, and dismissal monitors.
@MainActor final class RegionOverlayWindowController: NSObject, NSWindowDelegate {
    private var panel: RegionOverlayPanel?
    private var store: RegionSessionStore?
    private var originFrame: CGRect = .zero
    private var previousApp: NSRunningApplication?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var menuObservers: [NSObjectProtocol] = []
    private var menuTracking = false
    private var visibility = UUID()
    private var ignoringMoveEvents = false
    private var originCanvasSize: CGSize = .zero
    private var toolbarOnTop = true
    private var canvasLeadingOffset: CGFloat = 0

    func presentCapture(appKitRect: CGRect) {
        capturePreviousAppIfNeeded()
        hideImmediately()
        let session = RegionSessionStore(screenRect: appKitRect)
        guard CGPreflightScreenCaptureAccess() else {
            present(store: session, at: appKitRect)
            session.showPermissionRequired(appKitRect: appKitRect)
            return
        }

        // Capture BEFORE presenting any overlay window so PressTrans never captures its own loading UI.
        let captureID = UUID()
        visibility = captureID
        let began = Date()
        Task { @MainActor [weak self] in
            let image = await RegionCaptureService.captureImage(appKitRect: appKitRect)
            guard let self, self.visibility == captureID else { return }
            self.present(store: session, at: appKitRect)
            session.beginWithCapturedImage(image, appKitRect: appKitRect, began: began)
        }
    }

    func presentMockDemo(centeredOn screen: NSScreen? = NSScreen.main ?? NSScreen.screens.first) {
        capturePreviousAppIfNeeded()
        let frame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let width: CGFloat = min(540, max(360, frame.width * 0.42))
        let height: CGFloat = min(320, max(220, frame.height * 0.38))
        let rect = CGRect(
            x: round(frame.midX - width / 2),
            y: round(frame.midY - height / 2),
            width: round(width),
            height: round(height)
        )
        let session = RegionSessionStore(screenRect: rect)
        present(store: session, at: rect)
        session.loadMockDemo(centeredOn: rect)
    }

    private func present(store: RegionSessionStore, at selection: CGRect) {
        hideImmediately()
        visibility = UUID()
        self.store = store

        let screens = NSScreen.screens
        let midpoint = CGPoint(x: selection.midX, y: selection.midY)
        let screen = screens.first { $0.frame.contains(midpoint) }
            ?? screens.first { $0.frame.intersects(selection) }
            ?? screens.first
        let visible = screen?.visibleFrame ?? selection

        let extra = RegionDesignTokens.toolbarHeight + RegionDesignTokens.toolbarGap
        let toolbarOnTop = selection.maxY + extra <= visible.maxY
        let panelWidth = max(
            selection.width,
            min(RegionDesignTokens.toolbarMinWidth, max(selection.width, visible.width - 24))
        )

        var panelMinX = selection.minX
        if panelMinX + panelWidth > visible.maxX - 8 {
            panelMinX = max(visible.minX + 8, visible.maxX - 8 - panelWidth)
        }
        panelMinX = max(visible.minX + 8, min(panelMinX, selection.minX))

        let canvasLeadingOffset = max(0, min(panelWidth - selection.width, selection.minX - panelMinX))
        let panelMinY = toolbarOnTop ? selection.minY : selection.minY - extra
        let panelHeight = selection.height + extra
        let frame = CGRect(x: panelMinX, y: panelMinY, width: panelWidth, height: panelHeight)
        self.originFrame = frame
        self.originCanvasSize = selection.size
        self.toolbarOnTop = toolbarOnTop
        self.canvasLeadingOffset = canvasLeadingOffset

        let newPanel = RegionOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "PressTrans Region Translation"
        newPanel.level = .floating
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.isMovableByWindowBackground = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.delegate = self

        let view = RegionOverlayView(
            store: store,
            panelWidth: panelWidth,
            canvasLeadingOffset: canvasLeadingOffset,
            toolbarOnTop: toolbarOnTop,
            onSnapBack: { [weak self] in self?.snapBack() },
            onClose: { [weak self] in self?.hide() },
            onRequestPermission: { CGRequestScreenCaptureAccess() }
        )

        let host = RegionHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: frame.size)
        newPanel.contentView = host
        newPanel.onDismiss = { [weak self] in self?.hide() }
        newPanel.onToggleCompare = { [weak store] in store?.toggleOriginal() }

        self.panel = newPanel
        startMonitors()

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ignoringMoveEvents = true
        newPanel.alphaValue = 0
        newPanel.setFrame(frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        newPanel.makeKeyAndOrderFront(nil)
        ignoringMoveEvents = false

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? 0 : RegionDesignTokens.fadeInDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            newPanel.animator().alphaValue = 1
        }
    }

    func snapBack() {
        guard let panel, let store else { return }
        ignoringMoveEvents = true
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.setFrame(originFrame, display: true, animate: !reduce)
        ignoringMoveEvents = false
        store.isDetached = false
    }

    func hide() {
        stopMonitors()
        store?.cancel()
        guard let panel else {
            restorePreviousApp()
            return
        }
        let current = visibility
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? 0 : RegionDesignTokens.fadeOutDuration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.visibility == current else { return }
                self.hideImmediately()
                self.restorePreviousApp()
            }
        })
    }

    private func hideImmediately() {
        visibility = UUID()
        stopMonitors()
        store?.cancel()
        panel?.orderOut(nil)
        panel?.delegate = nil
        panel = nil
        store = nil
    }

    private func capturePreviousAppIfNeeded() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }
    }

    private func restorePreviousApp() {
        let app = previousApp
        previousApp = nil
        let hasOtherVisibleWindow = NSApp.windows.contains { $0.isVisible && $0.level == .normal }
        if !hasOtherVisibleWindow {
            app?.activate()
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard !ignoringMoveEvents, let panel, let store else { return }
        let dist = hypot(panel.frame.minX - originFrame.minX, panel.frame.minY - originFrame.minY)
        if dist > 6 {
            store.isDetached = true
            store.isPinned = true
        }
    }

    private func isPointInsideInteractiveSurface(_ screenPoint: CGPoint) -> Bool {
        guard let panel else { return false }
        let f = panel.frame
        let toolbarH = RegionDesignTokens.toolbarHeight
        let toolbarGap = RegionDesignTokens.toolbarGap
        let toolbarLeading = min(canvasLeadingOffset, max(0, f.width - RegionDesignTokens.toolbarMinWidth))
        let toolbarWidth = max(RegionDesignTokens.toolbarMinWidth, 280)

        let canvasRect: CGRect
        let toolbarRect: CGRect
        if toolbarOnTop {
            canvasRect = CGRect(
                x: f.minX + canvasLeadingOffset,
                y: f.minY,
                width: originCanvasSize.width,
                height: originCanvasSize.height
            )
            toolbarRect = CGRect(
                x: f.minX + toolbarLeading,
                y: f.maxY - toolbarH - 2,
                width: toolbarWidth,
                height: toolbarH + 6
            )
        } else {
            canvasRect = CGRect(
                x: f.minX + canvasLeadingOffset,
                y: f.minY + toolbarH + toolbarGap,
                width: originCanvasSize.width,
                height: originCanvasSize.height
            )
            toolbarRect = CGRect(
                x: f.minX + toolbarLeading,
                y: f.minY - 2,
                width: toolbarWidth,
                height: toolbarH + 6
            )
        }

        return canvasRect.insetBy(dx: -4, dy: -4).contains(screenPoint)
            || toolbarRect.insetBy(dx: -8, dy: -4).contains(screenPoint)
    }

    private func startMonitors() {
        stopMonitors()
        menuObservers.append(NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuTracking = true }
        })
        menuObservers.append(NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuTracking = false }
        })

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let store = self.store else { return }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.hide() }
                    return
                }
                guard !self.menuTracking, !store.isPinned, !store.showProtocolJSON else { return }
                if self.isPointInsideInteractiveSurface(NSEvent.mouseLocation) { return }
                self.hide()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    if self.store?.showProtocolJSON == true {
                        self.store?.showProtocolJSON = false
                    } else {
                        self.hide()
                    }
                    return nil
                }
                if event.keyCode == 49 && panel.isVisible && self.store?.showProtocolJSON != true {
                    self.store?.toggleOriginal()
                    return nil
                }
            }
            if event.type == .leftMouseDown, let store = self.store {
                if self.menuTracking || store.isPinned || store.showProtocolJSON { return event }
                let isPanelOrChild = event.window == nil
                    || event.window === panel
                    || event.window?.parent === panel
                    || (panel.childWindows?.contains(where: { $0 === event.window }) == true)
                if !isPanelOrChild && !self.isPointInsideInteractiveSurface(NSEvent.mouseLocation) {
                    self.hide()
                }
            }
            return event
        }
    }

    private func stopMonitors() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        for observer in menuObservers { NotificationCenter.default.removeObserver(observer) }
        menuObservers.removeAll()
        menuTracking = false
    }
}
