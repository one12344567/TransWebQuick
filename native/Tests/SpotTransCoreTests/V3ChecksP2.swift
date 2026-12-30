import AppKit
import CoreGraphics
import Foundation
import SpotTransCore

@MainActor
public func checkV3Phase2() async throws {
    let canvasSize = CGSize(width: 480, height: 260)
    let scale: CGFloat = 2.0
    let pxW = Int(canvasSize.width * scale)
    let pxH = Int(canvasSize.height * scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    // 1. Flat background test (light slate #F1F5F9)
    do {
        var buf = [UInt8](repeating: 0, count: pxW * pxH * 4)
        for i in stride(from: 0, to: buf.count, by: 4) {
            buf[i] = 241; buf[i + 1] = 245; buf[i + 2] = 249; buf[i + 3] = 255
        }
        let rgba = RGBA8Buffer(width: pxW, height: pxH, pixels: buf)
        let bg = V3RegionPartitioner.classifyBackground(buffer: rgba, rectPt: CGRect(x: 40, y: 40, width: 120, height: 30), canvasSize: canvasSize)
        guard case .flat(let rgb) = bg else {
            preconditionFailure("Expected .flat background, got \(bg)")
        }
        precondition(abs(Int(rgb.r) - 241) <= 2 && abs(Int(rgb.g) - 245) <= 2 && abs(Int(rgb.b) - 249) <= 2,
                     "Flat color mismatch: \(rgb.hex)")
    }

    // 2. 2D linear gradient background test
    do {
        var buf = [UInt8](repeating: 0, count: pxW * pxH * 4)
        for y in 0..<pxH {
            for x in 0..<pxW {
                let p = (y * pxW + x) * 4
                let r = UInt8(min(255, 60 + x * 140 / pxW))
                let g = UInt8(min(255, 80 + y * 120 / pxH))
                let b: UInt8 = 180
                buf[p] = r; buf[p + 1] = g; buf[p + 2] = b; buf[p + 3] = 255
            }
        }
        let rgba = RGBA8Buffer(width: pxW, height: pxH, pixels: buf)
        let bg = V3RegionPartitioner.classifyBackground(buffer: rgba, rectPt: CGRect(x: 60, y: 60, width: 180, height: 40), canvasSize: canvasSize)
        guard case .gradient = bg else {
            preconditionFailure("Expected .gradient background, got \(bg)")
        }
    }

    // 3. Textured noise background test
    do {
        var buf = [UInt8](repeating: 0, count: pxW * pxH * 4)
        var seed: UInt64 = 12345
        for i in stride(from: 0, to: buf.count, by: 4) {
            seed = seed &* 6364136223846793005 &+ 1
            let n = UInt8((seed >> 24) & 0xFF)
            buf[i] = n; buf[i + 1] = UInt8((Int(n) + 80) % 256); buf[i + 2] = UInt8((Int(n) + 160) % 256); buf[i + 3] = 255
        }
        let rgba = RGBA8Buffer(width: pxW, height: pxH, pixels: buf)
        let bg = V3RegionPartitioner.classifyBackground(buffer: rgba, rectPt: CGRect(x: 60, y: 60, width: 120, height: 30), canvasSize: canvasSize)
        guard case .textured = bg else {
            preconditionFailure("Expected .textured background, got \(bg)")
        }
    }

    // 4. "PREPRINT" with horizontal rule crossing + inline icon entering obstacleMask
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

        // Draw "PREPRINT" + horizontal rule across the bottom of the text box
        ("PREPRINT" as NSString).draw(at: NSPoint(x: 60, y: 400), withAttributes: [
            .font: NSFont.boldSystemFont(ofSize: 28),
            .foregroundColor: NSColor.black
        ])
        NSColor.darkGray.setFill()
        NSRect(x: 40, y: 396, width: 320, height: 3).fill() // horizontal rule

        // Draw a red inline icon square inside a paragraph area (at x=220, y=220 AppKit -> top-left y ~ 140pt)
        NSColor(srgbRed: 0.9, green: 0.2, blue: 0.2, alpha: 1.0).setFill()
        NSRect(x: 240, y: 200, width: 24, height: 24).fill()
        NSGraphicsContext.restoreGraphicsState()

        let cg = rep.cgImage!
        let obs = try await V3Observer.observe(image: cg, canvasSize: canvasSize)
        let (containers, _) = V3ContainerDetector.detectContainers(
            buffer: obs.buffer, canvasSize: canvasSize, lines: obs.lines, documentAnalysis: obs.documentAnalysis
        )
        let part = V3RegionPartitioner.partition(
            buffer: obs.buffer, canvasSize: canvasSize, containers: containers, glyphInkMask: obs.glyphInkMask
        )

        // Verify horizontal rule (around top-left yPt = (pxH - 397)/scale = 61.5pt, xPt = 160pt) is in obstacleMask
        let ruleY = Int(61.5 * part.obstacleMask.scaleY)
        let ruleX = Int(160.0 * part.obstacleMask.scaleX)
        precondition(part.obstacleMask.data[ruleY * part.obstacleMask.width + ruleX] != 0,
                     "Horizontal rule outside/crossing PREPRINT must enter obstacleMask")

        // Verify inline icon (top-left xPt=126, yPt=(pxH - 212)/scale = 154pt) is in obstacleMask
        let iconY = Int(154.0 * part.obstacleMask.scaleY)
        let iconX = Int(126.0 * part.obstacleMask.scaleX)
        precondition(part.obstacleMask.data[iconY * part.obstacleMask.width + iconX] != 0,
                     "Inline icon must enter obstacleMask")
    }

    // 5. Mixed light-left + dark-right split panels
    do {
        guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4, space: space, bitmapInfo: info) else {
            preconditionFailure("CGContext failed")
        }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pxW / 2, height: pxH))
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: pxW / 2, y: 0, width: pxW / 2, height: pxH))
        let img = ctx.makeImage()!
        let buf = RGBA8Buffer(cgImage: img)!
        let (containers, _) = V3ContainerDetector.detectContainers(
            buffer: buf, canvasSize: canvasSize, lines: [], documentAnalysis: DocumentStructureAnalysis()
        )
        let panels = containers.filter { $0.kind == .panel }
        precondition(panels.count == 2, "Expected 2 split panels for mixed light/dark, got \(panels.count)")
        precondition(panels[0].estimatedBg.luminance > 200 && panels[1].estimatedBg.luminance < 50,
                     "Expected light left panel and dark right panel")
    }

    // 6. Strict alignment regression: left-aligned text crossing page midX must NOT be centered
    do {
        let midLine = CGRect(x: 48, y: 80, width: 384, height: 22) // midX = 240 == canvasSize.width/2!
        let align = V3LayoutPlanner.determineAlignment(
            rects: [midLine],
            unionRect: midLine,
            backbone: V3TextStyle(fontPt: 14, weight: .regular),
            refBodyPt: 14,
            containerBounds: CGRect(origin: .zero, size: canvasSize),
            containerKind: .page,
            canvasSize: canvasSize
        )
        precondition(align == .leading, "Left-aligned line crossing page midpoint must remain .leading, got \(align)")
    }

    print("V3 P2 checks passed: flat/gradient/textured classification, PREPRINT rule & inline icon obstacleMask, light/dark split containers, strict leading alignment")
}
