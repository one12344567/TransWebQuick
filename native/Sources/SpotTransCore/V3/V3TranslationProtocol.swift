import CoreGraphics
import Foundation

public struct V3TagSpec: Sendable {
    public var id: String          // "s1", "s2", ...
    public var style: V3TextStyle
    public var isCode: Bool
    public var originalText: String

    public init(id: String, style: V3TextStyle, isCode: Bool, originalText: String) {
        self.id = id
        self.style = style
        self.isCode = isCode
        self.originalText = originalText
    }
}

public struct V3EncodedUnitPayload: Sendable {
    public var taggedSource: String
    public var tags: [V3TagSpec]
    public var atoms: [V3Atom]
    public var atomCutouts: [String: CGImage]
    public var extraCoverRectsPt: [CGRect]

    public init(
        taggedSource: String,
        tags: [V3TagSpec],
        atoms: [V3Atom],
        atomCutouts: [String: CGImage],
        extraCoverRectsPt: [CGRect] = []
    ) {
        self.taggedSource = taggedSource
        self.tags = tags
        self.atoms = atoms
        self.atomCutouts = atomCutouts
        self.extraCoverRectsPt = extraCoverRectsPt
    }
}

public struct V3DecodedTranslation: Sendable {
    public var isValid: Bool
    public var plainTextWithAttachments: String
    public var runs: [V3StyleRun]
    public var orderedAtoms: [V3Atom]
}

/// S5 Styled Translation Protocol:
/// - Coalesces contiguous inline formula spans (including garbled OCR neighbors and clipped right-edge ink)
///   into unified alpha-masked pixel cutouts (`⟦A0⟧`, `⟦A1⟧`, ...).
/// - Encodes emphasis / code StyleRuns into paired `⟦sN⟧...⟦/sN⟧` tags.
/// - Decodes lightweight inline LaTeX (`$t_0$`, `$\Delta t$`, `\mathbb{R}`) into native CoreText
///   `scriptLevel` + serif-italic `V3StyleRun`s.
public enum V3TranslationProtocol {
    private static let directMathChars = CharacterSet(charactersIn: "→←↔⇒⇐⇔∈∉∑∏∫≤≥≈≠±×÷∂∇∞ΔΣΠΘΩαβγδεζηθλμπρσφψω")
    private static let proseStopwords: Set<String> = [
        "a", "an", "the", "and", "or", "of", "to", "in", "on", "by", "for", "from", "with",
        "as", "is", "are", "be", "can", "due", "two", "each", "only", "too", "not", "use",
        "set", "run", "per", "via", "we", "our", "its", "this", "that", "time", "flow", "grid",
        "which", "where", "when", "while", "since", "therefore", "thus", "also", "both", "such",
        "into", "over", "under", "between", "through", "during", "before", "after", "above", "below",
        "field", "cell", "cells", "point", "points", "cloud", "clouds", "scene", "method", "methods",
        "motion", "static", "align", "aligns", "known", "basic", "step", "steps", "frame", "frames",
        "input", "fixed", "vary", "used", "current", "existing", "require", "function", "formulated",
        "generally", "expresses", "relative", "spatial", "translation", "subsequent", "estimators",
        "object", "detection", "cannot", "directly", "address", "asynchronous", "continuously"
    ]

    public static func extractAtomsAndEncode(
        planned: V3PlannedBlock,
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        startingAtomIndex: Int = 0
    ) -> V3EncodedUnitPayload {
        var workingSource = planned.source
        var v3Atoms: [V3Atom] = []
        var cutouts: [String: CGImage] = [:]
        var extraCoverRectsPt: [CGRect] = []

        if planned.mode.isFlow && planned.isTranslatable {
            let lineResult = extractCoalescedLineAtoms(
                planned: planned,
                buffer: buffer,
                canvasSize: canvasSize,
                startingAtomIndex: startingAtomIndex
            )
            if !lineResult.atoms.isEmpty {
                workingSource = lineResult.taggedSource
                v3Atoms = lineResult.atoms
                cutouts = lineResult.cutouts
                extraCoverRectsPt = lineResult.extraCoverRectsPt
            } else {
                // Fallback to token-level AtomDetector (keycaps, inline $...$, isolated math clusters)
                let wordStyles = planned.lineStyles.flatMap(\.wordStyles)
                let wordSegs: [WordSegment] = wordStyles.map { ws in
                    WordSegment(
                        id: ws.word.id,
                        quad: ws.word.quad,
                        text: ws.word.text,
                        confidence: ws.word.confidence,
                        fontPt: ws.fontPt,
                        fgHex: ws.ink.hex,
                        bgHex: "#FFFFFF",
                        strokePx: nil,
                        isBold: ws.weight == .bold || ws.weight == .semibold,
                        isVertical: false,
                        angleDeg: ws.word.quad.angleDeg(in: canvasSize),
                        isCurvedOrWordArt: false,
                        isCodeIdentifier: ws.isCode,
                        isStandaloneFormula: AtomDetector.containsInlineMathCluster(ws.word.text) && !ws.isCode
                    )
                }
                let outcome = AtomDetector.detectAndCutout(
                    segments: wordSegs,
                    buffer: buffer,
                    canvasSize: canvasSize,
                    startingAtomIndex: startingAtomIndex
                )
                if !outcome.atoms.isEmpty {
                    workingSource = outcome.sourceWithPlaceholders
                    cutouts = outcome.cutouts
                    v3Atoms = outcome.atoms.map { a in
                        V3Atom(
                            id: a.id,
                            sourceHint: a.sourceHint,
                            widthPt: a.advanceWidthPt,
                            heightPt: a.heightPt,
                            baselineOffsetPt: a.baselineOffsetPt,
                            quad: a.quad
                        )
                    }
                }
            }
        }

        // Build paired ⟦sN⟧...⟦/sN⟧ tags for emphasis / code runs that differ from backbone
        let backbone = planned.backboneStyle
        let allRuns = planned.lineStyles.flatMap(\.runs)
        var tags: [V3TagSpec] = []
        var tagged = workingSource
        var tagCounter = 1

        var seenTokens = Set<String>()
        for run in allRuns {
            let tok = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tok.isEmpty, !seenTokens.contains(tok) else { continue }
            let differsWeight = run.style.weight != backbone.weight
            let differsColor = run.style.ink.toLab().deltaE(to: backbone.ink.toLab()) > 10.0
            let hasHighlight = run.style.highlight != nil
            if tok.count <= 1 && !run.isCode && !hasHighlight { continue }
            guard run.isCode || hasHighlight || differsWeight || differsColor else { continue }
            guard let r = findWholeTokenRange(of: tok, in: tagged) else { continue }
            seenTokens.insert(tok)

            let tid = "s\(tagCounter)"
            tagCounter += 1
            tags.append(V3TagSpec(id: tid, style: run.style, isCode: run.isCode, originalText: tok))
            tagged.replaceSubrange(r, with: "⟦\(tid)⟧\(tok)⟦/\(tid)⟧")
        }

        return V3EncodedUnitPayload(
            taggedSource: tagged,
            tags: tags,
            atoms: v3Atoms,
            atomCutouts: cutouts,
            extraCoverRectsPt: extraCoverRectsPt
        )
    }

    // MARK: - Coalesced Line-by-Line Formula Span Cutouts

    private static func extractCoalescedLineAtoms(
        planned: V3PlannedBlock,
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        startingAtomIndex: Int
    ) -> (taggedSource: String, atoms: [V3Atom], cutouts: [String: CGImage], extraCoverRectsPt: [CGRect]) {
        var atomCounter = startingAtomIndex
        var atoms: [V3Atom] = []
        var cutouts: [String: CGImage] = [:]
        var extraCoverRectsPt: [CGRect] = []
        var lineTexts: [String] = []
        let fontPt = planned.backboneStyle.fontPt
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))

        for ls in planned.lineStyles {
            let wsList = ls.wordStyles
            guard wsList.count >= 2 else {
                lineTexts.append(ls.line.text.trimmingCharacters(in: .whitespacesAndNewlines))
                continue
            }

            let wordRects = wsList.map { $0.word.quad.boundingRectPt(in: canvasSize) }
            let proseIndices = wsList.indices.filter { idx in
                let t = wsList[idx].word.text.trimmingCharacters(in: .punctuationCharacters)
                let asciiLetters = t.unicodeScalars.filter { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) }.count
                return asciiLetters >= 3 && !isDirectMathSeed(wsList[idx], wordRect: wordRects[idx], medH: fontPt * 1.2, medMidY: Double(wordRects[idx].midY))
            }
            let proseHeights = proseIndices.map { Double(wordRects[$0].height) }.sorted()
            let proseMidYs = proseIndices.map { Double(wordRects[$0].midY) }.sorted()
            let medH = proseHeights.isEmpty ? (fontPt * 1.15) : proseHeights[proseHeights.count / 2]
            let medMidY = proseMidYs.isEmpty ? Double(ls.line.quad.boundingRectPt(in: canvasSize).midY) : proseMidYs[proseMidYs.count / 2]

            let scriptInfo = measureLineBitmap2DScripts(
                wsList: wsList,
                wordRects: wordRects,
                backboneInk: planned.backboneStyle.ink,
                buffer: buffer,
                canvasSize: canvasSize
            )

            var isMath = wsList.indices.map { idx in
                isDirectMathSeed(wsList[idx], wordRect: wordRects[idx], medH: medH, medMidY: medMidY)
                    || scriptInfo.flags[idx]
            }

            // Same-line span coalescing across math connectors and garbled short formula fragments
            if isMath.contains(true) {
                var changed = true
                while changed {
                    changed = false
                    for i in wsList.indices where !isMath[i] {
                        let leftIsMath = (i > 0 && isMath[i - 1] && Double(wordRects[i].minX - wordRects[i - 1].maxX) <= fontPt * 1.45)
                        let rightIsMath = (i + 1 < wsList.count && isMath[i + 1] && Double(wordRects[i + 1].minX - wordRects[i].maxX) <= fontPt * 1.45)
                        guard leftIsMath || rightIsMath else { continue }
                        let isSandwiched = leftIsMath && rightIsMath
                        let raw = wsList[i].word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let nextRaw = (i + 1 < wsList.count) ? wsList[i + 1].word.text : ""
                        let prevRaw = (i > 0) ? wsList[i - 1].word.text : ""
                        if isMathNeighborConnector(raw, prevToken: prevRaw, nextToken: nextRaw, confidence: wsList[i].word.confidence, isSandwiched: isSandwiched) {
                            isMath[i] = true
                            changed = true
                        }
                    }
                }
            }

            if !isMath.contains(true) {
                lineTexts.append(ls.line.text.trimmingCharacters(in: .whitespacesAndNewlines))
                continue
            }

            // Compute row baseline from non-math prose words on the same line
            let rowBaselineY: Double = scriptInfo.proseBaselineYPt ?? {
                if let refIdx = proseIndices.first(where: { !isMath[$0] }) {
                    return Double(wordRects[refIdx].maxY) - fontPt * 0.14
                }
                return Double(ls.line.quad.boundingRectPt(in: canvasSize).maxY) - fontPt * 0.14
            }()

            var lineParts: [String] = []
            var i = 0
            while i < wsList.count {
                if !isMath[i] {
                    lineParts.append(wsList[i].word.text)
                    i += 1
                    continue
                }
                let startIdx = i
                var endIdx = i
                while endIdx + 1 < wsList.count && isMath[endIdx + 1]
                        && Double(wordRects[endIdx + 1].minX - wordRects[endIdx].maxX) <= fontPt * 1.65 {
                    endIdx += 1
                }

                // Single-token plain variable like "t1," or "to" is better handled by lightweight math runs unless it's a real symbol/script
                if startIdx == endIdx {
                    let single = wsList[startIdx].word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if single == "€" || single == "=" || single == "+" || single == "-" {
                        lineParts.append(wsList[startIdx].word.text)
                        i = endIdx + 1
                        continue
                    }
                    let hasSymbolOrOp = single.unicodeScalars.contains { directMathChars.contains($0) }
                        || single.contains("^") || single.contains("*")
                        || AtomDetector.isKeycapToken(single)
                    if !hasSymbolOrOp && !scriptInfo.flags[startIdx] && wsList[startIdx].word.confidence >= 0.75 {
                        lineParts.append(wsList[startIdx].word.text)
                        i = endIdx + 1
                        continue
                    }
                }

                var spanRect = wordRects[startIdx...endIdx].reduce(CGRect.null) { $0.isNull ? $1 : $0.union($1) }
                if (startIdx...endIdx).contains(where: { scriptInfo.flags[$0] }) {
                    var minTop = Double.infinity
                    var maxBot = -Double.infinity
                    for k in startIdx...endIdx {
                        if let sp = scriptInfo.fullInkSpansPt[k] {
                            minTop = min(minTop, sp.top)
                            maxBot = max(maxBot, sp.bot)
                        }
                    }
                    if minTop < maxBot {
                        let clampedTop = max(0.0, minTop - 1.0)
                        let clampedBot = min(Double(canvasSize.height), maxBot + 1.0)
                        spanRect = CGRect(
                            x: max(0.0, Double(spanRect.minX) - 0.8),
                            y: clampedTop,
                            width: min(Double(canvasSize.width) - max(0.0, Double(spanRect.minX) - 0.8), Double(spanRect.width) + 1.6),
                            height: max(4.0, clampedBot - clampedTop)
                        )
                    }
                }
                // Rightward ink-connected expansion when formula reaches line end (recovers OCR-clipped trailing tokens like "3)")
                let origMaxX = spanRect.maxX
                if endIdx == wsList.count - 1 {
                    spanRect = expandRightwardFormulaInk(
                        spanRect: spanRect,
                        buffer: buffer,
                        canvasSize: canvasSize,
                        maxReachPt: fontPt * 2.8,
                        sx: sx,
                        sy: sy
                    )
                    if spanRect.maxX > origMaxX + 0.5 {
                        let tailStart = max(0, origMaxX - 1.0)
                        let tailRect = CGRect(
                            x: tailStart,
                            y: max(0, spanRect.minY - 1.5),
                            width: (spanRect.maxX - tailStart) + 1.5,
                            height: spanRect.height + 3.0
                        )
                        extraCoverRectsPt.append(tailRect)
                    }
                }

                let normRect = CGRect(
                    x: max(0, spanRect.minX / canvasSize.width),
                    y: max(0, spanRect.minY / canvasSize.height),
                    width: min(1.0 - max(0, spanRect.minX / canvasSize.width), spanRect.width / canvasSize.width),
                    height: min(1.0 - max(0, spanRect.minY / canvasSize.height), spanRect.height / canvasSize.height)
                )
                let spanQuad = Quad(topLeftRect: normRect)
                if let res = AtomDetector.cutAtomPatchWithRect(from: buffer, quad: spanQuad, canvasSize: canvasSize) {
                    let atomID = "A\(atomCounter)"
                    atomCounter += 1
                    cutouts[atomID] = res.image

                    let hint = wsList[startIdx...endIdx].map(\.word.text).joined(separator: " ")
                    let baselineOffset = rowBaselineY - Double(res.tightRectPt.maxY)
                    let atom = V3Atom(
                        id: atomID,
                        sourceHint: hint,
                        widthPt: Double(res.tightRectPt.width),
                        heightPt: Double(res.tightRectPt.height),
                        baselineOffsetPt: baselineOffset,
                        quad: spanQuad
                    )
                    atoms.append(atom)
                    lineParts.append(atom.placeholder)
                } else {
                    for k in startIdx...endIdx {
                        lineParts.append(wsList[k].word.text)
                    }
                }
                i = endIdx + 1
            }
            lineTexts.append(lineParts.joined(separator: " "))
        }

        // Join lines handling hyphen continuation
        guard var joined = lineTexts.first else {
            return (planned.source, atoms, cutouts, extraCoverRectsPt)
        }
        for next in lineTexts.dropFirst() {
            let t = next.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if joined.hasSuffix("-"), let f = t.first, f.isLowercase {
                joined.removeLast()
                joined += t
            } else {
                joined += " " + t
            }
        }
        return (joined, atoms, cutouts, extraCoverRectsPt)
    }

    private static func findWholeTokenRange(of token: String, in text: String) -> Range<String.Index>? {
        func isASCIIWord(_ ch: Character) -> Bool {
            guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
            return (0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
        }
        let startsWord = token.first.map(isASCIIWord) ?? false
        let endsWord = token.last.map(isASCIIWord) ?? false
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let r = text.range(of: token, range: searchStart..<text.endIndex) {
            let leftOK = !startsWord || r.lowerBound == text.startIndex || !isASCIIWord(text[text.index(before: r.lowerBound)])
            let rightOK = !endsWord || r.upperBound == text.endIndex || !isASCIIWord(text[r.upperBound])
            if leftOK && rightOK {
                return r
            }
            searchStart = r.upperBound
        }
        return nil
    }

    /// Measures per-word vertical ink spans on the actual bitmap (bounded by blank vertical gaps)
    /// so stacked 2D superscript+subscript tensors are reliably detected even when Vision OCR
    /// assigns identical line boxes and misreads them as plain ASCII words.
    private static func measureLineBitmap2DScripts(
        wsList: [V3ExtractedWordStyle],
        wordRects: [CGRect],
        backboneInk: V3RGB,
        buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) -> (flags: [Bool], fullInkSpansPt: [(top: Double, bot: Double)?], proseBaselineYPt: Double?) {
        let count = wsList.count
        let empty = ([Bool](repeating: false, count: count), [(top: Double, bot: Double)?](repeating: nil, count: count), Double?.none)
        guard count >= 3, !wordRects.isEmpty else { return empty }

        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let neutralInk = (Int(max(backboneInk.r, max(backboneInk.g, backboneInk.b))) - Int(min(backboneInk.r, min(backboneInk.g, backboneInk.b)))) < 35

        let lineUnion = wordRects.reduce(CGRect.null) { $0.isNull ? $1 : $0.union($1) }
        let ux0 = max(0, Int(floor(Double(lineUnion.minX) * sx)))
        let ux1 = min(buffer.width - 1, Int(ceil(Double(lineUnion.maxX) * sx)) - 1)
        let uyTop = max(0, Int(floor(Double(lineUnion.minY) * sy)) - 2)
        let uyBot = min(buffer.height - 1, Int(ceil(Double(lineUnion.maxY) * sy)) + 2)
        guard ux1 > ux0 else { return empty }

        var bgRs: [Int] = [], bgGs: [Int] = [], bgBs: [Int] = []
        let xStep = max(1, (ux1 - ux0) / 48)
        var sxPos = ux0
        while sxPos <= ux1 {
            let t = buffer.pixelRGB(x: sxPos, y: uyTop)
            let b = buffer.pixelRGB(x: sxPos, y: uyBot)
            bgRs.append(t.r); bgGs.append(t.g); bgBs.append(t.b)
            bgRs.append(b.r); bgGs.append(b.g); bgBs.append(b.b)
            sxPos += xStep
        }
        guard !bgRs.isEmpty else { return empty }
        bgRs.sort(); bgGs.sort(); bgBs.sort()
        let mid = bgRs.count / 2
        let bgLab = V3RGB(r: UInt8(bgRs[mid]), g: UInt8(bgGs[mid]), b: UInt8(bgBs[mid])).toLab()
        let maxBlankGapPx = max(4, Int(ceil(2.4 * sy)))

        func measureSpan(box: CGRect, trimRightPt: Double, padRightPt: Double) -> (top: Double, bot: Double)? {
            let px0 = max(0, Int(floor(Double(box.minX) * sx)))
            let px1 = min(buffer.width - 1, max(px0, Int(ceil((Double(box.maxX) - trimRightPt + padRightPt) * sx)) - 1))
            let py0 = max(0, Int(floor((Double(box.minY) - 1.2) * sy)))
            let py1 = min(buffer.height - 1, Int(ceil((Double(box.maxY) + 1.2) * sy)) - 1)
            guard py1 >= py0, px1 >= px0 else { return nil }

            var active = [Bool](repeating: false, count: py1 - py0 + 1)
            for py in py0...py1 {
                for px in px0...px1 {
                    let c = buffer.pixelRGB(x: px, y: py)
                    if neutralInk && (max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b))) > 35 {
                        continue
                    }
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: bgLab) > 12.0 {
                        active[py - py0] = true
                        break
                    }
                }
            }
            let midIdx = (py1 - py0) / 2
            var seed: Int? = nil
            for d in 0..<active.count {
                if midIdx - d >= 0 && active[midIdx - d] { seed = midIdx - d; break }
                if midIdx + d < active.count && active[midIdx + d] { seed = midIdx + d; break }
            }
            guard let s = seed else { return nil }
            var top = py0 + s, bot = py0 + s
            var u = s, gap = 0
            while u > 0 {
                u -= 1
                if active[u] { top = py0 + u; gap = 0 }
                else { gap += 1; if gap > maxBlankGapPx { break } }
            }
            var dn = s; gap = 0
            while dn + 1 < active.count {
                dn += 1
                if active[dn] { bot = py0 + dn; gap = 0 }
                else { gap += 1; if gap > maxBlankGapPx { break } }
            }
            return (Double(top) / sy, Double(bot + 1) / sy)
        }

        var spans = [(top: Double, bot: Double)?](repeating: nil, count: count)
        var fullSpans = [(top: Double, bot: Double)?](repeating: nil, count: count)
        var proseTops: [Double] = []
        var proseBots: [Double] = []

        for k in 0..<count {
            let text = wsList[k].word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let box = wordRects[k]
            let trimComma = (text.hasSuffix(",") || text.hasSuffix(";")) && box.width > 5.0 ? 3.0 : 0.0
            spans[k] = measureSpan(box: box, trimRightPt: trimComma, padRightPt: 0.0)
            fullSpans[k] = measureSpan(box: box, trimRightPt: 0.0, padRightPt: 0.8)
            if let sp = spans[k] {
                let letters = text.trimmingCharacters(in: .punctuationCharacters)
                if letters.count >= 4 && letters.allSatisfy({ $0.isASCII && $0.isLetter }) {
                    proseTops.append(sp.top)
                    if !letters.contains(where: { "gjpqyQJ".contains($0) }) {
                        proseBots.append(sp.bot)
                    }
                }
            }
        }

        guard proseTops.count >= 3, proseBots.count >= 2 else { return empty }
        proseTops.sort(); proseBots.sort()
        let capTop = proseTops[proseTops.count / 2]
        let baseBot = proseBots[proseBots.count / 2]
        let capH = baseBot - capTop
        guard capH >= 6.0 else { return empty }

        var flags = [Bool](repeating: false, count: count)
        for k in 0..<count {
            if wsList[k].isCode || wsList[k].highlight != nil { continue }
            guard let sp = spans[k] else { continue }
            let raw = wsList[k].word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let core = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
            guard !core.isEmpty else { continue }

            let above = capTop - sp.top
            let below = sp.bot - baseBot
            let spanH = sp.bot - sp.top

            // Case 1: Pure floating superscript (e.g. detached t0 -> "to", "›to")
            if above >= capH * 0.18 && below <= -capH * 0.22 && core.count <= 5 {
                flags[k] = true
                continue
            }

            if proseStopwords.contains(core.lowercased()) { continue }
            if core.lowercased() == "al" { continue }
            if core.range(of: #"^(19|20)\d{2}[a-z]?$"#, options: .regularExpression) != nil { continue }
            if core.count >= 3 && core.allSatisfy({ $0.isASCII && $0.isLowercase }) { continue }
            if raw.range(of: #"^\([A-Z0-9]{2,6}\)[.,;:]*$|^\d+[\.\)]$"#, options: .regularExpression) != nil { continue }

            let hasDescender = core.contains(where: { "gjpqyQJ,;()[]{}".contains($0) })
            let isLongTitleWord = core.range(of: #"^[A-Z][a-z]{3,}$"#, options: .regularExpression) != nil

            // Case 2: Stacked superscript + subscript tensor
            if above >= capH * 0.18 && below >= capH * 0.18 && spanH >= capH * 1.38 && (!isLongTitleWord || !hasDescender) {
                flags[k] = true
                continue
            }
            // Case 3: Base + tall superscript
            if above >= capH * 0.24 && spanH >= capH * 1.15 && core.count <= 8 && !isLongTitleWord {
                flags[k] = true
                continue
            }
            // Case 4: Base + subscript with no descender letters (e.g. H_C, W_C, H_BEV, m_0)
            if below >= capH * 0.16 && core.count <= 6 && !hasDescender && core.contains(where: \.isLetter) {
                flags[k] = true
                continue
            }
            // Case 5: OCR-garbled tensor symbols
            if core.contains(where: { "§›‹‡".contains($0) })
                || core.range(of: #"^[A-Z][A-Z]?((BEV|BFV|EEV)|RE[vy]|rey|ryt)$"#, options: .regularExpression) != nil {
                flags[k] = true
            }
        }
        return (flags, fullSpans, baseBot)
    }

    private static func isDirectMathSeed(_ ws: V3ExtractedWordStyle, wordRect: CGRect, medH: Double, medMidY: Double) -> Bool {
        let t = ws.word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if AtomDetector.isKeycapToken(t) { return true }
        if ws.isCode { return false }
        if t.unicodeScalars.contains(where: { directMathChars.contains($0) }) { return true }
        if t.contains("€") && t.range(of: #"^€\d"#, options: .regularExpression) == nil {
            return true
        }
        if t == "=" { return true }
        if t.range(of: #"^-[A-Za-z0-9]+$"#, options: .regularExpression) != nil {
            return true
        }
        if t.contains("-") && t.range(of: #"[a-z][A-Z]"#, options: .regularExpression) != nil {
            return true
        }
        if t.range(of: #"^[（(][A-Za-z]{1,4}[,，'*+]"#, options: .regularExpression) != nil {
            return true
        }
        if t.contains("+") || t.contains("*") || t.contains("^") {
            if t.range(of: #"[A-Za-z][+*'′]|[+][A-Za-z]"#, options: .regularExpression) != nil {
                return true
            }
        }
        // Matrix/set/function signatures like R(N*,2), R(N',3), R（N*，2）, R(N°, 2), RR（Nt+At,3）.
        if t.range(of: #"^[A-Za-z]{1,3}\s*[（(][^）)]*[,，*'+°0-9]"#, options: .regularExpression) != nil {
            return true
        }
        // Script/baseline-deviating small token
        let lowerClean = t.trimmingCharacters(in: .punctuationCharacters).lowercased()
        if Double(wordRect.height) < medH * 0.70 && abs(Double(wordRect.midY) - medMidY) >= medH * 0.16 && t.count <= 8 && !proseStopwords.contains(lowerClean) {
            return true
        }
        return false
    }

    private static func isMathNeighborConnector(
        _ raw: String,
        prevToken: String,
        nextToken: String,
        confidence: Double,
        isSandwiched: Bool
    ) -> Bool {
        let lower = raw.trimmingCharacters(in: .punctuationCharacters).lowercased()
        if lower.isEmpty { return true }
        if lower == "e" && (nextToken.hasPrefix("R(") || nextToken.hasPrefix("R（") || nextToken.hasPrefix("RR")) {
            return true
        }
        if raw == "At" && (prevToken.contains("+") || prevToken.contains("→") || prevToken.contains("->") || prevToken == "€" || nextToken == "€" || nextToken == "=") {
            return true
        }
        if (raw == "It" || raw == "pt") && (nextToken == "€" || nextToken == "∈" || nextToken == "e") {
            return true
        }
        if raw == "-" || raw == "+" || raw == "=" {
            return true
        }
        if proseStopwords.contains(lower) {
            return false
        }
        if isSandwiched {
            return raw.count <= 14
        }
        let cleanAlpha = raw.trimmingCharacters(in: .punctuationCharacters)
        if cleanAlpha.count >= 4 && cleanAlpha.allSatisfy(\.isLetter) {
            return false
        }
        if cleanAlpha.count <= 3 && !cleanAlpha.isEmpty && (cleanAlpha.first?.isUppercase == true || raw.hasPrefix("(") || raw.hasPrefix("（") || raw.hasSuffix(")") || raw.hasSuffix("）")) {
            return true
        }
        _ = confidence
        return false
    }

    private static func expandRightwardFormulaInk(
        spanRect: CGRect,
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        maxReachPt: Double,
        sx: Double,
        sy: Double
    ) -> CGRect {
        let bgRect = spanRect.insetBy(dx: -2.0, dy: -3.0)
        let bx0 = max(0, Int(floor(Double(bgRect.minX) * sx)))
        let bx1 = min(buffer.width - 1, Int(ceil(Double(bgRect.maxX) * sx)))
        let by0 = max(0, Int(floor(Double(bgRect.minY) * sy)))
        let by1 = min(buffer.height - 1, Int(ceil(Double(bgRect.maxY) * sy)))
        guard bx1 > bx0, by1 > by0 else { return spanRect }

        var bRs: [Int] = [], bGs: [Int] = [], bBs: [Int] = []
        for px in bx0...bx1 {
            let t = buffer.pixelRGB(x: px, y: by0)
            let b = buffer.pixelRGB(x: px, y: by1)
            bRs.append(t.r); bGs.append(t.g); bBs.append(t.b)
            bRs.append(b.r); bGs.append(b.g); bBs.append(b.b)
        }
        bRs.sort(); bGs.sort(); bBs.sort()
        let mid = bRs.count / 2
        let bgLab = V3RGB(r: UInt8(bRs[mid]), g: UInt8(bGs[mid]), b: UInt8(bBs[mid])).toLab()

        let startPx = max(0, Int(ceil(Double(spanRect.maxX) * sx)))
        let endPx = min(buffer.width - 2, Int(ceil((Double(spanRect.maxX) + maxReachPt) * sx)))
        let y0 = max(0, Int(floor((Double(spanRect.minY) - 1.5) * sy)))
        let y1 = min(buffer.height - 1, Int(ceil((Double(spanRect.maxY) + 1.5) * sy)))
        let maxGapPx = max(4, Int(ceil(4.5 * sx)))
        var lastInkPx = startPx - 1

        if endPx >= startPx {
            for px in startPx...endPx {
                if px - lastInkPx > maxGapPx { break }
                var colHit = false
                for py in y0...y1 {
                    let c = buffer.pixelRGB(x: px, y: py)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: bgLab) > 14.0 {
                        colHit = true
                        break
                    }
                }
                if colHit { lastInkPx = px }
            }
        }
        let newMaxXPt = max(Double(spanRect.maxX), Double(lastInkPx + 1) / sx)
        return CGRect(
            x: spanRect.minX,
            y: spanRect.minY,
            width: min(canvasSize.width - spanRect.minX, CGFloat(newMaxXPt) - spanRect.minX),
            height: spanRect.height
        )
    }

    // MARK: - Validation & Inline Math CoreText Decoding

    /// Validates an incoming translation (paired `⟦sN⟧` tags, `⟦AN⟧` atom placeholders, verbatim `isCode`)
    /// and decodes lightweight `$...$` / bare `t_0` inline math into CoreText `V3StyleRun`s.
    public static func validateAndDecode(
        translation: String,
        tags: [V3TagSpec],
        atoms: [V3Atom],
        baseStyle: V3TextStyle
    ) -> V3DecodedTranslation {
        var trimmed = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
        }
        // Clean duplicated sentence period around atom placeholders (e.g. "。." or ".。")
        trimmed = trimmed
            .replacingOccurrences(of: "。.", with: "。")
            .replacingOccurrences(of: ".。", with: "。")

        for atom in atoms {
            if countOccurrences(of: atom.placeholder, in: trimmed) != 1 {
                return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
            }
        }

        if let regex = try? NSRegularExpression(pattern: #"⟦([^⟧]+)⟧"#, options: []) {
            let ns = trimmed as NSString
            let expectedTagNames = Set(tags.flatMap { [$0.id, "/\($0.id)"] } + atoms.map(\.id))
            for m in regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                let inner = ns.substring(with: m.range(at: 1))
                if !expectedTagNames.contains(inner) {
                    return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
                }
            }
        }

        let hasAnyStyleTag = tags.contains { trimmed.contains("⟦\($0.id)⟧") }
        var working = trimmed
        var extractedRuns: [(token: String, tag: V3TagSpec)] = []

        if hasAnyStyleTag {
            for tag in tags {
                let open = "⟦\(tag.id)⟧"
                let close = "⟦/\(tag.id)⟧"
                guard countOccurrences(of: open, in: working) == 1,
                      countOccurrences(of: close, in: working) == 1,
                      let openRange = working.range(of: open),
                      let closeRange = working.range(of: close),
                      openRange.upperBound <= closeRange.lowerBound else {
                    return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
                }
                let inner = String(working[openRange.upperBound..<closeRange.lowerBound])
                if inner.contains("⟦s") || inner.contains("⟦/s") {
                    return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
                }
                let requiresVerbatimCode = tag.isCode && (!isPlainHyphenatedProseWord(tag.originalText) || tag.style.highlight != nil)
                if requiresVerbatimCode && inner != tag.originalText {
                    return V3DecodedTranslation(isValid: false, plainTextWithAttachments: trimmed, runs: [], orderedAtoms: [])
                }
                extractedRuns.append((inner, tag))
                working.replaceSubrange(closeRange, with: "")
                working.replaceSubrange(openRange, with: "")
            }
        } else {
            for tag in tags where working.contains(tag.originalText) {
                extractedRuns.append((tag.originalText, tag))
            }
        }

        let (attachedText, orderedAtoms) = replaceAtomPlaceholdersWithAttachments(in: working, atoms: atoms)
        let mathDecoded = renderInlineMathToRuns(in: attachedText, baseStyle: baseStyle)
        if mathDecoded.hasUnparsedLatex {
            return V3DecodedTranslation(isValid: false, plainTextWithAttachments: mathDecoded.plainText, runs: [], orderedAtoms: [])
        }

        let alignedRuns = buildAlignedRuns(in: mathDecoded.plainText, matches: extractedRuns, baseStyle: baseStyle)
        let mergedRuns = mergeStyleAndMathRuns(styleRuns: alignedRuns, mathRuns: mathDecoded.mathRuns)
        return V3DecodedTranslation(
            isValid: true,
            plainTextWithAttachments: mathDecoded.plainText,
            runs: mergedRuns,
            orderedAtoms: orderedAtoms
        )
    }

    /// Parses inline `$...$` / `\(...\)` math and bare single-letter sub/superscripts (`t_0`, `x^2`)
    /// into plain text + CoreText `V3StyleRun`s with `scriptLevel` and serif-italic styling.
    public static func renderInlineMathToRuns(
        in text: String,
        baseStyle: V3TextStyle
    ) -> (plainText: String, mathRuns: [V3StyleRun], hasUnparsedLatex: Bool) {
        // Pre-wrap bare single-letter sub/superscripts outside $...$ (never touching snake_case identifiers)
        let wrapped = wrapBareMathScripts(in: text)
        let segments = RegionMathParser.parseInline(wrapped)
        var out = ""
        var mathRuns: [V3StyleRun] = []
        var runIdx = 1

        func appendRun(str: String, style: V3TextStyle, isMath: Bool) {
            guard !str.isEmpty else { return }
            let loc = (out as NSString).length
            out += str
            let len = (str as NSString).length
            if isMath {
                mathRuns.append(V3StyleRun(
                    id: "mr\(runIdx)",
                    utf16Location: loc,
                    utf16Length: len,
                    text: str,
                    style: style,
                    isCode: false,
                    isMath: true
                ))
                runIdx += 1
            }
        }

        func emitMathNodes(_ nodes: [MathNode], level: Int, italic: Bool, bold: Bool) {
            for node in nodes {
                switch node {
                case .text(let s):
                    let hasLatin = s.unicodeScalars.contains { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) }
                    var st = baseStyle
                    st.family = hasLatin ? .serif : baseStyle.family
                    st.isItalic = hasLatin ? italic : false
                    st.weight = bold ? .bold : baseStyle.weight
                    st.scriptLevel = level
                    appendRun(str: s, style: st, isMath: true)
                case .symbol(let s):
                    var st = baseStyle
                    st.family = .serif
                    st.isItalic = false
                    st.weight = bold ? .bold : baseStyle.weight
                    st.scriptLevel = level
                    appendRun(str: s, style: st, isMath: true)
                case .styled(let kind, let inner):
                    let innerItalic = (kind == .italic) ? true : (kind == .roman ? false : italic)
                    let innerBold = bold || (kind == .bold)
                    emitMathNodes(inner, level: level, italic: innerItalic, bold: innerBold)
                case .group(let inner):
                    emitMathNodes(inner, level: level, italic: italic, bold: bold)
                case .script(let base, let sub, let sup):
                    emitMathNodes(base, level: level, italic: italic, bold: bold)
                    if let sub, !sub.isEmpty {
                        emitMathNodes(sub, level: -1, italic: false, bold: bold)
                    }
                    if let sup, !sup.isEmpty {
                        emitMathNodes(sup, level: 1, italic: false, bold: bold)
                    }
                case .fraction(let num, let den):
                    emitMathNodes(num, level: level, italic: italic, bold: bold)
                    appendRun(str: "/", style: V3TextStyle(fontPt: baseStyle.fontPt, weight: baseStyle.weight, ink: baseStyle.ink, family: .serif, scriptLevel: level), isMath: true)
                    emitMathNodes(den, level: level, italic: italic, bold: bold)
                case .accent(let kind, let base):
                    emitMathNodes(base, level: level, italic: italic, bold: bold)
                    let mark = switch kind {
                    case .tilde: "\u{0303}"
                    case .bar: "\u{0304}"
                    case .hat: "\u{0302}"
                    case .vec: "\u{20D7}"
                    }
                    appendRun(str: mark, style: V3TextStyle(fontPt: baseStyle.fontPt, weight: baseStyle.weight, ink: baseStyle.ink, family: .serif, scriptLevel: level), isMath: true)
                }
            }
        }

        for seg in segments {
            switch seg {
            case .text(let s, let bold):
                if bold {
                    var st = baseStyle
                    st.weight = .bold
                    appendRun(str: s, style: st, isMath: false)
                    let loc = (out as NSString).length - (s as NSString).length
                    mathRuns.append(V3StyleRun(
                        id: "br\(runIdx)",
                        utf16Location: max(0, loc),
                        utf16Length: (s as NSString).length,
                        text: s,
                        style: st,
                        isCode: false,
                        isMath: false
                    ))
                    runIdx += 1
                } else {
                    out += s
                }
            case .math(let nodes):
                emitMathNodes(nodes, level: 0, italic: true, bold: false)
            }
        }

        let rawLatexPattern = #"\\(?:frac|dfrac|tfrac|mathbb|mathcal|mathbf|mathrm|text|begin|end|alpha|beta|gamma|delta|Delta|theta|in|to)\b|[A-Za-z0-9]_\{[^}]+\}|[A-Za-z0-9]\^\{[^}]+\}"#
        let hasUnparsed = out.range(of: rawLatexPattern, options: .regularExpression) != nil
        return (out, mathRuns, hasUnparsed)
    }

    private static func wrapBareMathScripts(in text: String) -> String {
        // Only wrap outside existing $...$ spans
        let parts = text.components(separatedBy: "$")
        let pat = #"(?<![A-Za-z0-9_\\$])([A-Za-zα-ωΑ-ΩΔℝℙ𝕍])((?:_(?:\{[^}\n]+\}|[A-Za-z0-9+\-→]+)|\^(?:\{[^}\n]+\}|[A-Za-z0-9+\-*']+))+)(?![A-Za-z0-9_])"#
        guard let regex = try? NSRegularExpression(pattern: pat, options: []) else { return text }
        var rebuilt: [String] = []
        for (idx, part) in parts.enumerated() {
            if idx % 2 == 1 {
                rebuilt.append(part)
            } else {
                let ns = part as NSString
                let replaced = regex.stringByReplacingMatches(in: part, range: NSRange(location: 0, length: ns.length), withTemplate: "$$$1$2$$")
                rebuilt.append(replaced)
            }
        }
        return rebuilt.joined(separator: "$")
    }

    private static func mergeStyleAndMathRuns(
        styleRuns: [V3StyleRun],
        mathRuns: [V3StyleRun]
    ) -> [V3StyleRun] {
        guard !mathRuns.isEmpty else { return styleRuns }
        guard !styleRuns.isEmpty else { return mathRuns }
        var merged = mathRuns
        for sr in styleRuns {
            let sEnd = sr.utf16Location + sr.utf16Length
            let overlapsMath = mathRuns.contains { mr in
                let mEnd = mr.utf16Location + mr.utf16Length
                return max(sr.utf16Location, mr.utf16Location) < min(sEnd, mEnd)
            }
            if !overlapsMath || sr.isCode {
                merged.append(sr)
            }
        }
        return merged.sorted { $0.utf16Location < $1.utf16Location }
    }

    public static func stripStyleTags(from taggedText: String) -> String {
        taggedText.replacingOccurrences(of: #"⟦/?s\d+⟧"#, with: "", options: .regularExpression)
    }

    public static func cleanDisplayText(_ text: String, atoms: [V3Atom] = []) -> String {
        var out = stripStyleTags(from: text)
        for atom in atoms where !atom.sourceHint.isEmpty {
            out = out.replacingOccurrences(of: atom.placeholder, with: atom.sourceHint)
        }
        var atomIdx = 0
        while let r = out.range(of: "\u{FFFC}") {
            let replacement = (atomIdx < atoms.count && !atoms[atomIdx].sourceHint.isEmpty) ? atoms[atomIdx].sourceHint : ""
            out.replaceSubrange(r, with: replacement)
            atomIdx += 1
        }
        return out
    }

    private static func replaceAtomPlaceholdersWithAttachments(
        in text: String,
        atoms: [V3Atom]
    ) -> (String, [V3Atom]) {
        guard !atoms.isEmpty else { return (text, []) }
        var out = text
        var indexed: [(loc: Int, atom: V3Atom)] = []
        for atom in atoms {
            if let r = out.range(of: atom.placeholder) {
                let loc = out.distance(from: out.startIndex, to: r.lowerBound)
                indexed.append((loc, atom))
            }
        }
        indexed.sort { $0.loc < $1.loc }
        for atom in atoms {
            out = out.replacingOccurrences(of: atom.placeholder, with: "\u{FFFC}")
        }
        return (out, indexed.map(\.atom))
    }

    private static func isPlainHyphenatedProseWord(_ text: String) -> Bool {
        text.range(of: #"^[A-Za-z]+(?:-[A-Za-z]+)+$"#, options: .regularExpression) != nil
    }

    private static func buildAlignedRuns(
        in plainText: String,
        matches: [(token: String, tag: V3TagSpec)],
        baseStyle: V3TextStyle
    ) -> [V3StyleRun] {
        let ns = plainText as NSString
        var runs: [V3StyleRun] = []
        for (idx, item) in matches.enumerated() {
            if item.tag.isCode && item.token != item.tag.originalText && isPlainHyphenatedProseWord(item.tag.originalText) && item.tag.style.highlight == nil {
                continue
            }
            let r = ns.range(of: item.token)
            guard r.location != NSNotFound, r.length > 0 else { continue }
            var st = item.tag.style
            st.fontPt = baseStyle.fontPt
            runs.append(V3StyleRun(
                id: "tr\(idx + 1)",
                utf16Location: r.location,
                utf16Length: r.length,
                text: item.token,
                style: st,
                isCode: item.tag.isCode
            ))
        }
        return runs
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var idx = haystack.startIndex
        while let r = haystack.range(of: needle, range: idx..<haystack.endIndex) {
            count += 1
            idx = r.upperBound
        }
        return count
    }
}
