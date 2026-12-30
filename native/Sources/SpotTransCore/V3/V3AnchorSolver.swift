import CoreGraphics
import CoreText
import Foundation

/// S6 Anchor Solver:
/// Solves sparse labels, UI controls, table cells, and tilted/vertical labels pinned strictly
/// to their original anchor point and angle (M5 <= 2 pt, <= 1 deg; M7 = 0).
public enum V3AnchorSolver {
    public static func maxAvailableScale(
        unit: V3Unit,
        groupStyle: V3TextStyle,
        containerKind: V3Container.Kind,
        obstacleMask: V3RegionMask?,
        allowTwoLineWrap: Bool = true
    ) -> Double {
        let floorScale = V3StyleGroup(id: unit.styleGroupID, style: groupStyle, memberIDs: []).minScaleFloor
        let text = (unit.translation ?? unit.source).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return 1.0 }

        // 1. Try s = 1.0 single-line
        if solve(unit: unit, text: text, runs: unit.translatedRuns, baseStyle: groupStyle, scale: 1.0, containerKind: containerKind, obstacleMask: obstacleMask, allowTwoLineWrap: false) != nil {
            return 1.0
        }

        // 2. Binary search single-line in [floorScale, 1.0]
        var lo = floorScale
        var hi = 1.0
        var best: Double? = nil
        for _ in 0..<8 {
            let mid = (lo + hi) * 0.5
            if solve(unit: unit, text: text, runs: unit.translatedRuns, baseStyle: groupStyle, scale: mid, containerKind: containerKind, obstacleMask: obstacleMask, allowTwoLineWrap: false) != nil {
                best = mid
                lo = mid
            } else {
                hi = mid
            }
        }
        if let best { return best }

        // 3. Try 2-line symmetric box wrap at floorScale if permitted
        if allowTwoLineWrap, !unit.isUIControl, containerKind != .tableCell,
           solve(unit: unit, text: text, runs: unit.translatedRuns, baseStyle: groupStyle, scale: floorScale, containerKind: containerKind, obstacleMask: obstacleMask, allowTwoLineWrap: true) != nil {
            return floorScale
        }

        return floorScale - 0.05
    }

    public static func solve(
        unit: V3Unit,
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double,
        containerKind: V3Container.Kind,
        obstacleMask: V3RegionMask?,
        allowTwoLineWrap: Bool
    ) -> V3SolvedLayout? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let canvasSize = unit.territory.canvasSize
        let origRect = unit.quad.boundingRectPt(in: canvasSize)
        guard !trimmed.isEmpty else {
            return V3SolvedLayout(fontPt: baseStyle.fontPt * scale, lineSpacingPt: 0, canvasFramePt: origRect, angleDeg: unit.quad.angleDeg(in: canvasSize), lines: [])
        }

        let angleDeg = unit.quad.angleDeg(in: canvasSize)
        if abs(angleDeg) >= 2.0 {
            return solveOriented(
                unit: unit,
                text: trimmed,
                runs: runs,
                baseStyle: baseStyle,
                scale: scale,
                angleDeg: angleDeg,
                obstacleMask: obstacleMask
            )
        }

        let fontPt = baseStyle.fontPt * scale
        let (attr, slices) = V3CoreTextTypesetter.buildAttributedString(text: trimmed, runs: runs, baseStyle: baseStyle, scale: scale)
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let nsText = trimmed as NSString
        let totalLen = nsText.length
        let baseFont = V3CoreTextTypesetter.makeCTFont(family: baseStyle.family, weight: baseStyle.weight, sizePt: fontPt)
        let defaultAsc = Double(CTFontGetAscent(baseFont))
        let defaultDesc = Double(CTFontGetDescent(baseFont))

        let edge = unit.mode.anchorEdge
        let anchorY = Double(origRect.midY)
        let singleLineH = defaultAsc + defaultDesc
        let singleTop = anchorY - singleLineH * 0.5
        let terrBounds = unit.territory.boundingRectPt
        let minYAllowed = terrBounds.isEmpty ? Double(origRect.minY) : Double(terrBounds.minY)
        let maxYAllowed = terrBounds.isEmpty ? Double(origRect.maxY) : Double(terrBounds.maxY)

        // Check horizontal span around anchorY
        let span = pickAnchorSpan(
            territory: unit.territory,
            minY: singleTop,
            maxY: singleTop + singleLineH,
            origRect: origRect,
            edge: edge,
            fallbackBounds: terrBounds
        )
        let availW = availableWidth(in: span, origRect: origRect, edge: edge)

        let fullLine = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: totalLen))
        var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
        let fullW = Double(CTLineGetTypographicBounds(fullLine, &asc, &desc, &lead))
        let actualAsc = max(defaultAsc, Double(asc))
        let actualDesc = max(defaultDesc, Double(desc))
        let actualH = actualAsc + actualDesc
        let rawLineTop = anchorY - actualH * 0.5
        let clampedTop = (maxYAllowed - minYAllowed) >= actualH
            ? min(max(rawLineTop, minYAllowed), maxYAllowed - actualH)
            : rawLineTop
        let lineTop = abs(clampedTop - rawLineTop) <= 1.6 ? clampedTop : rawLineTop

        let terrRects = unit.territory.toRectsPt()
        if fullW <= availW - 0.2
            && lineTop >= minYAllowed - 0.05
            && (lineTop + actualH) <= maxYAllowed + 0.05 {
            let fullRowSpans = unit.territory.availableSpans(minYPt: lineTop, maxYPt: lineTop + actualH)
            var originX = pinnedOriginX(origRect: origRect, lineW: fullW, edge: edge)
            if !unit.isUIControl,
               let snapSpan = fullRowSpans.first(where: {
                   ($0.maxX - $0.minX) >= max(fullW + 8.0, Double(origRect.width) + 12.0)
                       && Double(originX) >= $0.minX - 1.6
                       && Double(originX + fullW) <= $0.maxX + 1.6
               }) {
                originX = min(max(Double(originX), snapSpan.minX), max(snapSpan.minX, snapSpan.maxX - fullW))
            }
            let framePt = CGRect(x: originX, y: lineTop, width: max(1.0, fullW), height: max(1.0, actualH))
            let exactRowMatch = fullRowSpans.contains { s in
                Double(framePt.minX) >= s.minX && Double(framePt.maxX) <= s.maxX
            }
            let rectContained = terrRects.isEmpty || terrRects.contains { t in
                framePt.minX >= t.minX - 0.25 && framePt.maxX <= t.maxX + 0.25 &&
                framePt.minY >= t.minY - 0.25 && framePt.maxY <= t.maxY + 0.25
            }
            if rectContained && (exactRowMatch || (fullRowSpans.isEmpty && spanContains(span, framePt: framePt))) {
                let lineSlices = slices.map {
                    V3SolvedRunSlice(utf16Location: $0.utf16Location, utf16Length: $0.utf16Length, style: $0.style, isCode: $0.isCode)
                }
                let solvedLine = V3SolvedLine(
                    text: trimmed,
                    baselineOriginPt: CGPoint(x: originX, y: lineTop + actualAsc),
                    framePt: framePt,
                    ascentPt: actualAsc,
                    descentPt: actualDesc,
                    slices: lineSlices,
                    highlights: [],
                    atoms: []
                )
                return V3SolvedLayout(
                    fontPt: fontPt,
                    lineSpacingPt: 0,
                    canvasFramePt: framePt,
                    angleDeg: angleDeg,
                    lines: [solvedLine]
                )
            }
        }

        // Backoff Step 4: 2-line symmetric wrap centered on anchorY (only if non-UIControl & non-tableCell)
        if allowTwoLineWrap, !unit.isUIControl, containerKind != .tableCell {
            let spacing = max(1.0, fontPt * 0.15)
            let twoLineH = singleLineH * 2.0 + spacing
            let twoTop = anchorY - twoLineH * 0.5
            let twoBot = anchorY + twoLineH * 0.5
            if twoTop >= minYAllowed - 0.5 && twoBot <= maxYAllowed + 0.5 {
                let twoSpan = pickAnchorSpan(
                    territory: unit.territory,
                    minY: twoTop + 1.0,
                    maxY: twoBot - 1.0,
                    origRect: origRect,
                    edge: edge,
                    fallbackBounds: terrBounds
                )
                let twoAvailW = availableWidth(in: twoSpan, origRect: origRect, edge: edge)
                if twoAvailW >= fontPt * 2.0 {
                    let count1 = CTTypesetterSuggestLineBreak(typesetter, 0, twoAvailW)
                    if count1 > 0 && count1 < totalLen {
                        let count2 = totalLen - count1
                        let l1 = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: count1))
                        let l2 = CTTypesetterCreateLine(typesetter, CFRange(location: count1, length: count2))
                        var a1: CGFloat = 0, d1: CGFloat = 0, ld1: CGFloat = 0
                        var a2: CGFloat = 0, d2: CGFloat = 0, ld2: CGFloat = 0
                        let w1 = Double(CTLineGetTypographicBounds(l1, &a1, &d1, &ld1))
                        let w2 = Double(CTLineGetTypographicBounds(l2, &a2, &d2, &ld2))
                        if w1 <= twoAvailW + 0.5 && w2 <= twoAvailW + 0.5 {
                            let asc1 = max(defaultAsc, Double(a1)), desc1 = max(defaultDesc, Double(d1))
                            let asc2 = max(defaultAsc, Double(a2)), desc2 = max(defaultDesc, Double(d2))
                            let h1 = asc1 + desc1, h2 = asc2 + desc2
                            let totH = h1 + spacing + h2
                            let y1 = anchorY - totH * 0.5
                            let y2 = y1 + h1 + spacing
                            let x1 = pinnedOriginX(origRect: origRect, lineW: w1, edge: edge)
                            let x2 = pinnedOriginX(origRect: origRect, lineW: w2, edge: edge)
                            let f1 = CGRect(x: x1, y: y1, width: max(1.0, w1), height: max(1.0, h1))
                            let f2 = CGRect(x: x2, y: y2, width: max(1.0, w2), height: max(1.0, h2))
                            if y1 >= minYAllowed - 0.5 && (y2 + h2) <= maxYAllowed + 0.5
                                && spanContains(twoSpan, framePt: f1) && spanContains(twoSpan, framePt: f2) {
                                let s1 = nsText.substring(with: NSRange(location: 0, length: count1))
                                let s2 = nsText.substring(with: NSRange(location: count1, length: count2))
                                let sl1 = V3SolvedLine(text: s1, baselineOriginPt: CGPoint(x: x1, y: y1 + asc1), framePt: f1, ascentPt: asc1, descentPt: desc1)
                                let sl2 = V3SolvedLine(text: s2, baselineOriginPt: CGPoint(x: x2, y: y2 + asc2), framePt: f2, ascentPt: asc2, descentPt: desc2)
                                return V3SolvedLayout(
                                    fontPt: fontPt,
                                    lineSpacingPt: spacing,
                                    canvasFramePt: f1.union(f2),
                                    angleDeg: 0,
                                    lines: [sl1, sl2]
                                )
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    private static func solveOriented(
        unit: V3Unit,
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double,
        angleDeg: Double,
        obstacleMask: V3RegionMask?
    ) -> V3SolvedLayout? {
        let canvasSize = unit.territory.canvasSize
        let origRect = unit.quad.boundingRectPt(in: canvasSize)
        let center = CGPoint(x: origRect.midX, y: origRect.midY)
        let origLen = max(unit.quad.widthPt(in: canvasSize), min(Double(origRect.width), Double(origRect.height)) > 1 ? max(Double(origRect.width), Double(origRect.height)) : 12.0)

        let rad = angleDeg * .pi / 180.0
        let ux = cos(rad)
        let uy = sin(rad)

        // Compute symmetric available half-length along (ux, uy) without hitting obstacles outside origRect
        let maxProbe = max(origLen * 0.5 + 32.0, 80.0)
        var posReach = origLen * 0.5
        var negReach = origLen * 0.5
        if let obs = obstacleMask {
            for sign in [1.0, -1.0] {
                var t = origLen * 0.5 + 2.0
                var clearReach = origLen * 0.5
                while t <= maxProbe {
                    let px = Double(center.x) + sign * t * ux
                    let py = Double(center.y) + sign * t * uy
                    if px < 2.0 || py < 2.0 || px >= Double(canvasSize.width) - 2.0 || py >= Double(canvasSize.height) - 2.0 {
                        break
                    }
                    let mx = min(obs.width - 1, max(0, Int(px * obs.scaleX)))
                    let my = min(obs.height - 1, max(0, Int(py * obs.scaleY)))
                    if obs.data[my * obs.width + mx] != 0 && !origRect.contains(CGPoint(x: px, y: py)) {
                        break
                    }
                    clearReach = t
                    t += 2.0
                }
                if sign > 0 { posReach = clearReach } else { negReach = clearReach }
            }
        } else {
            posReach = maxProbe
            negReach = maxProbe
        }
        let availW = max(origLen, min(posReach, negReach) * 2.0)

        let fontPt = baseStyle.fontPt * scale
        let (attr, slices) = V3CoreTextTypesetter.buildAttributedString(text: text, runs: runs, baseStyle: baseStyle, scale: scale)
        let ctLine = CTLineCreateWithAttributedString(attr)
        var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
        let lineW = Double(CTLineGetTypographicBounds(ctLine, &asc, &desc, &lead))
        guard lineW <= availW + 1.0 else { return nil }

        let baseFont = V3CoreTextTypesetter.makeCTFont(family: baseStyle.family, weight: baseStyle.weight, sizePt: fontPt)
        let actualAsc = max(Double(CTFontGetAscent(baseFont)), Double(asc))
        let actualDesc = max(Double(CTFontGetDescent(baseFont)), Double(desc))
        let lineH = actualAsc + actualDesc

        let originX = Double(center.x) - lineW * 0.5
        let lineTop = Double(center.y) - lineH * 0.5
        let boxW: Double
        let boxH: Double
        if abs(angleDeg) >= 75.0 {
            let cosA = abs(cos(rad))
            let sinA = abs(sin(rad))
            boxW = max(1.0, lineW * cosA + lineH * sinA)
            boxH = max(1.0, lineW * sinA + lineH * cosA)
        } else {
            boxW = max(1.0, lineW)
            boxH = max(1.0, lineH)
        }
        let halfW = max(0.5, min(boxW * 0.5, Double(center.x) - 0.5, Double(canvasSize.width - center.x) - 0.5))
        let halfH = max(0.5, min(boxH * 0.5, Double(center.y) - 0.5, Double(canvasSize.height - center.y) - 0.5))
        let framePt = CGRect(
            x: Double(center.x) - halfW,
            y: Double(center.y) - halfH,
            width: halfW * 2.0,
            height: halfH * 2.0
        )
        let lineSlices = slices.map {
            V3SolvedRunSlice(utf16Location: $0.utf16Location, utf16Length: $0.utf16Length, style: $0.style, isCode: $0.isCode)
        }
        let solvedLine = V3SolvedLine(
            text: text,
            baselineOriginPt: CGPoint(x: originX, y: lineTop + actualAsc),
            framePt: framePt,
            ascentPt: actualAsc,
            descentPt: actualDesc,
            slices: lineSlices,
            highlights: [],
            atoms: []
        )
        return V3SolvedLayout(
            fontPt: fontPt,
            lineSpacingPt: 0,
            canvasFramePt: framePt,
            angleDeg: angleDeg,
            lines: [solvedLine]
        )
    }

    private static func pickAnchorSpan(
        territory: V3RegionMask,
        minY: Double,
        maxY: Double,
        origRect: CGRect,
        edge: AnchorEdge,
        fallbackBounds: CGRect
    ) -> (minX: Double, maxX: Double) {
        let spans = territory.availableSpans(minYPt: minY, maxYPt: maxY)
        let anchorX: Double = switch edge {
        case .leading: Double(origRect.minX) + 1.0
        case .trailing: Double(origRect.maxX) - 1.0
        case .center: Double(origRect.midX)
        }
        if let containing = spans.first(where: { anchorX >= $0.minX - 1.0 && anchorX <= $0.maxX + 1.0 }) {
            return containing
        }
        if let widest = spans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }) {
            return widest
        }
        if !fallbackBounds.isEmpty {
            return (Double(fallbackBounds.minX), Double(fallbackBounds.maxX))
        }
        return (Double(origRect.minX), Double(origRect.maxX))
    }

    private static func availableWidth(in span: (minX: Double, maxX: Double), origRect: CGRect, edge: AnchorEdge) -> Double {
        let w: Double
        switch edge {
        case .leading:
            w = span.maxX - Double(origRect.minX)
        case .trailing:
            w = Double(origRect.maxX) - span.minX
        case .center:
            let half = min(Double(origRect.midX) - span.minX, span.maxX - Double(origRect.midX))
            w = max(0.0, half * 2.0)
        }
        return max(Double(origRect.width), w)
    }

    private static func pinnedOriginX(origRect: CGRect, lineW: Double, edge: AnchorEdge) -> Double {
        switch edge {
        case .leading: return Double(origRect.minX)
        case .trailing: return Double(origRect.maxX) - lineW
        case .center: return Double(origRect.midX) - lineW * 0.5
        }
    }

    private static func spanContains(_ span: (minX: Double, maxX: Double), framePt: CGRect) -> Bool {
        Double(framePt.minX) >= span.minX - 0.2 && Double(framePt.maxX) <= span.maxX + 0.2
    }
}
