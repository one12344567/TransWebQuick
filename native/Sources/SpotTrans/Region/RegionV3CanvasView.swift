import AppKit
import SwiftUI
import SpotTransCore

/// Live true-vector NSView drawing v3 overlays directly via CoreText/CoreGraphics at the screen's
/// native Retina backing scale (zero raster bitmap stretching).
struct RegionV3CanvasView: View {
    @ObservedObject var store: RegionSessionStore
    let scene: V3Scene
    let assets: V3RenderAssets
    let canvasSize: CGSize

    var body: some View {
        let sx = canvasSize.width / max(1, scene.canvasSize.width)
        let sy = canvasSize.height / max(1, scene.canvasSize.height)
        let drawBase = store.isDetached || store.opaqueInPlaceBackdrop || store.showOriginal

        ZStack(alignment: .topLeading) {
            if store.showOriginal, let cg = store.capturedImage {
                Image(decorative: cg, scale: 1.0, orientation: .up)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: canvasSize.width, height: canvasSize.height)
            } else {
                V3VectorNSViewRepresentable(
                    scene: scene,
                    originalImage: store.capturedImage,
                    atomCutouts: assets.atomCutouts,
                    drawBaseImage: drawBase
                )
                .frame(width: canvasSize.width, height: canvasSize.height)

                ForEach(scene.units) { unit in
                    let rawFrame = unit.solved?.canvasFramePt ?? unit.quad.boundingRectPt(in: scene.canvasSize)
                    let unitFrame = CGRect(
                        x: rawFrame.minX * sx,
                        y: rawFrame.minY * sy,
                        width: max(14, rawFrame.width * sx),
                        height: max(14, rawFrame.height * sy)
                    )
                    V3UnitHitTarget(store: store, unit: unit, unitFrame: unitFrame, canvasSize: canvasSize)
                }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
    }
}

private struct V3VectorNSViewRepresentable: NSViewRepresentable {
    let scene: V3Scene
    let originalImage: CGImage?
    let atomCutouts: [String: CGImage]
    let drawBaseImage: Bool

    func makeNSView(context: Context) -> V3VectorCanvasNSView {
        V3VectorCanvasNSView()
    }

    func updateNSView(_ nsView: V3VectorCanvasNSView, context: Context) {
        nsView.scene = scene
        nsView.originalImage = originalImage
        nsView.atomCutouts = atomCutouts
        nsView.drawBaseImage = drawBaseImage
        nsView.needsDisplay = true
    }
}

private final class V3VectorCanvasNSView: NSView {
    var scene: V3Scene?
    var originalImage: CGImage?
    var atomCutouts: [String: CGImage] = [:]
    var drawBaseImage: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    override var isOpaque: Bool { drawBaseImage }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let scene, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        // NSView is already scaled by backingScaleFactor in draw(_:), so draw at scale=1.0 in point space!
        let sx = bounds.width / max(1, scene.canvasSize.width)
        let sy = bounds.height / max(1, scene.canvasSize.height)
        ctx.scaleBy(x: sx, y: sy)
        V3CanvasRenderer.drawVectorOverlay(
            in: ctx,
            scene: scene,
            originalImage: originalImage,
            scale: 1.0,
            drawBaseImage: drawBaseImage,
            atomCutouts: atomCutouts
        )
        ctx.restoreGState()
    }
}

private struct V3UnitHitTarget: View {
    @ObservedObject var store: RegionSessionStore
    let unit: V3Unit
    let unitFrame: CGRect
    let canvasSize: CGSize

    private var isHovered: Bool { store.hoveredBlockID == unit.id }
    private var isCopied: Bool { store.copiedBlockID == unit.id }

    private var isHoverDegraded: Bool {
        unit.degradation == .hoverCard && unit.isTranslatable && unit.translation != nil
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())

            if isHovered {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.0)
            } else if isHoverDegraded {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.32), style: StrokeStyle(lineWidth: 0.9, dash: [3, 2]))
            }

            if isCopied {
                Text(L("已复制"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
                    .padding(2)
            }
        }
        .frame(width: unitFrame.width, height: unitFrame.height)
        .offset(x: unitFrame.minX, y: unitFrame.minY)
        .onHover { inside in
            store.hoveredBlockID = inside ? unit.id : (store.hoveredBlockID == unit.id ? nil : store.hoveredBlockID)
        }
        .onTapGesture {
            let text = V3TranslationProtocol.cleanDisplayText(unit.translation ?? unit.source, atoms: unit.atoms)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            store.copiedBlockID = unit.id
        }
        .popover(
            isPresented: Binding(
                get: { unit.degradation == .hoverCard && isHovered },
                set: { _ in }
            ),
            arrowEdge: unitFrame.midY > canvasSize.height * 0.5 ? .top : .bottom
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(V3TranslationProtocol.cleanDisplayText(unit.translation ?? unit.source, atoms: unit.atoms))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                Text(V3TranslationProtocol.cleanDisplayText(unit.source, atoms: unit.atoms))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .padding(10)
            .frame(maxWidth: 300, alignment: .leading)
        }
    }
}
