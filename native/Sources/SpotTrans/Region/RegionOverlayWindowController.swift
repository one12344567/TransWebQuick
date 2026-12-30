import AppKit
import Combine
import SwiftUI

private final class RegionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onDismiss: (() -> Void)?
    var onToggleCompare: (() -> Void)?
    var onToggleLens: (() -> Void)?
    var onCycleLens: ((Bool) -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { // Space
            onToggleCompare?()
            return
        }
        if event.keyCode == 37 { // L
            onToggleLens?()
            return
        }
        if event.keyCode == 48 { // Tab
            onCycleLens?(event.modifierFlags.contains(.shift))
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
    private var originCanvasLeadingOffset: CGFloat = 0
    private var currentCanvasViewportSize: CGSize = .zero
    private var currentCanvasLeadingOffset: CGFloat = 0
    private var toolbarOnTop = true
    private var hasUserDragged = false
    private var cancellables: Set<AnyCancellable> = []
    private var resizeCoalesceTask: Task<Void, Never>?

    func presentCapture(appKitRect: CGRect) {
        capturePreviousAppIfNeeded()
        hideImmediately()
        let session = RegionSessionStore(screenRect: appKitRect)
        guard CGPreflightScreenCaptureAccess() else {
            present(store: session, at: appKitRect)
            session.showPermissionRequired(appKitRect: appKitRect)
            return
        }

        // Capture BEFORE presenting any overlay window so SpotTrans never captures its own loading UI.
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
        if panelMinX + panelWidth > visible.maxX {
            panelMinX = max(visible.minX, visible.maxX - panelWidth)
        }
        panelMinX = max(visible.minX, min(panelMinX, selection.minX))

        let canvasLeadingOffset = max(0, min(panelWidth - selection.width, selection.minX - panelMinX))
        let panelMinY = toolbarOnTop ? selection.minY : selection.minY - extra
        let panelHeight = selection.height + extra
        let frame = CGRect(x: panelMinX, y: panelMinY, width: panelWidth, height: panelHeight)
        self.originFrame = frame
        self.originCanvasSize = selection.size
        self.originCanvasLeadingOffset = canvasLeadingOffset
        self.currentCanvasViewportSize = selection.size
        self.currentCanvasLeadingOffset = canvasLeadingOffset
        self.toolbarOnTop = toolbarOnTop
        self.hasUserDragged = false

        let newPanel = RegionOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "SpotTrans Region Translation"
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
            viewportCanvasSize: selection.size,
            onSnapBack: { [weak self] in self?.snapBack() },
            onClose: { [weak self] in self?.hide() },
            onRequestPermission: { CGRequestScreenCaptureAccess() }
        )

        let host = RegionHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: frame.size)
        newPanel.contentView = host
        newPanel.onDismiss = { [weak self] in self?.handleEscapeKey() }
        newPanel.onToggleCompare = { [weak store] in store?.toggleOriginal() }
        newPanel.onToggleLens = { [weak store] in store?.toggleOrCycleLens(toggleIfSingle: true) }
        newPanel.onCycleLens = { [weak store] backward in store?.toggleOrCycleLens(backward: backward) }

        self.panel = newPanel
        observeStoreGeometry(store)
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
        guard panel != nil, let store else { return }
        hasUserDragged = false
        ignoringMoveEvents = true
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isElasticExpanded = !store.showOriginal
            && (store.activeCanvasSize.width > originCanvasSize.width + 0.5
                || store.activeCanvasSize.height > originCanvasSize.height + 0.5)
        if isElasticExpanded {
            updatePanelGeometry(targetCanvasSize: store.activeCanvasSize, showOriginal: store.showOriginal, animate: !reduce)
            store.isDetached = true
        } else {
            updatePanelGeometry(targetCanvasSize: originCanvasSize, showOriginal: store.showOriginal, animate: !reduce)
            store.isDetached = false
        }
        ignoringMoveEvents = false
    }

    private func handleEscapeKey() {
        if store?.showProtocolJSON == true {
            store?.showProtocolJSON = false
            return
        }
        if store?.inspectedUnitID != nil {
            store?.inspectedUnitID = nil
            return
        }
        if store?.activeLensUnitID != nil {
            store?.activeLensUnitID = nil
            return
        }
        hide()
    }

    private func observeStoreGeometry(_ store: RegionSessionStore) {
        cancellables.removeAll()
        Publishers.CombineLatest(
            store.$activeCanvasSize.removeDuplicates(),
            store.$showOriginal.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] newSize, showOriginal in
            guard let self, let currentStore = self.store else { return }
            self.resizeCoalesceTask?.cancel()
            if !currentStore.phase.isBusy || showOriginal {
                self.updatePanelGeometry(targetCanvasSize: newSize, showOriginal: showOriginal, animate: false)
            } else {
                // Coalesce window frame resizing during active group streaming to prevent mid-stream jitter.
                self.resizeCoalesceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard !Task.isCancelled, let self, let activeStore = self.store else { return }
                    self.updatePanelGeometry(
                        targetCanvasSize: activeStore.activeCanvasSize,
                        showOriginal: activeStore.showOriginal,
                        animate: false
                    )
                }
            }
        }
        .store(in: &cancellables)
    }

    private func updatePanelGeometry(targetCanvasSize: CGSize, showOriginal: Bool, animate: Bool) {
        guard let panel, let store else { return }
        let isElasticExpanded = !showOriginal
            && (targetCanvasSize.width > originCanvasSize.width + 0.5
                || targetCanvasSize.height > originCanvasSize.height + 0.5)

        if isElasticExpanded && !store.isDetached {
            store.isDetached = true
        }

        let newFrame: CGRect
        let viewportSize: CGSize
        let newLeadingOffset: CGFloat

        if !isElasticExpanded && !hasUserDragged {
            newFrame = originFrame
            viewportSize = originCanvasSize
            newLeadingOffset = originCanvasLeadingOffset
        } else {
            let screens = NSScreen.screens
            let refPoint = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
            let screen = screens.first { $0.frame.contains(refPoint) }
                ?? screens.first { $0.frame.intersects(panel.frame) }
                ?? screens.first { $0.frame.contains(CGPoint(x: originFrame.midX, y: originFrame.midY)) }
                ?? NSScreen.main
                ?? screens.first
            let visible = screen?.visibleFrame ?? originFrame

            let extra = RegionDesignTokens.toolbarHeight + RegionDesignTokens.toolbarGap
            let maxViewportW = max(240, visible.width - 16)
            let maxViewportH = max(160, visible.height - extra - 16)
            viewportSize = CGSize(
                width: round(min(targetCanvasSize.width, maxViewportW)),
                height: round(min(targetCanvasSize.height, maxViewportH))
            )
            let panelWidth = max(
                viewportSize.width,
                min(RegionDesignTokens.toolbarMinWidth, max(viewportSize.width, visible.width - 24))
            )
            let panelHeight = viewportSize.height + extra
            newLeadingOffset = hasUserDragged ? min(currentCanvasLeadingOffset, max(0, panelWidth - viewportSize.width)) : 0

            let anchorMinX = hasUserDragged ? panel.frame.minX : originFrame.minX
            let anchorMaxY = hasUserDragged ? panel.frame.maxY : originFrame.maxY
            var minX = anchorMinX
            var minY = anchorMaxY - panelHeight
            if minX + panelWidth > visible.maxX - 8 {
                minX = max(visible.minX + 8, visible.maxX - panelWidth - 8)
            }
            minX = max(visible.minX + 8, minX)
            if minY < visible.minY + 8 {
                minY = min(visible.maxY - panelHeight - 8, visible.minY + 8)
            }
            minY = max(visible.minY + 8, minY)
            newFrame = CGRect(x: round(minX), y: round(minY), width: round(panelWidth), height: round(panelHeight))
        }

        currentCanvasViewportSize = viewportSize
        currentCanvasLeadingOffset = newLeadingOffset

        if let host = panel.contentView as? RegionHostingView {
            host.rootView = RegionOverlayView(
                store: store,
                panelWidth: newFrame.width,
                canvasLeadingOffset: newLeadingOffset,
                toolbarOnTop: toolbarOnTop,
                viewportCanvasSize: viewportSize,
                onSnapBack: { [weak self] in self?.snapBack() },
                onClose: { [weak self] in self?.hide() },
                onRequestPermission: { CGRequestScreenCaptureAccess() }
            )
            host.frame = CGRect(origin: .zero, size: newFrame.size)
        }

        if panel.frame != newFrame {
            ignoringMoveEvents = true
            panel.setFrame(newFrame, display: true, animate: animate)
            ignoringMoveEvents = false
        }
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
        resizeCoalesceTask?.cancel()
        resizeCoalesceTask = nil
        cancellables.removeAll()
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
            hasUserDragged = true
            store.isDetached = true
            store.isPinned = true
        }
    }

    private func isPointInsideInteractiveSurface(_ screenPoint: CGPoint) -> Bool {
        guard let panel else { return false }
        let f = panel.frame
        let toolbarH = RegionDesignTokens.toolbarHeight
        let toolbarGap = RegionDesignTokens.toolbarGap
        let toolbarLeading = min(currentCanvasLeadingOffset, max(0, f.width - RegionDesignTokens.toolbarMinWidth))
        let toolbarWidth = max(RegionDesignTokens.toolbarMinWidth, 280)

        let canvasRect: CGRect
        let toolbarRect: CGRect
        if toolbarOnTop {
            canvasRect = CGRect(
                x: f.minX + currentCanvasLeadingOffset,
                y: f.minY,
                width: currentCanvasViewportSize.width,
                height: currentCanvasViewportSize.height
            )
            toolbarRect = CGRect(
                x: f.minX + toolbarLeading,
                y: f.maxY - toolbarH - 2,
                width: toolbarWidth,
                height: toolbarH + 6
            )
        } else {
            canvasRect = CGRect(
                x: f.minX + currentCanvasLeadingOffset,
                y: f.minY + toolbarH + toolbarGap,
                width: currentCanvasViewportSize.width,
                height: currentCanvasViewportSize.height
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
                    if event.keyCode == 53 { self.handleEscapeKey() }
                    return
                }
                guard !self.menuTracking, !store.isPinned, !store.showProtocolJSON, store.inspectedUnitID == nil else { return }
                if self.isPointInsideInteractiveSurface(NSEvent.mouseLocation) { return }
                self.hide()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.handleEscapeKey()
                    return nil
                }
                if event.keyCode == 49 && panel.isVisible && self.store?.showProtocolJSON != true {
                    self.store?.toggleOriginal()
                    return nil
                }
                if event.keyCode == 37 && panel.isVisible && self.store?.v2Scene != nil && self.store?.showProtocolJSON != true {
                    self.store?.toggleOrCycleLens(toggleIfSingle: true)
                    return nil
                }
                if event.keyCode == 48 && panel.isVisible
                    && self.store?.v2Scene?.units.contains(where: { $0.degradation == .lens }) == true
                    && self.store?.showProtocolJSON != true {
                    self.store?.toggleOrCycleLens(backward: event.modifierFlags.contains(.shift))
                    return nil
                }
            }
            if event.type == .leftMouseDown, let store = self.store {
                if self.menuTracking || store.isPinned || store.showProtocolJSON || store.inspectedUnitID != nil { return event }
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
