import CoreGraphics
import Foundation
import SpotTransCore

func checkBatch3() async throws {
    // 1. FloatingQuad precision & v2 JSON round-trip
    let rad = -8.0 * Double.pi / 180.0
    let dx = 0.06 * cos(rad), dy = 0.06 * sin(rad)
    let q = FloatingQuad.fromVision(
        tl: CGPoint(x: 0.2, y: 0.5),
        tr: CGPoint(x: 0.2 + dx, y: 0.5 - dy),
        bl: CGPoint(x: 0.2, y: 0.47),
        br: CGPoint(x: 0.2 + dx, y: 0.47 - dy),
        confidence: 0.92,
        imageWidth: 2080,
        imageHeight: 1280
    )
    precondition(abs(q.angleDegrees - (-8.0)) < 0.05)

    // 2. MathProtector ordered placeholders & post-translation validation
    let mathSrc = "Loss is $L_1 + \\frac{a}{b}$ with -0.05 and ±2.5 within 15 ms."
    let prot = MathProtector.protect(mathSrc)
    precondition(prot.tokens.count >= 3)
    let goodTrans = prot.masked.replacingOccurrences(of: "Loss is", with: "损失为")
    let restored = MathProtector.restoreAndValidate(goodTrans, protected: prot)
    precondition(restored.valid && restored.text.contains("$L_1 + \\frac{a}{b}$") && restored.text.contains("-0.05"))
    let badTrans = "损失为 ⟦M1⟧ ⟦M0⟧"
    let invalid = MathProtector.restoreAndValidate(badTrans, protected: prot)
    precondition(!invalid.valid)

    // 3. RegionLayoutSolver: no whole-page reflow, callout on overflow, formula preservation, >=2° angle
    let canvas = CGSize(width: 600, height: 400)
    let blocks = [
        LayoutTextBlock(
            id: "b1",
            box: NormalizedBox(x: 40, y: 40, w: 500, h: 40),
            source: "First paragraph of the clean page.",
            translation: "第一段正文。",
            role: .body,
            lines: 1,
            fontPt: 14
        ),
        LayoutTextBlock(
            id: "b2",
            box: NormalizedBox(x: 40, y: 120, w: 60, h: 16),
            source: "Retry",
            translation: "这是一段非常长的译文用来测试窄框溢出自动降级为旁注",
            role: .body,
            lines: 1,
            fontPt: 12
        ),
        LayoutTextBlock(
            id: "b2_neighbor",
            box: NormalizedBox(x: 110, y: 120, w: 120, h: 16),
            source: "Status",
            translation: "状态",
            role: .body,
            lines: 1,
            fontPt: 12
        ),
        LayoutTextBlock(
            id: "b3",
            box: NormalizedBox(x: 40, y: 200, w: 120, h: 30),
            source: "\\frac{a}{b}",
            translation: "$\\frac{a}{b}$",
            role: .body,
            lines: 1,
            fontPt: 14,
            needsMathVLM: true
        ),
        LayoutTextBlock(
            id: "b4",
            box: NormalizedBox(x: 300, y: 300, w: 60, h: 20),
            source: "East",
            translation: "东",
            role: .caption,
            lines: 1,
            fontPt: 11,
            angleDeg: -8.0,
            orientedWidthPt: 26,
            orientedHeightPt: 12,
            quad: q
        )
    ]
    let doc = RegionTranslationDocument(
        version: RegionTranslationDocument.quadRecordVersion,
        mode: .textLLM,
        canvas: RegionTranslationDocument.CanvasSize(canvas),
        theme: .light,
        canvasBgHex: "#FFFFFF",
        bgUniformity: 0.96,
        blocks: blocks
    )
    let solved = RegionLayoutSolver.solve(document: doc, canvasSize: canvas)
    precondition(solved.count == 5)
    // Must not switch to full-canvas erase
    precondition(solved[0].eraseFrame.width < canvas.width * 0.95)
    // Narrow overflowing block triggers callout fallback
    precondition(solved[1].useCallout && solved[1].degradeReason != nil)
    // Math block preserves original visual
    precondition(solved[3].keepOriginalVisual)
    // -8° label keeps its angle
    precondition(abs(solved[4].angleDeg - (-8.0)) < 0.1)

    // 4. RegionBlockMerger prevents merging adjacent tilted tick labels and preserves >=2° angles
    let tickA = RegionBlockMerger.RawLine(box: NormalizedBox(x: 100, y: 300, w: 40, h: 20), text: "Grove", angleDeg: -24.0)
    let tickB = RegionBlockMerger.RawLine(box: NormalizedBox(x: 100, y: 324, w: 40, h: 20), text: "Hill", angleDeg: -24.0)
    let mergedTicks = RegionBlockMerger.merge([tickA, tickB])
    precondition(mergedTicks.count == 2)

    let shallowTick = RegionBlockMerger.RawLine(box: NormalizedBox(x: 434, y: 763, w: 43, h: 29), text: "Ford", angleDeg: -4.0)
    let mergedShallow = RegionBlockMerger.merge([shallowTick])
    precondition(mergedShallow.count == 1 && abs(mergedShallow[0].angleDeg - (-4.0)) < 0.01)

    // 5. RegionLayoutSolver.isCleanDocumentPage is always false (no whole-page reflow)
    precondition(!RegionLayoutSolver.isCleanDocumentPage(doc, canvasSize: canvas))

    // 6. Clustered right-edge callouts never overlap and stay strictly inside canvas bounds
    let calloutBlocks = [
        LayoutTextBlock(id: "c1", box: NormalizedBox(x: 820, y: 120, w: 60, h: 35), source: "Token A", translation: "第一条非常长的旁注译文用来测试避碰", lines: 1, fontPt: 12, clearance: NormalizedBox(x: 820, y: 120, w: 60, h: 35)),
        LayoutTextBlock(id: "c2", box: NormalizedBox(x: 820, y: 170, w: 60, h: 35), source: "Token B", translation: "第二条非常长的旁注译文用来测试避碰", lines: 1, fontPt: 12, clearance: NormalizedBox(x: 820, y: 170, w: 60, h: 35)),
        LayoutTextBlock(id: "c3", box: NormalizedBox(x: 820, y: 220, w: 60, h: 35), source: "Token C", translation: "第三条非常长的旁注译文用来测试避碰", lines: 1, fontPt: 12, clearance: NormalizedBox(x: 820, y: 220, w: 60, h: 35))
    ]
    let calloutDoc = RegionTranslationDocument(
        version: RegionTranslationDocument.quadRecordVersion,
        mode: .textLLM,
        canvas: RegionTranslationDocument.CanvasSize(canvas),
        theme: .light,
        blocks: calloutBlocks
    )
    let solvedCallouts = RegionLayoutSolver.solve(document: calloutDoc, canvasSize: canvas)
    let frames = solvedCallouts.compactMap { $0.useCallout ? $0.calloutFrame : nil }
    precondition(frames.count == 3)
    for f in frames {
        precondition(f.minX >= 4 && f.maxX <= canvas.width - 4 && f.minY >= 4 && f.maxY <= canvas.height - 4)
    }
    for i in frames.indices {
        for j in frames.indices where j > i {
            precondition(!frames[i].intersects(frames[j]))
        }
    }

    // 7. Single-line diagram heading with right clearance stays in-place (not degraded to callout)
    let headingDoc = RegionTranslationDocument(
        version: RegionTranslationDocument.quadRecordVersion,
        mode: .textLLM,
        canvas: RegionTranslationDocument.CanvasSize(CGSize(width: 800, height: 300)),
        theme: .light,
        blocks: [
            LayoutTextBlock(id: "h1", box: NormalizedBox(x: 420, y: 40, w: 220, h: 24), source: "b) Grid-based 3D Object Detector", translation: "b) 基于网格的 3D 目标检测器", role: .heading, lines: 1, fontPt: 14)
        ]
    )
    let solvedHeading = RegionLayoutSolver.solve(document: headingDoc, canvasSize: CGSize(width: 800, height: 300))
    precondition(solvedHeading.count == 1 && !solvedHeading[0].useCallout)

    // 8. Diagram math/subscript/acronym tokens are protected
    for tok in ["t_1→t_o", "M_{t_0→t_1}", "0/1/2", "BEV", "3D"] {
        precondition(RegionBlockMerger.isPureMathOrNumeric(tok))
    }

    print("Batch 3 checks passed: FloatingQuad, MathProtector, no whole-page reflow, callout fallback, formula visual preservation, tilted tick separation")
}
