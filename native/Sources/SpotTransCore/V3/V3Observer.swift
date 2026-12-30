import CoreGraphics
import Foundation
import Vision

public struct V3ObservedWord: Sendable {
    public var id: String
    public var lineID: String
    public var text: String
    public var quad: Quad
    public var confidence: Double
}

public struct V3ObservedLine: Sendable {
    public var id: String
    public var text: String
    public var quad: Quad
    public var confidence: Double
    public var isVertical: Bool
    public var words: [V3ObservedWord]
    public var hadStrippedLeadingIcon: Bool = false
}

public struct V3ObservationResult: Sendable {
    public var srgbImage: CGImage
    public var buffer: RGBA8Buffer
    public var canvasSize: CGSize
    public var lines: [V3ObservedLine]
    public var glyphInkMask: V3RegionMask
    public var documentAnalysis: DocumentStructureAnalysis
}

/// S1 Observation: Vision OCR (line + word quads), polarity-agnostic glyph ink mask
/// (excluding crossing rules/lines so they stay in obstacles), and DocumentStructureVoter.
public enum V3Observer {
    public static func observe(
        image: CGImage,
        canvasSize: CGSize
    ) async throws -> V3ObservationResult {
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        guard let buffer = RGBA8Buffer(cgImage: srgb) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Launch RecognizeDocumentsRequest concurrently BEFORE Vision OCR!
        async let rawDocTask: Any? = {
            if #available(macOS 26.0, *) {
                return await DocumentStructureVoter.recognizeRawDocument(image: srgb)
            }
            return nil
        }()

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.minimumTextHeight = min(req.minimumTextHeight, 8.0 / Float(max(1, srgb.height)))
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        req.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]
        try VNImageRequestHandler(cgImage: srgb, options: [:]).perform([req])

        let observations = req.results ?? []
        var lines: [V3ObservedLine] = []
        var allWordQuads: [(quad: Quad, isVertical: Bool)] = []
        var wordCounter = 1

        // Sort observations deterministically in top-to-bottom, left-to-right order
        let sortedObs = observations.sorted { a, b in
            let ay = 1.0 - a.boundingBox.maxY
            let by = 1.0 - b.boundingBox.maxY
            if abs(ay - by) > 0.01 { return ay < by }
            if abs(a.boundingBox.minX - b.boundingBox.minX) > 0.002 {
                return a.boundingBox.minX < b.boundingBox.minX
            }
            if abs(a.boundingBox.maxY - b.boundingBox.maxY) > 0.001 {
                return a.boundingBox.maxY > b.boundingBox.maxY
            }
            if abs(a.boundingBox.maxX - b.boundingBox.maxX) > 0.001 {
                return a.boundingBox.maxX < b.boundingBox.maxX
            }
            return (a.topCandidates(1).first?.string ?? "") < (b.topCandidates(1).first?.string ?? "")
        }

        for (lIdx, obs) in sortedObs.enumerated() {
            guard let cand = obs.topCandidates(1).first else { continue }
            let trimmed = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let minConf: Float = (trimmed.count >= 12 && trimmed.contains(where: \.isLetter)) ? 0.18 : 0.30
            guard cand.confidence >= minConf, !trimmed.isEmpty else { continue }

            let lineID = "ol\(lIdx + 1)"
            var lineText = cand.string
            var lineConf = Double(cand.confidence)
            var lineQuad = Quad.fromVision(
                tl: obs.topLeft, tr: obs.topRight,
                bl: obs.bottomLeft, br: obs.bottomRight
            )
            let lineAngle = lineQuad.angleDeg(in: canvasSize)
            let isVertical = (obs.boundingBox.height * canvasSize.height > obs.boundingBox.width * canvasSize.width * 2.2 && trimmed.count >= 3)
                || (abs(lineAngle) >= 75 && trimmed.count >= 2)

            if isVertical {
                var resolvedAngle = abs(lineAngle) >= 75.0 ? lineAngle : (lineQuad.boundingRect.midX >= 0.78 ? 90.0 : -90.0)
                if lineConf < 0.90 || abs(lineAngle) < 75.0,
                   let rec = LocalCoordinateSystem.reOCRVerticalStrip(image: srgb, topLeftNormRect: lineQuad.boundingRect) {
                    if rec.confidence > lineConf || trimmed.count <= 3 {
                        lineText = rec.text
                        lineConf = rec.confidence
                    }
                    resolvedAngle = rec.angleDeg
                }
                if abs(lineAngle) < 75.0 {
                    lineQuad = makeVerticalOrientedQuad(boundingRect: lineQuad.boundingRect, angleDeg: resolvedAngle)
                }
            }

            let ranges = isVertical ? [] : LocalCoordinateSystem.tokenizeRanges(in: lineText)
            var words: [V3ObservedWord] = []
            if ranges.isEmpty {
                let wid = "ow\(wordCounter)"; wordCounter += 1
                let cleanText = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
                words.append(V3ObservedWord(id: wid, lineID: lineID, text: cleanText, quad: lineQuad, confidence: lineConf))
                allWordQuads.append((lineQuad, isVertical))
            } else {
                var fallbackNeeded = false
                var rawQuads: [Quad?] = []
                for r in ranges {
                    if let boxObs = try? cand.boundingBox(for: r) {
                        rawQuads.append(Quad.fromVision(
                            tl: boxObs.topLeft, tr: boxObs.topRight,
                            bl: boxObs.bottomLeft, br: boxObs.bottomRight
                        ))
                    } else {
                        rawQuads.append(nil)
                        fallbackNeeded = true
                    }
                }
                if fallbackNeeded {
                    let fb = LocalCoordinateSystem.fallbackTokenBoxes(
                        rawString: lineText,
                        tokenRanges: ranges,
                        lineQuad: lineQuad,
                        buffer: buffer,
                        canvasSize: canvasSize
                    )
                    for i in ranges.indices where rawQuads[i] == nil {
                        rawQuads[i] = fb[i]
                    }
                }
                for (i, r) in ranges.enumerated() {
                    let wText = String(lineText[r])
                    let wq = rawQuads[i] ?? lineQuad
                    let wid = "ow\(wordCounter)"; wordCounter += 1
                    words.append(V3ObservedWord(id: wid, lineID: lineID, text: wText, quad: wq, confidence: lineConf))
                    allWordQuads.append((wq, isVertical))
                }
            }

            lines.append(V3ObservedLine(
                id: lineID,
                text: lineText,
                quad: lineQuad,
                confidence: lineConf,
                isVertical: isVertical,
                words: words
            ))
        }

        let rawLines = lines
        let strippedWordIDs = stripLeadingHallucinatedIcons(lines: &lines, buffer: buffer, canvasSize: canvasSize)
        tightenLeadingWordLeftEdges(lines: &lines, buffer: buffer, canvasSize: canvasSize)
        let cleanedWordQuads: [(quad: Quad, isVertical: Bool)] = lines.flatMap { line in
            line.words.map { ($0.quad, line.isVertical) }
        }

        // Compute glyphInkMask while awaiting rawDocTask, then align table headers
        let glyphMask = buildGlyphInkMask(buffer: buffer, canvasSize: canvasSize, wordQuads: cleanedWordQuads)
        let preliminarySegments: [WordSegment] = rawLines.flatMap { line -> [WordSegment] in
            line.words.map { w in
                WordSegment(
                    id: w.id,
                    quad: w.quad,
                    text: w.text,
                    confidence: w.confidence,
                    fontPt: max(8.0, w.quad.heightPt(in: canvasSize) * 0.72),
                    isVertical: line.isVertical,
                    angleDeg: w.quad.angleDeg(in: canvasSize)
                )
            }
        }

        let rawDocAny = await rawDocTask
        var docAnalysis: DocumentStructureAnalysis
        if #available(macOS 26.0, *) {
            docAnalysis = DocumentStructureVoter.analyzePrecomputed(
                image: srgb,
                observation: rawDocAny as? DocumentObservation,
                segments: preliminarySegments,
                canvasSize: canvasSize
            )
        } else {
            docAnalysis = DocumentStructureAnalysis(segments: preliminarySegments, isDocumentLike: false)
        }

        docAnalysis = sanitizeHallucinatedTables(docAnalysis: docAnalysis, lines: rawLines, canvasSize: canvasSize)
        if !strippedWordIDs.isEmpty {
            docAnalysis.segments.removeAll { strippedWordIDs.contains($0.id) }
        }
        let tightenedWordQuadByID = Dictionary(
            uniqueKeysWithValues: lines.flatMap { $0.words.map { ($0.id, $0.quad) } }
        )
        for sIdx in docAnalysis.segments.indices {
            if let updated = tightenedWordQuadByID[docAnalysis.segments[sIdx].id] {
                docAnalysis.segments[sIdx].quad = updated
            }
        }
        lines = splitMergedTableHeaderLines(lines: lines, alignedSegments: docAnalysis.segments)

        return V3ObservationResult(
            srgbImage: srgb,
            buffer: buffer,
            canvasSize: canvasSize,
            lines: lines,
            glyphInkMask: glyphMask,
            documentAnalysis: docAnalysis
        )
    }

    /// Builds a surgical replaceable-text mask at `V3RegionMask.defaultMaxEdge` covering every OCR word's
    /// true glyph ink (dilated 2 px in bitmap space to swallow anti-aliased fringes), while strictly EXCLUDING
    /// thin continuous horizontal/vertical rules, borders, ticks, and standalone icons so they stay in `obstacleMask`.
    private static func stripLeadingHallucinatedIcons(
        lines: inout [V3ObservedLine],
        buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) -> Set<String> {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        var strippedWordIDs = Set<String>()

        func isHallucinatedIconWord(_ first: V3ObservedWord, nextMinXPt: Double) -> Bool {
            let ft = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPunctCluster = ft.count >= 2 && ft.count <= 4
                && ft.unicodeScalars.allSatisfy { !CharacterSet.alphanumerics.contains($0) }
            guard ft.count == 1 || isPunctCluster else { return false }

            let firstRect = first.quad.boundingRectPt(in: canvasSize)
            let x0 = max(0, Int(floor((Double(firstRect.minX) - 1.5) * sx)))
            let x1 = min(buffer.width - 1, max(x0, Int(ceil(min(Double(firstRect.maxX) + 1.5, nextMinXPt - 0.5) * sx))))
            let y0 = max(0, Int(floor((Double(firstRect.minY) - 1.5) * sy)))
            let y1 = min(buffer.height - 1, max(y0, Int(ceil((Double(firstRect.maxY) + 1.5) * sy))))
            guard x1 > x0, y1 > y0 else { return false }

            var bgSamples: [Double] = []
            bgSamples.reserveCapacity((x1 - x0 + 1) * 2)
            for px in x0...x1 {
                for py in [y0, y1] {
                    let c = buffer.pixelRGB(x: px, y: py)
                    bgSamples.append(0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b))
                }
            }
            bgSamples.sort()
            let bgLuma = bgSamples[bgSamples.count / 2]

            var inkMinX = Int.max
            var inkMaxX = Int.min
            var inkMinY = Int.max
            var inkMaxY = Int.min
            var inkCount = 0
            for py in y0...y1 {
                for px in x0...x1 {
                    let c = buffer.pixelRGB(x: px, y: py)
                    let luma = 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
                    if abs(luma - bgLuma) >= 28.0 {
                        inkCount += 1
                        if px < inkMinX { inkMinX = px }
                        if px > inkMaxX { inkMaxX = px }
                        if py < inkMinY { inkMinY = py }
                        if py > inkMaxY { inkMaxY = py }
                    }
                }
            }
            guard inkCount > 0, inkMaxX >= inkMinX, inkMaxY >= inkMinY else { return false }

            let inkWPt = Double(inkMaxX - inkMinX + 1) / sx
            let inkHPt = Double(inkMaxY - inkMinY + 1) / sy
            let bboxArea = max(1, (inkMaxX - inkMinX + 1) * (inkMaxY - inkMinY + 1))
            let fillRatio = Double(inkCount) / Double(bboxArea)
            let maxDim = max(inkWPt, inkHPt)
            let minDim = min(inkWPt, inkHPt)
            let gapPt = nextMinXPt - Double(firstRect.maxX)

            if ft.count == 1, let ch = ft.first {
                let isHallucinatedBullet = "•·◦●○".contains(ch)
                    && ((maxDim >= 9.5 && minDim >= 8.5) || (fillRatio < 0.52 && maxDim >= 8.0))
                let isHallucinatedBar = "Il|".contains(ch)
                    && inkWPt >= 9.5 && inkHPt >= 9.5
                    && (inkWPt / max(0.1, inkHPt)) >= 0.72
                let aspect = inkWPt / max(0.1, inkHPt)
                let isExplicitIcon = "®©✓✔☑☒✕✖✗✘⊗⊕★☆".contains(ch)
                    || ("oO0@".contains(ch) && gapPt >= 5.5 && minDim >= 9.5 && fillRatio < 0.52 && aspect >= 0.80 && aspect <= 1.25)
                return isHallucinatedBullet || isHallucinatedBar || isExplicitIcon
            } else {
                let aspect = inkWPt / max(0.1, inkHPt)
                return inkWPt >= 8.0 && inkHPt >= 8.0 && aspect >= 0.60 && aspect <= 1.60 && gapPt >= 1.2
            }
        }

        // Pass A: Leading hallucinated icon word inside a multi-word line
        for idx in lines.indices {
            guard !lines[idx].isVertical, lines[idx].words.count >= 2 else { continue }
            let first = lines[idx].words[0]
            let second = lines[idx].words[1]
            let nextMinX = Double(second.quad.boundingRectPt(in: canvasSize).minX)
            guard isHallucinatedIconWord(first, nextMinXPt: nextMinX) else { continue }

            let ft = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            strippedWordIDs.insert(first.id)
            lines[idx].hadStrippedLeadingIcon = true
            lines[idx].words.removeFirst()
            let trimmedLine = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.hasPrefix(ft) {
                lines[idx].text = String(trimmedLine.dropFirst(ft.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                lines[idx].text = lines[idx].words.map(\.text).joined(separator: " ")
            }
            let unionPt = lines[idx].words.dropFirst().reduce(
                lines[idx].words[0].quad.boundingRectPt(in: canvasSize)
            ) { $0.union($1.quad.boundingRectPt(in: canvasSize)) }
            lines[idx].quad = Quad(topLeftRect: CGRect(
                x: unionPt.minX / max(1.0, canvasSize.width),
                y: unionPt.minY / max(1.0, canvasSize.height),
                width: max(1e-4, unionPt.width / max(1.0, canvasSize.width)),
                height: max(1e-4, unionPt.height / max(1.0, canvasSize.height))
            ))
        }

        // Pass B: Standalone 1-word icon lines immediately left of a sibling text line on the same row
        var toRemove: [Int] = []
        for idx in lines.indices {
            guard !lines[idx].isVertical, lines[idx].words.count == 1 else { continue }
            let w0 = lines[idx].words[0]
            let r0 = w0.quad.boundingRectPt(in: canvasSize)
            var bestSiblingIdx: Int? = nil
            var bestHGap = Double.infinity
            for otherIdx in lines.indices where otherIdx != idx {
                guard !lines[otherIdx].isVertical, !lines[otherIdx].words.isEmpty else { continue }
                let ro = lines[otherIdx].quad.boundingRectPt(in: canvasSize)
                let vOver = min(Double(r0.maxY), Double(ro.maxY)) - max(Double(r0.minY), Double(ro.minY))
                guard vOver >= 0.45 * Double(min(r0.height, ro.height)) else { continue }
                let hGap = Double(ro.minX) - Double(r0.maxX)
                guard hGap >= -2.0 && hGap <= 36.0 else { continue }
                if hGap < bestHGap {
                    bestHGap = hGap
                    bestSiblingIdx = otherIdx
                }
            }
            if let sibIdx = bestSiblingIdx {
                let ro = lines[sibIdx].quad.boundingRectPt(in: canvasSize)
                if isHallucinatedIconWord(w0, nextMinXPt: Double(ro.minX)) {
                    strippedWordIDs.insert(w0.id)
                    lines[sibIdx].hadStrippedLeadingIcon = true
                    toRemove.append(idx)
                }
            }
        }
        for idx in toRemove.sorted(by: >) {
            lines.remove(at: idx)
        }
        return strippedWordIDs
    }

    private static func tightenLeadingWordLeftEdges(
        lines: inout [V3ObservedLine],
        buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let bridgePx = max(1, Int(round(0.8 * sx)))

        for idx in lines.indices {
            guard !lines[idx].isVertical,
                  !lines[idx].words.isEmpty,
                  abs(lines[idx].quad.angleDeg(in: canvasSize)) < 2.0 else { continue }
            let r0 = lines[idx].words[0].quad.boundingRectPt(in: canvasSize)
            guard r0.width >= 8.0, r0.height >= 6.0 else { continue }

            let x0 = max(0, Int(floor(Double(r0.minX) * sx)))
            let x1 = min(buffer.width - 1, Int(ceil(Double(r0.maxX) * sx)) - 1)
            let yTop = max(0, Int(floor((Double(r0.minY) - 1.2) * sy)))
            let yBot = min(buffer.height - 1, Int(ceil((Double(r0.maxY) + 1.2) * sy)))
            let iy0 = max(0, Int(floor((Double(r0.minY) + 0.5) * sy)))
            let iy1 = min(buffer.height - 1, Int(ceil((Double(r0.maxY) - 0.5) * sy)))
            guard x1 > x0 + 4, iy1 >= iy0 else { continue }

            var bgSamples: [Double] = []
            bgSamples.reserveCapacity((x1 - x0 + 1) * 2)
            for px in x0...x1 {
                for py in [yTop, yBot] {
                    let c = buffer.pixelRGB(x: px, y: py)
                    bgSamples.append(0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b))
                }
            }
            bgSamples.sort()
            let bgLuma = bgSamples[bgSamples.count / 2]

            var colHasInk = [Bool](repeating: false, count: x1 - x0 + 1)
            for px in x0...x1 {
                for py in iy0...iy1 {
                    let c = buffer.pixelRGB(x: px, y: py)
                    let luma = 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
                    if abs(luma - bgLuma) >= 26.0 {
                        colHasInk[px - x0] = true
                        break
                    }
                }
            }

            // Bridge micro-gaps inside glyphs
            if colHasInk.count > bridgePx + 2 {
                var i = 0
                while i < colHasInk.count {
                    if colHasInk[i] {
                        var gapEnd = i + 1
                        while gapEnd < colHasInk.count && !colHasInk[gapEnd] && (gapEnd - i - 1) <= bridgePx {
                            gapEnd += 1
                        }
                        if gapEnd < colHasInk.count && colHasInk[gapEnd] && (gapEnd - i - 1) > 0 && (gapEnd - i - 1) <= bridgePx {
                            for k in (i + 1)..<gapEnd { colHasInk[k] = true }
                        }
                    }
                    i += 1
                }
            }

            var runs: [(startPx: Int, endPx: Int)] = []
            var runStart: Int? = nil
            for i in colHasInk.indices {
                if colHasInk[i] {
                    if runStart == nil { runStart = x0 + i }
                } else if let s = runStart {
                    runs.append((s, x0 + i - 1))
                    runStart = nil
                }
            }
            if let s = runStart { runs.append((s, x1)) }
            guard !runs.isEmpty else { continue }

            var chosenStartPx = runs[0].startPx
            if runs.count >= 2 {
                let firstW = Double(runs[0].endPx - runs[0].startPx + 1) / sx
                let firstOffset = Double(runs[0].startPx - x0) / sx
                let gapW = Double(runs[1].startPx - runs[0].endPx - 1) / sx
                let restSpan = Double(runs.last!.endPx - runs[1].startPx + 1) / sx
                if firstW <= 6.5 && firstOffset <= 3.5 && gapW >= 4.0 && restSpan >= 8.0 {
                    chosenStartPx = runs[1].startPx
                }
            }

            let newMinXPt = max(Double(r0.minX), Double(chosenStartPx) / sx - 0.5)
            guard newMinXPt - Double(r0.minX) >= 1.8, Double(r0.maxX) - newMinXPt >= 4.0 else { continue }

            lines[idx].words[0].quad = Quad(topLeftRect: CGRect(
                x: newMinXPt / max(1.0, canvasSize.width),
                y: Double(r0.minY) / max(1.0, canvasSize.height),
                width: max(1e-4, (Double(r0.maxX) - newMinXPt) / max(1.0, canvasSize.width)),
                height: max(1e-4, Double(r0.height) / max(1.0, canvasSize.height))
            ))
            let unionPt = lines[idx].words.dropFirst().reduce(
                lines[idx].words[0].quad.boundingRectPt(in: canvasSize)
            ) { $0.union($1.quad.boundingRectPt(in: canvasSize)) }
            lines[idx].quad = Quad(topLeftRect: CGRect(
                x: unionPt.minX / max(1.0, canvasSize.width),
                y: unionPt.minY / max(1.0, canvasSize.height),
                width: max(1e-4, unionPt.width / max(1.0, canvasSize.width)),
                height: max(1e-4, unionPt.height / max(1.0, canvasSize.height))
            ))
        }
    }

    public static func buildGlyphInkMask(
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        wordQuads: [(quad: Quad, isVertical: Bool)]
    ) -> V3RegionMask {
        var mask = V3RegionMask(canvasSize: canvasSize, maxEdge: V3RegionMask.defaultMaxEdge)
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let mScaleX = mask.scaleX
        let mScaleY = mask.scaleY

        for item in wordQuads {
            let rectPt = item.quad.boundingRectPt(in: canvasSize)
            let innerPt = rectPt.insetBy(dx: -1.0, dy: -1.0)
            let expPt = rectPt.insetBy(dx: -2.0, dy: -2.0)
            let x0 = max(0, Int(floor(Double(expPt.minX) * sx)))
            let y0 = max(0, Int(floor(Double(expPt.minY) * sy)))
            let x1 = min(buffer.width - 1, Int(ceil(Double(expPt.maxX) * sx)) - 1)
            let y1 = min(buffer.height - 1, Int(ceil(Double(expPt.maxY) * sy)) - 1)
            let bw = x1 - x0 + 1
            let bh = y1 - y0 + 1
            guard bw >= 2, bh >= 2 else { continue }

            let ix0 = max(0, Int(floor(Double(innerPt.minX) * sx)) - x0)
            let iy0 = max(0, Int(floor(Double(innerPt.minY) * sy)) - y0)
            let ix1 = min(bw - 1, Int(ceil(Double(innerPt.maxX) * sx)) - 1 - x0)
            let iy1 = min(bh - 1, Int(ceil(Double(innerPt.maxY) * sy)) - 1 - y0)

            // Sample local background from the outer perimeter
            var bgRs: [Int] = [], bgGs: [Int] = [], bgBs: [Int] = []
            for x in x0...x1 {
                let top = buffer.pixelRGB(x: x, y: max(0, y0 - 1))
                let bot = buffer.pixelRGB(x: x, y: min(buffer.height - 1, y1 + 1))
                bgRs.append(top.r); bgGs.append(top.g); bgBs.append(top.b)
                bgRs.append(bot.r); bgGs.append(bot.g); bgBs.append(bot.b)
            }
            bgRs.sort(); bgGs.sort(); bgBs.sort()
            let mid = bgRs.count / 2
            let bgLab = V3RGB(r: UInt8(bgRs[mid]), g: UInt8(bgGs[mid]), b: UInt8(bgBs[mid])).toLab()

            // Mark only true ink pixels inside innerPt (deltaE > 6.0 from local background)
            var inkGrid = [Bool](repeating: false, count: bw * bh)
            for ry in max(0, iy0)...max(0, iy1) {
                for rx in max(0, ix0)...max(0, ix1) {
                    let c = buffer.pixelRGB(x: x0 + rx, y: y0 + ry)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: bgLab) > 6.0 {
                        inkGrid[ry * bw + rx] = true
                    }
                }
            }

            // Exclude thin continuous horizontal rules (<= 4px thick)
            if bw >= 16 {
                var rowActive = [Bool](repeating: false, count: bh)
                let wideBox = Double(bw) / sx >= 56.0
                for ry in 0..<bh {
                    var cnt = 0
                    var leftEdgeInk = false
                    var rightEdgeInk = false
                    for rx in 0..<bw {
                        let c = buffer.pixelRGB(x: x0 + rx, y: y0 + ry)
                        let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                        if lab.deltaE(to: bgLab) > 10.0 {
                            cnt += 1
                            if rx <= 1 { leftEdgeInk = true }
                            if rx >= bw - 2 { rightEdgeInk = true }
                        }
                    }
                    let ratio = Double(cnt) / Double(bw)
                    if (wideBox && ratio >= 0.85) || ((leftEdgeInk || rightEdgeInk) && ratio >= 0.82) {
                        rowActive[ry] = true
                    }
                }
                var ry = 0
                while ry < bh {
                    if rowActive[ry] {
                        var end = ry
                        while end + 1 < bh && rowActive[end + 1] { end += 1 }
                        if (end - ry + 1) <= 4 {
                            for clearY in ry...end {
                                for rx in 0..<bw { inkGrid[clearY * bw + rx] = false }
                            }
                        }
                        ry = end + 1
                    } else {
                        ry += 1
                    }
                }
            }

            // Exclude thin continuous vertical rules (<= 4px thick)
            if bh >= 16 {
                var colActive = [Bool](repeating: false, count: bw)
                let tallBox = Double(bh) / sy >= 26.0
                for rx in 0..<bw {
                    var cnt = 0
                    var topEdgeInk = false
                    var botEdgeInk = false
                    for ry in 0..<bh {
                        let c = buffer.pixelRGB(x: x0 + rx, y: y0 + ry)
                        let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                        if lab.deltaE(to: bgLab) > 10.0 {
                            cnt += 1
                            if ry <= 1 { topEdgeInk = true }
                            if ry >= bh - 2 { botEdgeInk = true }
                        }
                    }
                    let ratio = Double(cnt) / Double(bh)
                    if (tallBox && ratio >= 0.85) || ((topEdgeInk || botEdgeInk) && ratio >= 0.82) {
                        colActive[rx] = true
                    }
                }
                var rx = 0
                while rx < bw {
                    if colActive[rx] {
                        var end = rx
                        while end + 1 < bw && colActive[end + 1] { end += 1 }
                        if (end - rx + 1) <= 4 {
                            for clearX in rx...end {
                                for ry in 0..<bh { inkGrid[ry * bw + clearX] = false }
                            }
                        }
                        rx = end + 1
                    } else {
                        rx += 1
                    }
                }
            }

            // Dilate surviving true glyph pixels by 2 px in bitmap space to swallow anti-aliased halos
            var replaceGrid = inkGrid
            for _ in 0..<2 {
                let prev = replaceGrid
                for ry in 0..<bh {
                    for rx in 0..<bw where !prev[ry * bw + rx] {
                        if (rx > 0 && prev[ry * bw + rx - 1])
                            || (rx + 1 < bw && prev[ry * bw + rx + 1])
                            || (ry > 0 && prev[(ry - 1) * bw + rx])
                            || (ry + 1 < bh && prev[(ry + 1) * bw + rx]) {
                            replaceGrid[ry * bw + rx] = true
                        }
                    }
                }
            }

            // Project onto V3RegionMask
            for ry in 0..<bh {
                let ptY = Double(y0 + ry) / sy
                let my = min(mask.height - 1, max(0, Int(ptY * mScaleY)))
                let mRow = my * mask.width
                for rx in 0..<bw where replaceGrid[ry * bw + rx] {
                    let ptX = Double(x0 + rx) / sx
                    let mx = min(mask.width - 1, max(0, Int(ptX * mScaleX)))
                    mask.data[mRow + mx] = 1
                }
            }
        }
        return mask
    }

    private static func makeVerticalOrientedQuad(boundingRect r: CGRect, angleDeg: Double) -> Quad {
        if angleDeg >= 0 {
            // +90 deg: top-to-bottom -> tl=TR, tr=BR, br=BL, bl=TL
            return Quad(
                tl: CGPoint(x: r.maxX, y: r.minY),
                tr: CGPoint(x: r.maxX, y: r.maxY),
                bl: CGPoint(x: r.minX, y: r.minY),
                br: CGPoint(x: r.minX, y: r.maxY)
            )
        } else {
            // -90 deg: bottom-to-top -> tl=BL, tr=TL, br=TR, bl=BR
            return Quad(
                tl: CGPoint(x: r.minX, y: r.maxY),
                tr: CGPoint(x: r.minX, y: r.minY),
                bl: CGPoint(x: r.maxX, y: r.maxY),
                br: CGPoint(x: r.maxX, y: r.minY)
            )
        }
    }

    /// Rejects borderless tables hallucinated by `RecognizeDocumentsRequest` over continuous prose paragraphs.
    /// When a table splits multiple prose lines across columns with normal inter-word spacing (`<= max(14pt, 1.15*lineH)`),
    /// stripping its `tableCell` / `.table` / `.tableCell` metadata restores natural paragraph flow.
    private static func sanitizeHallucinatedTables(
        docAnalysis: DocumentStructureAnalysis,
        lines: [V3ObservedLine],
        canvasSize: CGSize
    ) -> DocumentStructureAnalysis {
        var segByID: [String: WordSegment] = [:]
        var splitChildrenByOrigID: [String: [WordSegment]] = [:]
        var tableIDs = Set<String>()
        for seg in docAnalysis.segments {
            segByID[seg.id] = seg
            if let tid = seg.tableCell?.tableID {
                tableIDs.insert(tid)
            }
            if let range = seg.id.range(of: "_h", options: .backwards) {
                let prefix = String(seg.id[..<range.lowerBound])
                splitChildrenByOrigID[prefix, default: []].append(seg)
            }
        }
        guard !tableIDs.isEmpty else { return docAnalysis }

        var hallucinatedIDs = Set<String>()
        for tid in tableIDs {
            var bridgedProseLines = 0
            for line in lines where !line.isVertical && line.words.count >= 4 {
                var positioned: [(minX: Double, maxX: Double, col: Int)] = []
                for w in line.words {
                    if let children = splitChildrenByOrigID[w.id], children.count >= 2 {
                        for ch in children {
                            if let tc = ch.tableCell, tc.tableID == tid {
                                let r = ch.quad.boundingRect
                                positioned.append((Double(r.minX) * Double(canvasSize.width), Double(r.maxX) * Double(canvasSize.width), tc.col))
                            }
                        }
                    } else if let tc = segByID[w.id]?.tableCell, tc.tableID == tid {
                        let r = w.quad.boundingRect
                        positioned.append((Double(r.minX) * Double(canvasSize.width), Double(r.maxX) * Double(canvasSize.width), tc.col))
                    }
                }
                let distinctCols = Set(positioned.map(\.col))
                guard distinctCols.count >= 2 else { continue }
                positioned.sort { $0.minX < $1.minX }
                let lineH = Double(line.quad.boundingRect.height) * Double(canvasSize.height)
                let maxProseGap = max(8.5, lineH * 0.62)
                var hasTightColBridge = false
                for i in 0..<(positioned.count - 1) {
                    if positioned[i].col != positioned[i + 1].col {
                        let gap = positioned[i + 1].minX - positioned[i].maxX
                        if gap <= maxProseGap {
                            hasTightColBridge = true
                            break
                        }
                    }
                }
                if hasTightColBridge {
                    bridgedProseLines += 1
                }
            }
            if bridgedProseLines >= 2 {
                hallucinatedIDs.insert(tid)
                continue
            }

            // Check B: row-level tight gap check across segments (catches Vision OCR pre-split lines)
            var byRow: [Int: [(minX: Double, maxX: Double, col: Int, h: Double, w: Double, text: String)]] = [:]
            var allSegsForTable: [(minX: Double, maxX: Double, col: Int, h: Double, w: Double, text: String)] = []
            for seg in docAnalysis.segments {
                guard let tc = seg.tableCell, tc.tableID == tid else { continue }
                let r = seg.quad.boundingRect
                let item = (
                    minX: Double(r.minX) * Double(canvasSize.width),
                    maxX: Double(r.maxX) * Double(canvasSize.width),
                    col: tc.col,
                    h: Double(r.height) * Double(canvasSize.height),
                    w: Double(r.width) * Double(canvasSize.width),
                    text: seg.text
                )
                byRow[tc.row, default: []].append(item)
                allSegsForTable.append(item)
            }
            var tightBridgeRows = 0
            for (_, items) in byRow {
                let rowCols = Set(items.map(\.col))
                guard rowCols.count >= 2 else { continue }
                let rowWords = items.reduce(0) { $0 + $1.text.split(whereSeparator: { $0.isWhitespace }).count }
                guard rowWords >= 5 else { continue }
                let sorted = items.sorted { $0.minX < $1.minX }
                let rowH = sorted.map(\.h).max() ?? 14.0
                let maxProseGap = max(8.5, rowH * 0.62)
                var tight = false
                for i in 0..<(sorted.count - 1) {
                    if sorted[i].col != sorted[i + 1].col && (sorted[i + 1].minX - sorted[i].maxX) <= maxProseGap {
                        tight = true
                        break
                    }
                }
                if tight { tightBridgeRows += 1 }
            }
            if tightBridgeRows >= 2 {
                hallucinatedIDs.insert(tid)
                continue
            }

            // Check C: 2-column bullet/checklist table (left col is only bullets/markers <= 32pt, right col is prose)
            let tableCols = Set(allSegsForTable.map(\.col)).sorted()
            if tableCols.count == 2 {
                let leftSegs = allSegsForTable.filter { $0.col == tableCols[0] }
                let rightSegs = allSegsForTable.filter { $0.col == tableCols[1] }
                let leftOnlyMarkers = !leftSegs.isEmpty && leftSegs.allSatisfy { s in
                    let trimmed = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isMarker = trimmed.range(of: "^[•·◦▪●○\\-*]+$|^\\d{1,2}[\\.\\)]$", options: .regularExpression) != nil
                    return isMarker && s.w <= 24.0
                }
                let rightProseCount = rightSegs.filter { $0.text.count >= 8 }.count
                if leftOnlyMarkers && rightProseCount >= 2 {
                    hallucinatedIDs.insert(tid)
                }
            }
        }

        guard !hallucinatedIDs.isEmpty else { return docAnalysis }

        var cleaned = docAnalysis
        cleaned.segments = docAnalysis.segments.map { seg in
            guard let tc = seg.tableCell, hallucinatedIDs.contains(tc.tableID) else { return seg }
            var copy = seg
            copy.tableCell = nil
            return copy
        }
        var removedCellRects: [CGRect] = []
        cleaned.hints = docAnalysis.hints.filter { h in
            if h.kind == .tableCell, let tid = h.tableCoord?.tableID, hallucinatedIDs.contains(tid) {
                removedCellRects.append(h.quad.boundingRectPt(in: canvasSize))
                return false
            }
            return true
        }
        cleaned.hints = cleaned.hints.filter { h in
            guard h.kind == .table else { return true }
            if hallucinatedIDs.count == tableIDs.count { return false }
            let tRect = h.quad.boundingRectPt(in: canvasSize)
            let overlapsRemoved = removedCellRects.contains { cr in
                let inter = tRect.intersection(cr)
                return !inter.isNull && (inter.width * inter.height) >= (cr.width * cr.height) * 0.5
            }
            return !overlapsRemoved
        }
        cleaned.tableAlignments = docAnalysis.tableAlignments.filter { !hallucinatedIDs.contains($0.tableID) }
        cleaned.tableCount = max(0, docAnalysis.tableCount - hallucinatedIDs.count)
        return cleaned
    }

    private static func splitMergedTableHeaderLines(
        lines: [V3ObservedLine],
        alignedSegments: [WordSegment]
    ) -> [V3ObservedLine] {
        var segByID: [String: WordSegment] = [:]
        var splitChildrenByOrigID: [String: [WordSegment]] = [:]
        for seg in alignedSegments {
            segByID[seg.id] = seg
            if let range = seg.id.range(of: "_h", options: .backwards) {
                let prefix = String(seg.id[..<range.lowerBound])
                splitChildrenByOrigID[prefix, default: []].append(seg)
            }
        }

        var result: [V3ObservedLine] = []
        for line in lines {
            // Case A: a single-word or multi-word line whose word(s) got split into _h1, _h2...
            var expandedWords: [(word: V3ObservedWord, col: Int?)] = []
            for w in line.words {
                if let children = splitChildrenByOrigID[w.id], children.count >= 2 {
                    for (cIdx, ch) in children.enumerated() {
                        expandedWords.append((
                            V3ObservedWord(id: "\(w.id)_h\(cIdx + 1)", lineID: line.id, text: ch.text, quad: ch.quad, confidence: w.confidence),
                            ch.tableCell?.col
                        ))
                    }
                } else {
                    expandedWords.append((w, segByID[w.id]?.tableCell?.col))
                }
            }

            let cols = Set(expandedWords.compactMap(\.col))
            if cols.count >= 2 {
                // Split this line into separate V3ObservedLines grouped by table column
                var byCol: [Int: [V3ObservedWord]] = [:]
                for item in expandedWords {
                    let c = item.col ?? 0
                    byCol[c, default: []].append(item.word)
                }
                for col in byCol.keys.sorted() {
                    let cWords = byCol[col]!
                    let subLineID = "\(line.id)_c\(col)"
                    let fixedWords = cWords.map {
                        V3ObservedWord(id: $0.id, lineID: subLineID, text: $0.text, quad: $0.quad, confidence: $0.confidence)
                    }
                    let subText = fixedWords.map(\.text).joined(separator: " ")
                    let minX = fixedWords.map { $0.quad.boundingRect.minX }.min() ?? line.quad.boundingRect.minX
                    let minY = fixedWords.map { $0.quad.boundingRect.minY }.min() ?? line.quad.boundingRect.minY
                    let maxX = fixedWords.map { $0.quad.boundingRect.maxX }.max() ?? line.quad.boundingRect.maxX
                    let maxY = fixedWords.map { $0.quad.boundingRect.maxY }.max() ?? line.quad.boundingRect.maxY
                    let subQuad = Quad(topLeftRect: CGRect(x: minX, y: minY, width: max(1e-4, maxX - minX), height: max(1e-4, maxY - minY)))
                    result.append(V3ObservedLine(
                        id: subLineID,
                        text: subText,
                        quad: subQuad,
                        confidence: line.confidence,
                        isVertical: line.isVertical,
                        words: fixedWords
                    ))
                }
            } else {
                result.append(line)
            }
        }
        return result
    }
}
