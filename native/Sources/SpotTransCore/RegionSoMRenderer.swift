import CoreGraphics
import CoreText
import Foundation

/// Renders Set-of-Mark (SoM) numbered bounding boxes onto a region screenshot for VLM alignment.
public enum RegionSoMRenderer {
    public static func annotate(image: CGImage, blocks: [LayoutTextBlock]) -> CGImage? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let maxDim = 1600.0
        let scale = min(1.0, maxDim / Double(max(srcW, srcH)))
        let w = max(1, Int((Double(srcW) * scale).rounded()))
        let h = max(1, Int((Double(srcH) * scale).rounded()))

        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: info
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let palette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
            (0.12, 0.45, 0.92), // Blue
            (0.06, 0.58, 0.38), // Emerald
            (0.86, 0.42, 0.08), // Orange
            (0.55, 0.25, 0.85)  // Violet
        ]
        let fontSize = max(9.5, min(13.0, Double(min(w, h)) * 0.022))
        let ctFont = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let whiteColor = CGColor(colorSpace: space, components: [1, 1, 1, 1])!

        for (index, block) in blocks.enumerated() where !RegionBlockMerger.isNumericOrSymbolic(block.source) {
            let color = palette[index % palette.count]
            let bx = CGFloat(block.box.x) / 1000.0 * CGFloat(w)
            let byTop = CGFloat(block.box.y) / 1000.0 * CGFloat(h)
            let bw = max(4, CGFloat(block.box.w) / 1000.0 * CGFloat(w))
            let bh = max(4, CGFloat(block.box.h) / 1000.0 * CGFloat(h))
            // CoreGraphics origin is bottom-left.
            let cgY = CGFloat(h) - (byTop + bh)
            let rect = CGRect(x: bx, y: cgY, width: bw, height: bh)

            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: space, components: [color.r, color.g, color.b, 0.70])!)
            ctx.setLineWidth(1.5)
            ctx.stroke(rect)

            let attrString = CFAttributedStringCreate(
                nil,
                block.id as CFString,
                [
                    kCTFontAttributeName: ctFont,
                    kCTForegroundColorAttributeName: whiteColor
                ] as CFDictionary
            )!
            let line = CTLineCreateWithAttributedString(attrString)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let padX: CGFloat = 3.5
            let padY: CGFloat = 1.5
            let pillW = ceil(bounds.width) + padX * 2
            let pillH = ceil(fontSize) + padY * 2

            // Prefer placing the pill just above or to the left of the box when space permits.
            var pillX = bx - pillW - 1
            if pillX < 2 { pillX = max(2, min(CGFloat(w) - pillW - 2, bx)) }
            var pillY = cgY + bh - pillH + 1
            if byTop >= pillH + 2 && pillX == bx {
                pillY = cgY + bh + 1
            }
            pillY = max(2, min(CGFloat(h) - pillH - 2, pillY))

            let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.setFillColor(CGColor(colorSpace: space, components: [color.r, color.g, color.b, 0.92])!)
            ctx.addPath(pillPath)
            ctx.fillPath()

            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: pillX + padX, y: pillY + padY + 1.5)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        return ctx.makeImage()
    }
}
