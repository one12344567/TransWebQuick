import CoreGraphics
import CoreText
import Foundation

/// True-vector CoreText & CoreGraphics renderer for v3.
/// Used BOTH by the live Retina `NSView` (`drawVectorOverlay`) AND by offscreen PNG export (`render`)
/// so live UI and evaluation share the exact same crisp vector path with zero raster stretching.
public enum V3CanvasRenderer {
    public static func render(
        scene: V3Scene,
        originalImage: CGImage,
        scale: CGFloat = 2.0,
        atomCutouts: [String: CGImage] = [:]
    ) -> CGImage? {
        let pxW = max(1, Int((scene.canvasSize.width * scale).rounded()))
        let pxH = max(1, Int((scene.canvasSize.height * scale).rounded()))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: space,
            bitmapInfo: info
        ) else {
            return nil
        }

        drawVectorOverlay(
            in: ctx,
            scene: scene,
            originalImage: originalImage,
            scale: scale,
            drawBaseImage: true,
            atomCutouts: atomCutouts
        )
        return ctx.makeImage()
    }

    /// Draws the v3 vector overlay into any bottom-left CoreGraphics context (point-scaled by `scale`).
    public static func drawVectorOverlay(
        in ctx: CGContext,
        scene: V3Scene,
        originalImage: CGImage?,
        scale: CGFloat,
        drawBaseImage: Bool,
        atomCutouts: [String: CGImage] = [:]
    ) {
        let canvasW = scene.canvasSize.width
        let canvasH = scene.canvasSize.height
        let pxW = canvasW * scale
        let pxH = canvasH * scale

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high

        if drawBaseImage, let originalImage {
            ctx.draw(originalImage, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
        }

        let groupMap = Dictionary(uniqueKeysWithValues: scene.styleGroups.map { ($0.id, $0) })

        // Pass 1: Cover original source areas cleanly per-line (vector solid cover / Mode B gradient erase)
        for unit in scene.units {
            guard unit.degradation == .none,
                  unit.isTranslatable,
                  let solved = unit.solved,
                  !solved.lines.isEmpty else {
                continue
            }
            let coverRects = V3Compositor.coverRects(for: unit, canvasSize: scene.canvasSize)
            for coverRect in coverRects {
                switch unit.background {
                case .flat(let rgb):
                    V3Compositor.drawFlatCover(
                        in: ctx,
                        coverRect: coverRect,
                        rgb: rgb,
                        canvasHeight: canvasH,
                        scale: scale,
                        obstacleMask: scene.obstacleMask
                    )

                case .gradient(let plane):
                    if let originalImage,
                       let patch = V3SeamlessEraser.makeGradientErasePatch(
                        in: originalImage,
                        canvasRect: coverRect,
                        canvasSize: scene.canvasSize,
                        plane: plane,
                        inkHint: groupMap[unit.styleGroupID]?.style.ink,
                        obstacleMask: scene.obstacleMask
                       ) {
                        let cgRect = CGRect(
                            x: coverRect.minX * scale,
                            y: (canvasH - coverRect.maxY) * scale,
                            width: coverRect.width * scale,
                            height: coverRect.height * scale
                        )
                        ctx.draw(patch, in: cgRect)
                    }

                case .textured:
                    continue
                }
            }
        }

        // Pass 2: Draw crisp vector CoreText lines, highlight capsules, and atom cutouts
        let containerMap = Dictionary(uniqueKeysWithValues: scene.containers.map { ($0.id, $0) })
        for unit in scene.units {
            guard unit.degradation == .none,
                  unit.isTranslatable,
                  let solved = unit.solved,
                  !solved.lines.isEmpty else {
                continue
            }
            if case .textured = unit.background, unit.overflowPillBg == nil { continue }

            var baseStyle = groupMap[unit.styleGroupID]?.style ?? V3TextStyle(fontPt: solved.fontPt)
            baseStyle.fontPt = solved.fontPt
            let isTilted = abs(solved.angleDeg) >= 2.0

            // Draw solid color-block pill fill when unit was rescued via overflow/pill-fill fallback
            if let pillBg = unit.overflowPillBg {
                ctx.saveGState()
                let pr = V3Compositor.pillRectPt(for: unit, canvasSize: scene.canvasSize)
                    ?? solved.canvasFramePt.insetBy(dx: -4.0, dy: -2.0)
                let cgPill = CGRect(
                    x: pr.minX * scale,
                    y: (canvasH - pr.maxY) * scale,
                    width: pr.width * scale,
                    height: pr.height * scale
                )
                let path = CGPath(
                    roundedRect: cgPill,
                    cornerWidth: 4.0 * scale,
                    cornerHeight: 4.0 * scale,
                    transform: nil
                )
                let bgColor = CGColor(
                    srgbRed: CGFloat(pillBg.r) / 255.0,
                    green: CGFloat(pillBg.g) / 255.0,
                    blue: CGFloat(pillBg.b) / 255.0,
                    alpha: 1.0
                )
                ctx.setFillColor(bgColor)
                ctx.addPath(path)
                ctx.fillPath()

                let matchesContainerBg: Bool = {
                    guard let cBg = containerMap[unit.containerID]?.estimatedBg else { return false }
                    return pillBg.toLab().deltaE(to: cBg.toLab()) <= 3.5
                }()
                if !matchesContainerBg {
                    let lum = 0.2126 * Double(pillBg.r) + 0.7152 * Double(pillBg.g) + 0.0722 * Double(pillBg.b)
                    let borderColor = lum > 140.0
                        ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
                        : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20)
                    ctx.setStrokeColor(borderColor)
                    ctx.setLineWidth(0.6 * scale)
                    ctx.addPath(path)
                    ctx.strokePath()
                }
                ctx.restoreGState()
            }

            ctx.saveGState()
            if isTilted {
                let anchorCenter = CGPoint(x: solved.canvasFramePt.midX * scale, y: (canvasH - solved.canvasFramePt.midY) * scale)
                ctx.translateBy(x: anchorCenter.x, y: anchorCenter.y)
                ctx.rotate(by: CGFloat(-solved.angleDeg * .pi / 180.0))
                ctx.translateBy(x: -anchorCenter.x, y: -anchorCenter.y)
            }

            for line in solved.lines {
                // Highlight / inline code capsules
                for frag in line.highlights {
                    ctx.saveGState()
                    ctx.setFillColor(frag.highlight.color.cgColor)
                    let r = frag.rectPt
                    let cgPill = CGRect(
                        x: r.minX * scale,
                        y: (canvasH - r.maxY) * scale,
                        width: r.width * scale,
                        height: r.height * scale
                    )
                    let path = CGPath(
                        roundedRect: cgPill,
                        cornerWidth: CGFloat(frag.highlight.cornerRadius) * scale,
                        cornerHeight: CGFloat(frag.highlight.cornerRadius) * scale,
                        transform: nil
                    )
                    ctx.addPath(path)
                    ctx.fillPath()
                    ctx.restoreGState()
                }

                let lineRuns: [V3StyleRun]? = line.slices.isEmpty ? nil : line.slices.enumerated().map { idx, s in
                    V3StyleRun(
                        id: "ls\(idx)",
                        utf16Location: s.utf16Location,
                        utf16Length: s.utf16Length,
                        text: "",
                        style: s.style,
                        isCode: s.isCode,
                        isMath: s.isMath
                    )
                }
                let lineAtoms: [V3Atom] = line.atoms.compactMap { placement in
                    guard var a = unit.atoms.first(where: { $0.id == placement.atomID }) else { return nil }
                    let atomScale = a.widthPt > 0 ? (Double(placement.framePt.width) / a.widthPt) : 1.0
                    a.widthPt = Double(placement.framePt.width)
                    a.heightPt = Double(placement.framePt.height)
                    a.baselineOffsetPt *= atomScale
                    return a
                }
                let (attr, _) = V3CoreTextTypesetter.buildAttributedString(
                    text: line.text,
                    runs: lineRuns,
                    baseStyle: baseStyle,
                    scale: 1.0,
                    atoms: lineAtoms
                )
                let ctLine = CTLineCreateWithAttributedString(attr)

                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                ctx.textMatrix = .identity
                let cgBaselineY = canvasH - line.baselineOriginPt.y
                ctx.textPosition = CGPoint(x: line.baselineOriginPt.x, y: cgBaselineY)
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()

                for atomPlacement in line.atoms {
                    if let cutout = atomCutouts[atomPlacement.atomID] {
                        let af = atomPlacement.framePt
                        let cgAtom = CGRect(
                            x: af.minX * scale,
                            y: (canvasH - af.maxY) * scale,
                            width: af.width * scale,
                            height: af.height * scale
                        )
                        ctx.draw(cutout, in: cgAtom)
                    }
                }
            }
            ctx.restoreGState()
        }
    }

}
