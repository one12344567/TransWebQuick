import CoreGraphics
import CoreText
import Foundation

/// Single-source-of-truth CoreText typesetter for v3.
/// Both layout measurement and CGContext rendering use the exact same CTFont, NSAttributedString,
/// and per-line origins so there is zero render-time scaling or SwiftUI reflow drift.
public enum V3CoreTextTypesetter {
    public struct TypesetResult: Sendable {
        public var fits: Bool
        public var layout: V3SolvedLayout
    }

    public static func makeCTFont(
        family: FontFamilyClass,
        weight: LayoutTextBlock.FontWeight,
        sizePt: Double,
        isItalic: Bool = false
    ) -> CTFont {
        let clampedSize = CGFloat(max(6.0, sizePt))
        let name: String = switch family {
        case .sans:
            switch weight {
            case .regular: "PingFangSC-Regular"
            case .medium: "PingFangSC-Medium"
            case .semibold, .bold: "PingFangSC-Semibold"
            }
        case .serif:
            if isItalic {
                switch weight {
                case .regular, .medium: "TimesNewRomanPS-ItalicMT"
                case .semibold, .bold: "TimesNewRomanPS-BoldItalicMT"
                }
            } else {
                switch weight {
                case .regular, .medium: "STSongti-SC-Regular"
                case .semibold, .bold: "STSongti-SC-Bold"
                }
            }
        case .mono:
            switch weight {
            case .regular, .medium: "SFMono-Regular"
            case .semibold, .bold: "SFMono-Bold"
            }
        }
        var font = CTFontCreateWithName(name as CFString, clampedSize, nil)
        if family == .mono {
            let psName = CTFontCopyPostScriptName(font) as String
            if psName != name && psName.contains("Helvetica") {
                let fallbackName = (weight == .semibold || weight == .bold) ? "Menlo-Bold" : "Menlo-Regular"
                font = CTFontCreateWithName(fallbackName as CFString, clampedSize, nil)
            }
        }
        if weight == .bold, family == .sans {
            if let boldFont = CTFontCreateCopyWithSymbolicTraits(font, clampedSize, nil, .boldTrait, .boldTrait) {
                return boldFont
            }
        }
        return font
    }

    private final class AtomDelegateBox: @unchecked Sendable {
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        init(width: CGFloat, ascent: CGFloat, descent: CGFloat) {
            self.width = width
            self.ascent = ascent
            self.descent = descent
        }
    }

    public static func buildAttributedString(
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double,
        atoms: [V3Atom] = []
    ) -> (attr: NSAttributedString, slices: [V3SolvedRunSlice]) {
        let res = buildAttributedStringWithAtoms(text: text, runs: runs, baseStyle: baseStyle, scale: scale, atoms: atoms)
        return (res.attr, res.slices)
    }

    public static func buildAttributedStringWithAtoms(
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double,
        atoms: [V3Atom] = []
    ) -> (attr: NSAttributedString, slices: [V3SolvedRunSlice], atomMap: [Int: V3Atom]) {
        let scaledPt = baseStyle.fontPt * scale
        let nsText = text as NSString
        let attr = NSMutableAttributedString(string: text)
        var slices: [V3SolvedRunSlice] = []

        if let runs, !runs.isEmpty {
            // Fill default base style first
            let baseFont = makeCTFont(family: baseStyle.family, weight: baseStyle.weight, sizePt: scaledPt, isItalic: baseStyle.isItalic)
            attr.addAttributes([
                kCTFontAttributeName as NSAttributedString.Key: baseFont,
                kCTForegroundColorAttributeName as NSAttributedString.Key: baseStyle.ink.cgColor
            ], range: NSRange(location: 0, length: nsText.length))

            for run in runs {
                let loc = max(0, min(nsText.length, run.utf16Location))
                let len = max(0, min(nsText.length - loc, run.utf16Length))
                guard len > 0 else { continue }
                var runStyle = run.style
                runStyle.fontPt = run.style.fontPt * scale
                let effectivePt = runStyle.scriptLevel != 0 ? max(6.0, runStyle.fontPt * 0.72) : runStyle.fontPt
                let font = makeCTFont(family: runStyle.family, weight: runStyle.weight, sizePt: effectivePt, isItalic: runStyle.isItalic)
                var attrs: [NSAttributedString.Key: Any] = [
                    kCTFontAttributeName as NSAttributedString.Key: font,
                    kCTForegroundColorAttributeName as NSAttributedString.Key: runStyle.ink.cgColor
                ]
                if runStyle.scriptLevel != 0 {
                    let offsetPt = (runStyle.scriptLevel < 0) ? (-runStyle.fontPt * 0.22) : (runStyle.fontPt * 0.36)
                    attrs[kCTBaselineOffsetAttributeName as NSAttributedString.Key] = offsetPt as CFNumber
                }
                attr.addAttributes(attrs, range: NSRange(location: loc, length: len))
                slices.append(V3SolvedRunSlice(
                    utf16Location: loc,
                    utf16Length: len,
                    style: runStyle,
                    isCode: run.isCode,
                    isMath: run.isMath
                ))
            }
        } else {
            var scaledStyle = baseStyle
            scaledStyle.fontPt = scaledPt
            let font = makeCTFont(family: baseStyle.family, weight: baseStyle.weight, sizePt: scaledPt)
            attr.addAttributes([
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: baseStyle.ink.cgColor
            ], range: NSRange(location: 0, length: nsText.length))
            if nsText.length > 0 {
                slices.append(V3SolvedRunSlice(
                    utf16Location: 0,
                    utf16Length: nsText.length,
                    style: scaledStyle,
                    isCode: false
                ))
            }
        }

        // Attach CTRunDelegate for each \u{FFFC} inline atom placeholder
        var atomMap: [Int: V3Atom] = [:]
        if !atoms.isEmpty {
            var atomCursor = 0
            for pos in 0..<nsText.length where nsText.character(at: pos) == 0xFFFC {
                guard atomCursor < atoms.count else { break }
                let atom = atoms[atomCursor]
                atomCursor += 1
                atomMap[pos] = atom

                let box = AtomDelegateBox(
                    width: CGFloat(atom.widthPt * scale + 2.0),
                    ascent: CGFloat(max(scaledPt * 0.75, atom.heightPt * scale + atom.baselineOffsetPt * scale)),
                    descent: CGFloat(max(0.0, -atom.baselineOffsetPt * scale))
                )
                var callbacks = CTRunDelegateCallbacks(
                    version: kCTRunDelegateVersion1,
                    dealloc: { refCon in
                        Unmanaged<AtomDelegateBox>.fromOpaque(refCon).release()
                    },
                    getAscent: { refCon in
                        Unmanaged<AtomDelegateBox>.fromOpaque(refCon).takeUnretainedValue().ascent
                    },
                    getDescent: { refCon in
                        Unmanaged<AtomDelegateBox>.fromOpaque(refCon).takeUnretainedValue().descent
                    },
                    getWidth: { refCon in
                        Unmanaged<AtomDelegateBox>.fromOpaque(refCon).takeUnretainedValue().width
                    }
                )
                if let delegate = CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(box).toOpaque()) {
                    attr.addAttribute(
                        kCTRunDelegateAttributeName as NSAttributedString.Key,
                        value: delegate,
                        range: NSRange(location: pos, length: 1)
                    )
                }
            }
        }
        return (attr, slices, atomMap)
    }

    public static func measureSingleLineWidth(
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double
    ) -> Double {
        let (attr, _) = buildAttributedString(text: text, runs: runs, baseStyle: baseStyle, scale: scale)
        let ctLine = CTLineCreateWithAttributedString(attr)
        return Double(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
    }

    /// Typesets `unit` inside `territory` (or `boundsRect` fallback) at `scale` and `lineSpacingPt`.
    public static func typeset(
        text: String,
        runs: [V3StyleRun]?,
        baseStyle: V3TextStyle,
        scale: Double,
        lineSpacingPt: Double,
        boundsRect: CGRect,
        territory: V3RegionMask?,
        mode: LayoutMode,
        angleDeg: Double = 0,
        atoms: [V3Atom] = []
    ) -> TypesetResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TypesetResult(
                fits: true,
                layout: V3SolvedLayout(fontPt: baseStyle.fontPt * scale, lineSpacingPt: lineSpacingPt, canvasFramePt: boundsRect, angleDeg: angleDeg, lines: [])
            )
        }

        let fontPt = baseStyle.fontPt * scale
        let (attr, slices, atomMap) = buildAttributedStringWithAtoms(text: trimmed, runs: runs, baseStyle: baseStyle, scale: scale, atoms: atoms)
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let nsText = trimmed as NSString
        let totalLen = nsText.length

        let baseFont = makeCTFont(family: baseStyle.family, weight: baseStyle.weight, sizePt: fontPt)
        let defaultAscent = Double(CTFontGetAscent(baseFont))
        let defaultDescent = Double(CTFontGetDescent(baseFont))
        let lineHeight = max(fontPt * 1.15, defaultAscent + defaultDescent + lineSpacingPt)

        var lines: [V3SolvedLine] = []
        var cursorY = Double(boundsRect.minY)
        var utf16Offset = 0
        var fits = true
        var seamNudges = 0
        let align = mode.anchorEdge
        let terrRects = territory?.toRectsPt() ?? []

        while utf16Offset < totalLen {
            let lineTop = cursorY
            let lineBottom = lineTop + defaultAscent + defaultDescent
            if lineBottom > Double(boundsRect.maxY) + 0.5 {
                fits = false
                break
            }

            // Determine all available horizontal spans at this Y band (sorted left-to-right).
            let rowSpans: [(minX: Double, maxX: Double)]
            if mode.isFlow, let territory {
                let rawSpans = territory.availableSpans(minYPt: lineTop, maxYPt: lineBottom)
                    .filter { ($0.maxX - $0.minX) >= fontPt * 1.5 }
                if rawSpans.isEmpty {
                    if seamNudges < 8 && lineBottom + 2.0 <= Double(boundsRect.maxY) {
                        seamNudges += 1
                        cursorY += 2.0
                        continue
                    }
                    fits = false
                    break
                }
                rowSpans = rawSpans
            } else {
                rowSpans = [(Double(boundsRect.minX), Double(boundsRect.maxX))]
            }

            let orderedSpans: [(minX: Double, maxX: Double)]
            if rowSpans.count <= 1 || !mode.isFlow {
                if let chosen = (align == .leading ? rowSpans.first : (align == .trailing ? rowSpans.last : rowSpans.max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) }))) {
                    orderedSpans = [chosen]
                } else {
                    orderedSpans = []
                }
            } else {
                orderedSpans = rowSpans
            }

            var straddledSeam = false
            var rowMaxAsc = defaultAscent
            var rowMaxDesc = defaultDescent
            for primarySpan in orderedSpans {
                while utf16Offset < totalLen && nsText.character(at: utf16Offset) == 0x20 {
                    utf16Offset += 1
                }
                guard utf16Offset < totalLen else { break }

                let spanW = max(8.0, primarySpan.maxX - primarySpan.minX)
                let availW = max(8.0, spanW - 0.8)

                var count: CFIndex
                if !mode.isFlow {
                    let fullLine = CTTypesetterCreateLine(typesetter, CFRange(location: utf16Offset, length: totalLen - utf16Offset))
                    let fullW = Double(CTLineGetTypographicBounds(fullLine, nil, nil, nil))
                    if fullW <= availW {
                        count = totalLen - utf16Offset
                    } else {
                        count = CTTypesetterSuggestLineBreak(typesetter, utf16Offset, availW)
                    }
                } else {
                    count = CTTypesetterSuggestLineBreak(typesetter, utf16Offset, availW)
                }
                if count <= 0 {
                    if orderedSpans.count > 1 { continue }
                    fits = false
                    break
                }

                // Keep inline code & short math runs from splitting across lines/spans when possible
                let lineEnd = utf16Offset + count
                if lineEnd < totalLen {
                    for s in slices where s.isCode || (s.isMath && s.utf16Length <= 24) {
                        let sEnd = s.utf16Location + s.utf16Length
                        if utf16Offset < s.utf16Location && lineEnd > s.utf16Location && lineEnd < sEnd {
                            let beforeCode = s.utf16Location - utf16Offset
                            if beforeCode > 0 {
                                count = beforeCode
                            }
                            break
                        }
                    }
                }

                var lineRange = CFRange(location: utf16Offset, length: count)
                var ctLine = CTTypesetterCreateLine(typesetter, lineRange)
                var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
                var lineW = Double(CTLineGetTypographicBounds(ctLine, &asc, &desc, &lead))
                while lineW > spanW - 0.2 && count > 1 {
                    count -= 1
                    lineRange = CFRange(location: utf16Offset, length: count)
                    ctLine = CTTypesetterCreateLine(typesetter, lineRange)
                    lineW = Double(CTLineGetTypographicBounds(ctLine, &asc, &desc, &lead))
                }

                let actualAsc = max(defaultAscent, Double(asc))
                let actualDesc = max(defaultDescent, Double(desc))
                rowMaxAsc = max(rowMaxAsc, actualAsc)
                rowMaxDesc = max(rowMaxDesc, actualDesc)
                if lineTop + actualAsc + actualDesc > Double(boundsRect.maxY) + 0.3 {
                    fits = false
                    break
                }
                let lineStr = nsText.substring(with: NSRange(location: utf16Offset, length: count))

                let originX: Double = switch align {
                case .leading: primarySpan.minX
                case .center: (primarySpan.minX + primarySpan.maxX - lineW) * 0.5
                case .trailing: primarySpan.maxX - lineW
                }
                let baselineY = lineTop + actualAsc
                let framePt = CGRect(
                    x: originX,
                    y: lineTop,
                    width: max(1.0, lineW),
                    height: max(1.0, actualAsc + actualDesc)
                )
                if !terrRects.isEmpty {
                    let inside = terrRects.contains { t in
                        framePt.minX >= t.minX - 0.25 && framePt.maxX <= t.maxX + 0.25 &&
                        framePt.minY >= t.minY - 0.25 && framePt.maxY <= t.maxY + 0.25
                    }
                    if !inside {
                        if seamNudges < 8 && lineTop + 2.0 + actualAsc + actualDesc <= Double(boundsRect.maxY) {
                            seamNudges += 1
                            cursorY += 2.0
                            straddledSeam = true
                            break
                        }
                        fits = false
                        break
                    }
                }

                var lineSlices: [V3SolvedRunSlice] = []
                var lineHighlights: [V3HighlightFragment] = []
                for s in slices {
                    let interStart = max(utf16Offset, s.utf16Location)
                    let interEnd = min(utf16Offset + count, s.utf16Location + s.utf16Length)
                    guard interEnd > interStart else { continue }
                    let subSlice = V3SolvedRunSlice(
                        utf16Location: interStart - utf16Offset,
                        utf16Length: interEnd - interStart,
                        style: s.style,
                        isCode: s.isCode,
                        isMath: s.isMath
                    )
                    lineSlices.append(subSlice)
                    if let hl = s.style.highlight {
                        let x0 = originX + Double(CTLineGetOffsetForStringIndex(ctLine, interStart, nil))
                        let x1 = originX + Double(CTLineGetOffsetForStringIndex(ctLine, interEnd, nil))
                        let pillH = min(actualAsc + actualDesc - 1.5, fontPt * 1.16)
                        let pillY = min(lineTop + actualAsc + actualDesc - 0.5 - pillH, max(lineTop + 0.5, baselineY - actualAsc * 0.82))
                        let pillX0 = max(primarySpan.minX, min(x0, x1) - hl.horizontalPadding)
                        let pillX1 = min(primarySpan.maxX, max(x0, x1) + hl.horizontalPadding)
                        let pillRect = CGRect(
                            x: pillX0,
                            y: pillY,
                            width: max(2.0, pillX1 - pillX0),
                            height: max(4.0, pillH)
                        )
                        lineHighlights.append(V3HighlightFragment(rectPt: pillRect, highlight: hl))
                    }
                }

                var lineAtoms: [V3AtomPlacement] = []
                for (pos, atom) in atomMap.sorted(by: { $0.key < $1.key }) where pos >= utf16Offset && pos < utf16Offset + count {
                    let offX = originX + Double(CTLineGetOffsetForStringIndex(ctLine, pos, nil))
                    let atomW = atom.widthPt * scale
                    let atomH = atom.heightPt * scale
                    let atomY = baselineY - atomH - atom.baselineOffsetPt * scale
                    lineAtoms.append(V3AtomPlacement(
                        atomID: atom.id,
                        framePt: CGRect(x: offX + 1.0, y: atomY, width: atomW, height: atomH)
                    ))
                }

                lines.append(V3SolvedLine(
                    text: lineStr,
                    baselineOriginPt: CGPoint(x: originX, y: baselineY),
                    framePt: framePt,
                    ascentPt: actualAsc,
                    descentPt: actualDesc,
                    slices: lineSlices,
                    highlights: lineHighlights,
                    atoms: lineAtoms
                ))

                utf16Offset += count
            }

            if !fits { break }
            if !straddledSeam {
                cursorY += max(lineHeight, rowMaxAsc + rowMaxDesc + lineSpacingPt)
            }
        }

        let unionFrame = lines.reduce(CGRect.null) { acc, l in
            acc.isNull ? l.framePt : acc.union(l.framePt)
        }
        return TypesetResult(
            fits: fits && utf16Offset >= totalLen,
            layout: V3SolvedLayout(
                fontPt: fontPt,
                lineSpacingPt: lineSpacingPt,
                canvasFramePt: unionFrame.isNull ? boundsRect : unionFrame,
                angleDeg: angleDeg,
                lines: lines
            )
        )
    }

    /// Solves a StyleGroup with uniform scaling (s = min(s_i) >= 0.80 & >= 9pt; units < floor degrade to .hoverCard).
    public static func solveStyleGroup(
        group: inout V3StyleGroup,
        units: inout [V3Unit],
        containerKinds: [String: V3Container.Kind] = [:],
        obstacleMask: V3RegionMask? = nil
    ) {
        let floorScale = group.minScaleFloor
        var memberScales: [(index: Int, maxScale: Double)] = []

        for idx in units.indices where units[idx].styleGroupID == group.id && units[idx].isTranslatable {
            let u = units[idx]
            if !u.mode.isFlow {
                let cKind = containerKinds[u.containerID] ?? .page
                let maxS = V3AnchorSolver.maxAvailableScale(
                    unit: u,
                    groupStyle: group.style,
                    containerKind: cKind,
                    obstacleMask: obstacleMask,
                    allowTwoLineWrap: true
                )
                memberScales.append((idx, maxS))
                continue
            }

            let text = u.translation ?? u.source
            let bounds = u.territory.boundingRectPt
            let targetRect = bounds.isEmpty ? u.quad.boundingRectPt(in: u.territory.canvasSize) : bounds
            let baseSpacing = max(1.0, group.style.fontPt * 0.22)
            let tightSpacing = max(0.5, group.style.fontPt * 0.15)

            // 1. Try s = 1.0 with original spacing, then tight spacing
            let r1 = typeset(
                text: text,
                runs: u.translatedRuns,
                baseStyle: group.style,
                scale: 1.0,
                lineSpacingPt: baseSpacing,
                boundsRect: targetRect,
                territory: u.territory,
                mode: u.mode,
                angleDeg: u.quad.angleDeg(in: u.territory.canvasSize),
                atoms: u.atoms
            )
            if r1.fits {
                memberScales.append((idx, 1.0))
                continue
            }
            let r1Tight = typeset(
                text: text,
                runs: u.translatedRuns,
                baseStyle: group.style,
                scale: 1.0,
                lineSpacingPt: tightSpacing,
                boundsRect: targetRect,
                territory: u.territory,
                mode: u.mode,
                angleDeg: u.quad.angleDeg(in: u.territory.canvasSize),
                atoms: u.atoms
            )
            if r1Tight.fits {
                memberScales.append((idx, 1.0))
                continue
            }

            // 2. Binary search max scale in [floorScale, 1.0]
            var lo = floorScale
            var hi = 1.0
            var bestFit: Double? = nil
            for _ in 0..<8 {
                let mid = (lo + hi) * 0.5
                let res = typeset(
                    text: text,
                    runs: u.translatedRuns,
                    baseStyle: group.style,
                    scale: mid,
                    lineSpacingPt: max(0.5, group.style.fontPt * mid * 0.15),
                    boundsRect: targetRect,
                    territory: u.territory,
                    mode: u.mode,
                    angleDeg: u.quad.angleDeg(in: u.territory.canvasSize),
                    atoms: u.atoms
                )
                if res.fits {
                    bestFit = mid
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let cKind = containerKinds[u.containerID] ?? .page
            if let bestFit {
                memberScales.append((idx, bestFit))
            } else if (cKind == .page || cKind == .column),
                      !u.isUIControl,
                      u.territory.toRectsPt().count > 1,
                      let cleanRect = V3LayoutPlanner.cleanSingleSubRect(
                        in: u.territory,
                        around: u.quad.boundingRectPt(in: u.territory.canvasSize),
                        boundsPt: targetRect
                      ),
                      cleanRect.width >= group.style.fontPt * 4.0,
                      cleanRect.height >= group.style.fontPt * 1.3 {
                var cleanMask = V3RegionMask(width: u.territory.width, height: u.territory.height, canvasSize: u.territory.canvasSize)
                cleanMask.fill(rectPt: cleanRect, value: 1)
                cleanMask = cleanMask.intersecting(u.territory)

                var cleanFit: Double? = nil
                if typeset(
                    text: text, runs: u.translatedRuns, baseStyle: group.style,
                    scale: 1.0, lineSpacingPt: tightSpacing, boundsRect: cleanRect,
                    territory: cleanMask, mode: u.mode, angleDeg: u.quad.angleDeg(in: u.territory.canvasSize), atoms: u.atoms
                ).fits {
                    cleanFit = 1.0
                } else {
                    var cLo = floorScale
                    var cHi = 1.0
                    for _ in 0..<8 {
                        let cMid = (cLo + cHi) * 0.5
                        if typeset(
                            text: text, runs: u.translatedRuns, baseStyle: group.style,
                            scale: cMid, lineSpacingPt: max(0.5, group.style.fontPt * cMid * 0.15), boundsRect: cleanRect,
                            territory: cleanMask, mode: u.mode, angleDeg: u.quad.angleDeg(in: u.territory.canvasSize), atoms: u.atoms
                        ).fits {
                            cleanFit = cMid
                            cLo = cMid
                        } else {
                            cHi = cMid
                        }
                    }
                }
                if let cleanFit {
                    units[idx].territory = cleanMask
                    memberScales.append((idx, cleanFit))
                } else {
                    memberScales.append((idx, floorScale - 0.05))
                }
            } else {
                memberScales.append((idx, floorScale - 0.05))
            }
        }

        let validScales = memberScales.filter { $0.maxScale >= floorScale }.map(\.maxScale)
        let groupScale = validScales.min() ?? 1.0
        group.scale = groupScale

        for item in memberScales {
            let idx = item.index
            if item.maxScale < floorScale {
                units[idx].degradation = .hoverCard
                units[idx].solved = nil
                continue
            }
            let u = units[idx]
            let text = u.translation ?? u.source
            if !u.mode.isFlow {
                let cKind = containerKinds[u.containerID] ?? .page
                if let solved = V3AnchorSolver.solve(
                    unit: u,
                    text: text,
                    runs: u.translatedRuns,
                    baseStyle: group.style,
                    scale: groupScale,
                    containerKind: cKind,
                    obstacleMask: obstacleMask,
                    allowTwoLineWrap: true
                ) {
                    units[idx].degradation = .none
                    units[idx].solved = solved
                    if abs(solved.angleDeg) >= 2.0 {
                        // Store unrotated solved frame in territory for tilted/vertical labels (M7 = 0)
                        units[idx].territory = V3RegionMask(canvasSize: u.territory.canvasSize, filledRects: [solved.canvasFramePt])
                    }
                } else {
                    units[idx].degradation = .hoverCard
                    units[idx].solved = nil
                }
                continue
            }

            let bounds = u.territory.boundingRectPt
            let targetRect = bounds.isEmpty ? u.quad.boundingRectPt(in: u.territory.canvasSize) : bounds
            let spacing = max(0.5, group.style.fontPt * groupScale * 0.18)
            var res = typeset(
                text: text,
                runs: u.translatedRuns,
                baseStyle: group.style,
                scale: groupScale,
                lineSpacingPt: spacing,
                boundsRect: targetRect,
                territory: u.territory,
                mode: u.mode,
                angleDeg: u.quad.angleDeg(in: u.territory.canvasSize),
                atoms: u.atoms
            )
            if !res.fits {
                res = typeset(
                    text: text,
                    runs: u.translatedRuns,
                    baseStyle: group.style,
                    scale: groupScale,
                    lineSpacingPt: max(0.5, group.style.fontPt * groupScale * 0.15),
                    boundsRect: targetRect,
                    territory: u.territory,
                    mode: u.mode,
                    angleDeg: u.quad.angleDeg(in: u.territory.canvasSize),
                    atoms: u.atoms
                )
            }
            if res.fits {
                units[idx].degradation = .none
                units[idx].solved = res.layout
            } else {
                units[idx].degradation = .hoverCard
                units[idx].solved = nil
            }
        }
    }
}
