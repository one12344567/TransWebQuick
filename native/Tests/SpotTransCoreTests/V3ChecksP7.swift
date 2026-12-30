import CoreGraphics
import CoreText
import Foundation
import SpotTransCore

@MainActor
public func checkV3Phase7() async throws {
    // 1. EngineMode & default CJK optical scale constant check
    precondition(EngineMode.allCases.contains(.legacy), "EngineMode must keep .legacy selectable")
    precondition(EngineMode.allCases.contains(.v2), "EngineMode must keep .v2 selectable")
    precondition(EngineMode.allCases.contains(.v3), "EngineMode must include .v3")
    precondition(abs(V3StyleGrouper.defaultCJKFontScale - 0.94) < 1e-6, "Default CJK optical scale must be 0.94")

    // 2. Verify >= 30 unseen holdout screenshots exist in fixtures/holdout
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let holdoutDir = repoRoot.appendingPathComponent("fixtures/holdout", isDirectory: true)
    let holdoutPNGs = (try? FileManager.default.contentsOfDirectory(at: holdoutDir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension.lowercased() == "png" }) ?? []
    if holdoutPNGs.isEmpty {
        print("V3 P7 holdout PNG count check skipped (local-only fixtures)")
    } else {
        precondition(holdoutPNGs.count >= 30, "Expected >= 30 holdout PNGs, got \(holdoutPNGs.count)")
    }

    // 3. Verify -90 deg left-margin vertical label keeps canvasFramePt inside [0, canvasWidth] (M7=0, M5=0)
    let canvasSize = CGSize(width: 672, height: 378)
    let origRect = CGRect(x: 11, y: 150, width: 14, height: 110) // center.x = 18, center.y = 205
    let normRect = CGRect(
        x: origRect.minX / canvasSize.width,
        y: origRect.minY / canvasSize.height,
        width: origRect.width / canvasSize.width,
        height: origRect.height / canvasSize.height
    )
    let verticalQuad = Quad(
        tl: CGPoint(x: normRect.minX, y: normRect.maxY),
        tr: CGPoint(x: normRect.minX, y: normRect.minY),
        bl: CGPoint(x: normRect.maxX, y: normRect.maxY),
        br: CGPoint(x: normRect.maxX, y: normRect.minY)
    )
    let territory = V3RegionMask(canvasSize: canvasSize, filledRects: [origRect])
    let unit = V3Unit(
        id: "u_vert",
        containerID: "page",
        quad: verticalQuad,
        mode: .anchor(.center),
        background: .flat(V3RGB(r: 248, g: 250, b: 252)),
        styleGroupID: "sg1",
        source: "Response time (ms)",
        territory: territory,
        translation: "响应时间（毫秒）"
    )
    let solved = V3AnchorSolver.solve(
        unit: unit,
        text: "响应时间（毫秒）",
        runs: nil,
        baseStyle: V3TextStyle(fontPt: 12.0),
        scale: 1.0,
        containerKind: .page,
        obstacleMask: nil,
        allowTwoLineWrap: false
    )
    precondition(solved != nil, "Vertical axis label should solve")
    if let s = solved {
        precondition(s.canvasFramePt.minX >= 0 && s.canvasFramePt.maxX <= canvasSize.width,
                     "Vertical label canvasFramePt must stay inside [0, canvasWidth]: \(s.canvasFramePt)")
        let shift = hypot(s.canvasFramePt.midX - origRect.midX, s.canvasFramePt.midY - origRect.midY)
        precondition(shift < 0.01, "Vertical label anchor shift must be < 0.01pt, got \(shift)")
    }

    // 4. Verify \mathbb{R} -> ℝ & vector subscript rendering in V3TranslationProtocol + V3CanvasRenderer
    let mathPlain = RegionMathParser.plainText(from: "$\\mathbb{R}^{(N^t, 2)}$")
    precondition(mathPlain.contains("ℝ") && !mathPlain.contains("mathbb"), "Expected ℝ from \\mathbb{R}, got \(mathPlain)")

    let baseStyle = V3TextStyle(fontPt: 14.0, ink: V3RGB(r: 15, g: 15, b: 15))
    let decoded = V3TranslationProtocol.validateAndDecode(
        translation: "在时刻 $t_0$ 到 $t_1$ 之间",
        tags: [],
        atoms: [],
        baseStyle: baseStyle
    )
    precondition(decoded.isValid, "Inline $t_0$ / $t_1$ math must validate cleanly")
    precondition(decoded.plainTextWithAttachments == "在时刻 t0 到 t1 之间", "Unexpected plain text: \(decoded.plainTextWithAttachments)")
    precondition(decoded.runs.contains(where: { $0.style.scriptLevel == -1 && $0.text == "0" }), "Expected subscript run for '0'")
    precondition(decoded.runs.contains(where: { $0.style.scriptLevel == -1 && $0.text == "1" }), "Expected subscript run for '1'")

    let (attr, _) = V3CoreTextTypesetter.buildAttributedString(
        text: "t0",
        runs: [
            V3StyleRun(id: "m1", utf16Location: 0, utf16Length: 1, text: "t", style: V3TextStyle(fontPt: 18, family: .serif, scriptLevel: 0, isItalic: true), isMath: true),
            V3StyleRun(id: "m2", utf16Location: 1, utf16Length: 1, text: "0", style: V3TextStyle(fontPt: 18, family: .serif, scriptLevel: -1, isItalic: false), isMath: true)
        ],
        baseStyle: V3TextStyle(fontPt: 18),
        scale: 1.0
    )
    let subLine = CTLineCreateWithAttributedString(attr)
    let pw = 80, ph = 40
    var buf = [UInt8](repeating: 255, count: pw * ph * 4)
    let sp = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    buf.withUnsafeMutableBytes { ptr in
        if let ctx = CGContext(data: ptr.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4, space: sp, bitmapInfo: info) {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
            ctx.textPosition = CGPoint(x: 10, y: 15)
            CTLineDraw(subLine, ctx)
        }
    }
    var tMaxY = -1, zeroMaxY = -1
    for y in 0..<ph {
        for x in 0..<pw where buf[(y * pw + x) * 4] < 200 {
            if x < 16 { tMaxY = max(tMaxY, y) } else { zeroMaxY = max(zeroMaxY, y) }
        }
    }
    precondition(zeroMaxY > tMaxY, "Subscript '0' bottom (\(zeroMaxY)) must render lower than 't' bottom (\(tMaxY))")

    // 5. Verify V3Compositor.applyOverflowAndPillFallback rescues .textured and .hoverCard units
    let texRect = CGRect(x: 420, y: 20, width: 220, height: 18)
    let flatRect = CGRect(x: 40, y: 170, width: 140, height: 16)
    let texUnit = V3Unit(
        id: "u_tex",
        containerID: "page",
        quad: Quad(topLeftRect: CGRect(x: texRect.minX / canvasSize.width, y: texRect.minY / canvasSize.height, width: texRect.width / canvasSize.width, height: texRect.height / canvasSize.height)),
        mode: .anchor(.leading),
        background: .textured,
        styleGroupID: "sg1",
        source: "b) Grid-based 3D Object Detector",
        territory: V3RegionMask(canvasSize: canvasSize),
        translation: "b) 基于网格的三维目标检测器",
        degradation: .none
    )
    let flatUnit = V3Unit(
        id: "u_flat",
        containerID: "page",
        quad: Quad(topLeftRect: CGRect(x: flatRect.minX / canvasSize.width, y: flatRect.minY / canvasSize.height, width: flatRect.width / canvasSize.width, height: flatRect.height / canvasSize.height)),
        mode: .anchor(.leading),
        background: .flat(V3RGB(r: 248, g: 250, b: 252)),
        styleGroupID: "sg1",
        source: ":element-wise multiplication",
        territory: V3RegionMask(canvasSize: canvasSize),
        translation: "：逐元素乘法",
        degradation: .hoverCard
    )
    let dummyBuf = RGBA8Buffer(width: 672, height: 378, pixels: [UInt8](repeating: 245, count: 672 * 378 * 4))
    var fallbackScene = V3Scene(
        canvasSize: canvasSize,
        containers: [V3Container(id: "page", parentID: nil, kind: .page, boundsPt: CGRect(origin: .zero, size: canvasSize), estimatedBg: V3RGB(r: 248, g: 250, b: 252))],
        units: [texUnit, flatUnit],
        styleGroups: [V3StyleGroup(id: "sg1", style: V3TextStyle(fontPt: 12.0, ink: V3RGB(r: 15, g: 15, b: 15)), scale: 1.0, memberIDs: ["u_tex", "u_flat"])],
        obstacleMask: V3RegionMask(canvasSize: canvasSize),
        coverableMask: V3RegionMask(canvasSize: canvasSize),
        localPrepMs: 1
    )
    V3Compositor.applyOverflowAndPillFallback(scene: &fallbackScene, buffer: dummyBuf)
    precondition(fallbackScene.units[0].degradation == .none && fallbackScene.units[0].solved != nil && fallbackScene.units[0].overflowPillBg != nil,
                 "Textured unit must be rescued with solved layout and solid pill background")
    precondition(fallbackScene.units[1].degradation == .none && fallbackScene.units[1].solved != nil,
                 "Degraded flat unit must be rescued with solved layout")

    print("V3 P7 checks passed: holdout=\(holdoutPNGs.count) cases, EngineMode(.legacy/.v2/.v3), k=0.94, vertical M7=0/M5=0, mathbb+subscript, fallback=pillFill")
}
