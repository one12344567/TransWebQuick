import CoreGraphics
import CoreText
import Foundation
import SpotTransCore

private final class MockConciseRewriter: V2ConciseRewriteBackend {
    let replacement: String?
    init(replacement: String?) {
        self.replacement = replacement
    }

    func rewriteConcise(
        unit: LayoutUnit,
        currentTranslation: String,
        maxEmWidthRatio: Double,
        effectiveTarget: String
    ) async throws -> String? {
        _ = unit; _ = currentTranslation; _ = maxEmWidthRatio; _ = effectiveTarget
        return replacement
    }
}

public func checkV2Milestone2() async throws {
    try checkInkLayeringDarkOnLightAndGradientAndGridline()
    try checkInkLayeringResidualRollbackAndTexturedLens()
    try checkTerritoryMapDisjointAndColumns()
    try await checkCoreTextSolverAndBackoffAndVerifier()
    try await checkElasticCanvasColumnAndFullWidthSeams()
    try await checkM2RepairsProtectionTiltedElasticAndShadow()
    print("V2 Milestone 2 checks passed: polarity-agnostic erasure, gridline protection, residual rollback, disjoint territory, single-typesetter CoreTextSolver, StyleGroup 6-step backoff, UnitVerifier, column/full-width ElasticCanvas")
}

// MARK: - 1. InkLayering: Dark-on-Light, Light-on-Dark-Gradient, Gridline Protection

private func checkInkLayeringDarkOnLightAndGradientAndGridline() throws {
    let canvas = CGSize(width: 520, height: 280)
    let img = renderM2TestCanvas(size: canvas) { ctx in
        // Top half: light solid card
        ctx.setFillColor(CGColor(red: 0.97, green: 0.98, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 520, height: 140))

        // Bottom half: rich purple-to-teal linear gradient across the banner (simulating Case 04/05/11)
        let gradSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colors = [
            CGColor(red: 0.12, green: 0.06, blue: 0.36, alpha: 1),
            CGColor(red: 0.56, green: 0.22, blue: 0.72, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: gradSpace, colors: colors, locations: [0, 1]) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 140, width: 520, height: 140))
            ctx.drawLinearGradient(grad, start: CGPoint(x: 20, y: 150), end: CGPoint(x: 210, y: 240), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()
        }

        // Unit 1: dark text on light solid background
        drawM2Text("Dark Ink Text", at: CGPoint(x: 32, y: 36), fontSize: 18, color: CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1), in: ctx)

        // Unit 2: white text on dark purple gradient
        drawM2Text("Light Gradient", at: CGPoint(x: 32, y: 184), fontSize: 18, color: CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1), in: ctx)

        // Unit 3 area + 2px horizontal & vertical gridlines crossing through & extending outside unit quad
        ctx.setFillColor(CGColor(red: 0.82, green: 0.18, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: 240, y: 54, width: 250, height: 2)) // horizontal gridline
        ctx.fill(CGRect(x: 350, y: 12, width: 2, height: 110)) // vertical gridline
        drawM2Text("Grid Cross", at: CGPoint(x: 295, y: 40), fontSize: 16, color: CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1), in: ctx)
    }

    let u1 = LayoutUnit(
        id: "u1", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 26.0 / 520.0, y: 30.0 / 280.0, width: 140.0 / 520.0, height: 32.0 / 280.0)),
        source: "Dark Ink Text", styleGroupID: "sg1", fgHex: "#14171C", resolvedFontPt: 18
    )
    let u2 = LayoutUnit(
        id: "u2", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 26.0 / 520.0, y: 178.0 / 280.0, width: 165.0 / 520.0, height: 32.0 / 280.0)),
        source: "Light Gradient", styleGroupID: "sg2", fgHex: "#FAFAFF", resolvedFontPt: 18
    )
    let u3 = LayoutUnit(
        id: "u3", groupID: "g3", segmentIDs: ["s3"],
        quad: Quad(topLeftRect: CGRect(x: 290.0 / 520.0, y: 34.0 / 280.0, width: 110.0 / 520.0, height: 30.0 / 280.0)),
        source: "Grid Cross", styleGroupID: "sg3", fgHex: "#141418", resolvedFontPt: 16
    )

    let srcBuf = RGBA8Buffer(cgImage: img)!
    let res = InkLayering.process(image: img, units: [u1, u2, u3], canvasSize: canvas)
    precondition(res.obstacleMutationCount == 0, "Protected gridlines must have 0 mutations, got \(res.obstacleMutationCount)")
    precondition(res.residualRollbackCount == 0, "Clean solid/gradient units should erase without rollback")

    let rU1 = res.units[0]
    let rU2 = res.units[1]
    if case .solid = rU1.bgModel {} else {
        preconditionFailure("Expected .solid bgModel for u1, got \(rU1.bgModel)")
    }
    if case .linearGradient2D = rU2.bgModel {} else {
        preconditionFailure("Expected .linearGradient2D bgModel for u2, got \(rU2.bgModel)")
    }
    precondition(rU2.degradation == .inPlace, "Light-on-gradient unit must erase inPlace cleanly")

    // Verify white glyph pixels in u2 were erased down to the dark purple background
    let erasedBuf = res.erasedBuffer
    var brightWhitePixelsAfter = 0
    for py in 182..<206 {
        for px in 30..<180 {
            let c = erasedBuf.pixelRGB(x: px, y: py)
            if c.r > 200 && c.g > 200 && c.b > 200 {
                brightWhitePixelsAfter += 1
            }
        }
    }
    precondition(brightWhitePixelsAfter == 0, "Light-on-dark-gradient glyphs should be erased cleanly, remaining=\(brightWhitePixelsAfter)")

    // Verify red gridline pixels at y=54..55 and x=350..351 remain 100% intact
    for px in 245..<485 {
        let orig = srcBuf.pixelRGB(x: px, y: 54)
        let after = erasedBuf.pixelRGB(x: px, y: 54)
        if orig.r > 180 && orig.g < 80 {
            precondition(orig.r == after.r && orig.g == after.g && orig.b == after.b,
                         "Protected horizontal gridline pixel mutated at (\(px), 54)")
        }
    }
    for py in 15..<115 {
        let orig = srcBuf.pixelRGB(x: 350, y: py)
        let after = erasedBuf.pixelRGB(x: 350, y: py)
        if orig.r > 180 && orig.g < 80 {
            precondition(orig.r == after.r && orig.g == after.g && orig.b == after.b,
                         "Protected vertical gridline pixel mutated at (350, \(py))")
        }
    }
}

// MARK: - 2. InkLayering: Residual Self-Check Rollback & Textured -> .lens

private func checkInkLayeringResidualRollbackAndTexturedLens() throws {
    let canvas = CGSize(width: 420, height: 220)
    let img = renderM2TestCanvas(size: canvas) { ctx in
        // Mid-gray solid background for top half
        ctx.setFillColor(CGColor(red: 0.50, green: 0.50, blue: 0.52, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))

        // Unit A: Dark primary text AND bright white secondary strokes inside the same unit quad.
        // Primary-ink alpha projection erases dark ink but leaves opposite-polarity white strokes -> triggers residual rollback!
        drawM2Text("Primary", at: CGPoint(x: 30, y: 40), fontSize: 18, color: CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1), in: ctx)
        ctx.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1))
        for k in 0..<4 {
            ctx.fill(CGRect(x: 112 + k * 15, y: 40, width: 5, height: 22))
        }

        // Unit B: High-frequency checkerboard / photo texture inside & around unit -> .textured -> .lens
        for y in stride(from: 120, to: 195, by: 4) {
            for x in stride(from: 20, to: 220, by: 4) {
                let even = ((x / 4) + (y / 4)) % 2 == 0
                ctx.setFillColor(even ? CGColor(red: 0.25, green: 0.35, blue: 0.55, alpha: 1) : CGColor(red: 0.75, green: 0.65, blue: 0.45, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        drawM2Text("Photo Label", at: CGPoint(x: 34, y: 145), fontSize: 16, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1), in: ctx)
    }

    let uA = LayoutUnit(
        id: "uA", groupID: "gA", segmentIDs: ["sA"],
        quad: Quad(topLeftRect: CGRect(x: 24.0 / 420.0, y: 30.0 / 220.0, width: 170.0 / 420.0, height: 38.0 / 220.0)),
        source: "Primary", styleGroupID: "sgA", resolvedFontPt: 18
    )
    let uB = LayoutUnit(
        id: "uB", groupID: "gB", segmentIDs: ["sB"],
        quad: Quad(topLeftRect: CGRect(x: 28.0 / 420.0, y: 138.0 / 220.0, width: 150.0 / 420.0, height: 34.0 / 220.0)),
        source: "Photo Label", styleGroupID: "sgB", resolvedFontPt: 16
    )

    let srcBuf = RGBA8Buffer(cgImage: img)!
    let res = InkLayering.process(image: img, units: [uA, uB], canvasSize: canvas)

    // Unit A should trigger residual self-check rollback -> .lens & 0 mutated pixels inside uA
    precondition(res.residualRollbackCount >= 1, "Leftover contrasting strokes should trigger residual rollback")
    precondition(res.units[0].degradation == .lens && !res.units[0].verified, "Rolled-back unit must degrade to .lens")
    for py in 30..<68 {
        for px in 24..<194 {
            let a = srcBuf.pixelRGB(x: px, y: py)
            let b = res.erasedBuffer.pixelRGB(x: px, y: py)
            precondition(a.r == b.r && a.g == b.g && a.b == b.b, "Rolled-back unit must restore original pixels at (\(px), \(py))")
        }
    }

    // Unit B should classify as .textured -> .lens without mutating pixels
    precondition(res.units[1].bgModel == .textured, "Checkerboard photo patch should classify as .textured, got \(res.units[1].bgModel)")
    precondition(res.units[1].degradation == .lens)
    for py in 138..<172 {
        for px in 28..<178 {
            let a = srcBuf.pixelRGB(x: px, y: py)
            let b = res.erasedBuffer.pixelRGB(x: px, y: py)
            precondition(a.r == b.r && a.g == b.g && a.b == b.b, "Textured .lens unit must never be erased")
        }
    }
}

// MARK: - 3. TerritoryMap: Disjointness, Gutter Margin & Column Boundaries

private func checkTerritoryMapDisjointAndColumns() throws {
    let canvas = CGSize(width: 600, height: 400)
    // Left column prose (u0), right column prose (u1), centered title (u2), trailing tag (u3), table cell (u4), preserved formula (u5)
    let u0 = LayoutUnit(
        id: "u0", groupID: "g0", segmentIDs: ["s0"],
        quad: Quad(topLeftRect: CGRect(x: 30.0 / 600.0, y: 90.0 / 400.0, width: 210.0 / 600.0, height: 60.0 / 400.0)),
        source: "Left column body paragraph text.", styleGroupID: "sg0",
        align: .leading, alignConfidence: 0.9, isProse: true
    )
    let u1 = LayoutUnit(
        id: "u1", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 330.0 / 600.0, y: 90.0 / 400.0, width: 210.0 / 600.0, height: 60.0 / 400.0)),
        source: "Right column body paragraph text.", styleGroupID: "sg0",
        align: .leading, alignConfidence: 0.9, isProse: true
    )
    let u2 = LayoutUnit(
        id: "u2", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 220.0 / 600.0, y: 20.0 / 400.0, width: 160.0 / 600.0, height: 30.0 / 400.0)),
        source: "Centered Title", styleGroupID: "sg2",
        align: .center, alignConfidence: 0.9, role: .heading
    )
    let u3 = LayoutUnit(
        id: "u3", groupID: "g3", segmentIDs: ["s3"],
        quad: Quad(topLeftRect: CGRect(x: 470.0 / 600.0, y: 260.0 / 400.0, width: 90.0 / 600.0, height: 24.0 / 400.0)),
        source: "Trailing", styleGroupID: "sg3",
        align: .trailing, alignConfidence: 0.9
    )
    let u4 = LayoutUnit(
        id: "u4", groupID: "g4", segmentIDs: ["s4"],
        quad: Quad(topLeftRect: CGRect(x: 40.0 / 600.0, y: 260.0 / 400.0, width: 120.0 / 600.0, height: 24.0 / 400.0)),
        source: "Cell A1", styleGroupID: "sg4",
        align: .leading, alignConfidence: 0.85, isTableCell: true
    )
    let u5 = LayoutUnit(
        id: "u5", groupID: "g5", segmentIDs: ["s5"],
        quad: Quad(topLeftRect: CGRect(x: 250.0 / 600.0, y: 260.0 / 400.0, width: 100.0 / 600.0, height: 30.0 / 400.0)),
        source: "E = mc^2", styleGroupID: "sg5",
        isStandaloneFormulaOrCode: true, degradation: .preserveOriginal
    )

    let units = [u0, u1, u2, u3, u4, u5]
    let tRes = TerritoryMapBuilder.build(units: units, canvasSize: canvas)
    let map = tRes.territoryMap

    precondition(max(map.gridWidth, map.gridHeight) <= 1200)

    // 1. Preserved unit u5 must be marked as -2 obstacle and never owned by any translatable unit
    let u5Owner = map.owner(atCanvasPoint: CGPoint(x: 300, y: 275))
    precondition(u5Owner == TerritoryLabelMap.obstacleLabel, "Preserved formula unit must be marked as obstacle (-2)")

    // 2. Prose column u0 must never cross the column gutter (midpoint ~285) into u1's column
    let b0 = map.territoryBoundsPt(forUnitIndex: 0)!
    let b1 = map.territoryBoundsPt(forUnitIndex: 1)!
    precondition(b0.maxX < b1.minX - 1.5, "Prose columns must remain separated by gutter: u0.maxX=\(b0.maxX), u1.minX=\(b1.minX)")

    // 3. Trailing unit u3 grows left (never past original right), table cell u4 stays tight
    let b3 = map.territoryBoundsPt(forUnitIndex: 3)!
    precondition(b3.minX < 470.0 && b3.maxX <= 562.0, "Trailing unit should grow left, got \(b3)")
    let b4 = map.territoryBoundsPt(forUnitIndex: 4)!
    precondition(b4.width <= 128.0, "Table cell territory must stay tight within cell bounds, got \(b4)")

    // 4. Every adjacent cell pair with different unit owners must have a >= 2 px/pt unclaimed/obstacle gutter
    for gy in 0..<map.gridHeight {
        for gx in 0..<(map.gridWidth - 1) {
            let a = map.labels[gy * map.gridWidth + gx]
            let b = map.labels[gy * map.gridWidth + (gx + 1)]
            if a >= 0 && b >= 0 && a != b {
                preconditionFailure("Adjacent cells (\(gx),\(gy)) owned by different units \(a) and \(b) without gutter")
            }
        }
    }

    // 5. availableLocalSpans returns valid spans
    let localSpans = map.availableLocalSpans(forUnitIndex: 0, quad: u0.quad, atLocalY: 4.0, lineHeightPt: 16.0)
    precondition(!localSpans.isEmpty && localSpans[0].maxX - localSpans[0].minX >= 200.0)
}

// MARK: - 4. CoreTextSolver: CTRunDelegate Atom, Tilted Warp, StyleGroup 6-Step Backoff, Verifier

private func checkCoreTextSolverAndBackoffAndVerifier() async throws {
    let canvas = CGSize(width: 560, height: 320)

    // Build an asymmetric atom cutout (top red, bottom blue) to verify upright CTRunDelegate placement
    let atomCutout = renderM2TestCanvas(size: CGSize(width: 24, height: 18)) { ctx in
        ctx.setFillColor(CGColor(red: 0.92, green: 0.12, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 9))
        ctx.setFillColor(CGColor(red: 0.12, green: 0.25, blue: 0.92, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 9, width: 24, height: 9))
    }

    let baseImg = renderM2TestCanvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))
        // Put recognizable green block under uBad so we can prove rollback restores original pixels
        ctx.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 320, y: 240, width: 160, height: 28))
    }

    let atomA0 = Atom(
        id: "A0",
        kind: .inlineMath,
        quad: Quad(topLeftRect: CGRect(x: 80.0 / 560.0, y: 24.0 / 320.0, width: 24.0 / 560.0, height: 18.0 / 320.0)),
        sourceHint: "x_1",
        baselineOffsetPt: 2.0,
        advanceWidthPt: 24.0,
        heightPt: 18.0
    )

    // uAtom: inline atom unit
    let uAtom = LayoutUnit(
        id: "uAtom", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 24.0 / 560.0, y: 24.0 / 320.0, width: 220.0 / 560.0, height: 32.0 / 320.0)),
        source: "Value ⟦A0⟧ ok",
        translation: "数值 ⟦A0⟧ 正常",
        atoms: [atomA0],
        styleGroupID: "sgAtom",
        resolvedFontPt: 14
    )

    // Two StyleGroup siblings (`sgShared`, baseFontPt = 11.0): uSib1 fits easily, uSib2 needs Step 4 scale down (~0.85)
    let uSib1 = LayoutUnit(
        id: "uSib1", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 24.0 / 560.0, y: 90.0 / 320.0, width: 180.0 / 560.0, height: 20.0 / 320.0)),
        source: "Short label",
        translation: "简短标签",
        styleGroupID: "sgShared",
        alignConfidence: 0.4, // tight territory
        resolvedFontPt: 11
    )
    let uSib2 = LayoutUnit(
        id: "uSib2", groupID: "g2", segmentIDs: ["s3"],
        quad: Quad(topLeftRect: CGRect(x: 24.0 / 560.0, y: 124.0 / 320.0, width: 118.0 / 560.0, height: 18.0 / 320.0)),
        source: "Longer label",
        translation: "这是一段十二个字超宽标签",
        styleGroupID: "sgShared",
        alignConfidence: 0.4, // tight territory so Step 4 scale-down kicks in
        resolvedFontPt: 11
    )

    // uRewrite: button that overflows even at 0.80, rescued by Step 5 concise rewrite
    let uRewrite = LayoutUnit(
        id: "uRewrite", groupID: "g3", segmentIDs: ["s4"],
        quad: Quad(topLeftRect: CGRect(x: 24.0 / 560.0, y: 170.0 / 320.0, width: 64.0 / 560.0, height: 16.0 / 320.0)),
        source: "Start",
        translation: "立即点击此处按钮开始使用全新功能",
        styleGroupID: "sgRewrite",
        align: .center,
        alignConfidence: 0.4,
        role: .button,
        resolvedFontPt: 12
    )

    // uTilted: -15 deg tilted label verifying inverse-homography rendering
    let rad = -15.0 * Double.pi / 180.0
    let cosA = cos(rad), sinA = sin(rad)
    let tw = 120.0, th = 26.0, ox = 330.0, oy = 110.0
    func tPt(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: (ox + x * cosA - y * sinA) / Double(canvas.width),
                y: (oy + x * sinA + y * cosA) / Double(canvas.height))
    }
    let uTilted = LayoutUnit(
        id: "uTilted", groupID: "g4", segmentIDs: ["s5"],
        quad: Quad(tl: tPt(0, 0), tr: tPt(tw, 0), bl: tPt(0, th), br: tPt(tw, th)),
        source: "Tilted",
        translation: "倾斜标签",
        styleGroupID: "sgTilted",
        resolvedFontPt: 14
    )

    // uBad: leaks raw LaTeX -> UnitVerifier must reject and restore green pixels
    let uBad = LayoutUnit(
        id: "uBad", groupID: "g5", segmentIDs: ["s6"],
        quad: Quad(topLeftRect: CGRect(x: 320.0 / 560.0, y: 240.0 / 320.0, width: 160.0 / 560.0, height: 28.0 / 320.0)),
        source: "Formula x",
        translation: "公式 $\\frac{a}{b}$",
        styleGroupID: "sgBad",
        resolvedFontPt: 14
    )

    let units = [uAtom, uSib1, uSib2, uRewrite, uTilted, uBad]
    let groups = [
        StyleGroup(id: "sgAtom", unitIDs: ["uAtom"], baseFontPt: 14),
        StyleGroup(id: "sgShared", unitIDs: ["uSib1", "uSib2"], baseFontPt: 11),
        StyleGroup(id: "sgRewrite", unitIDs: ["uRewrite"], baseFontPt: 12),
        StyleGroup(id: "sgTilted", unitIDs: ["uTilted"], baseFontPt: 14),
        StyleGroup(id: "sgBad", unitIDs: ["uBad"], baseFontPt: 14)
    ]

    let tRes = TerritoryMapBuilder.build(units: units, canvasSize: canvas)
    let solveRes = await CoreTextSolver.solveAll(
        units: units,
        styleGroups: groups,
        sourceImage: baseImg,
        erasedImage: baseImg,
        territoryMap: tRes.territoryMap,
        atomCutouts: ["A0": atomCutout],
        canvasSize: canvas,
        conciseRewriter: MockConciseRewriter(replacement: "开始"),
        enableElasticCanvas: false
    )

    // Check atom unit & upright cutout pixels
    let solvedAtomUnit = solveRes.units[0]
    precondition(solvedAtomUnit.verified && solvedAtomUnit.degradation == .inPlace)
    let atomPlacement = solvedAtomUnit.solvedLayout!.lines.flatMap(\.atomPlacements).first!
    precondition(atomPlacement.atomID == "A0")

    let renderedBuf = solveRes.renderedBuffer
    let uAtomOrigin = solvedAtomUnit.quad.boundingRectPt(in: canvas).origin
    let topRedY = Int(Double(uAtomOrigin.y) + Double(atomPlacement.frameInLocalPt.minY) + 3.0)
    let botBlueY = Int(Double(uAtomOrigin.y) + Double(atomPlacement.frameInLocalPt.maxY) - 3.0)
    let midAtomX = Int(Double(uAtomOrigin.x) + Double(atomPlacement.frameInLocalPt.midX))
    let topPx = renderedBuf.pixelRGB(x: midAtomX, y: topRedY)
    let botPx = renderedBuf.pixelRGB(x: midAtomX, y: botBlueY)
    precondition(topPx.r > 180 && topPx.b < 80, "Atom cutout top half should be red (upright), got \(topPx)")
    precondition(botPx.b > 180 && botPx.r < 80, "Atom cutout bottom half should be blue (upright), got \(botPx)")

    // Check StyleGroup shared scale & >= 0.80 / >= 9pt floor
    let s1 = solveRes.units[1]
    let s2 = solveRes.units[2]
    precondition(s1.verified && s2.verified)
    precondition(abs(s1.resolvedScale - s2.resolvedScale) < 1e-4 && s1.resolvedScale < 1.0,
                 "StyleGroup siblings must share reduced scale, got \(s1.resolvedScale) vs \(s2.resolvedScale)")
    precondition(s1.resolvedScale >= 0.80 - 1e-6 && s1.resolvedFontPt >= 9.0 - 1e-6)

    // Check Step 5 concise rewrite rescued uRewrite
    let rew = solveRes.units[3]
    precondition(rew.verified && rew.translation == "开始", "Step 5 concise rewrite should rescue button, got \(rew.translation ?? "nil")")

    // Check tilted unit rendered non-white pixels along tilted band
    let tilted = solveRes.units[4]
    precondition(tilted.verified && tilted.degradation == .inPlace)
    var tiltedInkCount = 0
    let tr = tilted.quad.boundingRectPt(in: canvas)
    for py in Int(tr.minY)...Int(tr.maxY) {
        for px in Int(tr.minX)...Int(tr.maxX) {
            let c = renderedBuf.pixelRGB(x: px, y: py)
            if c.r < 200 || c.g < 200 || c.b < 200 { tiltedInkCount += 1 }
        }
    }
    precondition(tiltedInkCount > 20, "Tilted CoreText line must inverse-warp into renderedBuffer")

    // Check UnitVerifier rolled back uBad and restored original green pixels
    let bad = solveRes.units[5]
    precondition(!bad.verified && bad.degradation == .lens, "Raw LaTeX leaking unit must roll back to .lens")
    let restoredSample = renderedBuf.pixelRGB(x: 360, y: 252)
    precondition(restoredSample.g > 140 && restoredSample.r < 60, "Rolled-back unit must restore original green pixels, got \(restoredSample)")

    // Check Diagnostics floors
    let d = solveRes.diagnostics
    precondition(d.lostAtomCount == 0 && d.underMinScaleCount == 0 && d.halfErasedParagraphs == 0 && d.overlapCount == 0 && d.truncationCount == 0)

    // Check incremental solveGroup late-arrival stability rule:
    // Settled uA at scale 1.0 MUST NOT shrink when late overflowing uB arrives in same StyleGroup!
    var incUnits = [
        LayoutUnit(
            id: "incA", groupID: "gInc1", segmentIDs: ["i1"],
            quad: Quad(topLeftRect: CGRect(x: 20.0 / 560.0, y: 20.0 / 320.0, width: 120.0 / 560.0, height: 22.0 / 320.0)),
            source: "Alpha", translation: "甲", styleGroupID: "sgInc", alignConfidence: 0.4, resolvedFontPt: 12
        ),
        LayoutUnit(
            id: "incB", groupID: "gInc2", segmentIDs: ["i2"],
            quad: Quad(topLeftRect: CGRect(x: 20.0 / 560.0, y: 60.0 / 320.0, width: 42.0 / 560.0, height: 18.0 / 320.0)),
            source: "Beta", translation: nil, styleGroupID: "sgInc", alignConfidence: 0.4, resolvedFontPt: 12
        )
    ]
    var incGroups = [StyleGroup(id: "sgInc", unitIDs: ["incA", "incB"], baseFontPt: 12)]
    let incT = TerritoryMapBuilder.build(units: incUnits, canvasSize: canvas).territoryMap
    let srcBuf = RGBA8Buffer(cgImage: baseImg)!
    var erasedInc = srcBuf
    var renderedInc = srcBuf
    var settled = Set<String>()

    await CoreTextSolver.solveGroup(
        groupID: "gInc1",
        units: &incUnits,
        styleGroups: &incGroups,
        settledUnitIDs: &settled,
        sourceBuffer: srcBuf,
        erasedBuffer: &erasedInc,
        renderedBuffer: &renderedInc,
        territoryMap: incT,
        atomCutouts: [:],
        canvasSize: canvas
    )
    precondition(incUnits[0].verified && incUnits[0].resolvedScale == 1.0 && settled.contains("incA"))

    incUnits[1].translation = "这是一个肯定会超出窄框的超长测试句"
    await CoreTextSolver.solveGroup(
        groupID: "gInc2",
        units: &incUnits,
        styleGroups: &incGroups,
        settledUnitIDs: &settled,
        sourceBuffer: srcBuf,
        erasedBuffer: &erasedInc,
        renderedBuffer: &renderedInc,
        territoryMap: incT,
        atomCutouts: [:],
        canvasSize: canvas
    )
    precondition(incUnits[0].resolvedScale == 1.0, "Late arrival MUST NOT shrink already-settled sibling scale")
    precondition(incUnits[1].degradation == .lens, "Overflowing late arrival without rewriter should degrade individually to .lens")
}

// MARK: - 5. ElasticCanvasPlanner: Column-Scoped & Full-Width Seam Detection & Splicing

private func checkElasticCanvasColumnAndFullWidthSeams() async throws {
    // 5a. Two-column layout with vertical divider line at x = 250
    let twoColCanvas = CGSize(width: 500, height: 220)
    let twoColImg = renderM2TestCanvas(size: twoColCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: twoColCanvas))
        // Vertical column divider extending cleanly top-to-bottom at x=250
        ctx.setFillColor(CGColor(red: 0.78, green: 0.80, blue: 0.84, alpha: 1))
        ctx.fill(CGRect(x: 250, y: 10, width: 2, height: 200))
        // Horizontal rule in right column ONLY at y=105..107 (seam at y=106 across right col would be illegal!)
        ctx.fill(CGRect(x: 270, y: 105, width: 200, height: 2))
    }

    let uLeftTop = LayoutUnit(
        id: "uLT", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 500.0, y: 20.0 / 220.0, width: 190.0 / 500.0, height: 50.0 / 220.0)),
        source: "Left top prose",
        translation: String(repeating: "左栏第一段包含非常多的中文正文内容需要足够垂直空间来完整排版并且避免截断或重叠现象发生", count: 3),
        styleGroupID: "sgLeft", isProse: true, resolvedFontPt: 13
    )
    let uLeftBot = LayoutUnit(
        id: "uLB", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 500.0, y: 120.0 / 220.0, width: 190.0 / 500.0, height: 40.0 / 220.0)),
        source: "Left bottom prose",
        translation: "左栏第二段",
        styleGroupID: "sgLeft", isProse: true, resolvedFontPt: 13
    )
    let uRightTop = LayoutUnit(
        id: "uRT", groupID: "g3", segmentIDs: ["s3"],
        quad: Quad(topLeftRect: CGRect(x: 280.0 / 500.0, y: 20.0 / 220.0, width: 190.0 / 500.0, height: 40.0 / 220.0)),
        source: "Right top prose",
        translation: "右栏第一段",
        styleGroupID: "sgRight", isProse: true, resolvedFontPt: 13
    )
    let uRightBot = LayoutUnit(
        id: "uRB", groupID: "g4", segmentIDs: ["s4"],
        quad: Quad(topLeftRect: CGRect(x: 280.0 / 500.0, y: 130.0 / 220.0, width: 190.0 / 500.0, height: 40.0 / 220.0)),
        source: "Right bottom prose",
        translation: "右栏第二段",
        styleGroupID: "sgRight", isProse: true, resolvedFontPt: 13
    )

    let twoColUnits = [uLeftTop, uLeftBot, uRightTop, uRightBot]
    let twoColBuf = RGBA8Buffer(cgImage: twoColImg)!

    // Horizontal rule at y=106 across right column must be rejected as illegal seam
    precondition(!ElasticCanvasPlanner.isLegalHorizontalSeam(
        atYPt: 106.0, spanRangePt: 260.0...490.0, units: twoColUnits, buffer: twoColBuf, canvasSize: twoColCanvas
    ), "Horizontal rule crossing y=106 must make seam illegal")

    // Seam overlapping uLeftTop (y=40) must be rejected
    precondition(!ElasticCanvasPlanner.isLegalHorizontalSeam(
        atYPt: 40.0, spanRangePt: 0.0...245.0, units: twoColUnits, buffer: twoColBuf, canvasSize: twoColCanvas
    ), "Seam intersecting unit quad must be illegal")

    // Detect column-scoped seam below uLeftTop
    let colSeam = ElasticCanvasPlanner.detectLegalHorizontalSeam(
        below: uLeftTop, allUnits: twoColUnits, buffer: twoColBuf, canvasSize: twoColCanvas, requiredDeltaPt: 40.0
    )
    precondition(colSeam != nil && colSeam!.spanRangePt != nil, "Two-column prose must produce column-scoped seam")
    precondition(colSeam!.spanRangePt!.upperBound < 260.0, "Left-column seam must NOT intrude into right column")

    let colSpliced = ElasticCanvasPlanner.applySeams([colSeam!], to: twoColBuf, units: twoColUnits, canvasSize: twoColCanvas)
    precondition(colSpliced.elasticCanvasSize.height > twoColCanvas.height)
    let shiftedLB = colSpliced.units[1].quad.boundingRectPt(in: colSpliced.elasticCanvasSize)
    let unshiftedRB = colSpliced.units[3].quad.boundingRectPt(in: colSpliced.elasticCanvasSize)
    precondition(abs(Double(shiftedLB.minY) - (120.0 + colSeam!.deltaPt)) < 1.5, "Downstream left-column unit must shift down by deltaPt")
    precondition(abs(Double(unshiftedRB.minY) - 130.0) < 1.0, "Sibling right-column unit must NOT shift vertically")

    // End-to-end CoreTextSolver with ElasticCanvas enabled on two-column overflow
    let tMap2 = TerritoryMapBuilder.build(units: twoColUnits, canvasSize: twoColCanvas, sourceBuffer: twoColBuf).territoryMap
    let elasticSolve = await CoreTextSolver.solveAll(
        units: twoColUnits,
        styleGroups: [
            StyleGroup(id: "sgLeft", unitIDs: ["uLT", "uLB"], baseFontPt: 13),
            StyleGroup(id: "sgRight", unitIDs: ["uRT", "uRB"], baseFontPt: 13)
        ],
        sourceImage: twoColImg,
        erasedImage: twoColImg,
        territoryMap: tMap2,
        atomCutouts: [:],
        canvasSize: twoColCanvas,
        enableElasticCanvas: true
    )
    precondition(elasticSolve.elasticCanvasSize != nil && !elasticSolve.elasticSeams.isEmpty)
    precondition(elasticSolve.units[0].degradation == .elasticCanvas && elasticSolve.units[0].verified)
    precondition(elasticSolve.diagnostics.overlapCount == 0 && elasticSolve.diagnostics.truncationCount == 0)

    // 5b. Full-width seam on 1-column page
    let oneColCanvas = CGSize(width: 360, height: 180)
    let oneColImg = renderM2TestCanvas(size: oneColCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: oneColCanvas))
    }
    let oneColBuf = RGBA8Buffer(cgImage: oneColImg)!
    let uFull1 = LayoutUnit(
        id: "uF1", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 360.0, y: 20.0 / 180.0, width: 320.0 / 360.0, height: 30.0 / 180.0)),
        source: "Full width top", styleGroupID: "sg1", isProse: true
    )
    let uFull2 = LayoutUnit(
        id: "uF2", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 360.0, y: 90.0 / 180.0, width: 320.0 / 360.0, height: 30.0 / 180.0)),
        source: "Full width bottom", styleGroupID: "sg1", isProse: true
    )
    let fullSeam = ElasticCanvasPlanner.detectLegalHorizontalSeam(
        below: uFull1, allUnits: [uFull1, uFull2], buffer: oneColBuf, canvasSize: oneColCanvas, requiredDeltaPt: 36.0
    )
    precondition(fullSeam != nil && fullSeam!.spanRangePt == nil, "Single-column document should produce full-width seam (spanRangePt == nil)")
    let fullSpliced = ElasticCanvasPlanner.applySeams([fullSeam!], to: oneColBuf, units: [uFull1, uFull2], canvasSize: oneColCanvas)
    let shiftedF2 = fullSpliced.units[1].quad.boundingRectPt(in: fullSpliced.elasticCanvasSize)
    precondition(abs(Double(shiftedF2.minY) - (90.0 + fullSeam!.deltaPt)) < 1.5)
}

// MARK: - 6. Targeted Repair Checks: Render Gridline Protection, -30/-45 Tilted Labels, 6x Elastic Prose, Shadow Non-Smear

private func checkM2RepairsProtectionTiltedElasticAndShadow() async throws {
    // 6a. End-to-end InkLayering + CoreTextSolver.renderUnit obstacleMutationCount == 0
    // when translated text sits directly over protectedMask == 1 gridline and next to a .lens unit.
    let gridCanvas = CGSize(width: 400, height: 180)
    let gridImg = renderM2TestCanvas(size: gridCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: gridCanvas))
        // 2px red horizontal gridline running across y=52 and vertical gridline at x=120
        ctx.setFillColor(CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 52, width: 340, height: 2))
        ctx.fill(CGRect(x: 120, y: 16, width: 2, height: 120))
        drawM2Text("Grid Label", at: CGPoint(x: 60, y: 38), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawM2Text("KeepLens", at: CGPoint(x: 185, y: 40), fontSize: 14, color: CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1), in: ctx)
    }
    let gSrcBuf = RGBA8Buffer(cgImage: gridImg)!
    var uOverGrid = LayoutUnit(
        id: "uGrid", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 56.0 / 400.0, y: 34.0 / 180.0, width: 124.0 / 400.0, height: 32.0 / 180.0)),
        source: "Grid Label",
        translation: "网格覆盖测试文本",
        styleGroupID: "sgGrid",
        resolvedFontPt: 16
    )
    let uNeighborLens = LayoutUnit(
        id: "uLens", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 182.0 / 400.0, y: 34.0 / 180.0, width: 90.0 / 400.0, height: 28.0 / 180.0)),
        source: "KeepLens",
        translation: "保留原图",
        styleGroupID: "sgLens",
        degradation: .lens,
        resolvedFontPt: 14
    )
    let inkRes = InkLayering.process(image: gridImg, units: [uOverGrid, uNeighborLens], canvasSize: gridCanvas)
    precondition(inkRes.obstacleMutationCount == 0, "InkLayering must never mutate protected gridlines, got \(inkRes.obstacleMutationCount)")
    uOverGrid = inkRes.units[0]
    let gridT = TerritoryMapBuilder.build(
        units: inkRes.units,
        canvasSize: gridCanvas,
        sourceBuffer: gSrcBuf,
        protectedPixelMask: inkRes.protectedMask
    ).territoryMap
    let gridSolve = await CoreTextSolver.solveAll(
        units: inkRes.units,
        styleGroups: [
            StyleGroup(id: "sgGrid", unitIDs: ["uGrid"], baseFontPt: 16),
            StyleGroup(id: "sgLens", unitIDs: ["uLens"], baseFontPt: 14)
        ],
        sourceImage: gridImg,
        erasedImage: inkRes.erasedBaseImage,
        territoryMap: gridT,
        atomCutouts: [:],
        canvasSize: gridCanvas,
        protectedPixelMask: inkRes.protectedMask,
        obstacleMutationCount: inkRes.obstacleMutationCount,
        residualRollbackCount: inkRes.residualRollbackCount,
        enableElasticCanvas: false
    )
    precondition(gridSolve.diagnostics.obstacleMutationCount == 0,
                 "Both InkLayering and CoreTextSolver.renderUnit must preserve protectedMask==1 pixels (got \(gridSolve.diagnostics.obstacleMutationCount))")
    precondition(gridSolve.diagnostics.halfErasedParagraphs == 0,
                 "Neighboring .lens unit must have 0 half-erased pixels, got \(gridSolve.diagnostics.halfErasedParagraphs)")
    for i in 0..<(gSrcBuf.width * gSrcBuf.height) where inkRes.protectedMask[i] == 1 {
        let p = i * 4
        precondition(
            gridSolve.renderedBuffer.pixels[p] == gSrcBuf.pixels[p]
                && gridSolve.renderedBuffer.pixels[p + 1] == gSrcBuf.pixels[p + 1]
                && gridSolve.renderedBuffer.pixels[p + 2] == gSrcBuf.pixels[p + 2],
            "Protected pixel at index \(i) mutated during CoreTextSolver.renderUnit"
        )
    }

    // 6b. Tilted single-line labels (-30 deg, -45 deg) with tight OCR-like box height (1.08 * fontPt) fit .inPlace cleanly
    let tiltCanvas = CGSize(width: 480, height: 260)
    let tiltImg = renderM2TestCanvas(size: tiltCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: tiltCanvas))
    }
    func makeTiltedQuad(ox: Double, oy: Double, w: Double, h: Double, deg: Double) -> Quad {
        let r = deg * Double.pi / 180.0
        let c = cos(r), s = sin(r)
        func pt(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: (ox + x * c - y * s) / Double(tiltCanvas.width),
                    y: (oy + x * s + y * c) / Double(tiltCanvas.height))
        }
        return Quad(tl: pt(0, 0), tr: pt(w, 0), bl: pt(0, h), br: pt(w, h))
    }
    let uTilt30ASCII = LayoutUnit(
        id: "t30", groupID: "gt", segmentIDs: ["st1"],
        quad: makeTiltedQuad(ox: 60, oy: 120, w: 62, h: 13.0, deg: -30.0), // 1.08 * 12pt
        source: "Alpine",
        translation: "Alpine",
        styleGroupID: "sgTilt1",
        resolvedFontPt: 12
    )
    let uTilt45CJK = LayoutUnit(
        id: "t45", groupID: "gt", segmentIDs: ["st2"],
        quad: makeTiltedQuad(ox: 230, oy: 170, w: 54, h: 13.0, deg: -45.0), // tight 1.08 * 12pt box
        source: "Harbor",
        translation: "海港区域",
        styleGroupID: "sgTilt2",
        resolvedFontPt: 12
    )
    let tiltUnits = [uTilt30ASCII, uTilt45CJK]
    let tiltT = TerritoryMapBuilder.build(units: tiltUnits, canvasSize: tiltCanvas).territoryMap
    let tiltSolve = await CoreTextSolver.solveAll(
        units: tiltUnits,
        styleGroups: [
            StyleGroup(id: "sgTilt1", unitIDs: ["t30"], baseFontPt: 12),
            StyleGroup(id: "sgTilt2", unitIDs: ["t45"], baseFontPt: 12)
        ],
        sourceImage: tiltImg,
        erasedImage: tiltImg,
        territoryMap: tiltT,
        atomCutouts: [:],
        canvasSize: tiltCanvas,
        enableElasticCanvas: false
    )
    precondition(tiltSolve.units[0].degradation == .inPlace && tiltSolve.units[0].verified,
                 "-30 deg tight ASCII label must fit .inPlace cleanly, got \(tiltSolve.units[0].degradation)")
    precondition(tiltSolve.units[1].degradation == .inPlace && tiltSolve.units[1].verified,
                 "-45 deg tight CJK label must fit .inPlace cleanly, got \(tiltSolve.units[1].degradation)")

    // 6c. 6x overflowing prose computes accurate requiredHeightPt and resolves via .elasticCanvas
    let proseCanvas = CGSize(width: 440, height: 220)
    let proseImg = renderM2TestCanvas(size: proseCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: proseCanvas))
    }
    let longProse = String(repeating: "这是一段显著长于原英文框高度的中文说明文字用于触发弹性画布切缝扩展并确保完整无截断显示。", count: 6)
    let uProse6x = LayoutUnit(
        id: "p6x", groupID: "gp1", segmentIDs: ["sp1"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 440.0, y: 18.0 / 220.0, width: 396.0 / 440.0, height: 36.0 / 220.0)),
        source: "First line across document body.",
        translation: longProse,
        styleGroupID: "sgProse1",
        isProse: true,
        resolvedFontPt: 13
    )
    let uFooter = LayoutUnit(
        id: "pFoot", groupID: "gp2", segmentIDs: ["sp2"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 440.0, y: 78.0 / 220.0, width: 396.0 / 440.0, height: 22.0 / 220.0)),
        source: "Footer note.",
        translation: "紧邻其下的页脚说明。",
        styleGroupID: "sgProse2",
        resolvedFontPt: 13
    )
    let proseUnits = [uProse6x, uFooter]
    let proseT = TerritoryMapBuilder.build(units: proseUnits, canvasSize: proseCanvas).territoryMap
    let constrainedMeasure = CoreTextLineLayout.measure(
        unit: uProse6x, unitIndex: 0, text: longProse,
        fontPt: 13, weight: .regular, lineSpacingPt: 2.0,
        territoryMap: proseT, useTerritory: true, canvasSize: proseCanvas
    )
    precondition(!constrainedMeasure.fits && constrainedMeasure.truncated)
    precondition(constrainedMeasure.requiredHeightPt > 100.0,
                 "6x prose requiredHeightPt must reflect full unconstrained height, got \(constrainedMeasure.requiredHeightPt)")

    let proseSolve = await CoreTextSolver.solveAll(
        units: proseUnits,
        styleGroups: [
            StyleGroup(id: "sgProse1", unitIDs: ["p6x"], baseFontPt: 13),
            StyleGroup(id: "sgProse2", unitIDs: ["pFoot"], baseFontPt: 13)
        ],
        sourceImage: proseImg,
        erasedImage: proseImg,
        territoryMap: proseT,
        atomCutouts: [:],
        canvasSize: proseCanvas,
        enableElasticCanvas: true
    )
    precondition(!proseSolve.elasticSeams.isEmpty && proseSolve.elasticCanvasSize != nil)
    precondition(proseSolve.units[0].degradation == .elasticCanvas && proseSolve.units[0].verified,
                 "6x overflowing prose must resolve via verified .elasticCanvas, got \(proseSolve.units[0].degradation)")
    precondition(proseSolve.diagnostics.truncationCount == 0 && proseSolve.diagnostics.underMinScaleCount == 0)

    // 6d. ElasticCanvasPlanner bottom-right shadow non-smear check under column-scoped seam
    let shadowCanvas = CGSize(width: 400, height: 160)
    let shadowImg = renderM2TestCanvas(size: shadowCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: shadowCanvas))
        // Right-column card drop shadow fading at the very bottom rows (y=152..160)
        for dy in 0..<8 {
            let shade = CGFloat(0.96 - Double(dy) * 0.08)
            ctx.setFillColor(CGColor(red: shade, green: shade, blue: shade, alpha: 1))
            ctx.fill(CGRect(x: 220, y: 152 + dy, width: 150, height: 1))
        }
    }
    let shadowBuf = RGBA8Buffer(cgImage: shadowImg)!
    let colSeamShadow = ElasticCutSeam(id: "sShadow", axis: .horizontal, positionPt: 70, deltaPt: 30, spanRangePt: 0.0...190.0)
    let shadowSpliced = ElasticCanvasPlanner.applySeams([colSeamShadow], to: shadowBuf, units: [], canvasSize: shadowCanvas)
    let extendedPx = shadowSpliced.elasticBuffer.pixelRGB(x: 300, y: shadowSpliced.elasticBuffer.height - 2)
    precondition(extendedPx.r > 230 && extendedPx.g > 230 && extendedPx.b > 230,
                 "Bottom-right shadow must NOT smear vertically into extended rows, got \(extendedPx)")

    // 6e. Pairwise Overlap Guard guarantees overlapCount == 0 even if two unit quads physically overlap
    let ovCanvas = CGSize(width: 360, height: 140)
    let ovImg = renderM2TestCanvas(size: ovCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: ovCanvas))
        drawM2Text("Large Block", at: CGPoint(x: 24, y: 24), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawM2Text("Overlap", at: CGPoint(x: 40, y: 36), fontSize: 12, color: CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1), in: ctx)
    }
    let uLarge = LayoutUnit(
        id: "ovA", groupID: "g1", segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 20.0 / 360.0, y: 20.0 / 140.0, width: 160.0 / 360.0, height: 34.0 / 140.0)),
        source: "Large Block", translation: "较大区块", styleGroupID: "sgOvA", resolvedFontPt: 16
    )
    let uSmall = LayoutUnit(
        id: "ovB", groupID: "g2", segmentIDs: ["s2"],
        quad: Quad(topLeftRect: CGRect(x: 36.0 / 360.0, y: 32.0 / 140.0, width: 90.0 / 360.0, height: 22.0 / 140.0)),
        source: "Overlap", translation: "重叠项", styleGroupID: "sgOvB", resolvedFontPt: 12
    )
    let ovUnits = [uLarge, uSmall]
    let ovT = TerritoryMapBuilder.build(units: ovUnits, canvasSize: ovCanvas).territoryMap
    let ovSolve = await CoreTextSolver.solveAll(
        units: ovUnits,
        styleGroups: [
            StyleGroup(id: "sgOvA", unitIDs: ["ovA"], baseFontPt: 16),
            StyleGroup(id: "sgOvB", unitIDs: ["ovB"], baseFontPt: 12)
        ],
        sourceImage: ovImg,
        erasedImage: ovImg,
        territoryMap: ovT,
        atomCutouts: [:],
        canvasSize: ovCanvas,
        enableElasticCanvas: false
    )
    precondition(ovSolve.diagnostics.overlapCount == 0, "Pairwise overlap guard must guarantee overlapCount == 0, got \(ovSolve.diagnostics.overlapCount)")
    precondition(ovSolve.units[0].degradation == .inPlace && ovSolve.units[0].verified)
    precondition(ovSolve.units[1].degradation == .lens && !ovSolve.units[1].verified)

    // 6f. 1-px bright white diagonal gridline (#FFFFFF) on cream background (#F3EFE0) crossing dark text ("Museum")
    let creamCanvas = CGSize(width: 240, height: 120)
    let creamImg = renderM2TestCanvas(size: creamCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 243.0 / 255.0, green: 239.0 / 255.0, blue: 224.0 / 255.0, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: creamCanvas))
        // 1px bright white diagonal road crossing through the top edge of "Museum"
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: 20, y: 80))
        ctx.addLine(to: CGPoint(x: 220, y: 20))
        ctx.strokePath()
        drawM2Text("Museum", at: CGPoint(x: 82, y: 48), fontSize: 15, color: CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1), in: ctx)
    }
    let creamSrcBuf = RGBA8Buffer(cgImage: creamImg)!
    let uMuseum = LayoutUnit(
        id: "uMus", groupID: "gm", segmentIDs: ["sm"],
        quad: Quad(topLeftRect: CGRect(x: 78.0 / 240.0, y: 44.0 / 120.0, width: 78.0 / 240.0, height: 24.0 / 120.0)),
        source: "Museum", translation: "博物馆", styleGroupID: "sgMus", resolvedFontPt: 15
    )
    let creamInk = InkLayering.process(image: creamImg, units: [uMuseum], canvasSize: creamCanvas)
    precondition(creamInk.obstacleMutationCount == 0, "Bright white diagonal line must have 0 obstacle mutations, got \(creamInk.obstacleMutationCount)")
    var brightMutated = 0
    for py in 20..<85 {
        for px in 20..<220 {
            let orig = creamSrcBuf.pixelRGB(x: px, y: py)
            if orig.r >= 250 && orig.g >= 250 && orig.b >= 250 {
                let after = creamInk.erasedBuffer.pixelRGB(x: px, y: py)
                if orig.r != after.r || orig.g != after.g || orig.b != after.b {
                    brightMutated += 1
                }
            }
        }
    }
    precondition(brightMutated == 0, "1-px bright white diagonal line on cream background must preserve 100% pixels, mutated=\(brightMutated)")
}

// MARK: - Test Canvas Helpers

private func renderM2TestCanvas(size: CGSize, draw: (CGContext) -> Void) -> CGImage {
    let w = max(2, Int(size.width))
    let h = max(2, Int(size.height))
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info)!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    draw(ctx)
    return ctx.makeImage()!
}

private func drawM2Text(_ text: String, at point: CGPoint, fontSize: CGFloat, color: CGColor, in ctx: CGContext) {
    let font = CTFontCreateWithName("HelveticaNeue" as CFString, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrStr)
    ctx.saveGState()
    ctx.translateBy(x: point.x, y: point.y + fontSize)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}
