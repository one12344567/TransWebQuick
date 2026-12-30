import CoreGraphics
import CoreText
import Foundation
import SpotTransCore

// MARK: - Deterministic Mock Backend for V2 Integration Checks

private final class IntegrationMockBackend: V2TextTranslationBackend, Sendable {
    let mapping: [String: String]

    init(mapping: [String: String]) {
        self.mapping = mapping
    }

    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        _ = policy; _ = effectiveTarget; _ = sceneLabels; _ = image
        var result: [String: String] = [:]
        for u in units {
            let trimmed = u.source.trimmingCharacters(in: .whitespacesAndNewlines)
            var candidate: String
            if let exact = mapping[trimmed] {
                candidate = exact
            } else if let match = mapping.first(where: { trimmed.localizedCaseInsensitiveContains($0.key) }) {
                candidate = match.value
            } else if !u.atoms.isEmpty {
                let ph = u.atoms.map(\.placeholder).joined(separator: " ")
                candidate = "译文 \(ph)"
            } else {
                candidate = "已翻译"
            }
            for atom in u.atoms where !candidate.contains(atom.placeholder) {
                candidate += " \(atom.placeholder)"
            }
            result[u.id] = candidate
            await onGroupPartial(u.groupID, [u.id: candidate])
        }
        return result
    }
}

// MARK: - Integration Entrypoint

public func checkV2Integration() async throws {
    try await checkDualColumnAcademicPaperAndTableAlignment()
    try await checkDarkGradientUIAndGridlineProtection()
    try await checkElasticSeamAndLensDegradation()
    try checkSceneIRLegacyRoundTripAndCodableDefaults()
    print("V2 Integration checks passed: dual-column academic paper + table header alignment, dark/gradient UI obstacle protection, elastic cut seam + lens degradation + scale floor, SceneIR->LegacyDocument round-trip & mode Codable defaults")
}

// MARK: - 1. Dual-Column Academic Paper + Inline Math + Table Header Column Alignment

private func checkDualColumnAcademicPaperAndTableAlignment() async throws {
    let canvas = CGSize(width: 780, height: 420)
    let img = renderV2Canvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))

        // Left column: prose with inline math symbol + standalone formula + second prose block
        drawV2Text("Key assumption: under bounded curvature,", at: CGPoint(x: 32, y: 36), fontSize: 13, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("parameter drift satisfies α ≤ 0.05 across steps.", at: CGPoint(x: 32, y: 56), fontSize: 13, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("w_i = exp(-beta * d_i^2)", at: CGPoint(x: 90, y: 120), fontSize: 14, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("This formulation prevents weight collapse.", at: CGPoint(x: 32, y: 184), fontSize: 13, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)

        // Right column: 4-column table with top/mid/bottom rules
        ctx.setFillColor(CGColor(red: 0.15, green: 0.16, blue: 0.20, alpha: 1))
        ctx.fill(CGRect(x: 410, y: 36, width: 320, height: 2))
        ctx.fill(CGRect(x: 410, y: 70, width: 320, height: 1.5))
        ctx.fill(CGRect(x: 410, y: 148, width: 320, height: 2))

        // Merged header visually spanning 4 columns
        drawV2Text("Estimator", at: CGPoint(x: 418, y: 46), fontSize: 12, bold: true, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("Bias", at: CGPoint(x: 528, y: 46), fontSize: 12, bold: true, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("Error", at: CGPoint(x: 598, y: 46), fontSize: 12, bold: true, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("Rank", at: CGPoint(x: 668, y: 46), fontSize: 12, bold: true, color: CGColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1), in: ctx)

        // Row 1
        drawV2Text("Uniform", at: CGPoint(x: 418, y: 84), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("-0.07", at: CGPoint(x: 528, y: 84), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("0.312", at: CGPoint(x: 598, y: 84), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("3", at: CGPoint(x: 676, y: 84), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)

        // Row 2
        drawV2Text("Adaptive", at: CGPoint(x: 418, y: 114), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("+0.02", at: CGPoint(x: 528, y: 114), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("0.214", at: CGPoint(x: 598, y: 114), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
        drawV2Text("1", at: CGPoint(x: 676, y: 114), fontSize: 12, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
    }

    let cw = Double(canvas.width)
    let ch = Double(canvas.height)
    func q(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Quad {
        Quad(topLeftRect: CGRect(x: x / cw, y: y / ch, width: w / cw, height: h / ch))
    }

    var segments: [WordSegment] = [
        WordSegment(id: "s1", quad: q(32, 34, 320, 20), text: "Key assumption: under bounded curvature,", fontPt: 13, containerID: "col_left"),
        WordSegment(id: "s2", quad: q(32, 54, 320, 20), text: "parameter drift satisfies α ≤ 0.05 across steps.", fontPt: 13, containerID: "col_left"),
        WordSegment(id: "s3", quad: q(88, 118, 200, 22), text: "w_i = exp(-beta * d_i^2)", fontPt: 14, isStandaloneFormula: true, containerID: "col_left"),
        WordSegment(id: "s4", quad: q(32, 182, 320, 20), text: "This formulation prevents weight collapse.", fontPt: 13, containerID: "col_left"),

        // Merged header segment mimicking Case 02 OCR merger failure
        WordSegment(id: "hMerged", quad: q(416, 44, 286, 20), text: "Estimator Bias Error Rank", fontPt: 12, isBold: true, containerID: "table_1"),

        // Data row 1
        WordSegment(id: "d10", quad: q(414, 82, 92, 18), text: "Uniform", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d11", quad: q(524, 82, 56, 18), text: "-0.07", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d12", quad: q(594, 82, 56, 18), text: "0.312", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d13", quad: q(664, 82, 42, 18), text: "3", fontPt: 12, containerID: "table_1"),

        // Data row 2
        WordSegment(id: "d20", quad: q(414, 112, 92, 18), text: "Adaptive", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d21", quad: q(524, 112, 56, 18), text: "+0.02", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d22", quad: q(594, 112, 56, 18), text: "0.214", fontPt: 12, containerID: "table_1"),
        WordSegment(id: "d23", quad: q(664, 112, 42, 18), text: "1", fontPt: 12, containerID: "table_1")
    ]

    let visionCells: [DocumentStructureVoter.VisionTableCellBox] = [
        .init(row: 0, col: 0, colSpan: 4, rect: CGRect(x: 410 / cw, y: 40 / ch, width: 320 / cw, height: 28 / ch)),
        .init(row: 1, col: 0, rect: CGRect(x: 412 / cw, y: 80 / ch, width: 100 / cw, height: 22 / ch)),
        .init(row: 1, col: 1, rect: CGRect(x: 522 / cw, y: 80 / ch, width: 60 / cw, height: 22 / ch)),
        .init(row: 1, col: 2, rect: CGRect(x: 592 / cw, y: 80 / ch, width: 60 / cw, height: 22 / ch)),
        .init(row: 1, col: 3, rect: CGRect(x: 662 / cw, y: 80 / ch, width: 58 / cw, height: 22 / ch)),
        .init(row: 2, col: 0, rect: CGRect(x: 412 / cw, y: 110 / ch, width: 100 / cw, height: 22 / ch)),
        .init(row: 2, col: 1, rect: CGRect(x: 522 / cw, y: 110 / ch, width: 60 / cw, height: 22 / ch)),
        .init(row: 2, col: 2, rect: CGRect(x: 592 / cw, y: 110 / ch, width: 60 / cw, height: 22 / ch)),
        .init(row: 2, col: 3, rect: CGRect(x: 662 / cw, y: 110 / ch, width: 58 / cw, height: 22 / ch))
    ]

    let buf = RGBA8Buffer(cgImage: img)!
    let aligned = DocumentStructureVoter.alignTableHeaderColumns(
        tableID: "table_1",
        tableRect: CGRect(x: 410 / cw, y: 36 / ch, width: 320 / cw, height: 112 / ch),
        visionCells: visionCells,
        segments: &segments,
        buffer: buf,
        canvasSize: canvas
    )
    precondition(aligned.summary.headerCols == 4 && aligned.summary.dataCols == 4,
                 "Expected merged 4-column table header to split into 4 aligned header cols, got header=\(aligned.summary.headerCols), data=\(aligned.summary.dataCols)")

    let docAnalysis = DocumentStructureAnalysis(
        hints: [
            DocumentHint(id: "p1", kind: .paragraph, quad: q(32, 34, 320, 42), segmentIDs: ["s1", "s2"]),
            DocumentHint(id: "p2", kind: .paragraph, quad: q(32, 182, 320, 22), segmentIDs: ["s4"]),
            DocumentHint(id: "table_1", kind: .table, quad: q(410, 36, 336, 112), segmentIDs: aligned.tableSegmentIDs)
        ] + aligned.cellHints,
        segments: segments,
        tableHeaderCols: aligned.summary.headerCols,
        tableDataCols: aligned.summary.dataCols,
        tableAlignments: [aligned.summary],
        paragraphCount: 2,
        tableCount: 1,
        listCount: 0,
        isDocumentLike: true
    )

    let mockBackend = IntegrationMockBackend(mapping: [
        "Key assumption": "关键假设：在有界曲率下，参数漂移在各步满足 ⟦A0⟧。",
        "This formulation prevents weight collapse.": "该公式可防止权重崩溃。",
        "Estimator": "估计量",
        "Bias": "偏差",
        "Error": "误差",
        "Rank": "排名",
        "Uniform": "均匀",
        "Adaptive": "自适应",
        "-0.07": "-0.07",
        "0.312": "0.312",
        "3": "3",
        "+0.02": "+0.02",
        "0.214": "0.214",
        "1": "1"
    ])

    let result = try await V2PipelineEngine.runPrepared(
        srgbImage: img,
        canvasSize: canvas,
        docAnalysis: docAnalysis,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        enableElasticCanvas: true,
        backends: V2PipelineBackends(
            appleTranslation: mockBackend,
            appleFoundationTranslation: mockBackend
        )
    )

    let diag = result.scene.diagnostics
    precondition(diag.tableHeaderCols == diag.tableDataCols && diag.tableHeaderCols == 4,
                 "tableHeaderCols (\(diag.tableHeaderCols)) must equal tableDataCols (\(diag.tableDataCols)) == 4")
    precondition(diag.proseCallouts == 0, "proseCallouts must be 0, got \(diag.proseCallouts)")
    precondition(diag.tableCallouts == 0, "tableCallouts must be 0, got \(diag.tableCallouts)")
    precondition(diag.crossContainerOverlaps == 0, "crossContainerOverlaps must be 0, got \(diag.crossContainerOverlaps)")
    precondition(diag.rawLatexLeakage == 0, "rawLatexLeakage must be 0, got \(diag.rawLatexLeakage)")
    precondition(diag.halfErasedParagraphs == 0, "halfErasedParagraphs must be 0, got \(diag.halfErasedParagraphs)")
    precondition(diag.lostAtomCount == 0, "lostAtomCount must be 0, got \(diag.lostAtomCount)")
    precondition(diag.underMinScaleCount == 0, "underMinScaleCount must be 0, got \(diag.underMinScaleCount)")
    precondition(diag.obstacleMutationCount == 0, "Table horizontal rules must stay unmutated")

    // Standalone formula unit must preserve original visual
    let formulaUnits = result.scene.units.filter(\.isStandaloneFormulaOrCode)
    precondition(!formulaUnits.isEmpty && formulaUnits.allSatisfy { $0.degradation == .preserveOriginal },
                 "Standalone formula must stay preserveOriginal")

    // Also run full OCR end-to-end V2PipelineEngine.run on the rendered academic page
    let e2eBackend = IntegrationMockBackend(mapping: [
        "Key assumption": "关键假设：在有界曲率下，",
        "parameter drift": "参数漂移保持稳定。",
        "This formulation": "该公式防止权重崩溃。",
        "Estimator": "估计量",
        "Bias": "偏差",
        "Error": "误差",
        "Rank": "排名",
        "Uniform": "均匀",
        "Adaptive": "自适应"
    ])
    let ocrResult = try await V2PipelineEngine.run(
        image: img,
        canvasSize: canvas,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        enableElasticCanvas: true,
        backends: V2PipelineBackends(
            appleTranslation: e2eBackend,
            appleFoundationTranslation: e2eBackend
        )
    )
    let ocrDiag = ocrResult.scene.diagnostics
    precondition(ocrDiag.proseCallouts == 0 && ocrDiag.tableCallouts == 0,
                 "OCR diag callouts: prose=\(ocrDiag.proseCallouts) table=\(ocrDiag.tableCallouts)")
    precondition(ocrDiag.crossContainerOverlaps == 0 && ocrDiag.rawLatexLeakage == 0 && ocrDiag.halfErasedParagraphs == 0,
                 "OCR diag failed: crossOverlap=\(ocrDiag.crossContainerOverlaps), rawLatex=\(ocrDiag.rawLatexLeakage), halfErased=\(ocrDiag.halfErasedParagraphs), units=\(ocrResult.scene.units.map { "\($0.id):[\($0.source)]->[\($0.translation ?? "nil")](\($0.degradation),\($0.containerID ?? "nil"))" })")
    precondition(ocrResult.assets.renderedOverlayImage != nil)
}

// MARK: - 2. Dark / Gradient UI (Light-on-Dark + Gridlines -> obstacleMutationCount == 0)

private func checkDarkGradientUIAndGridlineProtection() async throws {
    let canvas = CGSize(width: 560, height: 260)
    let img = renderV2Canvas(size: canvas) { ctx in
        // Dark IDE body
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))

        // Purple/indigo linear gradient banner at top
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colors = [
            CGColor(red: 0.18, green: 0.09, blue: 0.44, alpha: 1),
            CGColor(red: 0.44, green: 0.18, blue: 0.68, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 16, y: 16, width: 528, height: 84))
            ctx.drawLinearGradient(grad, start: CGPoint(x: 16, y: 16), end: CGPoint(x: 544, y: 100), options: [])
            ctx.restoreGState()
        }

        // Light-on-dark gradient text
        drawV2Text("Cluster Health Overview", at: CGPoint(x: 34, y: 34), fontSize: 18, bold: true, color: CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1), in: ctx)

        // Crisp 2px gridlines / divider borders in dark panel crossing & framing text
        ctx.setFillColor(CGColor(red: 0.25, green: 0.30, blue: 0.40, alpha: 1))
        ctx.fill(CGRect(x: 20, y: 146, width: 520, height: 2))
        ctx.fill(CGRect(x: 260, y: 112, width: 2, height: 132))

        drawV2Text("Active Nodes", at: CGPoint(x: 34, y: 122), fontSize: 14, color: CGColor(red: 0.90, green: 0.93, blue: 0.98, alpha: 1), in: ctx)
        drawV2Text("Build Output", at: CGPoint(x: 280, y: 122), fontSize: 14, color: CGColor(red: 0.90, green: 0.93, blue: 0.98, alpha: 1), in: ctx)
        drawV2Text("All checks healthy", at: CGPoint(x: 34, y: 168), fontSize: 14, color: CGColor(red: 0.90, green: 0.93, blue: 0.98, alpha: 1), in: ctx)
    }

    let cw = Double(canvas.width)
    let ch = Double(canvas.height)
    let segments = [
        WordSegment(id: "d1", quad: Quad(topLeftRect: CGRect(x: 30 / cw, y: 30 / ch, width: 250 / cw, height: 30 / ch)), text: "Cluster Health Overview", fontPt: 18, fgHex: "#FAFAFF", bgHex: "#3A1F70", isBold: true),
        WordSegment(id: "d2", quad: Quad(topLeftRect: CGRect(x: 30 / cw, y: 118 / ch, width: 130 / cw, height: 24 / ch)), text: "Active Nodes", fontPt: 14, fgHex: "#E6EDF9", bgHex: "#14171F"),
        WordSegment(id: "d3", quad: Quad(topLeftRect: CGRect(x: 276 / cw, y: 118 / ch, width: 120 / cw, height: 24 / ch)), text: "Build Output", fontPt: 14, fgHex: "#E6EDF9", bgHex: "#14171F"),
        WordSegment(id: "d4", quad: Quad(topLeftRect: CGRect(x: 30 / cw, y: 164 / ch, width: 165 / cw, height: 24 / ch)), text: "All checks healthy", fontPt: 14, fgHex: "#E6EDF9", bgHex: "#14171F")
    ]
    let mockBackend = IntegrationMockBackend(mapping: [
        "Cluster Health Overview": "集群健康概览",
        "Active Nodes": "活跃节点",
        "Build Output": "构建输出",
        "All checks healthy": "所有检查正常"
    ])

    let result = try await V2PipelineEngine.runPrepared(
        srgbImage: img,
        canvasSize: canvas,
        docAnalysis: DocumentStructureAnalysis(segments: segments, isDocumentLike: true),
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        backends: V2PipelineBackends(
            appleTranslation: mockBackend,
            appleFoundationTranslation: mockBackend
        )
    )

    precondition(result.scene.theme == .dark, "Dark UI must resolve .dark theme, got \(result.scene.theme)")
    precondition(result.scene.diagnostics.obstacleMutationCount == 0,
                 "Gridlines/dividers must suffer 0 pixel mutations, got \(result.scene.diagnostics.obstacleMutationCount)")
    precondition(result.scene.diagnostics.halfErasedParagraphs == 0)
    precondition(result.scene.diagnostics.overlapCount == 0)
    precondition(result.scene.units.allSatisfy { $0.verified && $0.degradation == .inPlace },
                 "Light-on-dark gradient and panel labels must render cleanly in place")
}

// MARK: - 3. Elastic Cut Seam Expansion + Lens Degradation + underMinScaleCount == 0

private func checkElasticSeamAndLensDegradation() async throws {
    // 3a. Elastic cut seam expansion on overflowing 2-line prose paragraph
    let elasticCanvas = CGSize(width: 440, height: 220)
    let elasticImg = renderV2Canvas(size: elasticCanvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: elasticCanvas))
        drawV2Text("First line of the summary paragraph spanning", at: CGPoint(x: 24, y: 20), fontSize: 13, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("across the full width of the document body.", at: CGPoint(x: 24, y: 38), fontSize: 13, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawV2Text("Footer note placed closely beneath.", at: CGPoint(x: 24, y: 80), fontSize: 13, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
    }
    let ew = Double(elasticCanvas.width)
    let eh = Double(elasticCanvas.height)
    let eSegs = [
        WordSegment(id: "e1a", quad: Quad(topLeftRect: CGRect(x: 20 / ew, y: 18 / eh, width: 396 / ew, height: 18 / eh)), text: "First line of the summary paragraph spanning", fontPt: 13, containerID: "body"),
        WordSegment(id: "e1b", quad: Quad(topLeftRect: CGRect(x: 20 / ew, y: 36 / eh, width: 396 / ew, height: 18 / eh)), text: "across the full width of the document body.", fontPt: 13, containerID: "body"),
        WordSegment(id: "e2", quad: Quad(topLeftRect: CGRect(x: 20 / ew, y: 78 / eh, width: 396 / ew, height: 22 / eh)), text: "Footer note placed closely beneath.", fontPt: 13, containerID: "footer")
    ]
    let eDoc = DocumentStructureAnalysis(
        hints: [
            DocumentHint(id: "ep1", kind: .paragraph, quad: Quad(topLeftRect: CGRect(x: 20 / ew, y: 18 / eh, width: 396 / ew, height: 38 / eh)), segmentIDs: ["e1a", "e1b"]),
            DocumentHint(id: "ep2", kind: .paragraph, quad: Quad(topLeftRect: CGRect(x: 20 / ew, y: 78 / eh, width: 396 / ew, height: 22 / eh)), segmentIDs: ["e2"])
        ],
        segments: eSegs,
        paragraphCount: 2,
        isDocumentLike: true
    )
    let longProse = String(repeating: "这是一段显著长于原英文框高度的中文说明文字用于触发弹性画布切缝扩展并确保完整无截断显示。", count: 6)
    let eBackend = IntegrationMockBackend(mapping: [
        "First line": longProse,
        "Footer note": "紧邻其下的页脚说明。"
    ])
    let elasticRes = try await V2PipelineEngine.runPrepared(
        srgbImage: elasticImg,
        canvasSize: elasticCanvas,
        docAnalysis: eDoc,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        enableElasticCanvas: true,
        backends: V2PipelineBackends(
            appleTranslation: eBackend,
            appleFoundationTranslation: eBackend
        )
    )
    precondition(!elasticRes.scene.elasticSeams.isEmpty,
                 "Overflowing prose must insert at least one ElasticCutSeam; units=\(elasticRes.scene.units.map { "\($0.id)(prose=\($0.isProse),deg=\($0.degradation),ver=\($0.verified),res=\($0.erasureResidual),scale=\($0.resolvedScale),rect=\($0.quad.boundingRectPt(in: elasticCanvas)),frame=\(String(describing: $0.solvedLayout?.canvasFramePt)))" })")
    precondition(elasticRes.assets.elasticRenderedImage != nil)
    precondition((elasticRes.assets.elasticCanvasSize?.height ?? 0) > elasticCanvas.height,
                 "Elastic canvas height must expand beyond original \(elasticCanvas.height)")
    precondition(elasticRes.scene.units.contains(where: { $0.degradation == .elasticCanvas && $0.verified }),
                 "Overflowing prose unit should resolve via verified .elasticCanvas")
    precondition(elasticRes.scene.diagnostics.underMinScaleCount == 0, "underMinScaleCount must be 0")
    precondition(elasticRes.scene.diagnostics.truncationCount == 0 && elasticRes.scene.diagnostics.overlapCount == 0)

    // 3b. Lens degradation on textured background + non-prose overflow (never shrinks below 0.80 / 9pt)
    let lensCanvas = CGSize(width: 340, height: 180)
    let lensImg = renderV2Canvas(size: lensCanvas) { ctx in
        // High-frequency textured checkerboard/photo-like pattern behind label
        for y in stride(from: 0, to: 180, by: 6) {
            for x in stride(from: 0, to: 340, by: 6) {
                let even = ((x / 6) + (y / 6)) % 2 == 0
                ctx.setFillColor(even
                    ? CGColor(red: 0.78, green: 0.56, blue: 0.36, alpha: 1)
                    : CGColor(red: 0.28, green: 0.42, blue: 0.62, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 6, height: 6))
            }
        }
        drawV2Text("STAGE", at: CGPoint(x: 110, y: 74), fontSize: 16, bold: true, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1), in: ctx)
    }
    let lw = Double(lensCanvas.width)
    let lh = Double(lensCanvas.height)
    let lSeg = WordSegment(
        id: "l1",
        quad: Quad(topLeftRect: CGRect(x: 106 / lw, y: 70 / lh, width: 72 / lw, height: 24 / lh)),
        text: "STAGE",
        fontPt: 16,
        fgHex: "#FFFFFF",
        bgHex: "#786666",
        isBold: true
    )
    let lBackend = IntegrationMockBackend(mapping: ["STAGE": "舞台"])
    let lensRes = try await V2PipelineEngine.runPrepared(
        srgbImage: lensImg,
        canvasSize: lensCanvas,
        docAnalysis: DocumentStructureAnalysis(segments: [lSeg], isDocumentLike: false),
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        enableElasticCanvas: false,
        backends: V2PipelineBackends(
            appleTranslation: lBackend,
            appleFoundationTranslation: lBackend
        )
    )
    let lensUnit = lensRes.scene.units[0]
    precondition(lensUnit.degradation == .lens, "Textured background label must degrade to .lens, got \(lensUnit.degradation)")
    precondition(lensUnit.translation == "舞台")
    precondition(lensRes.scene.diagnostics.underMinScaleCount == 0, "underMinScaleCount must be 0 even under Lens degradation")
    precondition(lensRes.scene.diagnostics.halfErasedParagraphs == 0, "Lens degradation must restore original textured pixels cleanly")
}

// MARK: - 4. SceneIR -> LegacyDocument Round-Trip & Mode Codable Defaults

private func checkSceneIRLegacyRoundTripAndCodableDefaults() throws {
    let canvas = CGSize(width: 800, height: 600)
    let tiltedQuad = Quad(
        tl: CGPoint(x: 0.10, y: 0.20),
        tr: CGPoint(x: 0.26, y: 0.16),
        bl: CGPoint(x: 0.11, y: 0.25),
        br: CGPoint(x: 0.27, y: 0.21)
    )

    let units: [LayoutUnit] = [
        LayoutUnit(
            id: "u1", groupID: "g1", segmentIDs: ["s1"],
            quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.05, width: 0.40, height: 0.08)),
            source: "System Overview",
            translation: "系统概览",
            styleGroupID: "sg1",
            align: .leading,
            role: .heading,
            fgHex: "#111827",
            bgModel: .solid(r: 255, g: 255, b: 255),
            isProse: true,
            resolvedFontPt: 18
        ),
        LayoutUnit(
            id: "u2", groupID: "g2", segmentIDs: ["s2"],
            quad: tiltedQuad,
            source: "Response Time",
            translation: "响应时间",
            styleGroupID: "sg2",
            align: .center,
            role: .caption,
            fgHex: "#1F2937",
            bgModel: .solid(r: 245, g: 247, b: 250),
            resolvedFontPt: 11
        ),
        LayoutUnit(
            id: "u3", groupID: "g3", segmentIDs: ["s3"],
            quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.40, width: 0.20, height: 0.04)),
            source: "grid_sample",
            translation: "grid_sample",
            styleGroupID: "sg3",
            isStandaloneFormulaOrCode: true,
            degradation: .preserveOriginal,
            resolvedFontPt: 12
        )
    ]

    let segments = [
        WordSegment(id: "s1", quad: units[0].quad, text: "System Overview", fontPt: 18, isBold: true),
        WordSegment(id: "s2", quad: tiltedQuad, text: "Response Time", fontPt: 11, angleDeg: tiltedQuad.angleDeg(in: canvas)),
        WordSegment(id: "s3", quad: units[2].quad, text: "grid_sample", fontPt: 12, isCodeIdentifier: true)
    ]
    let styleGroups = [
        StyleGroup(id: "sg1", unitIDs: ["u1"], baseFontPt: 18, weight: .bold),
        StyleGroup(id: "sg2", unitIDs: ["u2"], baseFontPt: 11, weight: .regular),
        StyleGroup(id: "sg3", unitIDs: ["u3"], baseFontPt: 12, weight: .regular)
    ]

    let scene = SceneIR(
        canvasSize: canvas,
        theme: .light,
        canvasBgHex: "#FFFFFF",
        bgUniformity: 0.94,
        segments: segments,
        units: units,
        styleGroups: styleGroups,
        elasticSeams: [ElasticCutSeam(id: "seam1", axis: .horizontal, positionPt: 90, deltaPt: 24)]
    )

    // SceneIR Codable round-trip
    let sceneData = try JSONEncoder().encode(scene)
    let decodedScene = try JSONDecoder().decode(SceneIR.self, from: sceneData)
    precondition(decodedScene == scene, "SceneIR Codable round-trip must preserve all fields")

    // Legacy RegionTranslationDocument conversion + Codable round-trip
    let legacyDoc = decodedScene.toLegacyDocument()
    precondition(legacyDoc.version == RegionTranslationDocument.quadRecordVersion)
    precondition(legacyDoc.mode == .textLLM)
    precondition(legacyDoc.canvas == RegionTranslationDocument.CanvasSize(canvas))
    precondition(legacyDoc.blocks.count == 3)
    precondition(legacyDoc.blocks[0].weight == .bold && legacyDoc.blocks[0].role == .heading)
    precondition(abs(legacyDoc.blocks[1].angleDeg - tiltedQuad.angleDeg(in: canvas)) < 0.05)
    precondition(legacyDoc.blocks[1].quad != nil)
    precondition(legacyDoc.blocks[2].isCodeIdentifier && legacyDoc.blocks[2].needsMathVLM)

    let legacyData = try JSONEncoder().encode(legacyDoc)
    let decodedLegacy = try JSONDecoder().decode(RegionTranslationDocument.self, from: legacyData)
    precondition(decodedLegacy.blocks.count == 3 && decodedLegacy.blocks[0].translation == "系统概览")

    // EngineMode & TranslationProviderMode Codable round-trip and canonical raw values
    precondition(EngineMode.v2.rawValue == "v2" && EngineMode.legacy.rawValue == "legacy")
    precondition(TranslationProviderMode.auto.rawValue == "auto")
    precondition(TranslationProviderMode.appleTranslation.rawValue == "apple_trans")
    precondition(TranslationProviderMode.appleFoundation.rawValue == "apple_fm")
    precondition(TranslationProviderMode.online.rawValue == "online")

    for em in EngineMode.allCases {
        let data = try JSONEncoder().encode(em)
        let decoded = try JSONDecoder().decode(EngineMode.self, from: data)
        precondition(decoded == em)
    }
    for pm in TranslationProviderMode.allCases {
        let data = try JSONEncoder().encode(pm)
        let decoded = try JSONDecoder().decode(TranslationProviderMode.self, from: data)
        precondition(decoded == pm)
    }

    // Legacy JSON compatibility: RegionTranslationDocument without v2 fields decodes safely
    let legacyMinimalJSON = """
    {"blocks":[{"id":"b1","box":{"x":10,"y":10,"w":100,"h":40},"source":"Hi","translation":"你好"}]}
    """
    let minimalDoc = try JSONDecoder().decode(RegionTranslationDocument.self, from: Data(legacyMinimalJSON.utf8))
    precondition(minimalDoc.blocks.count == 1 && minimalDoc.theme == .light && minimalDoc.mode == .localOCRPreview)
}

// MARK: - Local Canvas Helpers

private func renderV2Canvas(size: CGSize, draw: (CGContext) -> Void) -> CGImage {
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

private func drawV2Text(
    _ text: String,
    at topLeft: CGPoint,
    fontSize: CGFloat,
    bold: Bool = false,
    color: CGColor,
    in ctx: CGContext
) {
    let fontName = bold ? "Helvetica-Bold" : "Helvetica"
    let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    CTLineGetTypographicBounds(line, &ascent, &descent, nil)
    ctx.saveGState()
    ctx.translateBy(x: topLeft.x, y: topLeft.y + ascent)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}
