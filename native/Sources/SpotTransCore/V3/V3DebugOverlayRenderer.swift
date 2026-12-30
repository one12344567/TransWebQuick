import AppKit
import CoreGraphics
import CoreText
import Foundation

/// Renders the v3 debug overlay:
/// - Red tint: obstacleMask
/// - Green tint: coverableMask
/// - Cyan dashed rects: detected containers
/// - Orange/gray outlines + [F/A | sgN | bgKind] tags: units & territories
public enum V3DebugOverlayRenderer {
    public static func render(
        scene: V3Scene,
        originalImage: CGImage,
        scale: CGFloat = 2.0
    ) -> CGImage? {
        let pxW = originalImage.width
        let pxH = originalImage.height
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

        ctx.draw(originalImage, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))

        // Overlay obstacleMask (red) and coverableMask (green) at pixel level
        if let obs = scene.obstacleMask {
            var overlay = [UInt8](repeating: 0, count: pxW * pxH * 4)
            let cov = scene.coverableMask
            for py in 0..<pxH {
                let my = min(obs.height - 1, Int(Double(py) / Double(pxH) * Double(obs.height)))
                let mRow = my * obs.width
                for px in 0..<pxW {
                    let mx = min(obs.width - 1, Int(Double(px) / Double(pxW) * Double(obs.width)))
                    let p = (py * pxW + px) * 4
                    if obs.data[mRow + mx] != 0 {
                        // Premultiplied red alpha ~ 0.30
                        overlay[p] = 72; overlay[p + 1] = 16; overlay[p + 2] = 16; overlay[p + 3] = 76
                    } else if let cov, cov.data[mRow + mx] != 0 {
                        // Premultiplied green alpha ~ 0.14
                        overlay[p] = 8; overlay[p + 1] = 36; overlay[p + 2] = 16; overlay[p + 3] = 36
                    }
                }
            }
            if let prov = CGDataProvider(data: Data(overlay) as CFData),
               let maskImg = CGImage(
                width: pxW, height: pxH, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: pxW * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent
               ) {
                ctx.draw(maskImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            }
        }

        // Top-left coordinate transform for vector annotations
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)

        // Containers (cyan dashed)
        for c in scene.containers where c.kind != .page {
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0.05, green: 0.75, blue: 0.85, alpha: 0.85))
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(c.boundsPt)
            ctx.restoreGState()
        }

        // Units & territories
        for u in scene.units {
            ctx.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.75, blue: 0.25, alpha: 0.75))
            ctx.setLineWidth(0.9)
            for tr in u.territory.toRectsPt() {
                ctx.stroke(tr)
            }

            let srcRect = u.quad.boundingRectPt(in: scene.canvasSize)
            ctx.setStrokeColor(
                u.degradation == .none
                    ? CGColor(srgbRed: 0.95, green: 0.50, blue: 0.10, alpha: 0.90)
                    : CGColor(srgbRed: 0.55, green: 0.55, blue: 0.65, alpha: 0.75)
            )
            ctx.setLineWidth(1.0)
            ctx.stroke(srcRect)

            let tag = "\(u.mode.isFlow ? "F" : "A")|\(u.styleGroupID)|\(u.background.label)"
            let attr = NSAttributedString(
                string: tag,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 8.0, weight: .semibold),
                    .foregroundColor: NSColor.white,
                    .backgroundColor: NSColor.black.withAlphaComponent(0.70)
                ]
            )
            let line = CTLineCreateWithAttributedString(attr)
            ctx.saveGState()
            ctx.translateBy(x: srcRect.minX, y: max(9, srcRect.minY - 2))
            ctx.scaleBy(x: 1, y: -1)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }
}
