import AppKit
import CoreGraphics
import Foundation
import SpotTransCore
import Vision

@MainActor
public func checkV3Phase6() async throws {
    let canvasSize = CGSize(width: 480, height: 240)
    let scale: CGFloat = 2.0
    let pxW = Int(canvasSize.width * scale)
    let pxH = Int(canvasSize.height * scale)

    // 1. Border-resilient classifyBackground & 1px border preservation under .flat cover
    do {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pxW, height: pxH).fill()

        // Draw a crisp dark 2px box border around (x=60..360, y=100..170 in AppKit bottom-left px)
        NSColor(srgbRed: 0.15, green: 0.20, blue: 0.30, alpha: 1.0).setStroke()
        let borderPath = NSBezierPath(rect: NSRect(x: 60, y: 100, width: 300, height: 70))
        borderPath.lineWidth = 2.0
        borderPath.stroke()

        // Draw text closely inside the box
        ("Deploy Release" as NSString).draw(at: NSPoint(x: 72, y: 122), withAttributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .semibold),
            .foregroundColor: NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
        ])
        NSGraphicsContext.restoreGraphicsState()

        let cg = rep.cgImage!
        let obs = try await V3Observer.observe(image: cg, canvasSize: canvasSize)
        precondition(!obs.lines.isEmpty, "Expected OCR line inside bordered box")
        let lr = obs.lines[0].quad.boundingRectPt(in: canvasSize)
        let bg = V3RegionPartitioner.classifyBackground(buffer: obs.buffer, rectPt: lr, canvasSize: canvasSize, glyphInkMask: obs.glyphInkMask)
        if case .textured = bg {
            preconditionFailure("Bordered flat box must NOT be misclassified as .textured")
        }

        // Verify border pixels remain in obstacleMask and are untouched by V3Pipeline.run
        let res1 = try await V3Pipeline.run(image: cg, canvasSize: canvasSize, scale: scale)
        let res2 = try await V3Pipeline.run(image: cg, canvasSize: canvasSize, scale: scale)

        // M9 determinism check
        let b1 = RGBA8Buffer(cgImage: res1.assets.renderedOverlayImage)!
        let b2 = RGBA8Buffer(cgImage: res2.assets.renderedOverlayImage)!
        precondition(b1.pixels == b2.pixels, "M9 determinism failed across consecutive runs")

        // Verify top border line (AppKit y=170px -> top-left py = pxH - 170) stayed unmutated
        let origBuf = RGBA8Buffer(cgImage: cg)!
        let borderTopY = pxH - 170
        var mutatedBorder = 0
        for px in 70..<350 {
            let o = origBuf.pixelRGB(x: px, y: borderTopY)
            let n = b1.pixelRGB(x: px, y: borderTopY)
            if abs(o.r - n.r) + abs(o.g - n.g) + abs(o.b - n.b) > 6 {
                mutatedBorder += 1
            }
        }
        precondition(mutatedBorder == 0, "Expected 0 mutated border pixels, got \(mutatedBorder)")
    }

    // 2. Post-erasure residual edge self-check fallback on high-noise chromatic gradient patch
    do {
        var noise = [UInt8](repeating: 0, count: pxW * pxH * 4)
        var rng: UInt64 = 987654321
        for i in stride(from: 0, to: noise.count, by: 4) {
            rng = rng &* 6364136223846793005 &+ 1
            let r = UInt8((rng >> 24) & 0xFF)
            rng = rng &* 6364136223846793005 &+ 1
            let g = UInt8((rng >> 24) & 0xFF)
            rng = rng &* 6364136223846793005 &+ 1
            let b = UInt8((rng >> 24) & 0xFF)
            noise[i] = r; noise[i + 1] = g; noise[i + 2] = b; noise[i + 3] = 255
        }
        let noisyCG = RGBA8Buffer(width: pxW, height: pxH, pixels: noise).makeCGImage()!
        let r = CGRect(x: 40, y: 40, width: 160, height: 24)
        let q = Quad(topLeftRect: CGRect(x: r.minX / canvasSize.width, y: r.minY / canvasSize.height, width: r.width / canvasSize.width, height: r.height / canvasSize.height))
        let plane = Plane2D(r0: 120, rx: 0.4, ry: 0.2, g0: 120, gx: 0.4, gy: 0.2, b0: 120, bx: 0.4, by: 0.2)
        let line = V3SolvedLine(text: "测试", baselineOriginPt: CGPoint(x: 40, y: 56), framePt: r, ascentPt: 12, descentPt: 3)
        let unit = V3Unit(
            id: "u1",
            containerID: "page",
            quad: q,
            mode: .anchor(.leading),
            background: .gradient(plane),
            styleGroupID: "sg1",
            source: "Test",
            territory: V3RegionMask(canvasSize: canvasSize, filledRects: [r]),
            translation: "测试",
            solved: V3SolvedLayout(fontPt: 13, lineSpacingPt: 2, canvasFramePt: r, lines: [line]),
            sourceCoverRectsPt: [r]
        )
        var scene = V3Scene(
            canvasSize: canvasSize,
            units: [unit],
            styleGroups: [V3StyleGroup(id: "sg1", style: V3TextStyle(fontPt: 13), memberIDs: ["u1"])]
        )
        V3Compositor.validateAndPrepare(scene: &scene, originalImage: noisyCG)
        precondition(scene.units[0].degradation == .hoverCard && scene.units[0].solved == nil,
                     "High-residual gradient erasure with wide corner deltaE must degrade to .hoverCard")
    }

    print("V3 P6 checks passed: surgical border preservation, border-resilient bg classification, S7 self-check, M9 determinism")
}
