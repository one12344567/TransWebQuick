import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SpotTransCore
import Vision

public func checkV2EngineM1() async throws {
    try await checkV2Milestone1()
}

public func checkV2Milestone1() async throws {
    // 1. Homography 8-DOF + Affine Fast-Path & Image Rectify/Composite Round-Trip
    let canvas = CGSize(width: 400, height: 300)

    // 1a. Affine parallelogram fast-path (tilted -15 deg)
    let rad = -15.0 * Double.pi / 180.0
    let cosA = cos(rad), sinA = sin(rad)
    let wPt = 100.0, hPt = 24.0
    let origin = CGPoint(x: 120, y: 150)
    func rotPt(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(
            x: Double(origin.x) + x * cosA - y * sinA,
            y: Double(origin.y) + x * sinA + y * cosA
        )
    }
    let affSrc = [rotPt(0, 0), rotPt(wPt, 0), rotPt(wPt, hPt), rotPt(0, hPt)]
    let affDst = [CGPoint(x: 0, y: 0), CGPoint(x: wPt, y: 0), CGPoint(x: wPt, y: hPt), CGPoint(x: 0, y: hPt)]
    let hAffine = HomographySolver.solveHomography(src: affSrc, dst: affDst)!
    precondition(hAffine.isAffine, "Parallelogram quad should trigger 2x3 affine fast-path")
    let hAffineInv = hAffine.inverted()!
    for i in 0..<4 {
        let mapped = hAffine.apply(to: affSrc[i])
        let back = hAffineInv.apply(to: mapped)
        precondition(hypot(Double(mapped.x - affDst[i].x), Double(mapped.y - affDst[i].y)) < 1e-4)
        precondition(hypot(Double(back.x - affSrc[i].x), Double(back.y - affSrc[i].y)) < 1e-4)
    }

    // 1b. Non-affine perspective trapezoid homography
    let perspSrc = [
        CGPoint(x: 80, y: 60),
        CGPoint(x: 220, y: 72),
        CGPoint(x: 248, y: 138),
        CGPoint(x: 68, y: 126)
    ]
    let perspDst = [
        CGPoint(x: 0, y: 0),
        CGPoint(x: 140, y: 0),
        CGPoint(x: 140, y: 60),
        CGPoint(x: 0, y: 60)
    ]
    let hPersp = HomographySolver.solveHomography(src: perspSrc, dst: perspDst)!
    precondition(!hPersp.isAffine, "Trapezoid quad should use full 8-DOF homography")
    let hPerspInv = hPersp.inverted()!
    for i in 0..<4 {
        let mapped = hPersp.apply(to: perspSrc[i])
        let back = hPerspInv.apply(to: mapped)
        precondition(hypot(Double(mapped.x - perspDst[i].x), Double(mapped.y - perspDst[i].y)) < 1e-4)
        precondition(hypot(Double(back.x - perspSrc[i].x), Double(back.y - perspSrc[i].y)) < 1e-4)
    }

    // 1c. Patch rectify + inverse composite round-trip on tilted text
    let tiltedImg = renderTestCanvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))
        ctx.saveGState()
        ctx.translateBy(x: 180, y: 150)
        ctx.rotate(by: CGFloat(-18.0 * Double.pi / 180.0))
        drawText("Rectify", at: CGPoint(x: -36, y: -10), fontSize: 18, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        ctx.restoreGState()
    }
    let tiltedQuad = Quad(
        tl: CGPoint(x: rotPt(0, 0).x / canvas.width, y: rotPt(0, 0).y / canvas.height),
        tr: CGPoint(x: rotPt(wPt, 0).x / canvas.width, y: rotPt(wPt, 0).y / canvas.height),
        bl: CGPoint(x: rotPt(0, hPt).x / canvas.width, y: rotPt(0, hPt).y / canvas.height),
        br: CGPoint(x: rotPt(wPt, hPt).x / canvas.width, y: rotPt(wPt, hPt).y / canvas.height)
    )
    let srcBuf = RGBA8Buffer(cgImage: tiltedImg)!
    let patch = PatchRectifier.rectifyPatch(from: srcBuf, quad: tiltedQuad, canvasSize: canvas, paddingPt: 4.0)!
    var dstBuf = RGBA8Buffer(width: srcBuf.width, height: srcBuf.height)
    // Fill dstBuf with white and composite patch back
    for i in stride(from: 0, to: dstBuf.pixels.count, by: 4) {
        dstBuf.pixels[i] = 255; dstBuf.pixels[i + 1] = 255; dstBuf.pixels[i + 2] = 255; dstBuf.pixels[i + 3] = 255
    }
    PatchRectifier.compositePatch(patch, onto: &dstBuf, alphaBlend: false, contentOnly: true)
    precondition(patch.buffer.width > 10 && patch.buffer.height > 10)

    // 2. Tokenization & Fallback Interpolation + Ink-Gap Column Scan (Latin + CJK)
    let mixedLine = "Alpha 测试  Beta"
    let tokenRanges = LocalCoordinateSystem.tokenizeRanges(in: mixedLine)
    precondition(tokenRanges.count == 3, "Expected Latin + CJK + Latin tokens, got \(tokenRanges.count)")
    precondition(String(mixedLine[tokenRanges[0]]) == "Alpha")
    precondition(String(mixedLine[tokenRanges[1]]) == "测试")
    precondition(String(mixedLine[tokenRanges[2]]) == "Beta")

    let gapImage = renderTestCanvas(size: CGSize(width: 320, height: 80)) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 80))
        drawText("LeftCol", at: CGPoint(x: 20, y: 30), fontSize: 16, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1), in: ctx)
        drawText("RightCol", at: CGPoint(x: 190, y: 30), fontSize: 16, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1), in: ctx)
    }
    let gapBuf = RGBA8Buffer(cgImage: gapImage)!
    let twoColText = "LeftCol RightCol"
    let twoColRanges = LocalCoordinateSystem.tokenizeRanges(in: twoColText)
    let lineQuad = Quad(topLeftRect: CGRect(x: 18.0 / 320.0, y: 20.0 / 80.0, width: 250.0 / 320.0, height: 28.0 / 80.0))
    let fbQuads = LocalCoordinateSystem.fallbackTokenBoxes(
        rawString: twoColText,
        tokenRanges: twoColRanges,
        lineQuad: lineQuad,
        buffer: gapBuf,
        canvasSize: CGSize(width: 320, height: 80)
    )
    precondition(fbQuads.count == 2 && fbQuads[0].boundingRect.maxX < fbQuads[1].boundingRect.minX)

    // 3. Vertical 90° & 270° Crop Re-OCR Recovery
    let vertCanvas = CGSize(width: 240, height: 240)
    let vertImg = renderTestCanvas(size: vertCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: vertCanvas))
        // Draw vertical strip rotated -90 deg (reading bottom-to-top, like rocket STAGE or swimlane title)
        ctx.saveGState()
        ctx.translateBy(x: 50, y: 180)
        ctx.rotate(by: -CGFloat.pi / 2.0)
        drawText("STAGE", at: CGPoint(x: 0, y: -8), fontSize: 20, color: CGColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1), in: ctx)
        ctx.restoreGState()
    }
    let stripRect = CGRect(x: 24.0 / 240.0, y: 70.0 / 240.0, width: 52.0 / 240.0, height: 130.0 / 240.0)
    let recoveredVert = LocalCoordinateSystem.reOCRVerticalStrip(image: vertImg, topLeftNormRect: stripRect)
    precondition(recoveredVert != nil && recoveredVert!.text.uppercased().contains("STAGE"),
                 "Vertical strip 90/270 re-OCR should recover STAGE, got: \(recoveredVert?.text ?? "nil")")

    // 4. Candidate Graph Barriers (Gridline, Container, Code/Formula Isolation) & 3 Strict Validation Checks
    let tableImg = renderTestCanvas(size: CGSize(width: 400, height: 200)) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        // Horizontal rule between y=60 and y=64
        ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 60, width: 360, height: 2))
        // Vertical gridline at x=200
        ctx.fill(CGRect(x: 200, y: 20, width: 2, height: 160))
    }
    let tableBuf = RGBA8Buffer(cgImage: tableImg)!
    let gCanvas = CGSize(width: 400, height: 200)

    let s1 = WordSegment(id: "s1", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.12, width: 0.35, height: 0.10)), text: "Header row")
    let s2 = WordSegment(id: "s2", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.38, width: 0.35, height: 0.10)), text: "body line one")
    let s3 = WordSegment(id: "s3", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.52, width: 0.35, height: 0.10)), text: "body line two")
    let s4 = WordSegment(id: "s4", quad: Quad(topLeftRect: CGRect(x: 0.55, y: 0.38, width: 0.30, height: 0.10)), text: "right cell", containerID: "boxB")
    let s5 = WordSegment(id: "s5", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.72, width: 0.25, height: 0.10)), text: "grid_sample", isCodeIdentifier: true)

    let segs = [s1, s2, s3, s4, s5]
    let edges = UnitGrouper.buildCandidateGraph(segments: segs, documentHints: [], buffer: tableBuf, canvasSize: gCanvas)
    // s1 -> s2 is blocked by horizontal rule at y=60; s2 -> s3 is connected; s2 -> s4 blocked by vertical gridline & containerID; s5 is isolated code identifier
    precondition(edges.contains { ($0.a == "s2" && $0.b == "s3") || ($0.a == "s3" && $0.b == "s2") })
    precondition(!edges.contains { ($0.a == "s1" && $0.b == "s2") || ($0.a == "s2" && $0.b == "s1") })
    precondition(!edges.contains { ($0.a == "s2" && $0.b == "s4") || ($0.a == "s4" && $0.b == "s2") })
    precondition(!edges.contains { $0.a == "s5" || $0.b == "s5" })

    // 4a. Check 1: Missing ID rejected -> fallback
    let missingAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g1", segmentIDs: ["s1"]),
        AdjudicatedGroup(id: "g2", segmentIDs: ["s2", "s3"]),
        AdjudicatedGroup(id: "g3", segmentIDs: ["s4"])
    ])
    let resMissing = UnitGrouper.finalizeUnits(segments: segs, adjudication: missingAdj, buffer: tableBuf, canvasSize: gCanvas)
    precondition(resMissing.usedAdjudicationFallback && resMissing.units.count == 4)

    // 4b. Check 1: Duplicate ID rejected -> fallback
    let dupAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g1", segmentIDs: ["s1"]),
        AdjudicatedGroup(id: "g2", segmentIDs: ["s2", "s3"]),
        AdjudicatedGroup(id: "g3", segmentIDs: ["s3", "s4"]),
        AdjudicatedGroup(id: "g4", segmentIDs: ["s5"])
    ])
    let resDup = UnitGrouper.finalizeUnits(segments: segs, adjudication: dupAdj, buffer: tableBuf, canvasSize: gCanvas)
    precondition(resDup.usedAdjudicationFallback)

    // 4c. Check 2: Disconnected subgraph (merging s1 and s2 across horizontal rule) rejected -> fallback
    let discAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g1", segmentIDs: ["s1", "s2", "s3"]),
        AdjudicatedGroup(id: "g2", segmentIDs: ["s4"]),
        AdjudicatedGroup(id: "g3", segmentIDs: ["s5"])
    ])
    let resDisc = UnitGrouper.finalizeUnits(segments: segs, adjudication: discAdj, buffer: tableBuf, canvasSize: gCanvas)
    precondition(resDisc.usedAdjudicationFallback && resDisc.units.count == 4)

    // 4d. Valid connected grouping accepted
    let validAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g1", segmentIDs: ["s1"]),
        AdjudicatedGroup(id: "g2", segmentIDs: ["s2", "s3"], translation: "正文第一行和第二行"),
        AdjudicatedGroup(id: "g3", segmentIDs: ["s4"]),
        AdjudicatedGroup(id: "g4", segmentIDs: ["s5"])
    ])
    let resValid = UnitGrouper.finalizeUnits(segments: segs, adjudication: validAdj, buffer: tableBuf, canvasSize: gCanvas)
    precondition(!resValid.usedAdjudicationFallback && resValid.units.count == 4)
    precondition(resValid.units.first(where: { $0.segmentIDs.contains("s5") })?.degradation == .preserveOriginal)

    // 5. Atom Detection, Pixel Cutout, Placeholder Check (Check 3) & Raw LaTeX Leakage Guard
    let atomCanvas = CGSize(width: 420, height: 100)
    let atomImg = renderTestCanvas(size: atomCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: atomCanvas))
        drawText("Press", at: CGPoint(x: 20, y: 40), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawText("x_1", at: CGPoint(x: 80, y: 46), fontSize: 11, color: CGColor(red: 0.1, green: 0.1, blue: 0.8, alpha: 1), in: ctx)
        drawText("now", at: CGPoint(x: 115, y: 40), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
    }
    let atomBuf = RGBA8Buffer(cgImage: atomImg)!
    let aSeg1 = WordSegment(id: "a1", quad: Quad(topLeftRect: CGRect(x: 20.0 / 420.0, y: 36.0 / 100.0, width: 52.0 / 420.0, height: 22.0 / 100.0)), text: "Press", confidence: 0.96, fontPt: 16)
    let aSeg2 = WordSegment(id: "a2", quad: Quad(topLeftRect: CGRect(x: 78.0 / 420.0, y: 32.0 / 100.0, width: 28.0 / 420.0, height: 14.0 / 100.0)), text: "x_1", confidence: 0.52, fontPt: 10)
    let aSeg3 = WordSegment(id: "a3", quad: Quad(topLeftRect: CGRect(x: 114.0 / 420.0, y: 36.0 / 100.0, width: 42.0 / 420.0, height: 22.0 / 100.0)), text: "now", confidence: 0.95, fontPt: 16)

    let atomOutcome = AtomDetector.detectAndCutout(segments: [aSeg1, aSeg2, aSeg3], buffer: atomBuf, canvasSize: atomCanvas)
    precondition(atomOutcome.atoms.count == 1)
    precondition(atomOutcome.sourceWithPlaceholders.contains("⟦A0⟧"))
    precondition(atomOutcome.cutouts["A0"] != nil && atomOutcome.cutouts["A0"]!.width > 0)
    precondition(!atomOutcome.shouldPreserveOriginal)

    let goodPh = AtomDetector.validatePlaceholders(in: "现在按 ⟦A0⟧", expectedAtoms: atomOutcome.atoms)
    precondition(goodPh.isValid)
    let missingPh = AtomDetector.validatePlaceholders(in: "现在按", expectedAtoms: atomOutcome.atoms)
    precondition(!missingPh.isValid && missingPh.missingAtomIDs == ["A0"])
    let latexPh = AtomDetector.validatePlaceholders(in: "现在按 ⟦A0⟧ $\\frac{a}{b}$", expectedAtoms: atomOutcome.atoms)
    precondition(!latexPh.isValid && latexPh.hasRawLatexLeakage)

    // >50% ambiguous line -> .preserveOriginal via Check 3 & finalizeUnits
    let ambSeg1 = WordSegment(id: "m1", quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.4, width: 0.70, height: 0.14)), text: "f(x)=α+β", confidence: 0.48, fontPt: 14, isStandaloneFormula: false)
    let ambSeg2 = WordSegment(id: "m2", quad: Quad(topLeftRect: CGRect(x: 0.77, y: 0.4, width: 0.15, height: 0.14)), text: "end", confidence: 0.95, fontPt: 14)
    let ambResult = UnitGrouper.finalizeUnits(
        segments: [ambSeg1, ambSeg2],
        adjudication: GroupingAdjudicationResult(groups: [AdjudicatedGroup(id: "g1", segmentIDs: ["m1", "m2"])]),
        buffer: atomBuf,
        canvasSize: atomCanvas
    )
    precondition(ambResult.units.first?.degradation == .preserveOriginal, ">50% ambiguous atom line must preserve original")

    // Check 3: broken atom translation cleared on finalizeUnits
    let badTransAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g1", segmentIDs: ["a1", "a2", "a3"], translation: "丢失占位的译文")
    ])
    let badTransRes = UnitGrouper.finalizeUnits(segments: [aSeg1, aSeg2, aSeg3], adjudication: badTransAdj, buffer: atomBuf, canvasSize: atomCanvas)
    precondition(!badTransRes.usedAdjudicationFallback)
    precondition(badTransRes.units.first?.translation == nil, "Check 3 must reject translation with missing atom placeholder")

    // 6. Table Header Column Alignment + Live RecognizeDocumentsRequest on case02-math-paper-twocol.png
    var hdrSegments = [
        WordSegment(id: "h1", quad: Quad(topLeftRect: CGRect(x: 0.10, y: 0.10, width: 0.80, height: 0.08)), text: "Method Score Speed"),
        WordSegment(id: "d1", quad: Quad(topLeftRect: CGRect(x: 0.10, y: 0.25, width: 0.22, height: 0.08)), text: "Ours"),
        WordSegment(id: "d2", quad: Quad(topLeftRect: CGRect(x: 0.40, y: 0.25, width: 0.20, height: 0.08)), text: "94.2"),
        WordSegment(id: "d3", quad: Quad(topLeftRect: CGRect(x: 0.70, y: 0.25, width: 0.20, height: 0.08)), text: "12ms")
    ]
    let cells = [
        DocumentStructureVoter.VisionTableCellBox(row: 1, col: 0, rect: CGRect(x: 0.08, y: 0.22, width: 0.26, height: 0.14)),
        DocumentStructureVoter.VisionTableCellBox(row: 1, col: 1, rect: CGRect(x: 0.37, y: 0.22, width: 0.26, height: 0.14)),
        DocumentStructureVoter.VisionTableCellBox(row: 1, col: 2, rect: CGRect(x: 0.67, y: 0.22, width: 0.26, height: 0.14))
    ]
    let tableAlign = DocumentStructureVoter.alignTableHeaderColumns(
        tableID: "t1",
        tableRect: CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.40),
        visionCells: cells,
        segments: &hdrSegments,
        canvasSize: CGSize(width: 500, height: 200)
    )
    precondition(tableAlign.summary.headerCols == 3 && tableAlign.summary.dataCols == 3,
                 "Merged header should split/align to match dataCols=3, got header=\(tableAlign.summary.headerCols)")

    // Live macOS 26+ RecognizeDocumentsRequest check on case02-math-paper-twocol.png
    if #available(macOS 26.0, *), let case02URL = findCase02FixtureURL(),
       let img = loadPNG(url: case02URL) {
        let size = CGSize(width: img.width, height: img.height)
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
        let obs = req.results ?? []
        let segs02 = await LocalCoordinateSystem.extractWordSegments(
            from: img,
            canvasSize: size,
            observations: obs,
            enableVerticalRecovery: false
        )
        let docAnalysis = await DocumentStructureVoter.analyze(image: img, segments: segs02, canvasSize: size)
        precondition(docAnalysis.paragraphCount > 0, "Expected paragraphs on case02")
        precondition(docAnalysis.tableCount >= 1, "Expected at least 1 table on case02")
        precondition(docAnalysis.tableHeaderCols == docAnalysis.tableDataCols,
                     "Table header cols (\(docAnalysis.tableHeaderCols)) must equal data cols (\(docAnalysis.tableDataCols))")
        print("V2 M1 live RecognizeDocumentsRequest case02: paragraphs=\(docAnalysis.paragraphCount), tables=\(docAnalysis.tableCount), headerCols=\(docAnalysis.tableHeaderCols), dataCols=\(docAnalysis.tableDataCols)")
    }

    // 7. Targeted Regression Checks:
    // 7a. Justified prose line with 8-12pt word gaps & subtle luminance variance must NOT shatter
    let proseCanvas = CGSize(width: 680, height: 80)
    let proseImg = renderTestCanvas(size: proseCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: proseCanvas))
        let darkInk = CGColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1)
        let softInk = CGColor(red: 0.28, green: 0.28, blue: 0.30, alpha: 1)
        // Draw justified-style prose words with exact 10pt gaps and subtle achromatic luminance shifts
        let words: [(String, CGColor)] = [
            ("Representations", darkInk),
            ("for", softInk),
            ("detection", darkInk),
            ("from", softInk),
            ("different", darkInk),
            ("features", darkInk)
        ]
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, 14, nil)
        var cursorX: CGFloat = 24
        for (w, col) in words {
            drawText(w, at: CGPoint(x: cursorX, y: 28), fontSize: 14, color: col, in: ctx)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: w, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            cursorX += CGFloat(width) + 10.0
        }
    }
    let proseReq = VNRecognizeTextRequest()
    proseReq.recognitionLevel = .accurate
    try VNImageRequestHandler(cgImage: proseImg, options: [:]).perform([proseReq])
    let proseSegs = await LocalCoordinateSystem.extractWordSegments(
        from: proseImg,
        canvasSize: proseCanvas,
        observations: proseReq.results ?? [],
        enableVerticalRecovery: false
    )
    precondition(proseSegs.count == 1,
                 "Justified prose line with 8-12pt word gaps and achromatic AA luminance variance must remain 1 segment, got \(proseSegs.count): \(proseSegs.map(\.text))")

    // 7b. Tilted short axis labels ("Grove Hill", "Jetty Knoll", "Bay") split & get accurate angles (<= 2 deg)
    let axisCanvas = CGSize(width: 560, height: 180)
    let axisSpecs: [(label: String, cx: Double, cy: Double, angleDeg: Double)] = [
        ("Bay", 70, 90, -30.0),
        ("Grove", 185, 88, 4.0),
        ("Hill", 252, 92, 8.0),
        ("Jetty", 355, 88, 24.0),
        ("Knoll", 442, 94, 30.0)
    ]
    let axisImg = renderTestCanvas(size: axisCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: axisCanvas))
        let ink = CGColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1)
        for spec in axisSpecs {
            ctx.saveGState()
            ctx.translateBy(x: spec.cx, y: spec.cy)
            ctx.rotate(by: CGFloat(spec.angleDeg * Double.pi / 180.0))
            drawText(spec.label, at: CGPoint(x: -20, y: -9), fontSize: 15, color: ink, in: ctx)
            ctx.restoreGState()
        }
    }
    let axisReq = VNRecognizeTextRequest()
    axisReq.recognitionLevel = .accurate
    try VNImageRequestHandler(cgImage: axisImg, options: [:]).perform([axisReq])
    let axisSegs = await LocalCoordinateSystem.extractWordSegments(
        from: axisImg,
        canvasSize: axisCanvas,
        observations: axisReq.results ?? [],
        enableVerticalRecovery: false
    )
    for spec in axisSpecs {
        guard let seg = axisSegs.first(where: { $0.text.localizedCaseInsensitiveContains(spec.label) }) else {
            preconditionFailure("Expected tilted axis segment '\(spec.label)' to be extracted, got: \(axisSegs.map(\.text))")
        }
        precondition(!seg.text.contains(" "),
                     "Tilted axis label '\(spec.label)' must not stay merged with neighbor: '\(seg.text)'")
        let err = abs(seg.angleDeg - spec.angleDeg)
        precondition(err <= 2.0,
                     "Tilted axis '\(spec.label)' angleDeg=\(seg.angleDeg) must be within 2° of \(spec.angleDeg) (err=\(err))")
    }

    // 7c. Table with spanning banner row above a 4-column header row aligns headerCols == dataCols == 4
    var bannerSegments = [
        WordSegment(id: "b0", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.06, width: 0.25, height: 0.06)), text: "Services Overview", fontPt: 16, isBold: true),
        WordSegment(id: "h0", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.18, width: 0.16, height: 0.05)), text: "Service", fontPt: 12),
        WordSegment(id: "h1", quad: Quad(topLeftRect: CGRect(x: 0.30, y: 0.18, width: 0.16, height: 0.05)), text: "Region", fontPt: 12),
        WordSegment(id: "h2", quad: Quad(topLeftRect: CGRect(x: 0.54, y: 0.18, width: 0.16, height: 0.05)), text: "Status", fontPt: 12),
        WordSegment(id: "h3", quad: Quad(topLeftRect: CGRect(x: 0.78, y: 0.18, width: 0.16, height: 0.05)), text: "Latency", fontPt: 12),
        WordSegment(id: "d0", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.32, width: 0.16, height: 0.05)), text: "auth-proxy", fontPt: 12),
        WordSegment(id: "d1", quad: Quad(topLeftRect: CGRect(x: 0.30, y: 0.32, width: 0.16, height: 0.05)), text: "us-west-2a", fontPt: 12),
        WordSegment(id: "d2", quad: Quad(topLeftRect: CGRect(x: 0.54, y: 0.32, width: 0.16, height: 0.05)), text: "Healthy", fontPt: 12),
        WordSegment(id: "d3", quad: Quad(topLeftRect: CGRect(x: 0.78, y: 0.32, width: 0.14, height: 0.05)), text: "12 ms", fontPt: 12)
    ]
    let bannerCells: [DocumentStructureVoter.VisionTableCellBox] = [
        .init(row: 0, col: 0, colSpan: 4, rect: CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.09)),
        .init(row: 1, col: 0, rect: CGRect(x: 0.05, y: 0.16, width: 0.22, height: 0.10)),
        .init(row: 1, col: 1, rect: CGRect(x: 0.28, y: 0.16, width: 0.22, height: 0.10)),
        .init(row: 1, col: 2, rect: CGRect(x: 0.52, y: 0.16, width: 0.22, height: 0.10)),
        .init(row: 1, col: 3, rect: CGRect(x: 0.76, y: 0.16, width: 0.20, height: 0.10)),
        .init(row: 2, col: 0, rect: CGRect(x: 0.05, y: 0.29, width: 0.22, height: 0.10)),
        .init(row: 2, col: 1, rect: CGRect(x: 0.28, y: 0.29, width: 0.22, height: 0.10)),
        .init(row: 2, col: 2, rect: CGRect(x: 0.52, y: 0.29, width: 0.22, height: 0.10)),
        .init(row: 2, col: 3, rect: CGRect(x: 0.76, y: 0.29, width: 0.20, height: 0.10))
    ]
    let bannerAlign = DocumentStructureVoter.alignTableHeaderColumns(
        tableID: "t_banner",
        tableRect: CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.40),
        visionCells: bannerCells,
        segments: &bannerSegments,
        canvasSize: CGSize(width: 600, height: 240)
    )
    precondition(bannerAlign.summary.headerCols == 4 && bannerAlign.summary.dataCols == 4,
                 "Spanning banner above 4-column header must align headerCols=4, dataCols=4, got \(bannerAlign.summary.headerCols)/\(bannerAlign.summary.dataCols)")

    // 7d. No-Swallowing Pass merges mid-paragraph swallowed word into enclosing paragraph
    let swCanvas = CGSize(width: 500, height: 200)
    let pLine1 = WordSegment(id: "sw1", quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.10, width: 0.80, height: 0.08)), text: "We extract multi-scale", fontPt: 12)
    let pLeft2 = WordSegment(id: "sw2", quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.22, width: 0.28, height: 0.08)), text: "features", fontPt: 12)
    let pRight2 = WordSegment(id: "sw3", quad: Quad(topLeftRect: CGRect(x: 0.36, y: 0.22, width: 0.49, height: 0.08)), text: "from different layers.", fontPt: 12)
    let swallowAdj = GroupingAdjudicationResult(groups: [
        AdjudicatedGroup(id: "g_para", segmentIDs: ["sw1", "sw3"]),
        AdjudicatedGroup(id: "g_orphan", segmentIDs: ["sw2"])
    ])
    let swallowRes = UnitGrouper.finalizeUnits(
        segments: [pLine1, pLeft2, pRight2],
        adjudication: swallowAdj,
        canvasSize: swCanvas
    )
    precondition(swallowRes.units.count == 1 && swallowRes.units[0].segmentIDs == ["sw1", "sw2", "sw3"],
                 "No-Swallowing Pass must merge swallowed mid-paragraph fragment into enclosing unit in row/left-to-right order, got units=\(swallowRes.units.map(\.segmentIDs))")

    // 7e. 2-column settings modal box with single-cell row 0 aligns headerCols == dataCols == 2
    var modalSegs = [
        WordSegment(id: "m0", quad: Quad(topLeftRect: CGRect(x: 0.06, y: 0.06, width: 0.24, height: 0.06)), text: "Sending Policy", fontPt: 13),
        WordSegment(id: "m1a", quad: Quad(topLeftRect: CGRect(x: 0.06, y: 0.20, width: 0.26, height: 0.06)), text: "Default Mode:", fontPt: 12),
        WordSegment(id: "m1b", quad: Quad(topLeftRect: CGRect(x: 0.72, y: 0.20, width: 0.22, height: 0.06)), text: "Local Only", fontPt: 12),
        WordSegment(id: "m2a", quad: Quad(topLeftRect: CGRect(x: 0.06, y: 0.34, width: 0.26, height: 0.06)), text: "Text Policy:", fontPt: 12),
        WordSegment(id: "m2b", quad: Quad(topLeftRect: CGRect(x: 0.72, y: 0.34, width: 0.22, height: 0.06)), text: "Allow Text", fontPt: 12)
    ]
    let modalCells: [DocumentStructureVoter.VisionTableCellBox] = [
        .init(row: 0, col: 0, colSpan: 1, rect: CGRect(x: 0.05, y: 0.05, width: 0.30, height: 0.08)),
        .init(row: 1, col: 0, colSpan: 1, rect: CGRect(x: 0.05, y: 0.18, width: 0.35, height: 0.10)),
        .init(row: 1, col: 1, colSpan: 1, rect: CGRect(x: 0.70, y: 0.18, width: 0.25, height: 0.10)),
        .init(row: 2, col: 0, colSpan: 1, rect: CGRect(x: 0.05, y: 0.32, width: 0.35, height: 0.10)),
        .init(row: 2, col: 1, colSpan: 1, rect: CGRect(x: 0.70, y: 0.32, width: 0.25, height: 0.10))
    ]
    let modalAlign = DocumentStructureVoter.alignTableHeaderColumns(
        tableID: "t_modal",
        tableRect: CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.42),
        visionCells: modalCells,
        segments: &modalSegs,
        canvasSize: CGSize(width: 600, height: 240)
    )
    precondition(modalAlign.summary.headerCols == 2 && modalAlign.summary.dataCols == 2,
                 "Single-cell row 0 above 2-col row 1 must align headerCols=2, dataCols=2, got \(modalAlign.summary.headerCols)/\(modalAlign.summary.dataCols)")

    print("V2 Milestone 1 checks passed: homography, segment splitting, vertical OCR, candidate barriers, 3 validation checks, atom cutouts, Vision document structure")
}

// MARK: - Test Image Helpers

private func renderTestCanvas(size: CGSize, draw: (CGContext) -> Void) -> CGImage {
    let w = max(2, Int(size.width))
    let h = max(2, Int(size.height))
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info)!
    // Flip to top-left coordinate system matching canvas points
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    draw(ctx)
    return ctx.makeImage()!
}

private func drawText(_ text: String, at point: CGPoint, fontSize: CGFloat, color: CGColor, in ctx: CGContext) {
    let font = CTFontCreateWithName("HelveticaNeue" as CFString, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]
    let attrStr = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrStr)
    ctx.saveGState()
    // Un-flip for CTLineDraw
    ctx.translateBy(x: point.x, y: point.y + fontSize)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

private func findCase02FixtureURL() -> URL? {
    let candidates = [
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/visual-suite/case02-math-paper-twocol.png"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/visual-suite/case02-math-paper-twocol.png"),
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SpotTransCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // native
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("fixtures/visual-suite/case02-math-paper-twocol.png")
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
}

private func loadPNG(url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}
