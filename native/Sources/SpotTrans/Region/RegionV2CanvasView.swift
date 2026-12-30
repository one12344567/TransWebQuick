import AppKit
import SwiftUI
import SpotTransCore

/// Renders the v2 CoreTextSolver bitmap directly (zero SwiftUI Text re-layout drift)
/// with per-unit transparent hit-test targets, Interactive Lens, UnitInspectorPopover,
/// and per-group streaming progress feedback.
struct RegionV2CanvasView: View {
    @ObservedObject var store: RegionSessionStore
    let scene: SceneIR
    let assets: SceneRenderAssets
    let canvasSize: CGSize
    let onRequestPermission: () -> Void

    var body: some View {
        let activeSceneSize: CGSize = {
            if !store.showOriginal, let elasticSize = assets.elasticCanvasSize {
                return elasticSize
            }
            return scene.canvasSize
        }()
        let sx = canvasSize.width / max(1, activeSceneSize.width)
        let sy = canvasSize.height / max(1, activeSceneSize.height)

        ZStack(alignment: .topLeading) {
            bitmapLayer

            if !store.showOriginal {
                ForEach(scene.units) { unit in
                    let rawFrame = unit.solvedLayout?.canvasFramePt
                        ?? unit.quad.boundingRectPt(in: activeSceneSize)
                    let unitFrame = CGRect(
                        x: rawFrame.minX * sx,
                        y: rawFrame.minY * sy,
                        width: max(14, rawFrame.width * sx),
                        height: max(14, rawFrame.height * sy)
                    )
                    UnitHitTargetView(
                        store: store,
                        unit: unit,
                        unitFrame: unitFrame
                    )
                }

                if let lensUnit = activeLensUnit {
                    let rawFrame = lensUnit.solvedLayout?.canvasFramePt
                        ?? lensUnit.quad.boundingRectPt(in: activeSceneSize)
                    let unitFrame = CGRect(
                        x: rawFrame.minX * sx,
                        y: rawFrame.minY * sy,
                        width: max(14, rawFrame.width * sx),
                        height: max(14, rawFrame.height * sy)
                    )
                    InteractiveLensCard(
                        store: store,
                        unit: lensUnit,
                        anchorFrame: unitFrame,
                        canvasSize: canvasSize
                    )
                }

                streamingAndStatusOverlay
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
        .onChange(of: store.hoveredBlockID) { _, hoveredID in
            if let hoveredID,
               let unit = scene.units.first(where: { $0.id == hoveredID }),
               unit.degradation == .lens {
                store.activeLensUnitID = unit.id
            }
        }
    }

    @ViewBuilder
    private var bitmapLayer: some View {
        let displayImage: CGImage = {
            if store.showOriginal {
                return store.capturedImage ?? assets.erasedBaseImage
            }
            if store.surfaceMode == .canvas {
                return assets.elasticRenderedImage ?? assets.renderedOverlayImage ?? assets.erasedBaseImage
            }
            return assets.elasticRenderedImage ?? assets.renderedOverlayImage ?? assets.erasedBaseImage
        }()

        Image(decorative: displayImage, scale: 1.0, orientation: .up)
            .resizable()
            .interpolation(.high)
            .frame(width: canvasSize.width, height: canvasSize.height)
    }

    private var activeLensUnit: LayoutUnit? {
        if let activeID = store.activeLensUnitID,
           let unit = scene.units.first(where: { $0.id == activeID && $0.degradation == .lens }) {
            return unit
        }
        if let hoveredID = store.hoveredBlockID,
           let unit = scene.units.first(where: { $0.id == hoveredID && $0.degradation == .lens }) {
            return unit
        }
        return nil
    }

    @ViewBuilder
    private var streamingAndStatusOverlay: some View {
        switch store.phase {
        case .translating(let done, let total, _):
            VStack {
                Spacer()
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    if let gp = store.v2StreamingProgress {
                        Text("\(L("组进度")) \(gp.completedGroups)/\(gp.totalGroups)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(L("翻译中")) \(done)/\(max(1, total))")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                }
                .padding(.bottom, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)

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

        default:
            EmptyView()
        }
    }
}

private struct UnitHitTargetView: View {
    @ObservedObject var store: RegionSessionStore
    let unit: LayoutUnit
    let unitFrame: CGRect

    private var isHovered: Bool { store.hoveredBlockID == unit.id }
    private var isLens: Bool { unit.degradation == .lens }
    private var isLensActive: Bool { store.activeLensUnitID == unit.id }
    private var isInspected: Bool { store.inspectedUnitID == unit.id }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())

            if isLens && (isHovered || isLensActive || isInspected) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(0.85),
                        style: StrokeStyle(lineWidth: isLensActive ? 1.4 : 0.9, dash: [3, 2])
                    )

                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.88), in: Capsule())
                    .offset(x: 4, y: -6)
            } else if !isLens && (isHovered || isInspected) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.accentColor.opacity(0.08))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.0)
                    }
            }
        }
        .frame(width: unitFrame.width, height: unitFrame.height)
        .offset(x: unitFrame.minX, y: unitFrame.minY)
        .onHover { inside in
            if inside {
                store.hoveredBlockID = unit.id
                if isLens {
                    store.activeLensUnitID = unit.id
                }
            } else if store.hoveredBlockID == unit.id {
                store.hoveredBlockID = nil
                if isLens && store.activeLensUnitID == unit.id && store.inspectedUnitID != unit.id {
                    store.activeLensUnitID = nil
                }
            }
        }
        .onTapGesture {
            if isLens {
                if store.activeLensUnitID == unit.id {
                    store.inspectedUnitID = unit.id
                } else {
                    store.activeLensUnitID = unit.id
                }
            } else {
                store.activeLensUnitID = nil
                store.inspectedUnitID = (store.inspectedUnitID == unit.id) ? nil : unit.id
            }
        }
        .popover(
            isPresented: Binding(
                get: { store.inspectedUnitID == unit.id },
                set: { presented in
                    if !presented && store.inspectedUnitID == unit.id {
                        store.inspectedUnitID = nil
                    }
                }
            ),
            arrowEdge: .bottom
        ) {
            UnitInspectorPopover(store: store, unit: unit)
        }
        .help(isLens ? L("按 L 或 Tab 切换放大镜 · Esc 关闭") : L("点击查看原文与详情"))
    }
}

private struct InteractiveLensCard: View {
    @ObservedObject var store: RegionSessionStore
    let unit: LayoutUnit
    let anchorFrame: CGRect
    let canvasSize: CGSize

    var body: some View {
        let cardWidth: CGFloat = min(max(210, anchorFrame.width * 1.4), min(320, max(190, canvasSize.width - 16)))
        let estimatedHeight: CGFloat = 112
        let clampedX = min(
            max(8, anchorFrame.midX - cardWidth * 0.5),
            max(8, canvasSize.width - cardWidth - 8)
        )
        let placeBelow = anchorFrame.maxY + 8 + estimatedHeight <= canvasSize.height - 8
        let rawY = placeBelow ? (anchorFrame.maxY + 8) : (anchorFrame.minY - estimatedHeight - 8)
        let clampedY = min(max(8, rawY), max(8, canvasSize.height - estimatedHeight - 8))

        let translated = store.readableUnitText(unit.translation ?? unit.source, atoms: unit.atoms)
        let original = store.readableUnitText(unit.source, atoms: unit.atoms)
        let isCopied = store.copiedBlockID == unit.id

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(L("交互放大镜"), systemImage: "sparkle.magnifyingglass")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Button {
                    store.copyUnitTranslation(unit)
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .help(L("复制译文"))

                Button {
                    store.inspectedUnitID = unit.id
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .help(L("查看详情"))

                Button {
                    store.activeLensUnitID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text(translated)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            Divider().opacity(0.45)

            Text(original)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(width: cardWidth, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1.0)
        }
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .offset(x: clampedX, y: clampedY)
    }
}

private struct UnitInspectorPopover: View {
    @ObservedObject var store: RegionSessionStore
    let unit: LayoutUnit

    var body: some View {
        let translated = store.readableUnitText(unit.translation ?? unit.source, atoms: unit.atoms)
        let original = store.readableUnitText(unit.source, atoms: unit.atoms)
        let isCopied = store.copiedBlockID == unit.id

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(degradationLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())

                Text("\(Int(unit.resolvedFontPt.rounded())) pt · \(L("缩放")) \(Int((unit.resolvedScale * 100).rounded()))%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                if isCopied {
                    Text(L("已复制"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("译文"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(translated)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.5)

            VStack(alignment: .leading, spacing: 4) {
                Text(L("原文"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(original)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(L("复制译文")) {
                    store.copyUnitTranslation(unit)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(L("复制原文")) {
                    store.copyUnitOriginal(unit)
                }
                .controlSize(.small)

                Spacer()

                Button(L("完成")) {
                    store.inspectedUnitID = nil
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 310, alignment: .leading)
    }

    private var degradationLabel: String {
        switch unit.degradation {
        case .inPlace: L("原位重排")
        case .elasticCanvas: L("弹性画布扩展")
        case .lens: L("放大镜模式")
        case .preserveOriginal: L("保留原文")
        }
    }
}
