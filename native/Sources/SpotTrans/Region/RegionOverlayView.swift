import AppKit
import SwiftUI
import SpotTransCore

/// Top-level composition for the 1:1 region overlay. Styling lives in RegionDesignTokens.
struct RegionOverlayView: View {
    @ObservedObject var store: RegionSessionStore
    let panelWidth: CGFloat
    let canvasLeadingOffset: CGFloat
    let toolbarOnTop: Bool
    var viewportCanvasSize: CGSize? = nil
    let onSnapBack: () -> Void
    let onClose: () -> Void
    let onRequestPermission: () -> Void

    var body: some View {
        let activeCanvasSize = store.activeCanvasSize
        let displayViewport = viewportCanvasSize ?? activeCanvasSize
        let needsScroll = activeCanvasSize.width > displayViewport.width + 0.5
            || activeCanvasSize.height > displayViewport.height + 0.5

        VStack(alignment: .leading, spacing: RegionDesignTokens.toolbarGap) {
            if toolbarOnTop {
                toolbarContainer
                canvasArea(activeCanvasSize: activeCanvasSize, displayViewport: displayViewport, needsScroll: needsScroll)
                    .padding(.leading, canvasLeadingOffset)
            } else {
                canvasArea(activeCanvasSize: activeCanvasSize, displayViewport: displayViewport, needsScroll: needsScroll)
                    .padding(.leading, canvasLeadingOffset)
                toolbarContainer
            }
        }
        .frame(
            width: panelWidth,
            height: displayViewport.height + RegionDesignTokens.toolbarHeight + RegionDesignTokens.toolbarGap,
            alignment: .topLeading
        )
        .background(Color.clear)
    }

    @ViewBuilder
    private func canvasArea(activeCanvasSize: CGSize, displayViewport: CGSize, needsScroll: Bool) -> some View {
        if needsScroll {
            ScrollView([.horizontal, .vertical]) {
                RegionCanvasView(
                    store: store,
                    canvasSize: activeCanvasSize,
                    onRequestPermission: onRequestPermission
                )
            }
            .frame(width: displayViewport.width, height: displayViewport.height, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: RegionDesignTokens.canvasCornerRadius, style: .continuous))
        } else {
            RegionCanvasView(
                store: store,
                canvasSize: activeCanvasSize,
                onRequestPermission: onRequestPermission
            )
        }
    }

    private var toolbarContainer: some View {
        RegionToolbarView(
            store: store,
            toolbarOnTop: toolbarOnTop,
            onSnapBack: onSnapBack,
            onClose: onClose,
            onRequestPermission: onRequestPermission
        )
        .padding(.leading, min(canvasLeadingOffset, max(0, panelWidth - RegionDesignTokens.toolbarMinWidth)))
    }
}

private struct RegionToolbarView: View {
    @ObservedObject var store: RegionSessionStore
    let toolbarOnTop: Bool
    let onSnapBack: () -> Void
    let onClose: () -> Void
    let onRequestPermission: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            RegionWindowDragHandle {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    if store.phase.isBusy {
                        ProgressView()
                            .controlSize(.mini)
                    }

                    if let icon = statusIcon {
                        Image(systemName: icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                    Text(statusBadge)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                        .padding(.horizontal, 2)
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .help(statusHelp)
            }

            Divider().frame(height: 12).padding(.horizontal, 2)

            if store.capturedImage != nil {
                toolbarButton(
                    icon: store.showOriginal ? "eye.slash" : "eye",
                    label: nil,
                    active: store.showOriginal,
                    help: L("切换原图对照 (空格)")
                ) {
                    store.toggleOriginal()
                }
            } else if case .permissionRequired = store.phase {
                Button(action: onRequestPermission) {
                    Text(L("授权录屏"))
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 6)
                        .frame(height: 22)
                }
                .buttonStyle(LookupButtonStyle())
                .help(L("允许屏幕录制以识别真实画面文字"))
            }

            toolbarButton(
                icon: store.copiedAll ? "checkmark" : "doc.on.doc",
                label: nil,
                active: store.copiedAll,
                help: L("复制全部译文")
            ) {
                store.copyAll()
            }

            if ServicePreferences.anomalyFeedbackEnabled && store.capturedImage != nil {
                Button {
                    store.toggleDislikeFeedback()
                } label: {
                    Image(systemName: store.isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(store.isDisliked ? Color.orange : Color.primary.opacity(0.85))
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LookupButtonStyle())
                .help(store.isDisliked ? L("已点踩（永久保留，点击可取消）") : L("点踩标记异常翻译（永久保留，可在设置中一键导出）"))
            }

            Menu {
                Button(store.isPinned ? L("取消固定") : L("固定悬浮窗")) {
                    store.isPinned.toggle()
                }
                if store.phase == .ready {
                    Button(L("加入收藏")) {
                        Task {
                            guard let item = StudyItem(regionBlocks: store.document.blocks) else { return }
                            let library = StudyLibrary.shared
                            if let fav = try? library.store() {
                                try? await fav.save(item)
                                library.changed()
                            }
                        }
                    }
                }
                Divider()
                if store.capturedImage != nil {
                    Button(store.surfaceMode == .inPlace ? L("纯净画布") : L("原位贴合")) {
                        store.toggleSurfaceMode()
                    }
                    if store.onlineConfigured && !store.phase.isBusy {
                        if !store.missingBlockIDs.isEmpty {
                            Button(L("仅重试缺失内容")) { store.retryMissingBlocks() }
                        }
                        if ServicePreferences.sendingPolicy.allows(.somAnnotatedImage, explicitUserRetry: true) {
                            Button(L("用图片重试")) { store.retryWithVisionLLM() }
                        }
                    }
                    Divider()
                }
                if store.isDetached {
                    Button(L("回到原位")) { onSnapBack() }
                }
                if UserDefaults.standard.bool(forKey: "developerMode") || ServicePreferences.anomalyFeedbackEnabled {
                    Button(L("查看排版协议 JSON")) {
                        store.showProtocolJSON.toggle()
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L("更多操作"))
            .popover(isPresented: $store.showProtocolJSON, arrowEdge: toolbarOnTop ? .top : .bottom) {
                RegionProtocolInspectorView(store: store)
            }

            toolbarButton(icon: "xmark", label: nil, active: false, help: L("关闭 · Esc"), action: onClose)
        }
        .padding(.horizontal, 6)
        .frame(height: RegionDesignTokens.toolbarHeight)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: RegionDesignTokens.toolbarCornerRadius, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.94))
                RoundedRectangle(cornerRadius: RegionDesignTokens.toolbarCornerRadius, style: .continuous)
                    .fill(.regularMaterial)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: RegionDesignTokens.toolbarCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7)
        }
        .shadow(color: .black.opacity(0.16), radius: RegionDesignTokens.toolbarShadowRadius, y: RegionDesignTokens.toolbarShadowY)
    }

    private var statusBadge: String {
        switch store.phase {
        case .capturing:
            return L("截图中…")
        case .recognizing:
            return L("识别中…")
        case .translating(let done, let total, let viaVision):
            if viaVision {
                return done > 0 ? "\(L("识图")) · \(done)" : L("识图中…")
            }
            return "\(L("翻译中")) \(done)/\(total)"
        case .permissionRequired:
            return L("需要录屏权限")
        case .error:
            return L("未能完成")
        case .ready:
            switch store.activeRoute {
            case .ocrTextLLM, .visionLLM:
                return L("云端模型")
            case .appleIntelligence, .appleTranslation:
                return L("本机翻译")
            case .offlineDictionary:
                return L("离线词典")
            case .mockTemplate:
                return L("1:1 模拟排版")
            }
        }
    }

    private var statusIcon: String? {
        guard case .ready = store.phase else { return nil }
        switch store.activeRoute {
        case .ocrTextLLM, .visionLLM:
            return "icloud.fill"
        case .appleIntelligence, .appleTranslation:
            return "cpu"
        case .offlineDictionary:
            return "book.closed"
        case .mockTemplate:
            return nil
        }
    }

    private var statusColor: Color {
        guard case .ready = store.phase else { return .secondary }
        switch store.activeRoute {
        case .ocrTextLLM, .visionLLM:
            return .accentColor
        case .appleIntelligence, .appleTranslation:
            return .green
        default:
            return .secondary
        }
    }

    private var statusHelp: String {
        guard case .ready = store.phase else { return "" }
        switch store.activeRoute {
        case .ocrTextLLM, .visionLLM:
            return "\(L("云端模型")) · \(ServicePreferences.provider.shortDisplayName) (\(ServicePreferences.model))"
        case .appleIntelligence, .appleTranslation:
            return L("Mac 本机端侧翻译")
        case .offlineDictionary:
            return L("离线词典")
        case .mockTemplate:
            return L("1:1 模拟排版")
        }
    }

    private func toolbarButton(
        icon: String,
        label: String?,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                if let label {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
            .padding(.horizontal, label == nil ? 6 : 7)
            .frame(minWidth: 26, minHeight: 24)
            .background(
                active ? Color.accentColor.opacity(0.15) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(active ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(LookupButtonStyle())
        .help(help)
    }
}

private struct RegionWindowDragHandle<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content.overlay(RegionWindowDragResponder())
    }
}

private struct RegionWindowDragResponder: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView { DragNSView() }
    func updateNSView(_ nsView: DragNSView, context: Context) {}

    final class DragNSView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private struct RegionCanvasView: View {
    @ObservedObject var store: RegionSessionStore
    let canvasSize: CGSize
    let onRequestPermission: () -> Void

    @AppStorage("popupStyle") private var popupStyle = "glass"
    @Environment(\.colorScheme) private var colorScheme

    init(store: RegionSessionStore, canvasSize: CGSize, onRequestPermission: @escaping () -> Void) {
        self.store = store
        self.canvasSize = canvasSize
        self.onRequestPermission = onRequestPermission
    }

    var body: some View {
        Group {
            if let scene = store.v3Scene, let assets = store.v3Assets {
                RegionV3CanvasView(
                    store: store,
                    scene: scene,
                    assets: assets,
                    canvasSize: canvasSize
                )
            } else if let scene = store.v2Scene, let assets = store.v2Assets {
                RegionV2CanvasView(
                    store: store,
                    scene: scene,
                    assets: assets,
                    canvasSize: canvasSize,
                    onRequestPermission: onRequestPermission
                )
            } else {
                ZStack(alignment: .topLeading) {
                    canvasBackground
                    if store.showOriginal {
                        originalComparisonLayer
                    } else {
                        translatedBlocksLayer
                        overlayFeedbackLayer
                    }
                }
                .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: RegionDesignTokens.canvasCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: RegionDesignTokens.canvasCornerRadius, style: .continuous)
                .strokeBorder(
                    RegionDesignTokens.canvasBorderColor(showOriginal: store.showOriginal),
                    lineWidth: RegionDesignTokens.canvasBorderWidth
                )
        }
        .shadow(
            color: (store.surfaceMode == .inPlace && store.capturedImage != nil) ? .clear : .black.opacity(0.20),
            radius: RegionDesignTokens.canvasShadowRadius,
            y: RegionDesignTokens.canvasShadowY
        )
    }

    @ViewBuilder
    private var canvasBackground: some View {
        if store.surfaceMode == .inPlace {
            if (store.isDetached || store.opaqueInPlaceBackdrop), let cg = store.capturedImage {
                Image(decorative: cg, scale: 1.0, orientation: .up)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: canvasSize.width, height: canvasSize.height)
            } else {
                // Anchored live in-place mode: unmasked regions are 100% transparent so underlying
                // videos, cursors, animations, and icons remain live and crisp!
                Color.clear
                    .frame(width: canvasSize.width, height: canvasSize.height)
            }
        } else if store.showOriginal, let cg = store.capturedImage {
            Image(decorative: cg, scale: 1.0, orientation: .up)
                .resizable()
                .interpolation(.high)
                .frame(width: canvasSize.width, height: canvasSize.height)
        } else {
            let dark = popupStyle == "graphite" || (store.document.theme == .dark && popupStyle != "paper") || colorScheme == .dark
            Group {
                if popupStyle == "glass" {
                    Rectangle().fill(.ultraThinMaterial)
                } else {
                    Rectangle().fill(dark ? Color(white: 0.14) : Color(white: 0.975))
                }
            }
            .overlay(
                Color(white: dark ? 0.12 : 0.99)
                    .opacity(popupStyle == "glass" ? 0.72 : 1)
            )
        }
    }

    private var originalComparisonLayer: some View {
        Color.clear
            .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
    }

    private var translatedBlocksLayer: some View {
        let blocks = store.solvedBlocks
        let inPlaceActive = store.surfaceMode == .inPlace && store.capturedImage != nil
        // Prohibit whole-page reflow switching; always render per-block in-place or callout.
        let visibleBlocks = inPlaceActive
            ? blocks.filter { !isBlockPending($0.block.id) && !isUnchanged($0.block) && !$0.keepOriginalVisual }
            : blocks
        let darkSurface = popupStyle == "graphite" || (store.document.theme == .dark && popupStyle != "paper") || colorScheme == .dark
        return ZStack(alignment: .topLeading) {
            if inPlaceActive {
                ForEach(visibleBlocks.filter { !$0.useCallout }) { solved in
                    if let cg = store.capturedImage {
                        let isTilted = abs(solved.angleDeg) >= 2.0
                        let aabb = isTilted
                            ? solved.block.box.rect(in: canvasSize).insetBy(dx: -3, dy: -3)
                            : solved.eraseFrame
                        if let patch = Self.makeSeamlessErasePatch(
                            in: cg,
                            canvasRect: aabb,
                            canvasSize: canvasSize,
                            fgHex: solved.block.fgHex,
                            bgHex: solved.block.bgHex,
                            isTilted: isTilted
                        ) {
                            Image(decorative: patch, scale: 1.0, orientation: .up)
                                .resizable()
                                .frame(width: aabb.width, height: aabb.height)
                                .offset(x: aabb.minX, y: aabb.minY)
                        } else {
                            let fillColor = RegionDesignTokens.patchColor(for: solved.block, theme: store.document.theme)
                            if isTilted {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(fillColor)
                                    .frame(width: solved.eraseFrame.width, height: solved.eraseFrame.height)
                                    .rotationEffect(.degrees(solved.angleDeg))
                                    .position(x: solved.eraseFrame.midX, y: solved.eraseFrame.midY)
                            } else {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(fillColor)
                                    .frame(width: solved.eraseFrame.width, height: solved.eraseFrame.height)
                                    .offset(x: solved.eraseFrame.minX, y: solved.eraseFrame.minY)
                            }
                        }
                    }
                }
            }
            ForEach(visibleBlocks) { solved in
                if solved.useCallout && inPlaceActive {
                    let cf = solved.calloutFrame ?? CGRect(
                        x: min(max(4, solved.frame.minX), max(4, canvasSize.width - 164)),
                        y: max(4, min(canvasSize.height - 28, solved.frame.maxY + 4)),
                        width: min(160, max(60, canvasSize.width - 8)),
                        height: 24
                    )
                    // Subtle anchor outline + leader line connecting the source box to its callout badge.
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.75)
                        .frame(width: solved.frame.width, height: solved.frame.height)
                        .offset(x: solved.frame.minX, y: solved.frame.minY)
                    Path { p in
                        let start = CGPoint(x: solved.frame.midX, y: cf.minY >= solved.frame.midY ? solved.frame.maxY : solved.frame.minY)
                        let end = CGPoint(x: max(cf.minX + 6, min(cf.maxX - 6, solved.frame.midX)), y: cf.minY >= solved.frame.midY ? cf.minY : cf.maxY)
                        p.move(to: start)
                        p.addLine(to: end)
                    }
                    .stroke(Color.accentColor.opacity(0.45), lineWidth: 1.0)
                    RegionCalloutBadge(store: store, solved: solved, darkSurface: darkSurface)
                        .frame(width: cf.width, height: cf.height, alignment: .leading)
                        .offset(x: cf.minX, y: cf.minY)
                } else if abs(solved.angleDeg) >= 2.0 {
                    RegionBlockView(
                        store: store,
                        solved: solved,
                        isPendingTranslation: isBlockPending(solved.block.id)
                    )
                    .frame(
                        width: solved.frame.width,
                        height: solved.frame.height,
                        alignment: .center
                    )
                    .rotationEffect(.degrees(solved.angleDeg))
                    .position(x: solved.frame.midX, y: solved.frame.midY)
                } else {
                    RegionBlockView(
                        store: store,
                        solved: solved,
                        isPendingTranslation: isBlockPending(solved.block.id)
                    )
                    .frame(
                        width: solved.frame.width,
                        height: solved.frame.height,
                        alignment: blockAlignment(for: solved)
                    )
                    .offset(x: solved.frame.minX, y: solved.frame.minY)
                }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
    }

    /// Per-block adaptive seamless eraser:
    /// - Samples a 4 px outer ring around THIS block (completely independent of global bgUniformity).
    /// - Mode A (Seamless Solid Cover): When the block's own outer ring is a clean dominant flat color
    ///   (e.g. white page, dark IDE/terminal, pastel card, even if inline gray code pills sit inside)
    ///   and no bright map gridline or vivid chart curve crosses the block, fills the block cleanly with
    ///   that exact outer color (with a 1 px feathered alpha edge) -> ZERO gray halos & ZERO pill ghosts.
    /// - Mode B (Polarity-Agnostic Gradient + Alpha Projection): For genuine gradients, tilted labels,
    ///   or blocks crossed by map/chart lines, fits a 2D linear RGB plane and erases only strokes via
    ///   polarity-agnostic alpha projection while protecting vivid lines and bright gridlines.
    private static func makeSeamlessErasePatch(
        in image: CGImage,
        canvasRect: CGRect,
        canvasSize: CGSize,
        fgHex: String?,
        bgHex: String?,
        isTilted: Bool
    ) -> CGImage? {
        guard canvasSize.width > 1, canvasSize.height > 1 else { return nil }
        let sx = CGFloat(image.width) / canvasSize.width
        let sy = CGFloat(image.height) / canvasSize.height
        let imgBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)

        let pxRect = CGRect(
            x: max(0, floor(canvasRect.minX * sx)),
            y: max(0, floor(canvasRect.minY * sy)),
            width: min(CGFloat(image.width), ceil(canvasRect.width * sx)),
            height: min(CGFloat(image.height), ceil(canvasRect.height * sy))
        ).intersection(imgBounds).integral
        let w = Int(pxRect.width), h = Int(pxRect.height)
        guard w >= 2, h >= 2 else { return nil }

        // Crop an expanded region (+5 px ring) so we can sample the true clean outer page background around this block.
        let ringPx = 5
        let expRect = pxRect.insetBy(dx: CGFloat(-ringPx), dy: CGFloat(-ringPx)).intersection(imgBounds).integral
        let ew = Int(expRect.width), eh = Int(expRect.height)
        guard ew >= w, eh >= h, let cropped = image.cropping(to: expRect) else { return nil }

        var expBuf = [UInt8](repeating: 0, count: ew * eh * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = expBuf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: ew, height: eh, bitsPerComponent: 8, bytesPerRow: ew * 4, space: space, bitmapInfo: info) else { return false }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: ew, height: eh))
            return true
        }
        guard drawn else { return nil }

        let offX = Int(pxRect.minX - expRect.minX)
        let offY = Int(pxRect.minY - expRect.minY)
        let total = w * h

        @inline(__always)
        func expRGB(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let p = (y * ew + x) * 4
            return (Int(expBuf[p]), Int(expBuf[p + 1]), Int(expBuf[p + 2]))
        }
        @inline(__always)
        func innerRGB(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            expRGB(x + offX, y + offY)
        }
        @inline(__always)
        func lum(_ r: Double, _ g: Double, _ b: Double) -> Double {
            0.299 * r + 0.587 * g + 0.114 * b
        }
        @inline(__always)
        func rgbDist(_ a: (r: Int, g: Int, b: Int), _ b: (r: Double, g: Double, b: Double)) -> Double {
            let dr = Double(a.r) - b.r, dg = Double(a.g) - b.g, db = Double(a.b) - b.b
            return sqrt(dr * dr + dg * dg + db * db)
        }

        // 1. Sample outer perimeter ring (low-gradient pixels outside pxRect) to detect clean local solid background.
        var ringSamples: [(r: Double, g: Double, b: Double)] = []
        ringSamples.reserveCapacity((ew + eh) * 6)
        for ey in 1..<(eh - 1) {
            for ex in 1..<(ew - 1) {
                let inside = ex >= offX && ex < offX + w && ey >= offY && ey < offY + h
                if inside { continue }
                let c = expRGB(ex, ey)
                let cL = expRGB(ex - 1, ey), cR = expRGB(ex + 1, ey)
                let cU = expRGB(ex, ey - 1), cD = expRGB(ex, ey + 1)
                let grad = max(
                    abs(cR.r - cL.r) + abs(cR.g - cL.g) + abs(cR.b - cL.b),
                    abs(cD.r - cU.r) + abs(cD.g - cU.g) + abs(cD.b - cU.b)
                )
                if grad <= 30 {
                    ringSamples.append((Double(c.r), Double(c.g), Double(c.b)))
                }
            }
        }

        func medianVal(_ arr: [Double]) -> Double {
            guard !arr.isEmpty else { return 255.0 }
            let s = arr.sorted()
            return s[s.count / 2]
        }

        var solidColor: (r: UInt8, g: UInt8, b: UInt8)? = nil
        if !isTilted && ringSamples.count >= 12 {
            let mR = medianVal(ringSamples.map(\.r))
            let mG = medianVal(ringSamples.map(\.g))
            let mB = medianVal(ringSamples.map(\.b))
            let cluster = ringSamples.filter { s in
                sqrt((s.r - mR) * (s.r - mR) + (s.g - mG) * (s.g - mG) + (s.b - mB) * (s.b - mB)) <= 18.0
            }
            let ratio = Double(cluster.count) / Double(ringSamples.count)
            if cluster.count >= 10 && ratio >= 0.65 {
                let cR = medianVal(cluster.map(\.r))
                let cG = medianVal(cluster.map(\.g))
                let cB = medianVal(cluster.map(\.b))
                var sq = 0.0
                for s in cluster {
                    sq += ((s.r - cR) * (s.r - cR) + (s.g - cG) * (s.g - cG) + (s.b - cB) * (s.b - cB)) / 3.0
                }
                let std = sqrt(sq / Double(cluster.count))
                if std <= 7.0 {
                    // Verify no bright map gridline or vivid chart/map line crosses THROUGH the outer ring into this block.
                    // Checking vivid lines on the outer ring ensures colored text inside a solid badge
                    // (e.g. orange "Warning" / amber "Degraded") is cleanly wiped by Mode A instead of mistaken for a curve!
                    let bgLum = lum(cR, cG, cB)
                    var ringVividCount = 0
                    for ey in 0..<eh {
                        for ex in 0..<ew {
                            let inside = ex >= offX && ex < offX + w && ey >= offY && ey < offY + h
                            if inside { continue }
                            let c = expRGB(ex, ey)
                            let d = rgbDist(c, (cR, cG, cB))
                            let chroma = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b))
                            if chroma >= 75 && d >= 65.0 { ringVividCount += 1 }
                        }
                    }
                    var darkerCount = 0, lighterCount = 0, brightHighlight = 0
                    for y in 0..<h {
                        for x in 0..<w {
                            let c = innerRGB(x, y)
                            let d = rgbDist(c, (cR, cG, cB))
                            let pLum = lum(Double(c.r), Double(c.g), Double(c.b))
                            if pLum > bgLum + 10.0 && d >= 16.0 { brightHighlight += 1 }
                            if d < 32.0 { continue }
                            if pLum < bgLum - 26.0 { darkerCount += 1 }
                            else if pLum > bgLum + 26.0 { lighterCount += 1 }
                        }
                    }
                    let hasBrightGridline = darkerCount > lighterCount * 2 && brightHighlight >= 10
                    let hasCrossingVividLine = ringVividCount >= 12
                    if !hasBrightGridline && !hasCrossingVividLine {
                        solidColor = (
                            UInt8(max(0, min(255, Int(cR.rounded())))),
                            UInt8(max(0, min(255, Int(cG.rounded())))),
                            UInt8(max(0, min(255, Int(cB.rounded()))))
                        )
                    }
                }
            }
        }

        // Mode A: Seamless Solid Cover with 1 px soft feathered outer edge (eliminates ALL gray halos & pill ghosts!)
        // Also preserves any vivid colored UI icon pixel that accidentally touches the outer 3 px left/right margin.
        if let sc = solidColor {
            let bgRef = (r: Double(sc.r), g: Double(sc.g), b: Double(sc.b))
            var out = [UInt8](repeating: 0, count: total * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let p = (y * w + x) * 4
                    let nearSideMargin = (x < 4 || x >= w - 4)
                    if nearSideMargin && w >= 12 {
                        let c = innerRGB(x, y)
                        let chroma = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b))
                        if chroma >= 48 && rgbDist(c, bgRef) >= 42.0 {
                            // Leave adjacent colored icon pixels transparent so the live icon shows through!
                            continue
                        }
                    }
                    let onEdge = (x == 0 || x == w - 1 || y == 0 || y == h - 1)
                    if onEdge && w >= 6 && h >= 6 {
                        // Premultiplied soft edge (alpha ~ 0.85) blends seamlessly into the surrounding page
                        let a: Double = 0.85
                        out[p] = UInt8((Double(sc.r) * a).rounded())
                        out[p + 1] = UInt8((Double(sc.g) * a).rounded())
                        out[p + 2] = UInt8((Double(sc.b) * a).rounded())
                        out[p + 3] = UInt8((255.0 * a).rounded())
                    } else {
                        out[p] = sc.r
                        out[p + 1] = sc.g
                        out[p + 2] = sc.b
                        out[p + 3] = 255
                    }
                }
            }
            let outData = Data(out)
            guard let provider = CGDataProvider(data: outData as CFData) else { return nil }
            return CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            )
        }

        // Mode B: Polarity-Agnostic 2D Linear Gradient Plane + Alpha Projection Stroke Eraser
        let fgFallback = fgHex.flatMap(RegionBlockMerger.parseHexRGB) ?? (24, 38, 59)
        let bgFallback = bgHex.flatMap(RegionBlockMerger.parseHexRGB) ?? (220, 225, 225)

        var sum1 = 0.0, sumX = 0.0, sumY = 0.0, sumXX = 0.0, sumXY = 0.0, sumYY = 0.0
        var sumR = 0.0, sumXR = 0.0, sumYR = 0.0
        var sumG = 0.0, sumXG = 0.0, sumYG = 0.0
        var sumB = 0.0, sumXB = 0.0, sumYB = 0.0

        func collectBackground(fgMinDist: Int) {
            sum1 = 0; sumX = 0; sumY = 0; sumXX = 0; sumXY = 0; sumYY = 0
            sumR = 0; sumXR = 0; sumYR = 0; sumG = 0; sumXG = 0; sumYG = 0; sumB = 0; sumXB = 0; sumYB = 0
            for ey in 0..<eh {
                for ex in 0..<ew {
                    let c = expRGB(ex, ey)
                    let dFg = abs(c.r - fgFallback.r) + abs(c.g - fgFallback.g) + abs(c.b - fgFallback.b)
                    let dBg = abs(c.r - bgFallback.r) + abs(c.g - bgFallback.g) + abs(c.b - bgFallback.b)
                    let mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b))
                    let isVividStroke = (mx - mn) >= 85 && dBg > 80
                    if dFg > fgMinDist && !isVividStroke {
                        let fx = Double(ex - offX), fy = Double(ey - offY)
                        sum1 += 1; sumX += fx; sumY += fy
                        sumXX += fx * fx; sumXY += fx * fy; sumYY += fy * fy
                        sumR += Double(c.r); sumXR += fx * Double(c.r); sumYR += fy * Double(c.r)
                        sumG += Double(c.g); sumXG += fx * Double(c.g); sumYG += fy * Double(c.g)
                        sumB += Double(c.b); sumXB += fx * Double(c.b); sumYB += fy * Double(c.b)
                    }
                }
            }
        }

        collectBackground(fgMinDist: 120)
        if sum1 < 12 { collectBackground(fgMinDist: 65) }

        func solvePlane(_ sC: Double, _ sXC: Double, _ sYC: Double, fallback: Double) -> (Double, Double, Double) {
            guard sum1 >= 6 else { return (fallback, 0, 0) }
            let a11 = sum1, a12 = sumX, a13 = sumY
            let a22 = sumXX, a23 = sumXY, a33 = sumYY
            let det = a11 * (a22 * a33 - a23 * a23)
                - a12 * (a12 * a33 - a23 * a13)
                + a13 * (a12 * a23 - a22 * a13)
            guard abs(det) > 1e-6 else { return (sC / sum1, 0, 0) }
            let d0 = sC * (a22 * a33 - a23 * a23) - a12 * (sXC * a33 - a23 * sYC) + a13 * (sXC * a23 - a22 * sYC)
            let dx = a11 * (sXC * a33 - a23 * sYC) - sC * (a12 * a33 - a23 * a13) + a13 * (a12 * sYC - sXC * a13)
            let dy = a11 * (a22 * sYC - sXC * a23) - a12 * (a12 * sYC - sXC * a13) + sC * (a12 * a23 - a22 * a13)
            return (d0 / det, dx / det, dy / det)
        }

        let planeR = solvePlane(sumR, sumXR, sumYR, fallback: Double(bgFallback.r))
        let planeG = solvePlane(sumG, sumXG, sumYG, fallback: Double(bgFallback.g))
        let planeB = solvePlane(sumB, sumXB, sumYB, fallback: Double(bgFallback.b))

        // Estimate true polarity-agnostic ink color from top contrast pixels inside the box.
        var contrastSamples: [(dist: Double, r: Double, g: Double, b: Double)] = []
        contrastSamples.reserveCapacity(total / 4)
        for y in 0..<h {
            for x in 0..<w {
                let c = innerRGB(x, y)
                let pr = max(0.0, min(255.0, planeR.0 + planeR.1 * Double(x) + planeR.2 * Double(y)))
                let pg = max(0.0, min(255.0, planeG.0 + planeG.1 * Double(x) + planeG.2 * Double(y)))
                let pb = max(0.0, min(255.0, planeB.0 + planeB.1 * Double(x) + planeB.2 * Double(y)))
                let d = rgbDist(c, (pr, pg, pb))
                if d >= 26.0 {
                    contrastSamples.append((d, Double(c.r), Double(c.g), Double(c.b)))
                }
            }
        }
        let inkC: (r: Double, g: Double, b: Double)
        if contrastSamples.count >= 6 {
            let top = contrastSamples.sorted { $0.dist > $1.dist }.prefix(max(6, contrastSamples.count / 10))
            inkC = (medianVal(top.map(\.r)), medianVal(top.map(\.g)), medianVal(top.map(\.b)))
        } else {
            inkC = (Double(fgFallback.r), Double(fgFallback.g), Double(fgFallback.b))
        }
        let inkLum = lum(inkC.r, inkC.g, inkC.b)

        func isProtectedFeature(c: (r: Int, g: Int, b: Int), pr: Double, pg: Double, pb: Double) -> Bool {
            let mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b))
            let pLum = lum(Double(c.r), Double(c.g), Double(c.b))
            let pPlaneLum = lum(pr, pg, pb)
            let dPlane = abs(Double(c.r) - pr) + abs(Double(c.g) - pg) + abs(Double(c.b) - pb)
            // Protect vivid colored chart/map lines that differ strongly from ink color
            let dInk = abs(Double(c.r) - inkC.r) + abs(Double(c.g) - inkC.g) + abs(Double(c.b) - inkC.b)
            if dPlane > 65.0 && (mx - mn) >= 75 && dInk > 90.0 {
                return true
            }
            // Protect bright white map gridlines when erasing dark ink
            if inkLum < pPlaneLum - 20.0 && pLum >= pPlaneLum + 10.0 && dPlane >= 18.0 {
                return true
            }
            return false
        }

        // Polarity-agnostic alpha projection: works identically for dark-on-light AND white-on-dark/gradient!
        var isInk = [Bool](repeating: false, count: total)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                let c = innerRGB(x, y)
                let pr = max(0.0, min(255.0, planeR.0 + planeR.1 * Double(x) + planeR.2 * Double(y)))
                let pg = max(0.0, min(255.0, planeG.0 + planeG.1 * Double(x) + planeG.2 * Double(y)))
                let pb = max(0.0, min(255.0, planeB.0 + planeB.1 * Double(x) + planeB.2 * Double(y)))
                if isProtectedFeature(c: c, pr: pr, pg: pg, pb: pb) { continue }

                let dr = inkC.r - pr, dg = inkC.g - pg, db = inkC.b - pb
                let denom = dr * dr + dg * dg + db * db
                guard denom > 25.0 else { continue }
                let ir = Double(c.r) - pr, ig = Double(c.g) - pg, ib = Double(c.b) - pb
                let alpha = max(0.0, min(1.0, (ir * dr + ig * dg + ib * db) / denom))
                if alpha >= 0.16 {
                    isInk[idx] = true
                }
            }
        }

        // Dilate 2 passes (2 px) to wipe antialiased gray halos completely while protecting vivid lines & gridlines.
        var mask = isInk
        for _ in 0..<2 {
            let prev = mask
            for y in 0..<h {
                for x in 0..<w where !prev[y * w + x] {
                    let hit = (x > 0 && prev[y * w + x - 1])
                        || (x + 1 < w && prev[y * w + x + 1])
                        || (y > 0 && prev[(y - 1) * w + x])
                        || (y + 1 < h && prev[(y + 1) * w + x])
                    if hit {
                        let c = innerRGB(x, y)
                        let pr = max(0.0, min(255.0, planeR.0 + planeR.1 * Double(x) + planeR.2 * Double(y)))
                        let pg = max(0.0, min(255.0, planeG.0 + planeG.1 * Double(x) + planeG.2 * Double(y)))
                        let pb = max(0.0, min(255.0, planeB.0 + planeB.1 * Double(x) + planeB.2 * Double(y)))
                        if isProtectedFeature(c: c, pr: pr, pg: pg, pb: pb) { continue }
                        mask[y * w + x] = true
                    }
                }
            }
        }

        var out = [UInt8](repeating: 0, count: total * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = y * w + x
                let p = idx * 4
                guard mask[idx] else { continue }
                out[p] = UInt8(max(0, min(255, Int((planeR.0 + planeR.1 * Double(x) + planeR.2 * Double(y)).rounded()))))
                out[p + 1] = UInt8(max(0, min(255, Int((planeG.0 + planeG.1 * Double(x) + planeG.2 * Double(y)).rounded()))))
                out[p + 2] = UInt8(max(0, min(255, Int((planeB.0 + planeB.1 * Double(x) + planeB.2 * Double(y)).rounded()))))
                out[p + 3] = 255
            }
        }

        let outData = Data(out)
        guard let provider = CGDataProvider(data: outData as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func isUnchanged(_ block: LayoutTextBlock) -> Bool {
        if block.isCodeIdentifier || RegionBlockMerger.isPureMathOrNumeric(block.source) {
            return true
        }
        func norm(_ s: String) -> String {
            LayoutTextBlock.plainCopyText(s)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "–", with: "-")
                .replacingOccurrences(of: "—", with: "-")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }
        let src = norm(block.source)
        let dst = norm(block.translation)
        return !src.isEmpty && src.caseInsensitiveCompare(dst) == .orderedSame
    }

    @ViewBuilder
    private var overlayFeedbackLayer: some View {
        switch store.phase {
        case .permissionRequired:
            VStack(spacing: 10) {
                Text(L("需要屏幕录制权限以读取框选区域内容"))
                    .font(.system(size: 13, weight: .medium))
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button(L("授权录屏"), action: onRequestPermission)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button(L("查看模拟演示")) {
                        store.loadMockDemo(centeredOn: store.screenRect)
                    }
                    .controlSize(.small)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .error(let message):
            VStack(spacing: 10) {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                HStack(spacing: 8) {
                    if store.capturedImage != nil {
                        Button(L("文本重试")) { store.retryWithTextLLM() }
                            .controlSize(.small)
                        if store.onlineConfigured && ServicePreferences.sendingPolicy.allows(.somAnnotatedImage, explicitUserRetry: true) {
                            Button(L("用图片重试")) { store.retryWithVisionLLM() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                    Button(L("模拟演示")) { store.loadMockDemo(centeredOn: store.screenRect) }
                        .controlSize(.small)
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .recognizing:
            if store.document.blocks.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在识别排版结构…"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .translating(_, _, true):
            if store.document.blocks.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在多模态识图并定位排版…"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .ready:
            if let notice = store.statusNotice {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Text(notice)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if store.onlineConfigured && store.activeRoute == .offlineDictionary {
                            Button(L("重试在线")) { store.retryWithTextLLM() }
                                .font(.system(size: 10.5, weight: .medium))
                                .buttonStyle(.link)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        default:
            EmptyView()
        }
    }

    private func isBlockPending(_ id: String) -> Bool {
        if case .translating = store.phase {
            return !store.translatedBlockIDs.contains(id)
        }
        return false
    }

    private func blockAlignment(for solved: RegionLayoutSolver.SolvedBlock) -> Alignment {
        let block = solved.block
        if solved.centerVertically {
            switch block.align {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
        switch block.align {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }
}

private struct RegionBlockView: View {
    @ObservedObject var store: RegionSessionStore
    let solved: RegionLayoutSolver.SolvedBlock
    let isPendingTranslation: Bool

    @AppStorage("popupStyle") private var popupStyle = "glass"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let block = solved.block
        let isHovered = store.hoveredBlockID == block.id
        let isCopied = store.copiedBlockID == block.id
        let darkSurface = popupStyle == "graphite" || (store.document.theme == .dark && popupStyle != "paper") || colorScheme == .dark
        let useAppearanceInk = store.surfaceMode == .canvas && store.capturedImage == nil
        let patchColor = RegionDesignTokens.patchColor(for: block, theme: store.document.theme)
        let inkColor = RegionDesignTokens.inkColor(
            for: block,
            theme: store.document.theme,
            useAppearanceInk: useAppearanceInk,
            darkSurface: darkSurface
        )
        let isPill = (block.role == .button || block.role == .badge) && solved.frame.width >= 40
        let align = blockAlignment(for: solved)

        ZStack(alignment: align) {
            if isPill && !(store.surfaceMode == .inPlace && store.capturedImage != nil) {
                RoundedRectangle(cornerRadius: RegionDesignTokens.blockPillCornerRadius, style: .continuous)
                    .fill(patchColor.opacity(0.92))
            } else if isHovered {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.accentColor.opacity(0.10))
            }

            if abs(solved.angleDeg) >= 2.0 {
                RegionRichTextView(
                    rawText: block.translation,
                    fontSize: solved.fontSize,
                    baseWeight: block.weight,
                    inkColor: isPendingTranslation ? inkColor.opacity(0.45) : inkColor,
                    lineSpacing: 0,
                    tracking: 0,
                    alignment: .center,
                    lineLimit: 1
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                RegionRichTextView(
                    rawText: solved.refittedLines?.joined(separator: "\n") ?? block.translation,
                    fontSize: solved.fontSize,
                    baseWeight: block.weight,
                    inkColor: isPendingTranslation ? inkColor.opacity(0.45) : inkColor,
                    lineSpacing: solved.lineSpacing,
                    tracking: solved.tracking,
                    alignment: textAlignment(for: block.align),
                    lineLimit: nil
                )
                .padding(.horizontal, isPill ? 6 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: align)
            }

            if isCopied {
                Text(L("已复制"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
                    .padding(2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .overlay {
            if isHovered {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            store.hoveredBlockID = inside ? block.id : (store.hoveredBlockID == block.id ? nil : store.hoveredBlockID)
        }
        .onTapGesture {
            store.copyBlock(block)
        }
        .help("\(block.source)\n\(L("点击复制译文"))")
    }

    private func blockAlignment(for solved: RegionLayoutSolver.SolvedBlock) -> Alignment {
        let block = solved.block
        if solved.centerVertically {
            switch block.align {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }
        switch block.align {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    private func textAlignment(for align: LayoutTextBlock.TextAlign) -> TextAlignment {
        switch align {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

private struct RegionProtocolInspectorView: View {
    @ObservedObject var store: RegionSessionStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("自定义排版协议 JSON"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let usage = store.usageRecord?.usage {
                    Text("\(usage.total) tokens")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Button(L("复制 JSON")) {
                    store.copyProtocolJSON()
                }
                .controlSize(.small)
            }
            ScrollView {
                Text(inspectorJSON)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(width: 430, height: 300)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(14)
    }

    private var inspectorJSON: String {
        if let scene = store.v3Scene {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(scene), let str = String(data: data, encoding: .utf8) {
                return str
            }
        }
        if let scene = store.v2Scene {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(scene), let str = String(data: data, encoding: .utf8) {
                return str
            }
        }
        return store.document.prettyJSON()
    }
}

private struct RegionCalloutBadge: View {
    @ObservedObject var store: RegionSessionStore
    let solved: RegionLayoutSolver.SolvedBlock
    let darkSurface: Bool

    var body: some View {
        Text(LayoutTextBlock.plainCopyText(solved.block.translation))
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(darkSurface ? Color.white : Color.primary)
            .lineLimit(3)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(
                (darkSurface ? Color(white: 0.16, opacity: 0.94) : Color(white: 0.98, opacity: 0.95)),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.50), lineWidth: 0.75)
            }
            .onTapGesture {
                store.copyBlock(solved.block)
            }
            .help(L("旁注译文（点击复制）"))
    }
}
