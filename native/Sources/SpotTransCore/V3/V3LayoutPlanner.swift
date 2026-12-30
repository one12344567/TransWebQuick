import CoreGraphics
import Foundation

public struct V3PlannedBlock: Sendable {
    public var id: String
    public var containerID: String
    public var quad: Quad
    public var lineRectsPt: [CGRect]
    public var source: String
    public var lineStyles: [V3ExtractedLineStyle]
    public var backboneStyle: V3TextStyle
    public var mode: LayoutMode
    public var background: BackgroundKind
    public var isTranslatable: Bool
    public var lineHeightPt: Double
    public var territory: V3RegionMask
    public var modeReason: String
    public var isUIControl: Bool
    public var maxCharBudget: Int?
    public var sourceCoverRectsPt: [CGRect]
}

/// S4 Layout Planner:
/// - Merges adjacent lines by backbone style (allowing bold lead-ins and inline code/highlight pills).
/// - Determines alignment strictly from actual geometry (NEVER using `midX ≈ 500` page-center guessing).
/// - Expands Flow and Anchor territories into free coverable space without overlapping obstacles or siblings.
public enum V3LayoutPlanner {
    public static func plan(
        lineStyles: [V3ExtractedLineStyle],
        containers: [V3Container],
        lineToContainer: [String: String],
        partition: V3PartitionResult,
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        glyphInkMask: V3RegionMask? = nil
    ) -> [V3PlannedBlock] {
        guard !lineStyles.isEmpty else { return [] }
        let containerMap = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0) })

        func isProbableMathWord(_ text: String) -> Bool {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return false }
            let mathChars = CharacterSet(charactersIn: "=→←↔∈€∑∏∫≤≥≈≠±×÷^_*（）")
            if t.unicodeScalars.contains(where: { mathChars.contains($0) || (0x0370...0x03FF).contains($0.value) }) {
                return true
            }
            if t.contains("(") && (t.contains(",") || t.contains("'") || t.contains("+")) {
                return true
            }
            return false
        }

        // Compute backbone style per line (prefer non-code, non-highlighted, non-math words)
        func backbone(of ls: V3ExtractedLineStyle) -> V3TextStyle {
            let nonMathCore = ls.wordStyles.filter { !$0.isCode && $0.highlight == nil && !isProbableMathWord($0.word.text) }
            let coreWords = nonMathCore.isEmpty ? ls.wordStyles.filter { !$0.isCode && $0.highlight == nil } : nonMathCore
            let chosen = coreWords.isEmpty ? ls.wordStyles : coreWords
            guard !chosen.isEmpty else { return ls.baseStyle }
            let pts = chosen.map(\.fontPt).sorted()
            let medPt = pts[pts.count / 2]
            let rs = chosen.map(\.ink.r).sorted(), gs = chosen.map(\.ink.g).sorted(), bs = chosen.map(\.ink.b).sorted()
            let m = chosen.count / 2
            let medInk = V3RGB(r: rs[m], g: gs[m], b: bs[m])
            var wCounts: [LayoutTextBlock.FontWeight: Int] = [:]
            for w in chosen { wCounts[w.weight, default: 0] += 1 }
            let rank: [LayoutTextBlock.FontWeight: Int] = [.regular: 0, .medium: 1, .semibold: 2, .bold: 3]
            let wMaj = wCounts.max(by: {
                if $0.value != $1.value { return $0.value < $1.value }
                return (rank[$0.key] ?? 0) > (rank[$1.key] ?? 0)
            })?.key ?? .regular
            let fam = chosen.first?.family ?? .sans
            return V3TextStyle(fontPt: medPt, weight: wMaj, ink: medInk, family: fam, highlight: ls.baseStyle.highlight)
        }

        struct WorkingCluster {
            var lines: [V3ExtractedLineStyle]
            var rects: [CGRect]
            var backbone: V3TextStyle
            var containerID: String
            var unionRect: CGRect {
                rects.reduce(CGRect.null) { $0.isNull ? $1 : $0.union($1) }
            }
        }

        // Order lines top-to-bottom, left-to-right deterministically
        let ordered = lineStyles.sorted { a, b in
            let ra = a.line.quad.boundingRectPt(in: canvasSize)
            let rb = b.line.quad.boundingRectPt(in: canvasSize)
            if abs(ra.minY - rb.minY) > max(4.0, min(ra.height, rb.height) * 0.45) {
                return ra.minY < rb.minY
            }
            return ra.minX < rb.minX
        }

        // Detect median body fontPt for standalone title centering check
        let bodyPts = ordered.filter { $0.line.text.count >= 25 }.map { backbone(of: $0).fontPt }.sorted()
        let refBodyPt = bodyPts.isEmpty ? 13.0 : bodyPts[bodyPts.count / 2]

        func proseLineMidY(_ ls: V3ExtractedLineStyle, rect: CGRect) -> Double {
            let ys = ls.wordStyles.compactMap { ws -> Double? in
                let t = ws.word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !isProbableMathWord(t), t.contains(where: \.isLetter) else { return nil }
                return Double(ws.word.quad.boundingRectPt(in: canvasSize).midY)
            }.sorted()
            return ys.count >= 2 ? ys[ys.count / 2] : Double(rect.midY)
        }

        // Precompute canvas-level reference intra-paragraph step and box gap
        var tightSteps: [Double] = []
        var tightGaps: [Double] = []
        if ordered.count >= 2 {
            for i in 1..<ordered.count {
                let a = ordered[i - 1], b = ordered[i]
                guard !a.line.isVertical, !b.line.isVertical,
                      abs(a.line.quad.angleDeg(in: canvasSize)) < 2.0,
                      abs(b.line.quad.angleDeg(in: canvasSize)) < 2.0 else { continue }
                let ra = a.line.quad.boundingRectPt(in: canvasSize)
                let rb = b.line.quad.boundingRectPt(in: canvasSize)
                let hOver = min(Double(ra.maxX), Double(rb.maxX)) - max(Double(ra.minX), Double(rb.minX))
                guard hOver > 120.0 else { continue }
                guard abs(backbone(of: a).fontPt - refBodyPt) <= 2.2,
                      abs(backbone(of: b).fontPt - refBodyPt) <= 2.2 else { continue }
                let step = proseLineMidY(b, rect: rb) - proseLineMidY(a, rect: ra)
                let boxGap = Double(rb.minY - ra.maxY)
                if step >= refBodyPt * 0.85 && step <= refBodyPt * 1.55 && boxGap <= refBodyPt * 0.25 {
                    tightSteps.append(step)
                    tightGaps.append(boxGap)
                }
            }
        }
        let globalRefStep: Double? = tightSteps.count >= 3 ? tightSteps.sorted()[tightSteps.count / 2] : nil
        let globalRefGap: Double? = tightGaps.count >= 3 ? tightGaps.sorted()[tightGaps.count / 2] : nil

        var clusters: [WorkingCluster] = []
        for ls in ordered {
            let r = ls.line.quad.boundingRectPt(in: canvasSize)
            let bb = backbone(of: ls)
            let cid = lineToContainer[ls.line.id] ?? "page"
            let angle = ls.line.quad.angleDeg(in: canvasSize)

            if ls.line.isVertical || abs(angle) >= 2.0 {
                clusters.append(WorkingCluster(lines: [ls], rects: [r], backbone: bb, containerID: cid))
                continue
            }

            // Try to merge into an existing cluster directly above
            var bestIdx: Int? = nil
            var bestGap = Double.infinity

            for cIdx in clusters.indices {
                let c = clusters[cIdx]
                guard c.containerID == cid else { continue }
                let lastRect = c.rects.last!
                let lastLine = c.lines.last!
                if lastLine.line.isVertical || abs(lastLine.line.quad.angleDeg(in: canvasSize)) >= 2.0 { continue }

                // Vertical gap check (tolerant of tall inline math superscript/subscript line boxes)
                let hasMathLine = ls.wordStyles.contains { isProbableMathWord($0.word.text) }
                    || lastLine.wordStyles.contains { isProbableMathWord($0.word.text) }
                let gap = Double(r.minY - lastRect.maxY)
                guard gap >= -min(Double(r.height), Double(lastRect.height)) * 0.48 else { continue }
                let isShortMenuOrLabel = !hasMathLine
                    && Double(max(r.width, lastRect.width)) < 240.0
                    && lastLine.wordStyles.count <= 5
                let maxLineGap: Double = isShortMenuOrLabel
                    ? max(8.0, min(c.backbone.fontPt * 1.05, Double(min(r.height, lastRect.height)) * 0.95))
                    : max(8.0, c.backbone.fontPt * 1.45)
                guard gap <= maxLineGap else { continue }

                // Paragraph-internal rhythm consistency: never jump across a >=2.4x (+8.5pt) vertical menu/paragraph break
                let curStep = proseLineMidY(ls, rect: r) - proseLineMidY(lastLine, rect: lastRect)
                if c.rects.count >= 2 {
                    var intraGaps: [Double] = []
                    var intraSteps: [Double] = []
                    for gi in 1..<c.rects.count {
                        intraGaps.append(Double(c.rects[gi].minY - c.rects[gi - 1].maxY))
                        intraSteps.append(proseLineMidY(c.lines[gi], rect: c.rects[gi]) - proseLineMidY(c.lines[gi - 1], rect: c.rects[gi - 1]))
                    }
                    intraGaps.sort()
                    intraSteps.sort()
                    let medIntra = intraGaps[intraGaps.count / 2]
                    let medStep = intraSteps[intraSteps.count / 2]
                    if !hasMathLine && medIntra >= 0 && gap > max(medIntra * 2.4, medIntra + 8.5) {
                        continue
                    }
                    // Natural paragraph \parskip break (immune to Vision box padding and tall inline math)
                    if medStep > 4.0,
                       curStep >= medStep * 1.26,
                       (curStep - medStep) >= max(3.2, c.backbone.fontPt * 0.26),
                       (gap - medIntra) >= max(3.5, c.backbone.fontPt * 0.30),
                       gap >= 1.5 {
                        continue
                    }
                } else if let refStep = globalRefStep, let refGap = globalRefGap,
                          Double(max(lastRect.width, r.width)) >= 220.0,
                          abs(c.backbone.fontPt - refBodyPt) <= 2.2 {
                    if curStep >= refStep * 1.28,
                       (curStep - refStep) >= max(3.5, c.backbone.fontPt * 0.28),
                       (gap - refGap) >= max(4.0, c.backbone.fontPt * 0.32),
                       gap >= 2.0 {
                        continue
                    }
                }

                // Never merge a non-bullet line with a new bulleted list item
                let curTrimmed = ls.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let firstCh = curTrimmed.first, "•·◦▪●".contains(firstCh) {
                    continue
                }
                if ls.line.hadStrippedLeadingIcon || hasDiscreteLeadingIconObstacle(before: r, prevRect: c.unionRect, obstacleMask: partition.obstacleMask) {
                    continue
                }

                // Horizontal overlap check (never merge two columns!)
                let hOver = min(Double(c.unionRect.maxX), Double(r.maxX)) - max(Double(c.unionRect.minX), Double(r.minX))
                guard hOver > 0 else { continue }

                // Style compatibility on backbone style
                let cObj = containerMap[c.containerID]
                let cKind = cObj?.kind ?? .page
                let isCompactBox = (cKind == .bubble)
                    || (cKind == .card && (cObj?.boundsPt.width ?? 999) <= 160.0 && (cObj?.boundsPt.height ?? 999) <= 72.0)
                let isContinuousProsePair = (cKind == .page || cKind == .card)
                    && !isCompactBox
                    && lastLine.wordStyles.count >= 6
                    && ls.wordStyles.count >= 5
                let baseTol = isCompactBox ? 3.2 : (hasMathLine ? 2.2 : 1.2)
                let maxFontDiff = isContinuousProsePair
                    ? max(baseTol, max(c.backbone.fontPt, bb.fontPt) * 0.18)
                    : baseTol
                guard abs(c.backbone.fontPt - bb.fontPt) <= maxFontDiff else { continue }
                guard c.backbone.ink.toLab().deltaE(to: bb.ink.toLab()) <= 10.0 else { continue }

                // Never merge headings with body paragraphs (heavy short title line above longer body)
                let prevHeavy = (c.backbone.weight == .bold || c.backbone.weight == .semibold)
                let curHeavy = (bb.weight == .bold || bb.weight == .semibold)
                if prevHeavy != curHeavy && c.lines.count == 1 && lastLine.line.text.count < 48 && !lastLine.line.text.hasSuffix(".") && !lastLine.line.text.hasSuffix("-") {
                    continue
                }

                // Alignment match: left edge aligned OR strictly centered with jagged left edges
                let bodyLeftX = Double(c.rects.map(\.minX).min() ?? c.rects[0].minX)
                let firstLineOutdent = Double(c.rects[0].minX) - Double(r.minX)
                let isFirstLineIndentContinuation = c.rects.count == 1
                    && firstLineOutdent >= max(6.0, bb.fontPt * 0.60)
                    && firstLineOutdent <= bb.fontPt * 3.0
                    && abs(Double(c.rects[0].maxX - r.maxX)) <= max(28.0, bb.fontPt * 2.2)
                    && ls.wordStyles.count >= 4
                let leftDiff = abs(bodyLeftX - Double(r.minX))
                let midDiff = abs(Double(c.unionRect.midX - r.midX))
                let leftAligned = (leftDiff <= max(8.0, bb.fontPt * 0.85)) || isFirstLineIndentContinuation
                let centerAligned = leftDiff > 10.0 && midDiff <= 6.0
                guard leftAligned || centerAligned else { continue }

                // Guard 3: New first-line indented paragraph (\parindent) after established flush-left margin
                let firstClusterText = c.lines[0].line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let clusterStartsAsList = c.lines[0].line.hadStrippedLeadingIcon
                    || firstClusterText.range(of: #"^([•·◦▪●○\-*]|\d{1,2}[\.\)]|\([a-zA-Z0-9]{1,2}\))\s*"#, options: .regularExpression) != nil
                let inwardIndent = Double(r.minX) - bodyLeftX
                if !centerAligned,
                   (c.rects.count >= 2 || !clusterStartsAsList),
                   inwardIndent >= max(8.5, bb.fontPt * 0.78),
                   inwardIndent <= bb.fontPt * 3.5,
                   abs(Double(r.maxX) - Double(c.unionRect.maxX)) <= max(28.0, bb.fontPt * 2.2) {
                    let indentGapRect = CGRect(
                        x: bodyLeftX + 1.0,
                        y: Double(r.minY) + 1.0,
                        width: max(1.0, inwardIndent - 3.0),
                        height: max(2.0, Double(r.height) - 2.0)
                    )
                    if !hasInkOrObstacleInRect(indentGapRect, obstacleMask: partition.obstacleMask, glyphInkMask: glyphInkMask) {
                        continue
                    }
                }

                // Guard 2: Typographic short tail line + verified blank right margin
                if leftAligned && !centerAligned && (cKind == .page || (cKind == .card && (cObj?.boundsPt.width ?? 0) >= 260.0)) {
                    let paraMinX = min(Double(c.unionRect.minX), Double(r.minX))
                    let paraMaxX = max(Double(c.unionRect.maxX), Double(r.maxX))
                    let paraWidth = paraMaxX - paraMinX
                    if paraWidth >= 220.0 {
                        let trailingSlackPt = paraMaxX - Double(lastRect.maxX)
                        let firstWordMaxX = Double(ls.wordStyles.first?.word.quad.boundingRectPt(in: canvasSize).maxX ?? (r.minX + CGFloat(bb.fontPt * 3.0)))
                        let nextFirstSpanPt = max(bb.fontPt * 1.5, firstWordMaxX - paraMinX)
                        let lastTrimmed = lastLine.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let isLikelyWordWrapHyphen = lastTrimmed.hasSuffix("-") && Double(lastRect.width) > paraWidth * 0.72
                        let endsComma = lastTrimmed.hasSuffix(",") || lastTrimmed.hasSuffix("，")
                        let endsTerminalPunct = lastTrimmed.last.map { ".!?:;。！？；”\")-]".contains($0) } ?? false
                        let nextStartsNewSentence = curTrimmed.first.map { $0.isUppercase || ($0.unicodeScalars.first?.value ?? 0) >= 0x4E00 } ?? false
                        if !isLikelyWordWrapHyphen && !endsComma,
                           Double(lastRect.width) <= paraWidth * 0.80,
                           trailingSlackPt >= nextFirstSpanPt + max(44.0, c.backbone.fontPt * 3.2),
                           (Double(r.width) >= Double(lastRect.width) + max(36.0, c.backbone.fontPt * 2.5) || ls.wordStyles.count >= 6),
                           (endsTerminalPunct || (c.rects.count >= 2 && Double(lastRect.width) <= paraWidth * 0.68 && nextStartsNewSentence)) {
                            let blankTailRect = CGRect(
                                x: Double(lastRect.maxX) + 5.0,
                                y: Double(lastRect.minY) + 2.0,
                                width: max(2.0, paraMaxX - Double(lastRect.maxX) - 7.0),
                                height: max(2.0, Double(lastRect.height) - 4.0)
                            )
                            if !hasInkOrObstacleInRect(blankTailRect, obstacleMask: partition.obstacleMask, glyphInkMask: glyphInkMask) {
                                continue
                            }
                        }
                    }
                }

                // Guard 4: Run-in bold \paragraph{Title.} section lead-in
                if c.lines.count >= 1 && c.backbone.weight == .regular && ls.wordStyles.count >= 5 {
                    var heavyPrefixCount = 0
                    for ws in ls.wordStyles {
                        if ws.weight == .bold || ws.weight == .semibold {
                            heavyPrefixCount += 1
                        } else {
                            break
                        }
                    }
                    if heavyPrefixCount >= 1 && heavyPrefixCount <= 4,
                       (ls.wordStyles[0].word.text.first?.isUppercase ?? false),
                       ls.wordStyles.count - heavyPrefixCount >= 3 {
                        let lastHeavyText = ls.wordStyles[heavyPrefixCount - 1].word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if lastHeavyText.hasSuffix(".") || lastHeavyText.hasSuffix(":") {
                            continue
                        }
                    }
                }

                // Check obstacle divider between lastRect and r
                if hasHorizontalObstacle(between: lastRect, and: r, obstacleMask: partition.obstacleMask) {
                    continue
                }

                // Never leapfrog over another intervening horizontal cluster between lastRect and r
                let leapfrogsIntervening = clusters.indices.contains { otherIdx in
                    guard otherIdx != cIdx, clusters[otherIdx].containerID == cid else { return false }
                    let oRect = clusters[otherIdx].unionRect
                    let xOverlap = min(Double(oRect.maxX), Double(r.maxX)) - max(Double(oRect.minX), Double(r.minX))
                    return xOverlap > 4.0
                        && Double(oRect.midY) > Double(lastRect.midY) + 1.0
                        && Double(oRect.midY) < Double(r.midY) - 1.0
                }
                if leapfrogsIntervening { continue }

                if gap < bestGap {
                    bestGap = gap
                    bestIdx = cIdx
                }
            }

            if let idx = bestIdx {
                clusters[idx].lines.append(ls)
                clusters[idx].rects.append(r)
            } else {
                clusters.append(WorkingCluster(lines: [ls], rects: [r], backbone: bb, containerID: cid))
            }
        }

        // Merge deterministic word-break hyphen continuations (e.g. "across con-" + "secutive...")
        var cIdx = 0
        while cIdx < clusters.count {
            let lastText = clusters[cIdx].lines.last!.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let cKind = containerMap[clusters[cIdx].containerID]?.kind ?? .page
            if cKind != .tableCell, cKind != .bubble,
               lastText.range(of: #"[A-Za-z]-$"#, options: .regularExpression) != nil {
                let lastRect = clusters[cIdx].rects.last!
                let maxGap = max(8.0, clusters[cIdx].backbone.fontPt * 1.5)
                if let nextIdx = ((cIdx + 1)..<clusters.count).first(where: { j in
                    guard clusters[j].containerID == clusters[cIdx].containerID else { return false }
                    let nKind = containerMap[clusters[j].containerID]?.kind ?? .page
                    guard nKind != .tableCell && nKind != .bubble else { return false }
                    let nRect = clusters[j].rects.first!
                    let nText = clusters[j].lines.first!.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let firstScalar = nText.unicodeScalars.first,
                          (0x61...0x7A).contains(firstScalar.value) else { return false }
                    let gap = Double(nRect.minY - lastRect.maxY)
                    guard gap >= -2.0 && gap <= maxGap else { return false }
                    guard abs(Double(lastRect.minX - nRect.minX)) <= 8.0 else { return false }
                    return !hasHorizontalObstacle(between: lastRect, and: nRect, obstacleMask: partition.obstacleMask)
                }) {
                    clusters[cIdx].lines.append(contentsOf: clusters[nextIdx].lines)
                    clusters[cIdx].rects.append(contentsOf: clusters[nextIdx].rects)
                    clusters.remove(at: nextIdx)
                    continue
                }
            }
            cIdx += 1
        }

        // Snap vertically stacked left-aligned sibling clusters in the same container onto shared left rails
        var eligibleByContainer: [String: [Int]] = [:]
        for idx in clusters.indices {
            let c = clusters[idx]
            guard !c.lines[0].line.isVertical,
                  abs(c.lines[0].line.quad.angleDeg(in: canvasSize)) < 2.0 else { continue }
            let cBounds = containerMap[c.containerID]?.boundsPt ?? CGRect(origin: .zero, size: canvasSize)
            let cKind = containerMap[c.containerID]?.kind ?? .page
            let align = determineAlignment(
                rects: c.rects,
                unionRect: c.unionRect,
                backbone: c.backbone,
                refBodyPt: refBodyPt,
                containerBounds: cBounds,
                containerKind: cKind,
                canvasSize: canvasSize
            )
            if align == .leading {
                eligibleByContainer[c.containerID, default: []].append(idx)
            }
        }
        for (_, indices) in eligibleByContainer where indices.count >= 2 {
            let byX = indices.sorted { clusters[$0].unionRect.minX < clusters[$1].unionRect.minX }
            var xGroups: [[Int]] = []
            for idx in byX {
                let x = Double(clusters[idx].unionRect.minX)
                if let lastGroup = xGroups.last,
                   let firstIdx = lastGroup.first,
                   x - Double(clusters[firstIdx].unionRect.minX) <= 6.5 {
                    xGroups[xGroups.count - 1].append(idx)
                } else {
                    xGroups.append([idx])
                }
            }
            for xGroup in xGroups where xGroup.count >= 2 {
                let byY = xGroup.sorted { clusters[$0].unionRect.minY < clusters[$1].unionRect.minY }
                var subgroups: [[Int]] = []
                for idx in byY {
                    let r = clusters[idx].unionRect
                    if let prevIdx = subgroups.last?.last {
                        let prevR = clusters[prevIdx].unionRect
                        let vOver = min(Double(prevR.maxY), Double(r.maxY)) - max(Double(prevR.minY), Double(r.minY))
                        let vGap = Double(r.minY - prevR.maxY)
                        if vOver <= 2.0 && vGap <= 160.0 {
                            subgroups[subgroups.count - 1].append(idx)
                        } else {
                            subgroups.append([idx])
                        }
                    } else {
                        subgroups.append([idx])
                    }
                }
                for members in subgroups where members.count >= 2 {
                    let sortedMinXs = members.map { Double(clusters[$0].unionRect.minX) }.sorted()
                    var railX = sortedMinXs[sortedMinXs.count / 2].rounded()
                    let hitsLeftObstacle = members.contains { m in
                        let mr = clusters[m].unionRect
                        let probe = CGRect(
                            x: max(0.0, railX - 1.5),
                            y: Double(mr.minY) + 1.0,
                            width: 2.0,
                            height: max(2.0, Double(mr.height) - 2.0)
                        )
                        return hasInkOrObstacleInRect(probe, obstacleMask: partition.obstacleMask, glyphInkMask: nil)
                    }
                    if hitsLeftObstacle {
                        railX = sortedMinXs.last!.rounded(.up)
                    }
                    for m in members {
                        for rIdx in clusters[m].rects.indices {
                            let old = clusters[m].rects[rIdx]
                            if abs(Double(old.minX) - railX) <= 6.5 && Double(old.maxX) - railX >= 4.0 {
                                clusters[m].rects[rIdx] = CGRect(
                                    x: CGFloat(railX),
                                    y: old.minY,
                                    width: old.maxX - CGFloat(railX),
                                    height: old.height
                                )
                            }
                        }
                    }
                }
            }
        }

        // Convert clusters into planned blocks with STRICT alignment & territory expansion
        var planned: [V3PlannedBlock] = []
        let allUnionRects = clusters.map(\.unionRect)

        for (idx, c) in clusters.enumerated() {
            let uid = "u\(idx + 1)"
            let unionRect = c.unionRect
            let container = containerMap[c.containerID]
            let cBounds = container?.boundsPt ?? CGRect(origin: .zero, size: canvasSize)
            let isTilted = c.lines.count == 1 && abs(c.lines[0].line.quad.angleDeg(in: canvasSize)) >= 2.0

            let align = determineAlignment(
                rects: c.rects,
                unionRect: unionRect,
                backbone: c.backbone,
                refBodyPt: refBodyPt,
                containerBounds: cBounds,
                containerKind: container?.kind ?? .page,
                canvasSize: canvasSize
            )

            var bgKind = V3RegionPartitioner.classifyBackground(
                buffer: buffer,
                rectPt: unionRect,
                canvasSize: canvasSize
            )
            if bgKind == .textured,
               let card = container, card.kind == .card,
               let gMask = glyphInkMask {
                let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
                let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
                let x0 = max(0, Int(floor(Double(unionRect.minX) * sx)) + 1)
                let y0 = max(0, Int(floor(Double(unionRect.minY) * sy)) + 1)
                let x1 = min(buffer.width - 1, Int(ceil(Double(unionRect.maxX) * sx)) - 2)
                let y1 = min(buffer.height - 1, Int(ceil(Double(unionRect.maxY) * sy)) - 2)
                if x1 > x0, y1 > y0 {
                    let cardLab = card.estimatedBg.toLab()
                    let stepX = max(1, (x1 - x0) / 48)
                    let stepY = max(1, (y1 - y0) / 32)
                    var total = 0, match = 0
                    var py = y0
                    while py <= y1 {
                        var px = x0
                        while px <= x1 {
                            let mx = min(gMask.width - 1, max(0, Int(Double(px) / Double(buffer.width) * Double(gMask.width))))
                            let my = min(gMask.height - 1, max(0, Int(Double(py) / Double(buffer.height) * Double(gMask.height))))
                            let clear = gMask.data[my * gMask.width + mx] == 0
                                && gMask.data[my * gMask.width + max(0, mx - 1)] == 0
                                && gMask.data[my * gMask.width + min(gMask.width - 1, mx + 1)] == 0
                                && gMask.data[max(0, my - 1) * gMask.width + mx] == 0
                                && gMask.data[min(gMask.height - 1, my + 1) * gMask.width + mx] == 0
                            if clear {
                                total += 1
                                let c = buffer.pixelRGB(x: px, y: py)
                                if V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab().deltaE(to: cardLab) <= 2.2 {
                                    match += 1
                                }
                            }
                            px += stepX
                        }
                        py += stepY
                    }
                    if total >= 24 && Double(match) / Double(total) >= 0.96 {
                        bgKind = .flat(card.estimatedBg)
                    }
                }
            }
            let joinedSource = joinClusterTexts(c.lines.map(\.line.text))
            let isFormula = isStandaloneDisplayFormula(joinedSource)
            let isDiagramNoise = isDiagramMathOrSubscriptNoise(joinedSource, lineCount: c.lines.count, rectPt: unionRect)
            let isTrans = !RegionBlockMerger.isCodeIdentifier(joinedSource)
                && !RegionBlockMerger.isPureMathOrNumeric(joinedSource)
                && !isFormula
                && !isDiagramNoise
                && !isSourceCodeStatement(joinedSource)

            let quad: Quad = (isTilted || c.lines[0].line.isVertical)
                ? c.lines[0].line.quad
                : Quad(topLeftRect: CGRect(
                    x: unionRect.minX / canvasSize.width,
                    y: unionRect.minY / canvasSize.height,
                    width: unionRect.width / canvasSize.width,
                    height: unionRect.height / canvasSize.height
                ))
            let angleDeg = quad.angleDeg(in: canvasSize)
            let avgLineH = c.rects.map { Double($0.height) }.reduce(0, +) / Double(max(1, c.rects.count))

            let decision = V3ModeClassifier.classify(
                unionRect: unionRect,
                lineCount: c.lines.count,
                sourceText: joinedSource,
                angleDeg: angleDeg,
                isVertical: c.lines[0].line.isVertical,
                align: align,
                background: bgKind,
                container: container,
                canvasSize: canvasSize,
                obstacleMask: partition.obstacleMask,
                lineHeightPt: avgLineH
            )
            let mode = decision.mode

            // Expand territory within container bounds up to siblings & obstacles (4pt margin)
            let territoryRect = computeExpandedTerritory(
                index: idx,
                origRect: unionRect,
                allRects: allUnionRects,
                containerBounds: cBounds,
                containerKind: container?.kind ?? .page,
                mode: mode,
                align: align,
                fontPt: c.backbone.fontPt,
                lineHeightPt: avgLineH,
                obstacleMask: partition.obstacleMask,
                canvasSize: canvasSize
            )
            var territory = V3RegionMask(canvasSize: canvasSize, filledRects: [territoryRect])
            if !isTilted && !c.lines[0].line.isVertical {
                // Subtract genuine external obstacles from BOTH Flow and Anchor territories
                let externalObs = partition.obstacleMask
                territory = territory.subtracting(externalObs)
                // Ensure non-obstacle pixels inside origRect stay available
                let srcOnly = V3RegionMask(canvasSize: canvasSize, filledRects: [unionRect])
                let resObs = externalObs.width == territory.width && externalObs.height == territory.height
                    ? externalObs
                    : externalObs.resampled(width: territory.width, height: territory.height)
                for i in territory.data.indices where srcOnly.data[i] != 0 && resObs.data[i] == 0 {
                    territory.data[i] = 1
                }
                // For Anchor units, shrink territory to a clean single rectangle around origRect so
                // rounded-corner notches never split toRectsPt() into disconnected strips.
                if !mode.isFlow {
                    let cleanAnchorRect = largestCleanRect(
                        in: territory,
                        around: unionRect,
                        boundsPt: territoryRect
                    )
                    territory = V3RegionMask(canvasSize: canvasSize, filledRects: [cleanAnchorRect])
                }
            }

            let charBudget: Int? = mode.isFlow
                ? nil
                : max(2, Int(floor(Double(territoryRect.width) / max(9.0, c.backbone.fontPt * 0.94))))

            let coverRects: [CGRect] = c.lines.compactMap { ls -> CGRect? in
                var lineUnion = ls.line.quad.boundingRectPt(in: canvasSize)
                for ws in ls.wordStyles {
                    lineUnion = lineUnion.union(ws.word.quad.boundingRectPt(in: canvasSize))
                }
                let r = lineUnion
                    .insetBy(dx: -1.5, dy: -2.0)
                    .intersection(CGRect(origin: .zero, size: canvasSize))
                return (!r.isNull && r.width > 1 && r.height > 1) ? r : nil
            }

            var blockBackbone = c.backbone
            if !isTilted && !c.lines[0].line.isVertical {
                blockBackbone.ink = measureBlockPerceivedInk(
                    buffer: buffer,
                    rectPt: unionRect,
                    canvasSize: canvasSize,
                    fallback: c.backbone.ink
                )
            }

            planned.append(V3PlannedBlock(
                id: uid,
                containerID: c.containerID,
                quad: quad,
                lineRectsPt: c.rects,
                source: joinedSource,
                lineStyles: c.lines,
                backboneStyle: blockBackbone,
                mode: mode,
                background: bgKind,
                isTranslatable: isTrans,
                lineHeightPt: avgLineH,
                territory: territory,
                modeReason: decision.reason,
                isUIControl: decision.isUIControl,
                maxCharBudget: charBudget,
                sourceCoverRectsPt: coverRects
            ))
        }

        // Enforce pairwise disjoint territories deterministically (source rect keeps priority)
        for i in planned.indices {
            for j in planned.indices where j > i {
                if planned[i].territory.intersects(planned[j].territory) {
                    let ri = planned[i].quad.boundingRectPt(in: canvasSize)
                    let rj = planned[j].quad.boundingRectPt(in: canvasSize)
                    if ri.height * ri.width <= rj.height * rj.width {
                        planned[j].territory = planned[j].territory.subtracting(planned[i].territory)
                    } else {
                        planned[i].territory = planned[i].territory.subtracting(planned[j].territory)
                    }
                }
            }
        }

        return planned
    }

    /// Strict geometry-based alignment detection (ZERO `midX ≈ 500` page-center guessing!).
    public static func determineAlignment(
        rects: [CGRect],
        unionRect: CGRect,
        backbone: V3TextStyle,
        refBodyPt: Double,
        containerBounds: CGRect,
        containerKind: V3Container.Kind,
        canvasSize: CGSize
    ) -> AnchorEdge {
        if rects.count >= 2 {
            // Exclude a very short final line from center-alignment spread
            let fullLines = rects.count >= 3 && rects.last!.width < rects[0].width * 0.55
                ? Array(rects.dropLast())
                : rects
            let leftMin = rects.map { Double($0.minX) }.min()!
            let leftMax = rects.map { Double($0.minX) }.max()!
            let leftSpread = leftMax - leftMin
            if leftSpread <= 8.0 {
                return .leading
            }
            let midMin = fullLines.map { Double($0.midX) }.min()!
            let midMax = fullLines.map { Double($0.midX) }.max()!
            let rightMin = fullLines.map { Double($0.maxX) }.min()!
            let rightMax = fullLines.map { Double($0.maxX) }.max()!
            if (midMax - midMin) <= 7.0 && leftSpread > 10.0 {
                return .center
            }
            if (rightMax - rightMin) <= 7.0 && leftSpread > 10.0 {
                return .trailing
            }
            return .leading
        }

        // Single line
        let r = rects[0]
        let leftMargin = Double(r.minX - containerBounds.minX)
        let rightMargin = Double(containerBounds.maxX - r.maxX)

        // Small containers (cards, nodes, table cells, badges)
        if Double(containerBounds.width) < Double(canvasSize.width) * 0.45 && containerKind != .page {
            if abs(leftMargin - rightMargin) <= 8.0 && leftMargin >= 5.0 && rightMargin >= 5.0 {
                return .center
            }
            if rightMargin <= 10.0 && leftMargin >= rightMargin + 20.0 {
                return .trailing
            }
            return .leading
        }

        // Page / large panel: only genuine standalone centered display titles!
        let isLargeTitle = backbone.fontPt >= max(16.0, refBodyPt * 1.25)
        let isNarrowEnough = Double(r.width) < Double(containerBounds.width) * 0.65
        let symmetricMargins = leftMargin >= Double(containerBounds.width) * 0.18
            && rightMargin >= Double(containerBounds.width) * 0.18
            && abs(leftMargin - rightMargin) <= 14.0
        if isLargeTitle && isNarrowEnough && symmetricMargins {
            return .center
        }

        return .leading
    }

    /// Re-attaches verbatim inline code runs & highlight pills from `sourceRuns` onto translated text.
    public static func attachInlineStyles(
        translation: String,
        sourceRuns: [V3StyleRun],
        baseStyle: V3TextStyle
    ) -> [V3StyleRun]? {
        let special = sourceRuns.filter { $0.isCode || $0.style.highlight != nil }
        guard !special.isEmpty else { return nil }
        let nsTrans = translation as NSString
        var out: [V3StyleRun] = []
        var runIdx = 1
        for sr in special {
            let token = sr.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.count >= 2 else { continue }
            let range = nsTrans.range(of: token)
            if range.location != NSNotFound && range.length > 0 {
                var st = sr.style
                st.fontPt = baseStyle.fontPt
                out.append(V3StyleRun(
                    id: "tr\(runIdx)",
                    utf16Location: range.location,
                    utf16Length: range.length,
                    text: token,
                    style: st,
                    isCode: sr.isCode
                ))
                runIdx += 1
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func computeExpandedTerritory(
        index: Int,
        origRect: CGRect,
        allRects: [CGRect],
        containerBounds: CGRect,
        containerKind: V3Container.Kind,
        mode: LayoutMode,
        align: AnchorEdge,
        fontPt: Double,
        lineHeightPt: Double,
        obstacleMask: V3RegionMask,
        canvasSize: CGSize
    ) -> CGRect {
        let edgePad = (containerKind == .card || containerKind == .bubble || containerKind == .tableCell) ? 2.0 : 4.0
        let isPage = (containerKind == .page)
        let topPad = (isPage && Double(origRect.minY - containerBounds.minY) <= 6.0) ? 0.5 : 1.5
        let botPad = (isPage && Double(containerBounds.maxY - origRect.maxY) <= 6.0) ? 0.5 : edgePad
        let leftPad = (isPage && Double(origRect.minX - containerBounds.minX) <= 6.0) ? 0.5 : edgePad
        let rightPad = (isPage && Double(containerBounds.maxX - origRect.maxX) <= 6.0) ? 0.5 : edgePad
        let gutter = 4.0
        var minX = max(Double(containerBounds.minX) + leftPad, Double(origRect.minX))
        var maxX = min(Double(containerBounds.maxX) - rightPad, Double(origRect.maxX))
        var minY = max(Double(containerBounds.minY) + topPad, Double(origRect.minY))
        var maxY = min(Double(containerBounds.maxY) - botPad, Double(origRect.maxY))

        if mode.isFlow {
            maxX = Double(containerBounds.maxX) - edgePad
            // Clamp right edge to nearest sibling in same horizontal band
            for (j, other) in allRects.enumerated() where j != index {
                let vOver = min(Double(other.maxY), maxY + lineHeightPt * 0.5) - max(Double(other.minY), minY)
                if vOver > 0 && Double(other.minX) >= Double(origRect.maxX) - 2.0 {
                    maxX = min(maxX, max(Double(origRect.maxX), Double(other.minX) - gutter))
                }
            }
            // Allow Flow paragraph to grow downward into free space inside its column/container
            var limitY = Double(containerBounds.maxY) - edgePad
            for (j, other) in allRects.enumerated() where j != index {
                let hOver = min(Double(other.maxX), maxX) - max(Double(other.minX), minX)
                if hOver > 4.0 && Double(other.minY) >= Double(origRect.maxY) - 2.0 {
                    let rawGap = Double(other.minY) - Double(origRect.maxY)
                    let paraGutter = rawGap >= 6.0 ? max(gutter, min(fontPt * 0.70, rawGap * 0.75)) : gutter
                    limitY = min(limitY, max(Double(origRect.maxY), Double(other.minY) - paraGutter))
                }
            }
            maxY = max(Double(origRect.maxY), limitY)
            clampAtObstacleWalls(minX: &minX, maxX: &maxX, maxY: &maxY, origRect: origRect, isFlow: true, obstacleMask: obstacleMask)
        } else {
            // Anchor expands horizontally along text direction AND gets vertical CJK breathing room centered on origRect.midY
            var roomLeft = Double(containerBounds.minX) + edgePad
            var roomRight = Double(containerBounds.maxX) - edgePad
            for (j, other) in allRects.enumerated() where j != index {
                let vOver = min(Double(other.maxY), Double(origRect.maxY)) - max(Double(other.minY), Double(origRect.minY))
                guard vOver > 2.0 else { continue }
                if Double(other.minX) >= Double(origRect.maxX) - 2.0 {
                    roomRight = min(roomRight, max(Double(origRect.maxX), Double(other.minX) - gutter))
                }
                if Double(other.maxX) <= Double(origRect.minX) + 2.0 {
                    roomLeft = max(roomLeft, min(Double(origRect.minX), Double(other.maxX) + gutter))
                }
            }
            switch align {
            case .leading:
                maxX = max(Double(origRect.maxX), roomRight)
            case .trailing:
                minX = min(Double(origRect.minX), roomLeft)
            case .center:
                let half = min(Double(origRect.midX) - roomLeft, roomRight - Double(origRect.midX))
                let effHalf = max(Double(origRect.width) * 0.5, half)
                minX = max(roomLeft, Double(origRect.midX) - effHalf)
                maxX = min(roomRight, Double(origRect.midX) + effHalf)
            }
            var dummyMaxY = maxY
            clampAtObstacleWalls(minX: &minX, maxX: &maxX, maxY: &dummyMaxY, origRect: origRect, isFlow: false, obstacleMask: obstacleMask)

            // Vertical breathing room for CJK ascent+descent (1.55x fontPt) centered on origRect.midY
            var topLim = Double(containerBounds.minY) + 1.0
            var botLim = Double(containerBounds.maxY) - 1.0
            for (j, other) in allRects.enumerated() where j != index {
                let hOver = min(Double(other.maxX), maxX) - max(Double(other.minX), minX)
                guard hOver > 4.0 else { continue }
                if Double(other.maxY) <= Double(origRect.minY) + 1.0 {
                    let gap = Double(origRect.minY - other.maxY)
                    let bound = gap < 5.0 ? (Double(other.maxY) + Double(origRect.minY)) * 0.5 - 0.3 : Double(other.maxY) + 2.0
                    topLim = max(topLim, bound)
                }
                if Double(other.minY) >= Double(origRect.maxY) - 1.0 {
                    let gap = Double(other.minY - origRect.maxY)
                    let bound = gap < 5.0 ? (Double(origRect.maxY) + Double(other.minY)) * 0.5 - 0.3 : Double(other.minY) - 2.0
                    botLim = min(botLim, bound)
                }
            }
            let minNeededH = max(Double(origRect.height), ceil(fontPt * 1.55))
            if containerKind == .card || containerKind == .bubble || containerKind == .tableCell {
                let halfRoom = max(minNeededH * 0.5, min(Double(origRect.midY) - topLim, botLim - Double(origRect.midY)))
                minY = max(topLim, Double(origRect.midY) - halfRoom)
                maxY = min(botLim, Double(origRect.midY) + halfRoom)
            } else {
                let halfNeed = minNeededH * 0.5
                minY = max(topLim, min(Double(origRect.minY), Double(origRect.midY) - halfNeed))
                maxY = min(botLim, max(Double(origRect.maxY), Double(origRect.midY) + halfNeed))
            }
        }

        let rect = CGRect(
            x: max(0, minX),
            y: max(0, minY),
            width: max(Double(origRect.width), maxX - minX),
            height: max(Double(origRect.height), maxY - minY)
        )
        return rect.intersection(CGRect(origin: .zero, size: canvasSize))
    }

    private static func clampAtObstacleWalls(
        minX: inout Double,
        maxX: inout Double,
        maxY: inout Double,
        origRect: CGRect,
        isFlow: Bool,
        obstacleMask: V3RegionMask
    ) {
        let y0 = max(0, Int(floor((Double(origRect.minY) + 1.0) * obstacleMask.scaleY)))
        let y1 = min(obstacleMask.height - 1, Int(ceil((Double(origRect.maxY) - 1.0) * obstacleMask.scaleY)))
        if y1 >= y0 {
            let rowCount = y1 - y0 + 1
            // Scan rightward from origRect.maxX
            let rxStart = max(0, Int(ceil((Double(origRect.maxX) + 1.5) * obstacleMask.scaleX)))
            let rxEnd = min(obstacleMask.width - 1, Int(floor(maxX * obstacleMask.scaleX)))
            if rxEnd >= rxStart {
                for mx in rxStart...rxEnd {
                    var hits = 0
                    for my in y0...y1 where obstacleMask.data[my * obstacleMask.width + mx] != 0 {
                        hits += 1
                    }
                    if Double(hits) / Double(rowCount) >= 0.50 {
                        maxX = min(maxX, max(Double(origRect.maxX), Double(mx) / obstacleMask.scaleX - 2.5))
                        break
                    }
                }
            }
            // Scan leftward from origRect.minX
            let lxStart = min(obstacleMask.width - 1, Int(floor((Double(origRect.minX) - 1.5) * obstacleMask.scaleX)))
            let lxEnd = max(0, Int(ceil(minX * obstacleMask.scaleX)))
            if lxStart >= lxEnd {
                for mx in stride(from: lxStart, through: lxEnd, by: -1) {
                    var hits = 0
                    for my in y0...y1 where obstacleMask.data[my * obstacleMask.width + mx] != 0 {
                        hits += 1
                    }
                    if Double(hits) / Double(rowCount) >= 0.50 {
                        minX = max(minX, min(Double(origRect.minX), Double(mx + 1) / obstacleMask.scaleX + 2.5))
                        break
                    }
                }
            }
        }

        if isFlow {
            let x0 = max(0, Int(floor((minX + 2.0) * obstacleMask.scaleX)))
            let x1 = min(obstacleMask.width - 1, Int(ceil((maxX - 2.0) * obstacleMask.scaleX)))
            if x1 > x0 {
                let colCount = x1 - x0 + 1
                let dyStart = max(0, Int(ceil((Double(origRect.maxY) + 1.5) * obstacleMask.scaleY)))
                let dyEnd = min(obstacleMask.height - 1, Int(floor(maxY * obstacleMask.scaleY)))
                if dyEnd >= dyStart {
                    for my in dyStart...dyEnd {
                        var hits = 0
                        let row = my * obstacleMask.width
                        for mx in x0...x1 where obstacleMask.data[row + mx] != 0 {
                            hits += 1
                        }
                        if Double(hits) / Double(colCount) >= 0.55 {
                            maxY = min(maxY, max(Double(origRect.maxY), Double(my) / obstacleMask.scaleY - 2.5))
                            break
                        }
                    }
                }
            }
        }
    }

    private static func isSourceCodeStatement(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.hasPrefix("# ") || t.hasPrefix("// ") {
            let words = t.dropFirst(2).split(whereSeparator: \.isWhitespace)
            let alphaWords = words.filter { $0.contains(where: \.isLetter) }
            if alphaWords.count >= 4 { return false }
        }
        let tokens = t.split(whereSeparator: \.isWhitespace)
        if tokens.count <= 8,
           t.range(of: #"^(?:def|class|return|import|from|elif|else:|try:|except\b|finally:|for\s+\w+\s+in\b|while\s+.+:|if\s+.+:)\b"#, options: .regularExpression) != nil {
            return true
        }
        if tokens.count <= 5 && (t.hasPrefix("if not ") || t.contains("[-") || t.contains(":]") || t.contains("[]") || t.contains("I]") || t.contains("{}")) {
            return true
        }
        if tokens.count <= 6,
           t.range(of: #"^[A-Za-z_]\w*\s*=\s*[A-Za-z0-9_"'\[(\{]"#, options: .regularExpression) != nil {
            return true
        }
        if t.range(of: #"[a-z]+_[a-z0-9_]*:\s*\S+.*\|\s*[a-z]+_[a-z0-9_]*:"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func measureBlockPerceivedInk(
        buffer: RGBA8Buffer,
        rectPt: CGRect,
        canvasSize: CGSize,
        fallback: V3RGB
    ) -> V3RGB {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)))
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)))
        guard x1 > x0 + 2, y1 > y0 + 2 else { return fallback }

        var bRs: [Int] = [], bGs: [Int] = [], bBs: [Int] = []
        for x in x0...x1 {
            let t = buffer.pixelRGB(x: x, y: y0)
            let b = buffer.pixelRGB(x: x, y: y1)
            bRs.append(t.r); bGs.append(t.g); bBs.append(t.b)
            bRs.append(b.r); bGs.append(b.g); bBs.append(b.b)
        }
        bRs.sort(); bGs.sort(); bBs.sort()
        let mid = bRs.count / 2
        let bgLab = V3RGB(r: UInt8(bRs[mid]), g: UInt8(bGs[mid]), b: UInt8(bBs[mid])).toLab()

        var samples: [(dE: Double, r: UInt8, g: UInt8, b: UInt8)] = []
        for y in stride(from: y0, through: y1, by: 2) {
            for x in stride(from: x0, through: x1, by: 2) {
                let c = buffer.pixelRGB(x: x, y: y)
                let rgb = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b))
                let d = rgb.toLab().deltaE(to: bgLab)
                if d > 12.0 {
                    samples.append((d, rgb.r, rgb.g, rgb.b))
                }
            }
        }
        guard samples.count >= 6 else { return fallback }
        samples.sort { $0.dE > $1.dE }
        let takeCount = min(samples.count, max(3, Int((Double(samples.count) * 0.20).rounded(.up))))
        let top = Array(samples.prefix(takeCount))
        let rs = top.map(\.r).sorted()
        let gs = top.map(\.g).sorted()
        let bs = top.map(\.b).sorted()
        let im = takeCount / 2
        return V3RGB(r: rs[im], g: gs[im], b: bs[im])
    }

    public static func cleanSingleSubRect(
        in mask: V3RegionMask,
        around origRect: CGRect,
        boundsPt: CGRect
    ) -> CGRect? {
        let minY = Double(boundsPt.minY)
        let maxY = Double(boundsPt.maxY)
        let spans = mask.availableSpans(minYPt: Double(origRect.minY) + 1.0, maxYPt: Double(origRect.maxY) - 1.0)
        guard let bestSpan = spans.first(where: { Double(origRect.midX) >= $0.minX - 1.0 && Double(origRect.midX) <= $0.maxX + 1.0 })
            ?? spans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }) else {
            return nil
        }
        var cleanMinY = minY
        var cleanMaxY = maxY
        let fullSpans = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
        if !fullSpans.contains(where: { $0.minX <= bestSpan.minX + 2.0 && $0.maxX >= bestSpan.maxX - 2.0 }) {
            let targetW = max(Double(origRect.width) * 0.85, (bestSpan.maxX - bestSpan.minX) * 0.85)
            while cleanMinY + 2.0 < cleanMaxY {
                let s = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
                if s.contains(where: { ($0.maxX - $0.minX) >= targetW }) { break }
                cleanMinY += 1.0
            }
            while cleanMaxY - 2.0 > cleanMinY {
                let s = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
                if s.contains(where: { ($0.maxX - $0.minX) >= targetW }) { break }
                cleanMaxY -= 1.0
            }
        }
        let finalSpans = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
        if let fs = finalSpans.first(where: { Double(origRect.midX) >= $0.minX - 1.0 && Double(origRect.midX) <= $0.maxX + 1.0 })
            ?? finalSpans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }) {
            let w = fs.maxX - fs.minX
            let h = cleanMaxY - cleanMinY
            guard w >= 8.0, h >= 8.0 else { return nil }
            return CGRect(x: fs.minX, y: cleanMinY, width: w, height: h)
        }
        return nil
    }

    private static func largestCleanRect(
        in mask: V3RegionMask,
        around origRect: CGRect,
        boundsPt: CGRect
    ) -> CGRect {
        let minY = Double(boundsPt.minY)
        let maxY = Double(boundsPt.maxY)
        let spans = mask.availableSpans(minYPt: Double(origRect.minY) + 1.0, maxYPt: Double(origRect.maxY) - 1.0)
        guard let bestSpan = spans.first(where: { Double(origRect.midX) >= $0.minX - 1.0 && Double(origRect.midX) <= $0.maxX + 1.0 })
            ?? spans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }) else {
            return origRect
        }
        // Check if full boundsPt Y range is clean across [bestSpan.minX, bestSpan.maxX]; otherwise tighten Y
        var cleanMinY = minY
        var cleanMaxY = maxY
        let fullSpans = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
        if !fullSpans.contains(where: { $0.minX <= bestSpan.minX + 2.0 && $0.maxX >= bestSpan.maxX - 2.0 }) {
            // Step inward from top/bottom until we get a clean horizontal span >= 85% of bestSpan width
            let targetW = max(Double(origRect.width), (bestSpan.maxX - bestSpan.minX) * 0.85)
            while cleanMinY < Double(origRect.minY) {
                let s = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
                if s.contains(where: { ($0.maxX - $0.minX) >= targetW }) { break }
                cleanMinY += 1.0
            }
            while cleanMaxY > Double(origRect.maxY) {
                let s = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
                if s.contains(where: { ($0.maxX - $0.minX) >= targetW }) { break }
                cleanMaxY -= 1.0
            }
        }
        let finalSpans = mask.availableSpans(minYPt: cleanMinY, maxYPt: cleanMaxY)
        if let fs = finalSpans.first(where: { Double(origRect.midX) >= $0.minX - 1.0 && Double(origRect.midX) <= $0.maxX + 1.0 })
            ?? finalSpans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }) {
            return CGRect(x: fs.minX, y: cleanMinY, width: max(Double(origRect.width), fs.maxX - fs.minX), height: max(4.0, cleanMaxY - cleanMinY))
        }
        return CGRect(x: bestSpan.minX, y: cleanMinY, width: max(Double(origRect.width), bestSpan.maxX - bestSpan.minX), height: max(4.0, cleanMaxY - cleanMinY))
    }

    private static func isDiagramMathOrSubscriptNoise(_ text: String, lineCount: Int, rectPt: CGRect) -> Bool {
        guard lineCount == 1, rectPt.height <= 22.0, rectPt.width <= 58.0 else { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(" "), t.count <= 8 else { return false }
        if t.contains(",") || t.contains("~") || t.contains("->") || t.contains("∈") || t.contains("ℝ") || t.contains("Δ") {
            return true
        }
        if t.range(of: "^[A-Z]{1,3}[0-9]+[A-Za-z0-9]*$", options: .regularExpression) != nil {
            return true
        }
        if t.range(of: "^[A-Z]{0,2}[BREF]{2}V$", options: .regularExpression) != nil {
            return true
        }
        let commonShortWords: Set<String> = [
            "all", "new", "add", "run", "set", "get", "top", "end", "yes", "no", "ok", "id", "on", "off",
            "ago", "ms", "sec", "min", "day", "log", "map", "app", "web", "tab", "row", "col", "key", "url",
            "api", "pro", "max", "avg", "sum", "out", "err", "src", "dst", "opt", "val", "var", "let", "def",
            "int", "str", "nil", "see", "use", "via", "per", "for", "and", "the", "not", "any", "one", "two"
        ]
        if rectPt.height <= 20.0 && rectPt.width <= 36.0 && t.count <= 3 && t == t.lowercased() && !commonShortWords.contains(t) {
            return true
        }
        return false
    }

    private static func isStandaloneDisplayFormula(_ text: String) -> Bool {
        if LocalCoordinateSystem.isStandaloneFormulaText(text) { return true }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        // Equation numbered display lines like "... (7)" or "Z,exp (-Bd3)"
        if t.range(of: #"\(\d{1,2}\)$"#, options: .regularExpression) != nil
            && (t.contains("=") || t.contains("exp") || t.contains("log") || t.contains("∑") || t.contains("∫")) {
            return true
        }
        if t.range(of: #"\b(?:exp|sin|cos|log|arg\s*min|arg\s*max)\s*\("#, options: .regularExpression) != nil
            && t.split(whereSeparator: \.isWhitespace).count <= 6 {
            return true
        }
        return false
    }

    private static func hasHorizontalObstacle(
        between top: CGRect,
        and bottom: CGRect,
        obstacleMask: V3RegionMask
    ) -> Bool {
        let y0 = Int(Double(top.maxY) * obstacleMask.scaleY)
        let y1 = Int(Double(bottom.minY) * obstacleMask.scaleY)
        guard y1 > y0 else { return false }
        let x0 = max(0, Int(Double(max(top.minX, bottom.minX)) * obstacleMask.scaleX))
        let x1 = min(obstacleMask.width - 1, Int(Double(min(top.maxX, bottom.maxX)) * obstacleMask.scaleX))
        guard x1 > x0 + 8 else { return false }
        let span = x1 - x0 + 1
        for y in y0..<min(obstacleMask.height, y1) {
            var hits = 0
            let row = y * obstacleMask.width
            for x in x0...x1 where obstacleMask.data[row + x] != 0 {
                hits += 1
            }
            if Double(hits) / Double(span) >= 0.72 { return true }
        }
        return false
    }

    private static func hasInkOrObstacleInRect(
        _ rectPt: CGRect,
        obstacleMask: V3RegionMask,
        glyphInkMask: V3RegionMask?
    ) -> Bool {
        func exceedsDensity(in mask: V3RegionMask) -> Bool {
            let x0 = max(0, Int(floor(Double(rectPt.minX) * mask.scaleX)))
            let x1 = min(mask.width - 1, Int(ceil(Double(rectPt.maxX) * mask.scaleX)))
            let y0 = max(0, Int(floor(Double(rectPt.minY) * mask.scaleY)))
            let y1 = min(mask.height - 1, Int(ceil(Double(rectPt.maxY) * mask.scaleY)))
            guard x1 >= x0, y1 >= y0 else { return false }
            var hits = 0
            var total = 0
            for y in y0...y1 {
                let row = y * mask.width
                for x in x0...x1 {
                    total += 1
                    if mask.data[row + x] != 0 {
                        hits += 1
                    }
                }
            }
            return Double(hits) / Double(max(1, total)) >= 0.015
        }
        if exceedsDensity(in: obstacleMask) { return true }
        if let gMask = glyphInkMask, exceedsDensity(in: gMask) { return true }
        return false
    }

    private static func hasDiscreteLeadingIconObstacle(
        before rect: CGRect,
        prevRect: CGRect,
        obstacleMask: V3RegionMask
    ) -> Bool {
        let gapY0Pt = Double(prevRect.maxY) + 1.5
        let gapY1Pt = Double(rect.minY) - 1.5
        guard gapY1Pt > gapY0Pt else { return false }

        let x0Pt = max(0.0, Double(rect.minX) - 36.0)
        let x1Pt = max(0.0, Double(rect.minX) - 2.5)
        guard x1Pt > x0Pt else { return false }

        let x0 = max(0, Int(floor(x0Pt * obstacleMask.scaleX)))
        let x1 = min(obstacleMask.width - 1, Int(ceil(x1Pt * obstacleMask.scaleX)))
        let y0 = max(0, Int(floor((Double(rect.minY) + 1.0) * obstacleMask.scaleY)))
        let y1 = min(obstacleMask.height - 1, Int(ceil((Double(rect.maxY) - 1.0) * obstacleMask.scaleY)))
        let gy0 = max(0, Int(floor(gapY0Pt * obstacleMask.scaleY)))
        let gy1 = min(obstacleMask.height - 1, Int(ceil(gapY1Pt * obstacleMask.scaleY)))
        guard x1 > x0, y1 > y0, gy1 >= gy0 else { return false }

        var discreteIconCols = 0
        var discreteIconHits = 0
        for x in x0...x1 {
            var hasGapInk = false
            for y in gy0...gy1 where obstacleMask.data[y * obstacleMask.width + x] != 0 {
                hasGapInk = true
                break
            }
            if hasGapInk { continue } // ignore continuous vertical borders/dividers

            var colHits = 0
            for y in y0...y1 where obstacleMask.data[y * obstacleMask.width + x] != 0 {
                colHits += 1
            }
            if colHits > 0 {
                discreteIconCols += 1
                discreteIconHits += colHits
            }
        }

        let iconSpanPt = Double(discreteIconCols) / max(0.1, obstacleMask.scaleX)
        return iconSpanPt >= 5.0 && discreteIconHits >= 6
    }

    private static func joinClusterTexts(_ lines: [String]) -> String {
        guard var out = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        for next in lines.dropFirst() {
            let t = next.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if out.hasSuffix("-"), let f = t.first, f.isLowercase {
                out.removeLast()
                out += t
            } else {
                out += " " + t
            }
        }
        return out
    }
}
