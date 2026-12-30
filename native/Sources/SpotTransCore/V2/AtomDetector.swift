import CoreGraphics
import Foundation

public struct AtomDetectionOutcome: Sendable {
    public let sourceWithPlaceholders: String
    public let styledSourceWithPlaceholders: String?
    public let atoms: [Atom]
    public let cutouts: [String: CGImage]
    public let ambiguousRatio: Double
    public let shouldPreserveOriginal: Bool

    public init(
        sourceWithPlaceholders: String,
        styledSourceWithPlaceholders: String?,
        atoms: [Atom],
        cutouts: [String: CGImage],
        ambiguousRatio: Double,
        shouldPreserveOriginal: Bool
    ) {
        self.sourceWithPlaceholders = sourceWithPlaceholders
        self.styledSourceWithPlaceholders = styledSourceWithPlaceholders
        self.atoms = atoms
        self.cutouts = cutouts
        self.ambiguousRatio = ambiguousRatio
        self.shouldPreserveOriginal = shouldPreserveOriginal
    }
}

public struct PlaceholderValidationResult: Equatable, Sendable {
    public let isValid: Bool
    public let missingAtomIDs: [String]
    public let duplicateAtomIDs: [String]
    public let unexpectedPlaceholders: [String]
    public let hasRawLatexLeakage: Bool

    public init(
        isValid: Bool,
        missingAtomIDs: [String],
        duplicateAtomIDs: [String],
        unexpectedPlaceholders: [String],
        hasRawLatexLeakage: Bool
    ) {
        self.isValid = isValid
        self.missingAtomIDs = missingAtomIDs
        self.duplicateAtomIDs = duplicateAtomIDs
        self.unexpectedPlaceholders = unexpectedPlaceholders
        self.hasRawLatexLeakage = hasRawLatexLeakage
    }
}

/// Detects inline atoms (superscripts/subscripts, inline math, keycaps, low-confidence embedded spans, inline icons),
/// extracts alpha-masked pixel cutouts with baseline offsets, and validates placeholder integrity.
public enum AtomDetector {
    private static let mathSymbols: Set<Character> = [
        "→", "←", "↔", "⇒", "⇐", "⇔", "∩", "∪", "∑", "∏", "∫",
        "≤", "≥", "≠", "≈", "±", "∓", "×", "÷", "∈", "∉", "⊂", "⊆", "∀", "∃", "∂", "∇", "∞",
        "Δ", "δ", "α", "β", "γ", "ε", "θ", "λ", "μ", "π", "ρ", "σ", "φ", "ψ", "ω", "Ω", "Σ", "Π"
    ]

    private static let keycapChars: Set<Character> = ["⌘", "⌥", "⇧", "⌃", "⏎", "⎋", "⌫", "⇥"]

    /// Detects atoms across a group of `WordSegment`s belonging to one `LayoutUnit`, cuts out pixels from `buffer`,
    /// and returns encoded source text with `⟦A0⟧`, `⟦A1⟧`, ... placeholders.
    public static func detectAndCutout(
        segments: [WordSegment],
        buffer: RGBA8Buffer?,
        canvasSize: CGSize,
        startingAtomIndex: Int = 0
    ) -> AtomDetectionOutcome {
        guard !segments.isEmpty else {
            return AtomDetectionOutcome(
                sourceWithPlaceholders: "",
                styledSourceWithPlaceholders: nil,
                atoms: [],
                cutouts: [:],
                ambiguousRatio: 0,
                shouldPreserveOriginal: false
            )
        }

        // Compute row-level baseline metrics for segments sharing horizontal rows
        let medianFontPt: Double = {
            let sorted = segments.map(\.fontPt).sorted()
            return sorted[sorted.count / 2]
        }()
        let lineConfidenceMax = segments.map(\.confidence).max() ?? 1.0
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))

        var atomCounter = startingAtomIndex
        var detectedAtoms: [Atom] = []
        var cutouts: [String: CGImage] = [:]
        var ambiguousWidthPt = 0.0
        var totalWidthPt = 0.0

        // Order segments in reading order for stable placeholder numbering
        let ordered = segments.sorted { a, b in
            let ra = a.quad.boundingRect
            let rb = b.quad.boundingRect
            let minH = max(1e-4, min(Double(ra.height), Double(rb.height)))
            let vOver = min(Double(ra.maxY), Double(rb.maxY)) - max(Double(ra.minY), Double(rb.minY))
            if vOver / minH >= 0.40 {
                return ra.minX < rb.minX
            }
            return ra.minY < rb.minY
        }

        var parts: [String] = []
        var styledParts: [String] = []
        var hasAnyBold = false

        for (idx, seg) in ordered.enumerated() {
            let segW = seg.quad.widthPt(in: canvasSize)
            let segH = seg.quad.heightPt(in: canvasSize)
            totalWidthPt += segW

            // Find peer segments on the same horizontal row for baseline comparison
            let rowPeers = ordered.filter { other in
                let rA = seg.quad.boundingRect
                let rB = other.quad.boundingRect
                let minH = max(1e-4, min(Double(rA.height), Double(rB.height)))
                let vOver = min(Double(rA.maxY), Double(rB.maxY)) - max(Double(rA.minY), Double(rB.minY))
                return vOver / minH >= 0.25
            }

            let atomClassification = classifySegmentAsAtom(
                seg,
                rowPeers: rowPeers,
                lineMedianFontPt: medianFontPt,
                lineMaxConfidence: lineConfidenceMax,
                canvasSize: canvasSize
            )

            if let kind = atomClassification.kind, ordered.count >= 2 {
                let atomID = "A\(atomCounter)"
                atomCounter += 1

                let ambiguous = atomClassification.isAmbiguous
                let expandPt = ambiguous ? 2.0 : 0.5
                var atomQuad = seg.quad
                if expandPt > 0.6 {
                    let r = atomQuad.boundingRect
                    let dx = expandPt / cw
                    let dy = expandPt / ch
                    let expanded = CGRect(
                        x: max(0, r.minX - dx),
                        y: max(0, r.minY - dy),
                        width: min(1.0 - max(0, r.minX - dx), r.width + dx * 2),
                        height: min(1.0 - max(0, r.minY - dy), r.height + dy * 2)
                    )
                    atomQuad = Quad(topLeftRect: expanded)
                }

                // Estimate baseline offset relative to row peers
                let nonAtomPeers = rowPeers.filter { $0.id != seg.id && !$0.isStandaloneFormula }
                let rowBaselineY: Double = {
                    if let ref = nonAtomPeers.first {
                        return Double(ref.quad.bl.y) * ch - ref.fontPt * 0.14
                    }
                    return Double(seg.quad.bl.y) * ch - seg.fontPt * 0.14
                }()
                let atomBottomY = Double(atomQuad.bl.y) * ch
                let baselineOffsetPt = rowBaselineY - atomBottomY

                let advanceW = max(4.0, atomQuad.widthPt(in: canvasSize))
                let heightPt = max(4.0, atomQuad.heightPt(in: canvasSize))

                if let buffer, let cutout = cutAtomPatch(
                    from: buffer,
                    quad: atomQuad,
                    canvasSize: canvasSize
                ) {
                    cutouts[atomID] = cutout
                }

                let atom = Atom(
                    id: atomID,
                    kind: kind,
                    quad: atomQuad,
                    sourceHint: seg.text,
                    baselineOffsetPt: baselineOffsetPt,
                    advanceWidthPt: advanceW,
                    heightPt: heightPt,
                    isAmbiguous: ambiguous
                )
                detectedAtoms.append(atom)
                if ambiguous { ambiguousWidthPt += advanceW }

                let ph = atom.placeholder
                parts.append(ph)
                styledParts.append(ph)
            } else {
                // Scan inside the segment for inline keycaps / inline math / `$...$` spans
                let inlineMatches = findInlineAtomSpans(in: seg.text)
                if !inlineMatches.isEmpty {
                    // Pre-assign IDs in forward reading order, then replace ranges from back to front.
                    var assigned: [(match: InlineSpanMatch, atomID: String)] = []
                    assigned.reserveCapacity(inlineMatches.count)
                    for match in inlineMatches {
                        assigned.append((match, "A\(atomCounter)"))
                        atomCounter += 1
                    }

                    var newAtoms: [Atom] = []
                    var replaced = seg.text
                    for item in assigned.reversed() {
                        let match = item.match
                        let atomID = item.atomID
                        let totalCount = max(1, seg.text.count)
                        let startOffset = seg.text.distance(from: seg.text.startIndex, to: match.range.lowerBound)
                        let spanCount = max(1, seg.text.distance(from: match.range.lowerBound, to: match.range.upperBound))
                        let u0 = Double(startOffset) / Double(totalCount)
                        let u1 = min(1.0, Double(startOffset + spanCount) / Double(totalCount))
                        let subQuad = interpolateHorizontalQuad(seg.quad, u0: u0, u1: u1)

                        let advW = max(4.0, subQuad.widthPt(in: canvasSize))
                        let hPt = max(4.0, subQuad.heightPt(in: canvasSize))

                        if let buffer, let cutout = cutAtomPatch(
                            from: buffer,
                            quad: subQuad,
                            canvasSize: canvasSize
                        ) {
                            cutouts[atomID] = cutout
                        }

                        let atom = Atom(
                            id: atomID,
                            kind: match.kind,
                            quad: subQuad,
                            sourceHint: String(seg.text[match.range]),
                            baselineOffsetPt: 0.0,
                            advanceWidthPt: advW,
                            heightPt: hPt,
                            isAmbiguous: match.isAmbiguous
                        )
                        newAtoms.append(atom)
                        if match.isAmbiguous { ambiguousWidthPt += advW }
                        replaced.replaceSubrange(match.range, with: atom.placeholder)
                    }
                    detectedAtoms.append(contentsOf: newAtoms.reversed())
                    parts.append(replaced)
                    if seg.isBold {
                        hasAnyBold = true
                        styledParts.append("**\(replaced)**")
                    } else {
                        styledParts.append(replaced)
                    }
                } else {
                    parts.append(seg.text)
                    if seg.isBold {
                        hasAnyBold = true
                        styledParts.append("**\(seg.text)**")
                    } else {
                        styledParts.append(seg.text)
                    }
                }
            }
            _ = idx; _ = segH
        }

        let joinedSource = joinSegmentTexts(parts)
        let joinedStyled: String? = hasAnyBold ? joinSegmentTexts(styledParts) : nil
        let ambiguousRatio = totalWidthPt > 0 ? (ambiguousWidthPt / totalWidthPt) : 0.0
        let preserveOriginal = ambiguousRatio > 0.50

        return AtomDetectionOutcome(
            sourceWithPlaceholders: joinedSource,
            styledSourceWithPlaceholders: joinedStyled,
            atoms: detectedAtoms,
            cutouts: cutouts,
            ambiguousRatio: ambiguousRatio,
            shouldPreserveOriginal: preserveOriginal
        )
    }

    // MARK: - Atom Classification & Inline Span Detection

    private static func classifySegmentAsAtom(
        _ seg: WordSegment,
        rowPeers: [WordSegment],
        lineMedianFontPt: Double,
        lineMaxConfidence: Double,
        canvasSize: CGSize
    ) -> (kind: Atom.Kind?, isAmbiguous: Bool) {
        let t = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return (nil, false) }

        // 1. Keycap segment (e.g. "⌥⇧T", "⌘⇧S")
        if isKeycapToken(t) {
            return (.keycap, false)
        }

        // 2. Baseline-deviating small segment (superscript/subscript) embedded in a row
        if rowPeers.count >= 2 {
            let refHeights = rowPeers.filter { $0.id != seg.id }.map { $0.quad.heightPt(in: canvasSize) }
            let medianRowH = refHeights.isEmpty ? seg.quad.heightPt(in: canvasSize) : refHeights.sorted()[refHeights.count / 2]
            let segH = seg.quad.heightPt(in: canvasSize)
            let segMidY = Double(seg.quad.boundingRect.midY) * Double(canvasSize.height)
            let refMidY = rowPeers.filter { $0.id != seg.id }
                .map { Double($0.quad.boundingRect.midY) * Double(canvasSize.height) }
                .reduce(0, +) / Double(max(1, rowPeers.count - 1))

            if segH < medianRowH * 0.72 && abs(segMidY - refMidY) >= medianRowH * 0.16 && t.count <= 10 {
                return (.inlineMath, seg.confidence < 0.65)
            }
        }

        // 3. Low OCR confidence span embedded inside higher-confidence prose line
        if seg.confidence < 0.62 && lineMaxConfidence >= 0.80 && t.count <= 16 {
            let hasMathOrSym = t.contains(where: { mathSymbols.contains($0) || $0 == "_" || $0 == "^" || $0 == "\\" })
            return (hasMathOrSym ? .inlineMath : .icon, true)
        }

        // 4. Inline math/Greek/operator cluster embedded inside a prose line
        if rowPeers.count >= 2 && (seg.isStandaloneFormula || containsInlineMathCluster(t)) && t.count <= 24 {
            let ambiguous = seg.confidence < 0.65 || t.contains("?") || t.contains("□")
            return (.inlineMath, ambiguous)
        }

        _ = lineMedianFontPt
        return (nil, false)
    }

    private struct InlineSpanMatch {
        let range: Range<String.Index>
        let kind: Atom.Kind
        let isAmbiguous: Bool
    }

    private static func findInlineAtomSpans(in text: String) -> [InlineSpanMatch] {
        var matches: [InlineSpanMatch] = []
        let ns = text as NSString
        // Match: (a) $...$ or \(...\), (b) keycap combos like ⌘⇧S / ⌥⇧T, (c) compact math/Greek clusters with operators/subscripts
        let pattern = #"\$[^$\n]+\$|\\\([^)\n]+\\\)|[⌘⌥⇧⌃⏎⎋]+[A-Za-z0-9⌘⌥⇧⌃⏎⎋]*|[A-Za-zα-ωΑ-ΩΔΣΠ]+(?:[_^]\{?[^\s]+\}?)+(?:\s*[=→←↔∩∪≤≥≠≈]\s*[^\s]+)*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let rawMatches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in rawMatches {
            guard let r = Range(m.range, in: text) else { continue }
            let sub = String(text[r])
            // Skip whole-string pure prose without math/keycap indicators
            if sub.count == text.count && text.split(whereSeparator: \.isWhitespace).count <= 1 && !isKeycapToken(sub) && !sub.contains("$") {
                continue
            }
            // Never treat snake_case software identifiers (e.g. "teamwork_orchestrator", "max_tokens")
            // as inline math subscript formulas; keep them as crisp text spans protected by skipsTranslation.
            if !sub.contains("$") && !sub.contains("^") && !sub.contains("{") && !sub.contains("\\") && !sub.contains(where: { mathSymbols.contains($0) }) {
                let parts = sub.split(separator: "_")
                if parts.count >= 2 && parts.allSatisfy({ $0.count >= 3 && $0.allSatisfy(\.isLetter) }) {
                    continue
                }
            }
            if isKeycapToken(sub) {
                matches.append(InlineSpanMatch(range: r, kind: .keycap, isAmbiguous: false))
            } else {
                matches.append(InlineSpanMatch(range: r, kind: .inlineMath, isAmbiguous: false))
            }
        }
        return matches
    }

    public static func isKeycapToken(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 10 else { return false }
        return trimmed.contains(where: { keycapChars.contains($0) })
    }

    public static func containsInlineMathCluster(_ text: String) -> Bool {
        if text.contains(where: { mathSymbols.contains($0) }) { return true }
        if (text.contains("_") || text.contains("^")) && text.count <= 20 && !RegionBlockMerger.isCodeIdentifier(text) {
            return true
        }
        if text.contains("$") && RegionMathParser.containsMath(text) { return true }
        return false
    }

    // MARK: - Alpha-Masked Pixel Cutout

    /// Cuts out foreground ink pixels of an atom from `buffer` using `PatchRectifier`,
    /// masking background pixels to transparent alpha and tight-cropping to non-transparent ink.
    public static func cutAtomPatch(
        from buffer: RGBA8Buffer,
        quad: Quad,
        canvasSize: CGSize
    ) -> CGImage? {
        cutAtomPatchWithRect(from: buffer, quad: quad, canvasSize: canvasSize)?.image
    }

    public static func cutAtomPatchWithRect(
        from buffer: RGBA8Buffer,
        quad: Quad,
        canvasSize: CGSize
    ) -> (image: CGImage, tightRectPt: CGRect)? {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let upright = abs(quad.angleDeg(in: canvasSize)) < 2.0

        let patchBuffer: RGBA8Buffer
        let originPtX: Double
        let originPtY: Double
        if upright {
            let rPt = quad.boundingRectPt(in: canvasSize).insetBy(dx: -1.5, dy: -1.5)
            let x0 = max(0, Int(floor(Double(rPt.minX) * sx)))
            let y0 = max(0, Int(floor(Double(rPt.minY) * sy)))
            let x1 = min(buffer.width - 1, Int(ceil(Double(rPt.maxX) * sx)))
            let y1 = min(buffer.height - 1, Int(ceil(Double(rPt.maxY) * sy)))
            let bw = x1 - x0 + 1, bh = y1 - y0 + 1
            guard bw >= 2, bh >= 2 else { return nil }
            var cropped = [UInt8](repeating: 0, count: bw * bh * 4)
            for py in 0..<bh {
                let srcOff = ((y0 + py) * buffer.width + x0) * 4
                let dstOff = (py * bw) * 4
                for b in 0..<(bw * 4) {
                    cropped[dstOff + b] = buffer.pixels[srcOff + b]
                }
            }
            patchBuffer = RGBA8Buffer(width: bw, height: bh, pixels: cropped)
            originPtX = Double(x0) / sx
            originPtY = Double(y0) / sy
        } else {
            guard let patch = PatchRectifier.rectifyPatch(
                from: buffer,
                quad: quad,
                canvasSize: canvasSize,
                paddingPt: 1.5
            ) else {
                return nil
            }
            patchBuffer = patch.buffer
            let rPt = quad.boundingRectPt(in: canvasSize).insetBy(dx: -1.5, dy: -1.5)
            originPtX = Double(rPt.minX)
            originPtY = Double(rPt.minY)
        }

        let w = patchBuffer.width
        let h = patchBuffer.height
        guard w >= 2, h >= 2 else { return nil }

        // Estimate background color from perimeter border pixels
        var bgR = 0.0, bgG = 0.0, bgB = 0.0, bgCount = 0.0
        for px in 0..<w {
            for py in [0, h - 1] {
                let c = patchBuffer.pixelRGB(x: px, y: py)
                bgR += Double(c.r); bgG += Double(c.g); bgB += Double(c.b); bgCount += 1.0
            }
        }
        for py in 1..<(h - 1) {
            for px in [0, w - 1] {
                let c = patchBuffer.pixelRGB(x: px, y: py)
                bgR += Double(c.r); bgG += Double(c.g); bgB += Double(c.b); bgCount += 1.0
            }
        }
        guard bgCount > 0 else { return nil }
        bgR /= bgCount; bgG /= bgCount; bgB /= bgCount

        // Find peak contrast in the interior to calibrate ink alpha
        var maxDist = 0.0
        for py in 0..<h {
            for px in 0..<w {
                let c = patchBuffer.pixelRGB(x: px, y: py)
                let dist = sqrt(pow(Double(c.r) - bgR, 2) + pow(Double(c.g) - bgG, 2) + pow(Double(c.b) - bgB, 2))
                if dist > maxDist { maxDist = dist }
            }
        }

        // If patch has essentially no foreground ink contrast, return raw content crop
        if maxDist < 28.0 {
            guard let img = patchBuffer.makeCGImage() else { return nil }
            let rect = CGRect(x: originPtX, y: originPtY, width: Double(w) / sx, height: Double(h) / sy)
            return (img, rect)
        }

        var cutoutPixels = [UInt8](repeating: 0, count: w * h * 4)
        var minInkX = w, maxInkX = -1, minInkY = h, maxInkY = -1
        let invScale = 1.0 / max(40.0, maxDist * 0.78)

        for py in 0..<h {
            for px in 0..<w {
                let c = patchBuffer.pixelRGB(x: px, y: py)
                let dist = sqrt(pow(Double(c.r) - bgR, 2) + pow(Double(c.g) - bgG, 2) + pow(Double(c.b) - bgB, 2))
                let rawAlpha = max(0.0, min(1.0, (dist - 16.0) * invScale))
                let i = (py * w + px) * 4
                if rawAlpha > 0.08 {
                    let alphaByte = UInt8(max(0, min(255, Int((rawAlpha * 255.0).rounded()))))
                    let aF = Double(alphaByte) / 255.0
                    cutoutPixels[i] = UInt8(max(0, min(255, Int((Double(c.r) * aF).rounded()))))
                    cutoutPixels[i + 1] = UInt8(max(0, min(255, Int((Double(c.g) * aF).rounded()))))
                    cutoutPixels[i + 2] = UInt8(max(0, min(255, Int((Double(c.b) * aF).rounded()))))
                    cutoutPixels[i + 3] = alphaByte
                    minInkX = min(minInkX, px); maxInkX = max(maxInkX, px)
                    minInkY = min(minInkY, py); maxInkY = max(maxInkY, py)
                }
            }
        }

        var rowHits = [Int](repeating: 0, count: h)
        for py in 0..<h {
            var hits = 0
            for px in 0..<w where cutoutPixels[(py * w + px) * 4 + 3] > 0 { hits += 1 }
            rowHits[py] = hits
        }
        let totalHits = rowHits.reduce(0, +)
        if h >= 10 && rowHits[0] > 0 {
            if let gapY = (1...min(5, h - 4)).first(where: { rowHits[$0] == 0 }) {
                let topHits = rowHits[0..<gapY].reduce(0, +)
                if topHits * 5 < totalHits {
                    for py in 0..<gapY {
                        for px in 0..<w {
                            let i = (py * w + px) * 4
                            cutoutPixels[i] = 0; cutoutPixels[i + 1] = 0; cutoutPixels[i + 2] = 0; cutoutPixels[i + 3] = 0
                        }
                    }
                }
            }
        }
        if h >= 10 && rowHits[h - 1] > 0 {
            if let gapOffset = (1...min(5, h - 4)).first(where: { rowHits[h - 1 - $0] == 0 }) {
                let botStart = h - gapOffset
                let botHits = rowHits[botStart..<h].reduce(0, +)
                if botHits * 5 < totalHits {
                    for py in botStart..<h {
                        for px in 0..<w {
                            let i = (py * w + px) * 4
                            cutoutPixels[i] = 0; cutoutPixels[i + 1] = 0; cutoutPixels[i + 2] = 0; cutoutPixels[i + 3] = 0
                        }
                    }
                }
            }
        }
        minInkX = w; maxInkX = -1; minInkY = h; maxInkY = -1
        for py in 0..<h {
            for px in 0..<w where cutoutPixels[(py * w + px) * 4 + 3] > 0 {
                minInkX = min(minInkX, px); maxInkX = max(maxInkX, px)
                minInkY = min(minInkY, py); maxInkY = max(maxInkY, py)
            }
        }

        guard maxInkX >= minInkX, maxInkY >= minInkY else {
            guard let img = patchBuffer.makeCGImage() else { return nil }
            let rect = CGRect(x: originPtX, y: originPtY, width: Double(w) / sx, height: Double(h) / sy)
            return (img, rect)
        }

        // Tight crop around ink with 1px safety border
        let cx0 = max(0, minInkX - 1)
        let cy0 = max(0, minInkY - 1)
        let cx1 = min(w - 1, maxInkX + 1)
        let cy1 = min(h - 1, maxInkY + 1)
        let cw = cx1 - cx0 + 1
        let ch = cy1 - cy0 + 1
        var tight = [UInt8](repeating: 0, count: cw * ch * 4)
        for ty in 0..<ch {
            let srcRow = ((cy0 + ty) * w + cx0) * 4
            let dstRow = (ty * cw) * 4
            for b in 0..<(cw * 4) {
                tight[dstRow + b] = cutoutPixels[srcRow + b]
            }
        }
        guard let img = RGBA8Buffer(width: cw, height: ch, pixels: tight).makeCGImage() else { return nil }
        let tightRect = CGRect(
            x: originPtX + Double(cx0) / sx,
            y: originPtY + Double(cy0) / sy,
            width: Double(cw) / sx,
            height: Double(ch) / sy
        )
        return (img, tightRect)
    }

    // MARK: - Placeholder Validation & Raw LaTeX Leakage Guard

    public static func validatePlaceholders(
        in translation: String,
        expectedAtoms: [Atom],
        expectedMathTokens: [String] = []
    ) -> PlaceholderValidationResult {
        let expectedIDs = expectedAtoms.map(\.id)
        let pattern = #"⟦(A\d+|M\d+)⟧"#
        var foundCounts: [String: Int] = [:]
        var foundOrder: [String] = []

        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            let ns = translation as NSString
            let matches = regex.matches(in: translation, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let tag = ns.substring(with: m.range(at: 1))
                foundCounts[tag, default: 0] += 1
                foundOrder.append(tag)
            }
        }

        let expectedSet = Set(expectedIDs)
        let expectedMathSet = Set(expectedMathTokens.indices.map { "M\($0)" })

        var missing: [String] = []
        var duplicates: [String] = []
        for id in expectedIDs {
            let c = foundCounts[id, default: 0]
            if c == 0 { missing.append(id) }
            else if c > 1 { duplicates.append(id) }
        }
        for idx in expectedMathTokens.indices {
            let mID = "M\(idx)"
            let c = foundCounts[mID, default: 0]
            if c == 0 { missing.append(mID) }
            else if c > 1 { duplicates.append(mID) }
        }

        let unexpected = foundCounts.keys.filter { !expectedSet.contains($0) && !expectedMathSet.contains($0) }.sorted()
        let rawLatex = containsRawLatexLeakage(translation)
        let valid = missing.isEmpty && duplicates.isEmpty && unexpected.isEmpty && !rawLatex

        return PlaceholderValidationResult(
            isValid: valid,
            missingAtomIDs: missing,
            duplicateAtomIDs: duplicates,
            unexpectedPlaceholders: unexpected,
            hasRawLatexLeakage: rawLatex
        )
    }

    public static func containsRawLatexLeakage(_ text: String) -> Bool {
        let latexPatterns = [
            #"\$[^$\n]+\$"#,
            #"\\\([^)\n]+\\\)"#,
            #"\\(?:frac|dfrac|tfrac|tilde|widetilde|bar|overline|hat|widehat|vec|mathbf|boldsymbol|mathrm|text|operatorname|alpha|beta|gamma|delta|Delta|epsilon|theta|lambda|mu|pi|sigma|Sigma|omega|Omega|sum|prod|int|cap|cup|le|leq|ge|geq|neq|approx|to|rightarrow|leftarrow)\b"#,
            #"[A-Za-z0-9]_\{[^}]+\}"#,
            #"[A-Za-z0-9]\^\{[^}]+\}"#
        ]
        for pat in latexPatterns {
            if text.range(of: pat, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Helpers

    private static func interpolateHorizontalQuad(_ q: Quad, u0: Double, u1: Double) -> Quad {
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
            CGPoint(x: Double(a.x) + (Double(b.x) - Double(a.x)) * t,
                    y: Double(a.y) + (Double(b.y) - Double(a.y)) * t)
        }
        return Quad(
            tl: lerp(q.tl, q.tr, u0),
            tr: lerp(q.tl, q.tr, u1),
            bl: lerp(q.bl, q.br, u0),
            br: lerp(q.bl, q.br, u1)
        )
    }

    private static func joinSegmentTexts(_ parts: [String]) -> String {
        guard var out = parts.first else { return "" }
        for next in parts.dropFirst() {
            guard !next.isEmpty else { continue }
            if out.hasSuffix("-"), let nf = next.first, nf.isLowercase {
                out.removeLast()
                out += next
            } else if let prevScalar = out.unicodeScalars.last,
                      let nextScalar = next.unicodeScalars.first,
                      isCJKScalar(prevScalar) && isCJKScalar(nextScalar) {
                out += next
            } else {
                out += " " + next
            }
        }
        return out
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
            || (0x3040...0x30FF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }
}
