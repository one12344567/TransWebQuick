import AppKit

private final class SelectionBackdropPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Full-screen multi-display crosshair overlay that records an exact AppKit screen rectangle.
@MainActor final class RegionSelectionController {
    private var windows: [SelectionBackdropPanel] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var cursorPushed = false
    private var onComplete: ((CGRect) -> Void)?
    private var onCancel: (() -> Void)?

    var isActive: Bool { !windows.isEmpty }

    func start(onComplete: @escaping (CGRect) -> Void, onCancel: @escaping () -> Void) {
        cancelSilently()
        self.onComplete = onComplete
        self.onCancel = onCancel

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            cancel()
            return
        }

        NSCursor.crosshair.push()
        cursorPushed = true

        for screen in screens {
            let panel = SelectionBackdropPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.onFinish = { [weak self, weak panel] localRect in
                guard let self, let panel else { return }
                let screenRect = panel.convertToScreen(localRect)
                self.finish(with: screenRect)
            }
            view.onCancel = { [weak self] in
                self?.cancel()
            }
            panel.contentView = view
            panel.orderFrontRegardless()
            windows.append(panel)
        }

        if let mainPanel = windows.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? windows.first {
            mainPanel.makeKeyAndOrderFront(nil)
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    func cancel() {
        let callback = onCancel
        cancelSilently()
        callback?()
    }

    private func finish(with rect: CGRect) {
        guard rect.width >= 24, rect.height >= 16 else {
            cancel()
            return
        }
        let callback = onComplete
        cancelSilently()
        // Wait one display frame so WindowServer clears the dim scrim before capture.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 55_000_000)
            callback?(rect)
        }
    }

    private func cancelSilently() {
        onComplete = nil
        onCancel = nil
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor); self.localKeyMonitor = nil }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor); self.globalKeyMonitor = nil }
        for window in windows {
            window.orderOut(nil)
        }
        windows.removeAll()
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

private final class SelectionOverlayView: NSView {
    var onFinish: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var anchorPoint: CGPoint?
    private var currentPoint: CGPoint?
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    private var selectionRect: CGRect? {
        guard let a = anchorPoint, let b = currentPoint else { return nil }
        return CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        ).integral
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        anchorPoint = p
        currentPoint = p
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        guard let rect = selectionRect else {
            onCancel?()
            return
        }
        onFinish?(rect)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let maskPath = NSBezierPath(rect: bounds)
        let activeRect = selectionRect
        if let rect = activeRect, rect.width > 1, rect.height > 1 {
            maskPath.appendRect(rect)
            maskPath.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(RegionDesignTokens.scrimAlpha).setFill()
        maskPath.fill()

        guard let rect = activeRect, rect.width > 1, rect.height > 1 else {
            drawHintPill(
                text: L("拖动框选翻译区域 · Esc 取消"),
                near: CGPoint(x: bounds.midX, y: bounds.midY + 60),
                centered: true
            )
            return
        }

        NSColor.white.withAlphaComponent(0.65).setStroke()
        let inner = NSBezierPath(rect: rect.insetBy(dx: 0.75, dy: 0.75))
        inner.lineWidth = 1
        inner.stroke()

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: rect)
        border.lineWidth = RegionDesignTokens.selectionBorderWidth
        border.stroke()

        drawCornerBrackets(for: rect)

        let label = "\(Int(rect.width)) × \(Int(rect.height))"
        let pillAnchor = CGPoint(x: rect.minX, y: rect.maxY + 8)
        drawHintPill(text: label, near: pillAnchor, centered: false)
    }

    private func drawCornerBrackets(for rect: CGRect) {
        let arm: CGFloat = min(10, min(rect.width, rect.height) * 0.3)
        guard arm >= 3 else { return }
        let path = NSBezierPath()
        path.lineWidth = RegionDesignTokens.selectionCornerBracketWidth
        NSColor.white.setStroke()

        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        path.line(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.line(to: CGPoint(x: rect.minX + arm, y: rect.maxY))

        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        path.line(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.line(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))

        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.line(to: CGPoint(x: rect.minX, y: rect.minY))
        path.line(to: CGPoint(x: rect.minX + arm, y: rect.minY))

        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.line(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.line(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
        path.stroke()
    }

    private func drawHintPill(text: String, near point: CGPoint, centered: Bool) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padH: CGFloat = 10
        let padV: CGFloat = 5
        let pillSize = CGSize(width: textSize.width + padH * 2, height: textSize.height + padV * 2)

        var x = centered ? point.x - pillSize.width / 2 : point.x
        var y = point.y
        if y + pillSize.height > bounds.maxY - 10 {
            y = max(10, point.y - pillSize.height - 22)
        }
        x = max(10, min(bounds.maxX - pillSize.width - 10, x))

        let pillRect = CGRect(origin: CGPoint(x: x, y: y), size: pillSize)
        NSColor.black.withAlphaComponent(0.76).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7).fill()

        NSColor.white.withAlphaComponent(0.18).setStroke()
        let border = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
        border.lineWidth = 0.75
        border.stroke()

        (text as NSString).draw(
            at: CGPoint(x: pillRect.minX + padH, y: pillRect.minY + padV),
            withAttributes: attrs
        )
    }
}
