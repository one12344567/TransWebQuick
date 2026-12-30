import AppKit
import CoreGraphics
import Foundation
import SwiftUI

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: srgb, components: [r, g, b, alpha])!
}

func squirclePath(rect: CGRect, radius: CGFloat) -> CGPath {
    let r = min(radius, min(rect.width, rect.height) * 0.49)
    return SwiftUI.RoundedRectangle(cornerRadius: r, style: .continuous)
        .path(in: rect)
        .cgPath
}

func fillGradient(_ ctx: CGContext, rect: CGRect, colors: [CGColor], start: CGPoint, end: CGPoint) {
    let grad = CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func drawRect(_ ctx: CGContext, rect: CGRect, radius: CGFloat, fill: CGColor) {
    let p = squirclePath(rect: rect, radius: radius)
    ctx.saveGState()
    ctx.addPath(p)
    ctx.setFillColor(fill)
    ctx.fillPath()
    ctx.restoreGState()
}

// Dual-scale deterministic cotton/mineral grain
let fineGrain: CGImage = {
    let size = 256
    var bytes = [UInt8](repeating: 0, count: size * size)
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    for i in 0..<bytes.count {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        bytes[i] = UInt8((seed >> 56) & 0xFF)
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}()

let softDapple: CGImage = {
    let size = 128
    var bytes = [UInt8](repeating: 0, count: size * size)
    var seed: UInt64 = 0xD1B5_4A32_D192_ED03
    for i in 0..<bytes.count {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        bytes[i] = UInt8((seed >> 56) & 0xFF)
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
}()

func applyDualCottonGrain(_ ctx: CGContext, in rect: CGRect, fineAlpha: CGFloat, dappleAlpha: CGFloat) {
    ctx.saveGState()
    ctx.setBlendMode(.overlay)
    ctx.setAlpha(fineAlpha)
    var y = rect.minY
    while y < rect.maxY {
        var x = rect.minX
        while x < rect.maxX {
            ctx.draw(fineGrain, in: CGRect(x: x, y: y, width: 256, height: 256))
            x += 256
        }
        y += 256
    }
    ctx.setAlpha(dappleAlpha)
    y = rect.minY
    while y < rect.maxY {
        var x = rect.minX
        while x < rect.maxX {
            ctx.draw(softDapple, in: CGRect(x: x, y: y, width: 256, height: 256))
            x += 256
        }
        y += 256
    }
    ctx.restoreGState()
}

func drawH5AVector(_ ctx: CGContext, scale s: CGFloat, includeGrain: Bool) {
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = squirclePath(rect: rect, radius: 185.4)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -22.0 * s), blur: 36.0 * s, color: color(0x1C1914, alpha: 0.24))
    ctx.addPath(path)
    ctx.setFillColor(color(0xFAF6EE))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    fillGradient(ctx, rect: rect, colors: [color(0xFAF6EE), color(0xEAE1D0)],
                 start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY))
    if includeGrain {
        applyDualCottonGrain(ctx, in: rect, fineAlpha: 0.032, dappleAlpha: 0.024)
    }

    // Blind-debossed inner margin frame
    let frame = rect.insetBy(dx: 36, dy: 36)
    ctx.saveGState()
    ctx.addPath(squirclePath(rect: frame, radius: 150))
    ctx.setStrokeColor(color(0x3A3630, alpha: 0.14))
    ctx.setLineWidth(2)
    ctx.strokePath()
    ctx.restoreGState()

    // Drafting registration marks
    for (cx, cy) in [(208.0, 208.0), (816.0, 816.0)] {
        ctx.saveGState()
        ctx.setStrokeColor(color(0x3A3630, alpha: 0.62))
        ctx.setLineWidth(2.2)
        ctx.strokeEllipse(in: CGRect(x: cx - 18, y: cy - 18, width: 36, height: 36))
        ctx.move(to: CGPoint(x: cx - 28, y: cy)); ctx.addLine(to: CGPoint(x: cx + 28, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - 28)); ctx.addLine(to: CGPoint(x: cx, y: cy + 28))
        ctx.move(to: CGPoint(x: cx - 10, y: cy - 10)); ctx.addLine(to: CGPoint(x: cx - 5, y: cy - 5))
        ctx.move(to: CGPoint(x: cx + 10, y: cy + 10)); ctx.addLine(to: CGPoint(x: cx + 5, y: cy + 5))
        ctx.strokePath()
        ctx.restoreGState()
    }

    let plateA = CGRect(x: 248, y: 248, width: 396, height: 396)
    let plateB = CGRect(x: 380, y: 380, width: 396, height: 396)
    let pathA = squirclePath(rect: plateA, radius: 32)
    let pathB = squirclePath(rect: plateB, radius: 32)

    // Letterpress bottom paper catch-lights
    ctx.saveGState()
    ctx.addPath(squirclePath(rect: plateA.offsetBy(dx: 0, dy: 3), radius: 32))
    ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.55))
    ctx.setLineWidth(3)
    ctx.strokePath()
    ctx.addPath(squirclePath(rect: plateB.offsetBy(dx: 0, dy: 3), radius: 32))
    ctx.strokePath()
    ctx.restoreGState()

    // Plate A: Vermilion
    ctx.saveGState()
    ctx.addPath(pathA)
    ctx.clip()
    fillGradient(ctx, rect: plateA, colors: [color(0xDF4B3B), color(0xC03526)],
                 start: CGPoint(x: plateA.minX, y: plateA.minY), end: CGPoint(x: plateA.maxX, y: plateA.maxY))
    if includeGrain {
        applyDualCottonGrain(ctx, in: plateA, fineAlpha: 0.036, dappleAlpha: 0.024)
    }
    for y in [302.0, 358.0, 428.0, 502.0, 574.0] {
        drawRect(ctx, rect: CGRect(x: 286, y: y, width: 74, height: 18), radius: 3, fill: color(0x8C1E14, alpha: 0.35))
    }
    ctx.addPath(pathA)
    ctx.setStrokeColor(color(0x000000, alpha: 0.16))
    ctx.setLineWidth(5)
    ctx.strokePath()
    ctx.restoreGState()

    // Plate B: Prussian Indigo
    ctx.saveGState()
    ctx.addPath(pathB)
    ctx.clip()
    fillGradient(ctx, rect: plateB, colors: [color(0x1F5278), color(0x133854)],
                 start: CGPoint(x: plateB.minX, y: plateB.minY), end: CGPoint(x: plateB.maxX, y: plateB.maxY))
    if includeGrain {
        applyDualCottonGrain(ctx, in: plateB, fineAlpha: 0.036, dappleAlpha: 0.024)
    }
    for y in [428.0, 502.0, 574.0, 668.0, 718.0] {
        drawRect(ctx, rect: CGRect(x: 664, y: y, width: 74, height: 18), radius: 3, fill: color(0x091D2E, alpha: 0.38))
    }
    ctx.addPath(pathB)
    ctx.setStrokeColor(color(0x000000, alpha: 0.16))
    ctx.setLineWidth(5)
    ctx.strokePath()
    ctx.restoreGState()

    // True geometric intersection: pathA ∩ pathB
    ctx.saveGState()
    ctx.addPath(pathA)
    ctx.clip()
    ctx.addPath(pathB)
    ctx.clip()
    let inter = plateA.intersection(plateB)
    fillGradient(ctx, rect: inter, colors: [color(0x131620), color(0x1B2030)],
                 start: CGPoint(x: inter.minX, y: inter.minY), end: CGPoint(x: inter.maxX, y: inter.maxY))
    if includeGrain {
        applyDualCottonGrain(ctx, in: inter, fineAlpha: 0.026, dappleAlpha: 0.015)
    }
    drawRect(ctx, rect: CGRect(x: 416, y: 428, width: 28, height: 28), radius: 4, fill: color(0xE85342))
    drawRect(ctx, rect: CGRect(x: 458, y: 428, width: 150, height: 28), radius: 4, fill: color(0xFDFBF6))
    drawRect(ctx, rect: CGRect(x: 416, y: 498, width: 192, height: 28), radius: 4, fill: color(0xFDFBF6))
    drawRect(ctx, rect: CGRect(x: 416, y: 568, width: 146, height: 28), radius: 4, fill: color(0xFDFBF6))
    ctx.restoreGState()

    // Outer top specular rim
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setStrokeColor(color(0xFFFDF8, alpha: 0.88))
    ctx.setLineWidth(5)
    ctx.strokePath()
    ctx.restoreGState()
    ctx.restoreGState()
}

let variants: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for (name, size) in variants {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: size * 4, bitsPerPixel: 32
    )!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    let s = CGFloat(size) / 1024.0
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: s, y: -s)
    drawH5AVector(ctx, scale: s, includeGrain: size >= 128)
    try rep.representation(using: .png, properties: [:])!
        .write(to: output.appendingPathComponent(name + ".png"))
}
