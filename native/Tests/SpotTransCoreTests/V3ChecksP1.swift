import AppKit
import CoreGraphics
import Foundation
import SpotTransCore
import Vision

@MainActor
public func checkV3Phase1() async throws {
    let canvasSize = CGSize(width: 600, height: 320)
    let scale: CGFloat = 2.0

    // Create a clean white 2x image
    let pxW = Int(canvasSize.width * scale), pxH = Int(canvasSize.height * scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4, space: space, bitmapInfo: info) else {
        preconditionFailure("Failed to create CGContext")
    }
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
    let bgImage = ctx.makeImage()!

    // 1. Style group with 2 normal units + 1 extreme long unit that cannot fit at 0.80x
    let r1 = CGRect(x: 24, y: 24, width: 250, height: 64)
    let r2 = CGRect(x: 310, y: 24, width: 250, height: 64)
    let r3 = CGRect(x: 24, y: 120, width: 120, height: 22)

    let baseStyle = V3TextStyle(fontPt: 13.0, weight: .regular, ink: V3RGB(r: 20, g: 24, b: 32), family: .sans)
    var group = V3StyleGroup(id: "sg1", style: baseStyle, scale: 1.0, memberIDs: ["u1", "u2", "u3"])

    var units = [
        V3Unit(
            id: "u1",
            containerID: "page",
            quad: Quad(topLeftRect: CGRect(x: r1.minX / canvasSize.width, y: r1.minY / canvasSize.height, width: r1.width / canvasSize.width, height: r1.height / canvasSize.height)),
            mode: .flow,
            background: .flat(V3RGB(r: 255, g: 255, b: 255)),
            styleGroupID: "sg1",
            source: "Unified layout rendering ensures consistent typography.",
            territory: V3RegionMask(canvasSize: canvasSize, filledRects: [r1]),
            translation: "统一排版渲染可确保多栏段落的字体大小与行距完全一致。"
        ),
        V3Unit(
            id: "u2",
            containerID: "page",
            quad: Quad(topLeftRect: CGRect(x: r2.minX / canvasSize.width, y: r2.minY / canvasSize.height, width: r2.width / canvasSize.width, height: r2.height / canvasSize.height)),
            mode: .flow,
            background: .flat(V3RGB(r: 255, g: 255, b: 255)),
            styleGroupID: "sg1",
            source: "Measurements and drawing share one CoreText typesetter.",
            territory: V3RegionMask(canvasSize: canvasSize, filledRects: [r2]),
            translation: "测量与绘制共享同一个排版器，渲染阶段不再二次缩放。"
        ),
        V3Unit(
            id: "u3",
            containerID: "page",
            quad: Quad(topLeftRect: CGRect(x: r3.minX / canvasSize.width, y: r3.minY / canvasSize.height, width: r3.width / canvasSize.width, height: r3.height / canvasSize.height)),
            mode: .anchor(.leading),
            background: .flat(V3RGB(r: 255, g: 255, b: 255)),
            styleGroupID: "sg1",
            source: "Short label",
            territory: V3RegionMask(canvasSize: canvasSize, filledRects: [r3]),
            translation: "这是一段故意写得非常长以至于缩放到零点八倍也绝对无法放进单行地盘里面的测试文本"
        )
    ]

    V3CoreTextTypesetter.solveStyleGroup(group: &group, units: &units)
    precondition(group.scale >= 0.80, "u3 must NOT drag group scale below 0.80; got \(group.scale)")
    precondition(units[0].degradation == .none && units[1].degradation == .none, "u1 and u2 must fit in place")
    precondition(units[2].degradation == .hoverCard && units[2].solved == nil, "u3 must degrade to hoverCard without ellipsis")
    precondition(abs((units[0].solved?.fontPt ?? 0) - (units[1].solved?.fontPt ?? -1)) < 0.001, "Same style group must have identical fontPt")
    precondition(!(units[0].solved?.lines.contains(where: { $0.text.contains("…") }) ?? false), "No ellipsis allowed")

    let scene = V3Scene(canvasSize: canvasSize, containers: [], units: units, styleGroups: [group])
    guard let rendered = V3CanvasRenderer.render(scene: scene, originalImage: bgImage, scale: scale) else {
        preconditionFailure("V3CanvasRenderer failed")
    }

    // Verify rendered text is upright and readable by Vision OCR
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    try VNImageRequestHandler(cgImage: rendered, options: [:]).perform([req])
    let recognized = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    precondition(recognized.contains("统一") || recognized.contains("排版") || recognized.contains("测量"),
                 "Expected upright Chinese text to be readable by Vision OCR, got: \(recognized)")
    print("V3 P1 checks passed: CoreText single-source typesetting, upright CGContext rendering, group scale isolation, no ellipsis")
}
