import AppKit
import SwiftUI
import PressTransCore

/// Top-level composition for the 1:1 region overlay. Styling lives in RegionDesignTokens.
struct RegionOverlayView: View {
    @ObservedObject var store: RegionSessionStore
    let panelWidth: CGFloat
    let canvasLeadingOffset: CGFloat
    let toolbarOnTop: Bool
    let onSnapBack: () -> Void
    let onClose: () -> Void
    let onRequestPermission: () -> Void

    var body: some View {
        let canvasSize = store.screenRect.size
        VStack(alignment: .leading, spacing: RegionDesignTokens.toolbarGap) {
            if toolbarOnTop {
                toolbarContainer
                RegionCanvasView(
                    store: store,
                    canvasSize: canvasSize,
                    onRequestPermission: onRequestPermission
                )
                .padding(.leading, canvasLeadingOffset)
            } else {
                RegionCanvasView(
                    store: store,
                    canvasSize: canvasSize,
                    onRequestPermission: onRequestPermission
                )
                .padding(.leading, canvasLeadingOffset)
                toolbarContainer
            }
        }
        .frame(
            width: panelWidth,
            height: canvasSize.height + RegionDesignTokens.toolbarHeight + RegionDesignTokens.toolbarGap,
            alignment: .topLeading
        )
        .background(Color.clear)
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

                    Text(statusBadge)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 2)
                }
                .frame(height: 24)
                .contentShape(Rectangle())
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

            if let item = store.studyItem {
                StudyBookmark(item: item, compact: true) {
                    guard store.phase == .ready else { return nil }
                    return StudyItem(regionBlocks: store.document.blocks)
                }
                .id(item.id)
            } else {
                toolbarButton(icon: "bookmark", label: nil, active: false, help: L("加入收藏")) {}
                    .disabled(true).opacity(0.45)
            }

            toolbarButton(
                icon: store.isPinned ? "pin.fill" : "pin",
                label: nil,
                active: store.isPinned,
                help: L("固定悬浮窗（点击外部不关闭）")
            ) {
                store.isPinned.toggle()
            }

            Menu {
                if store.capturedImage != nil {
                    Button(store.surfaceMode == .inPlace ? L("纯净画布") : L("原位贴合")) {
                        store.toggleSurfaceMode()
                    }
                    if store.onlineConfigured && !store.phase.isBusy {
                        Button(L("多模态识图重译")) { store.retryWithVisionLLM() }
                        Button(L("OCR+文本重译")) { store.retryWithTextLLM() }
                    }
                    Divider()
                }
                if store.isDetached {
                    Button(L("回到原位")) { onSnapBack() }
                }
                Button(L("查看排版协议 JSON")) {
                    store.showProtocolJSON.toggle()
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
            case .ocrTextLLM: return L("1:1 译文")
            case .visionLLM: return L("识图")
            case .offlineDictionary: return L("本地词典")
            case .mockTemplate: return L("1:1 模拟排版")
            }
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

    var body: some View {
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
        .clipShape(RoundedRectangle(cornerRadius: RegionDesignTokens.canvasCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: RegionDesignTokens.canvasCornerRadius, style: .continuous)
                .strokeBorder(
                    RegionDesignTokens.canvasBorderColor(showOriginal: store.showOriginal),
                    lineWidth: RegionDesignTokens.canvasBorderWidth
                )
        }
        .shadow(color: .black.opacity(0.20), radius: RegionDesignTokens.canvasShadowRadius, y: RegionDesignTokens.canvasShadowY)
    }

    @ViewBuilder
    private var canvasBackground: some View {
        if store.showOriginal || store.surfaceMode == .inPlace, let cg = store.capturedImage {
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
        let cleanDocActive = inPlaceActive && store.phase == .ready
            && RegionLayoutSolver.isCleanDocumentPage(store.document, canvasSize: canvasSize)
            && !blocks.isEmpty
        let visibleBlocks = cleanDocActive
            ? blocks
            : (inPlaceActive ? blocks.filter { !isBlockPending($0.block.id) && !isUnchanged($0.block) } : blocks)
        return ZStack(alignment: .topLeading) {
            if cleanDocActive {
                Rectangle()
                    .fill(RegionDesignTokens.documentBackdropColor(document: store.document))
                    .frame(width: canvasSize.width, height: canvasSize.height)
            } else if inPlaceActive {
                ForEach(visibleBlocks) { solved in
                    if abs(solved.angleDeg) > 4 {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(RegionDesignTokens.patchColor(for: solved.block, theme: store.document.theme))
                            .frame(width: solved.eraseFrame.width, height: solved.eraseFrame.height)
                            .rotationEffect(.degrees(solved.angleDeg))
                            .position(x: solved.eraseFrame.midX, y: solved.eraseFrame.midY)
                    } else {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(RegionDesignTokens.patchColor(for: solved.block, theme: store.document.theme))
                            .frame(width: solved.eraseFrame.width, height: solved.eraseFrame.height)
                            .offset(x: solved.eraseFrame.minX, y: solved.eraseFrame.minY)
                    }
                }
            }
            ForEach(visibleBlocks) { solved in
                if abs(solved.angleDeg) > 4 {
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
                        if store.onlineConfigured {
                            Button(L("多模态识图")) { store.retryWithVisionLLM() }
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

            if abs(solved.angleDeg) > 4 {
                RegionRichTextView(
                    rawText: block.translation,
                    fontSize: solved.fontSize,
                    baseWeight: block.weight,
                    inkColor: isPendingTranslation ? inkColor.opacity(0.45) : inkColor,
                    lineSpacing: 0,
                    tracking: 0,
                    alignment: .center,
                    lineLimit: 1,
                    minScaleFactor: 0.72
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                RegionRichTextView(
                    rawText: block.translation,
                    fontSize: solved.fontSize,
                    baseWeight: block.weight,
                    inkColor: isPendingTranslation ? inkColor.opacity(0.45) : inkColor,
                    lineSpacing: solved.lineSpacing,
                    tracking: solved.tracking,
                    alignment: textAlignment(for: block.align),
                    lineLimit: nil,
                    minScaleFactor: block.lines > 1 ? 0.72 : 0.85
                )
                .padding(.horizontal, isPill ? 6 : 1)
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
                Text(store.document.prettyJSON())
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
}
