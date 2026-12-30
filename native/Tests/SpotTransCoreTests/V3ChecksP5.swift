import CoreGraphics
import Foundation
import SpotTransCore

@MainActor
public func checkV3Phase5() async throws {
    let canvasSize = CGSize(width: 500, height: 260)
    let baseStyle = V3TextStyle(fontPt: 13.0, weight: .regular, ink: V3RGB(r: 24, g: 24, b: 27), family: .sans)
    let hlStyle = V3TextStyle(
        fontPt: 13.0,
        weight: .medium,
        ink: V3RGB(r: 113, g: 63, b: 18),
        family: .sans,
        highlight: V3Highlight(color: V3RGB(r: 254, g: 240, b: 138))
    )
    let codeStyle = V3TextStyle(
        fontPt: 12.0,
        weight: .regular,
        ink: V3RGB(r: 15, g: 23, b: 42),
        family: .mono,
        highlight: V3Highlight(color: V3RGB(r: 241, g: 245, b: 249))
    )

    // 1. V3TranslationProtocol paired tags, code verbatim, raw LaTeX rejection & atom placeholders
    let tags = [
        V3TagSpec(id: "s1", style: codeStyle, isCode: true, originalText: "npm install"),
        V3TagSpec(id: "s2", style: hlStyle, isCode: false, originalText: "token-based")
    ]
    let dummyQuad = Quad(topLeftRect: CGRect(x: 0.4, y: 0.1, width: 0.04, height: 0.04))
    let atom = V3Atom(id: "A0", sourceHint: "C_3D", widthPt: 20, heightPt: 13, baselineOffsetPt: 0, quad: dummyQuad)

    let good = "运行 ⟦s1⟧npm install⟦/s1⟧ 来配置 ⟦s2⟧基于令牌⟦/s2⟧ 的 ⟦A0⟧ 检测器。"
    let decGood = V3TranslationProtocol.validateAndDecode(translation: good, tags: tags, atoms: [atom], baseStyle: baseStyle)
    precondition(decGood.isValid, "Valid paired tags + atom must decode")
    precondition(decGood.runs.count == 2 && decGood.orderedAtoms.count == 1, "Expected 2 runs and 1 atom")
    precondition(decGood.plainTextWithAttachments.contains("\u{FFFC}"), "Atom placeholder must convert to U+FFFC")

    let badCode = "运行 ⟦s1⟧npm 安装⟦/s1⟧ 来配置 ⟦s2⟧基于令牌⟦/s2⟧ 的 ⟦A0⟧ 检测器。"
    precondition(!V3TranslationProtocol.validateAndDecode(translation: badCode, tags: tags, atoms: [atom], baseStyle: baseStyle).isValid,
                 "Mutated code token must fail validation")

    let inlineSup = "运行 ⟦s1⟧npm install⟦/s1⟧ 来配置 ⟦s2⟧$x^2$⟦/s2⟧ 的 ⟦A0⟧ 检测器。"
    let decSup = V3TranslationProtocol.validateAndDecode(translation: inlineSup, tags: tags, atoms: [atom], baseStyle: baseStyle)
    precondition(decSup.isValid && decSup.runs.contains(where: { $0.style.scriptLevel == 1 && $0.text == "2" }),
                 "Inline $x^2$ must decode into vector superscript run")

    let badLatex = "运行 ⟦s1⟧npm install⟦/s1⟧ 来配置 ⟦s2⟧\\begin{align}x^2⟦/s2⟧ 的 ⟦A0⟧ 检测器。"
    precondition(!V3TranslationProtocol.validateAndDecode(translation: badLatex, tags: tags, atoms: [atom], baseStyle: baseStyle).isValid,
                 "Unparseable raw LaTeX must fail validation")

    // 2. Multi-span obstacle wrapping around an inline square icon
    let bounds = CGRect(x: 20, y: 20, width: 320, height: 120)
    var territory = V3RegionMask(canvasSize: canvasSize, filledRects: [bounds])
    let obstacle = V3RegionMask(canvasSize: canvasSize, filledRects: [CGRect(x: 110, y: 20, width: 22, height: 22)])
    territory = territory.subtracting(obstacle)

    let resWrap = V3CoreTextTypesetter.typeset(
        text: "左侧行内警告图标在排版过程中保持原位不动，周围译文自动绕开。",
        runs: nil,
        baseStyle: baseStyle,
        scale: 1.0,
        lineSpacingPt: 3.0,
        boundsRect: bounds,
        territory: territory,
        mode: .flow
    )
    precondition(resWrap.fits && resWrap.layout.lines.count >= 2, "Expected Flow text to wrap across spans")
    let sameRowPair = resWrap.layout.lines.count >= 2 && abs(resWrap.layout.lines[0].baselineOriginPt.y - resWrap.layout.lines[1].baselineOriginPt.y) < 1.0
    precondition(sameRowPair, "Expected first two slices to share baseline on left & right of inline obstacle")
    precondition(resWrap.layout.lines[0].framePt.maxX <= 111.0 && resWrap.layout.lines[1].framePt.minX >= 131.0,
                 "Wrapped spans must leave gap over obstacle")

    // 3. Multi-line highlight capsule splitting + CTRunDelegate atom placement
    let hlText = "这是一段跨越换行的连续高亮强调文本，用于验证胶囊分片与行内公式 ￼ 附件占位。"
    let nsHL = hlText as NSString
    let hlRange = NSRange(location: 4, length: 14) // spans across line wrap at narrow width
    let hlRun = V3StyleRun(id: "r1", utf16Location: hlRange.location, utf16Length: hlRange.length, text: nsHL.substring(with: hlRange), style: hlStyle)
    let narrowRect = CGRect(x: 20, y: 20, width: 150, height: 140)
    let resHL = V3CoreTextTypesetter.typeset(
        text: hlText,
        runs: [hlRun],
        baseStyle: baseStyle,
        scale: 1.0,
        lineSpacingPt: 3.0,
        boundsRect: narrowRect,
        territory: V3RegionMask(canvasSize: canvasSize, filledRects: [narrowRect]),
        mode: .flow,
        atoms: [atom]
    )
    precondition(resHL.fits, "Expected highlight + atom text to fit")
    let hlFrags = resHL.layout.lines.flatMap(\.highlights)
    let atomPlacements = resHL.layout.lines.flatMap(\.atoms)
    precondition(hlFrags.count >= 2, "Expected wrapped highlight run to split into >= 2 line capsule fragments, got \(hlFrags.count)")
    precondition(atomPlacements.count == 1 && atomPlacements[0].atomID == "A0", "Expected 1 placed inline atom A0")

    print("V3 P5 checks passed: styled tag protocol, multi-span inline obstacle wrap, split highlight capsules, CTRunDelegate atom placement")
}
