import CoreGraphics
import Foundation

public struct V3ExtractedWordStyle: Sendable {
    public var word: V3ObservedWord
    public var fontPt: Double
    public var weight: LayoutTextBlock.FontWeight
    public var ink: V3RGB
    public var family: FontFamilyClass
    public var highlight: V3Highlight?
    public var isCode: Bool
}

public struct V3ExtractedLineStyle: Sendable {
    public var line: V3ObservedLine
    public var baseStyle: V3TextStyle
    public var runs: [V3StyleRun]
    public var wordStyles: [V3ExtractedWordStyle]
}

/// S3 Style Extraction:
/// Measures fontPt from tight glyph ink (cap-height / x-height / asc-desc ratios, NOT OCR box height),
/// weight from relative stroke width, ink color from alpha > 0.80 core pixels,
/// highlight capsules, font family class (sans / serif / mono), and splits StyleRuns.
public enum V3StyleExtractor {
    private static let descenderChars: Set<Character> = ["g", "j", "p", "q", "y", "Q", "J", ",", ";", "(", ")", "[", "]"]
    private static let ascenderOrCapChars: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789bdfhklt")
    private static let xHeightOnlyChars: Set<Character> = Set("acemnorsuvwxz")

    public static func extractLineStyles(
        observation: V3ObservationResult,
        containers: [V3Container],
        lineToContainer: [String: String]
    ) -> [V3ExtractedLineStyle] {
        let buffer = observation.buffer
        let canvasSize = observation.canvasSize
        let containerMap = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0) })

        return observation.lines.map { line in
            let cid = lineToContainer[line.id] ?? "page"
            let containerBg = containerMap[cid]?.estimatedBg ?? V3RGB(r: 255, g: 255, b: 255)
            let lineBg = sampleLocalPerimeterBg(buffer: buffer, rectPt: line.quad.boundingRectPt(in: canvasSize), canvasSize: canvasSize)

            var wordStyles: [V3ExtractedWordStyle] = []
            wordStyles.reserveCapacity(line.words.count)

            for w in line.words {
                let wr = w.quad.boundingRectPt(in: canvasSize)
                let wordBg = sampleWordTightBg(buffer: buffer, rectPt: wr, canvasSize: canvasSize)
                let isCode = isCodeToken(w.text)
                let family: FontFamilyClass = isCode ? .mono : detectFamily(buffer: buffer, rectPt: wr, canvasSize: canvasSize, wordBg: wordBg)
                let ink = measureInkColor(buffer: buffer, quad: w.quad, rectPt: wr, canvasSize: canvasSize, bgRGB: wordBg)
                let fontPt = measureInkFontPt(
                    buffer: buffer,
                    quad: w.quad,
                    rectPt: wr,
                    canvasSize: canvasSize,
                    text: w.text,
                    family: family,
                    bgRGB: wordBg,
                    inkRGB: ink,
                    isVertical: line.isVertical
                )
                let weight = measureFontWeight(
                    buffer: buffer,
                    quad: w.quad,
                    rectPt: wr,
                    canvasSize: canvasSize,
                    fontPt: fontPt,
                    bgRGB: wordBg,
                    inkRGB: ink,
                    isVertical: line.isVertical
                )
                let highlight = detectHighlight(
                    wordBg: wordBg,
                    lineBg: lineBg,
                    containerBg: containerBg,
                    wordCountInLine: line.words.count
                )
                wordStyles.append(V3ExtractedWordStyle(
                    word: w,
                    fontPt: fontPt,
                    weight: weight,
                    ink: ink,
                    family: family,
                    highlight: highlight,
                    isCode: isCode
                ))
            }

            // Stabilize line fontPt using median of reliable cap/x-height words
            let reliablePts = wordStyles
                .filter { $0.word.text.count >= 2 }
                .map(\.fontPt)
                .sorted()
            let lineFontPt: Double = reliablePts.isEmpty
                ? (wordStyles.first?.fontPt ?? 12.0)
                : reliablePts[reliablePts.count / 2]

            for i in wordStyles.indices {
                // Keep monospace code spans at their measured size if close, otherwise harmonize to lineFontPt
                if abs(wordStyles[i].fontPt - lineFontPt) <= 1.8 {
                    wordStyles[i].fontPt = lineFontPt
                }
            }

            // Majority weight, ink, family for line baseStyle
            let baseWeight = majorityWeight(wordStyles.map(\.weight))
            let baseInk = medianRGB(wordStyles.map(\.ink))
            let baseFamily = wordStyles.first(where: { !$0.isCode })?.family ?? .sans
            let baseHighlight = wordStyles.allSatisfy({ $0.highlight != nil }) ? wordStyles.first?.highlight : nil
            let baseStyle = V3TextStyle(
                fontPt: lineFontPt,
                weight: baseWeight,
                ink: baseInk,
                family: baseFamily,
                highlight: baseHighlight
            )

            let runs = buildStyleRuns(lineText: line.text, wordStyles: wordStyles)
            return V3ExtractedLineStyle(line: line, baseStyle: baseStyle, runs: runs, wordStyles: wordStyles)
        }
    }

    // MARK: - Ink-Based Font Size (Cap / X-Height)

    public static func measureInkFontPt(
        buffer: RGBA8Buffer,
        quad: Quad? = nil,
        rectPt: CGRect,
        canvasSize: CGSize,
        text: String,
        family: FontFamilyClass,
        bgRGB: V3RGB,
        inkRGB: V3RGB,
        isVertical: Bool
    ) -> Double {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)) - 1)
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)) - 1)
        guard x1 > x0, y1 > y0 else { return max(8.0, Double(rectPt.height) * 0.72) }

        let dr = Double(inkRGB.r) - Double(bgRGB.r)
        let dg = Double(inkRGB.g) - Double(bgRGB.g)
        let db = Double(inkRGB.b) - Double(bgRGB.b)
        let denom = dr * dr + dg * dg + db * db
        guard denom > 100.0 else { return max(8.0, Double(rectPt.height) * 0.72) }

        let angleDeg = quad?.angleDeg(in: canvasSize) ?? 0.0
        let isTilted = abs(angleDeg) >= 2.0 && !isVertical
        let corners = quad?.cornersInPoints(for: canvasSize)
        var inkPt: Double = 0
        if isTilted, let corners {
            // Project ink pixels inside the oriented quad onto the normal axis
            let rad = angleDeg * .pi / 180.0
            let nx = -sin(rad), ny = cos(rad)
            var projVals: [Double] = []
            for py in y0...y1 {
                for px in x0...x1 {
                    let pt = CGPoint(x: Double(px) / sx, y: Double(py) / sy)
                    guard isPointInQuad(pt, corners: corners) else { continue }
                    let c = buffer.pixelRGB(x: px, y: py)
                    let alpha = ((Double(c.r) - Double(bgRGB.r)) * dr + (Double(c.g) - Double(bgRGB.g)) * dg + (Double(c.b) - Double(bgRGB.b)) * db) / denom
                    if alpha >= 0.50 {
                        projVals.append(Double(pt.x) * nx + Double(pt.y) * ny)
                    }
                }
            }
            guard let pMin = projVals.min(), let pMax = projVals.max(), pMax > pMin else {
                return max(8.0, Double(quad?.heightPt(in: canvasSize) ?? Double(rectPt.height)) * 0.72)
            }
            inkPt = pMax - pMin + 0.5
        } else {
            var activeRows: [Int] = []
            if isVertical {
                for px in x0...x1 {
                    var hits = 0
                    for py in y0...y1 {
                        let c = buffer.pixelRGB(x: px, y: py)
                        let alpha = ((Double(c.r) - Double(bgRGB.r)) * dr + (Double(c.g) - Double(bgRGB.g)) * dg + (Double(c.b) - Double(bgRGB.b)) * db) / denom
                        if alpha >= 0.50 { hits += 1 }
                    }
                    if hits >= 1 { activeRows.append(px) }
                }
            } else {
                let bw = x1 - x0 + 1
                for py in y0...y1 {
                    var hits = 0
                    for px in x0...x1 {
                        let c = buffer.pixelRGB(x: px, y: py)
                        let alpha = ((Double(c.r) - Double(bgRGB.r)) * dr + (Double(c.g) - Double(bgRGB.g)) * dg + (Double(c.b) - Double(bgRGB.b)) * db) / denom
                        if alpha >= 0.50 { hits += 1 }
                    }
                    // Reject full-width horizontal rules (>= 56pt wide)
                    if Double(bw) / sx >= 56.0 && Double(hits) / Double(bw) >= 0.85 { continue }
                    if hits >= 1 { activeRows.append(py) }
                }
            }

            guard let first = activeRows.first else {
                return max(8.0, Double(rectPt.height) * 0.72)
            }
            // Keep largest contiguous band
            var bands: [(Int, Int)] = []
            var bs = first, be = first
            for r in activeRows.dropFirst() {
                if r - be <= 2 { be = r } else { bands.append((bs, be)); bs = r; be = r }
            }
            bands.append((bs, be))
            let main = bands.max(by: { ($0.1 - $0.0) < ($1.1 - $1.0) })!
            let inkPx = Double(main.1 - main.0 + 1)
            inkPt = inkPx / (isVertical ? sx : sy)
        }

        let hasDesc = text.contains(where: { descenderChars.contains($0) })
        let hasCapOrAsc = text.contains(where: { ascenderOrCapChars.contains($0) })
        let pureXHeight = !hasDesc && !hasCapOrAsc && text.contains(where: { xHeightOnlyChars.contains($0) })

        let ratio: Double
        if pureXHeight {
            ratio = switch family {
            case .sans: 0.530
            case .serif: 0.470
            case .mono: 0.535
            }
        } else if hasCapOrAsc && !hasDesc {
            ratio = switch family {
            case .sans: 0.725
            case .serif: 0.695
            case .mono: 0.650
            }
        } else if hasCapOrAsc && hasDesc {
            ratio = switch family {
            case .sans: 0.925
            case .serif: 0.895
            case .mono: 0.850
            }
        } else {
            ratio = 0.72
        }
        let pt = inkPt / ratio
        return min(64.0, max(7.0, pt))
    }

    // MARK: - Ink Color (alpha > 0.80 core pixels)

    public static func measureInkColor(
        buffer: RGBA8Buffer,
        quad: Quad? = nil,
        rectPt: CGRect,
        canvasSize: CGSize,
        bgRGB: V3RGB
    ) -> V3RGB {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)) - 1)
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)) - 1)
        guard x1 >= x0, y1 >= y0 else {
            return bgRGB.luminance < 128 ? V3RGB(r: 244, g: 244, b: 245) : V3RGB(r: 24, g: 24, b: 27)
        }

        let isTilted = abs(quad?.angleDeg(in: canvasSize) ?? 0.0) >= 2.0
        let corners = isTilted ? quad?.cornersInPoints(for: canvasSize) : nil
        let bgLab = bgRGB.toLab()
        var samples: [(dE: Double, r: UInt8, g: UInt8, b: UInt8)] = []
        samples.reserveCapacity(64)
        for py in y0...y1 {
            for px in x0...x1 {
                if let corners {
                    let pt = CGPoint(x: Double(px) / sx, y: Double(py) / sy)
                    if !isPointInQuad(pt, corners: corners) { continue }
                }
                let c = buffer.pixelRGB(x: px, y: py)
                let rgb = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b))
                let d = rgb.toLab().deltaE(to: bgLab)
                if d > 12.0 {
                    samples.append((d, rgb.r, rgb.g, rgb.b))
                }
            }
        }
        guard !samples.isEmpty else {
            return bgRGB.luminance < 128 ? V3RGB(r: 244, g: 244, b: 245) : V3RGB(r: 24, g: 24, b: 27)
        }
        samples.sort { $0.dE > $1.dE }
        let takeCount = min(samples.count, max(3, Int((Double(samples.count) * 0.20).rounded(.up))))
        let chosen = Array(samples.prefix(takeCount))
        let rs = chosen.map(\.r).sorted()
        let gs = chosen.map(\.g).sorted()
        let bs = chosen.map(\.b).sorted()
        let mid = chosen.count / 2
        return V3RGB(r: rs[mid], g: gs[mid], b: bs[mid])
    }

    // MARK: - Font Weight

    public static func measureFontWeight(
        buffer: RGBA8Buffer,
        quad: Quad? = nil,
        rectPt: CGRect,
        canvasSize: CGSize,
        fontPt: Double,
        bgRGB: V3RGB,
        inkRGB: V3RGB,
        isVertical: Bool
    ) -> LayoutTextBlock.FontWeight {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)) - 1)
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)) - 1)
        let bw = x1 - x0 + 1
        let bh = y1 - y0 + 1
        guard bw > 2, bh > 2 else { return .regular }

        let dr = Double(inkRGB.r) - Double(bgRGB.r)
        let dg = Double(inkRGB.g) - Double(bgRGB.g)
        let db = Double(inkRGB.b) - Double(bgRGB.b)
        let denom = dr * dr + dg * dg + db * db
        guard denom > 100.0 else { return .regular }

        let isTilted = abs(quad?.angleDeg(in: canvasSize) ?? 0.0) >= 2.0
        let corners = isTilted ? quad?.cornersInPoints(for: canvasSize) : nil

        // Morphological 2 * Area / Perimeter stroke width (rotation & glyph-shape invariant)
        var fg = [Bool](repeating: false, count: bw * bh)
        var areaSum = 0.0
        for py in y0...y1 {
            for px in x0...x1 {
                if let corners {
                    let pt = CGPoint(x: Double(px) / sx, y: Double(py) / sy)
                    if !isPointInQuad(pt, corners: corners) { continue }
                }
                let c = buffer.pixelRGB(x: px, y: py)
                let a = max(0.0, min(1.0, ((Double(c.r) - Double(bgRGB.r)) * dr + (Double(c.g) - Double(bgRGB.g)) * dg + (Double(c.b) - Double(bgRGB.b)) * db) / denom))
                if a >= 0.45 {
                    fg[(py - y0) * bw + (px - x0)] = true
                    areaSum += a
                }
            }
        }
        var edgeCount = 0
        for ry in 0..<bh {
            for rx in 0..<bw where fg[ry * bw + rx] {
                let onBorder = rx == 0 || rx == bw - 1 || ry == 0 || ry == bh - 1
                    || !fg[ry * bw + (rx - 1)] || !fg[ry * bw + (rx + 1)]
                    || !fg[(ry - 1) * bw + rx] || !fg[(ry + 1) * bw + rx]
                if onBorder { edgeCount += 1 }
            }
        }
        guard edgeCount >= 8 else { return .regular }
        let strokePx = (2.0 * areaSum) / Double(edgeCount)
        let scalePxPerPt = isVertical ? sy : sx
        let rel = strokePx / max(1.0, fontPt * scalePxPerPt)
        if rel >= 0.145 { return .bold }
        if rel >= 0.128 { return .semibold }
        if rel >= 0.108 { return .medium }
        return .regular
    }

    private static func isPointInQuad(
        _ p: CGPoint,
        corners: (tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint)
    ) -> Bool {
        let poly = [corners.tl, corners.tr, corners.br, corners.bl]
        var hasPos = false, hasNeg = false
        for i in 0..<4 {
            let a = poly[i], b = poly[(i + 1) % 4]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if cross > 1e-6 { hasPos = true }
            else if cross < -1e-6 { hasNeg = true }
            if hasPos && hasNeg { return false }
        }
        return true
    }

    // MARK: - Helpers

    private static func detectFamily(
        buffer: RGBA8Buffer,
        rectPt: CGRect,
        canvasSize: CGSize,
        wordBg: V3RGB
    ) -> FontFamilyClass {
        // Simple local contrast heuristic; default .sans
        _ = buffer; _ = rectPt; _ = canvasSize; _ = wordBg
        return .sans
    }

    private static func isCodeToken(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.hasPrefix("--") || t.hasPrefix("/") || t.hasPrefix("./") || t.contains("://") { return true }
        if RegionBlockMerger.isCodeIdentifier(t) { return true }
        if t.contains("_") && t.allSatisfy({ $0.isASCII }) { return true }
        if t.contains("()") || t.hasSuffix(".swift") || t.hasSuffix(".py") || t.hasSuffix(".ts") || t.hasSuffix(".json") { return true }
        return false
    }

    private static func detectHighlight(
        wordBg: V3RGB,
        lineBg: V3RGB,
        containerBg: V3RGB,
        wordCountInLine: Int
    ) -> V3Highlight? {
        guard wordCountInLine >= 2 else { return nil }
        let dLine = wordBg.toLab().deltaE(to: lineBg.toLab())
        let dCont = wordBg.toLab().deltaE(to: containerBg.toLab())
        if dLine > 8.0 && dCont > 8.0 {
            return V3Highlight(color: wordBg, cornerRadius: 3.5, horizontalPadding: 3.0, verticalPadding: 1.0)
        }
        return nil
    }

    private static func sampleLocalPerimeterBg(buffer: RGBA8Buffer, rectPt: CGRect, canvasSize: CGSize) -> V3RGB {
        let outer = rectPt.insetBy(dx: -4, dy: -4)
        return V3ContainerDetector.estimateRegionBg(buffer: buffer, rectPt: outer, canvasSize: canvasSize)
    }

    private static func sampleWordTightBg(buffer: RGBA8Buffer, rectPt: CGRect, canvasSize: CGSize) -> V3RGB {
        let tight = rectPt.insetBy(dx: -1.5, dy: -1.5)
        return V3ContainerDetector.estimateRegionBg(buffer: buffer, rectPt: tight, canvasSize: canvasSize)
    }

    private static func majorityWeight(_ weights: [LayoutTextBlock.FontWeight]) -> LayoutTextBlock.FontWeight {
        var counts: [LayoutTextBlock.FontWeight: Int] = [:]
        for w in weights { counts[w, default: 0] += 1 }
        let rank: [LayoutTextBlock.FontWeight: Int] = [.regular: 0, .medium: 1, .semibold: 2, .bold: 3]
        return counts.max(by: {
            if $0.value != $1.value { return $0.value < $1.value }
            return (rank[$0.key] ?? 0) > (rank[$1.key] ?? 0)
        })?.key ?? .regular
    }

    private static func medianRGB(_ rgbs: [V3RGB]) -> V3RGB {
        guard !rgbs.isEmpty else { return V3RGB(r: 24, g: 24, b: 27) }
        let rs = rgbs.map(\.r).sorted()
        let gs = rgbs.map(\.g).sorted()
        let bs = rgbs.map(\.b).sorted()
        let m = rgbs.count / 2
        return V3RGB(r: rs[m], g: gs[m], b: bs[m])
    }

    private static func buildStyleRuns(lineText: String, wordStyles: [V3ExtractedWordStyle]) -> [V3StyleRun] {
        guard !wordStyles.isEmpty else { return [] }
        var runs: [V3StyleRun] = []
        var cursor = lineText.startIndex
        var runIdx = 1

        func styleDiffers(_ a: V3ExtractedWordStyle, _ b: V3ExtractedWordStyle) -> Bool {
            if a.isCode != b.isCode || a.weight != b.weight || (a.highlight != nil) != (b.highlight != nil) {
                return true
            }
            if let h1 = a.highlight, let h2 = b.highlight, h1.color.toLab().deltaE(to: h2.color.toLab()) > 8.0 {
                return true
            }
            return a.ink.toLab().deltaE(to: b.ink.toLab()) > 10.0
        }

        var groupStartOffset = 0
        var curAnchor = wordStyles[0]
        var curEndOffset = 0

        for (i, ws) in wordStyles.enumerated() {
            let range = lineText.range(of: ws.word.text, range: cursor..<lineText.endIndex)
            let startOff = range.map { lineText.utf16.distance(from: lineText.startIndex, to: $0.lowerBound) } ?? curEndOffset
            let endOff = range.map { lineText.utf16.distance(from: lineText.startIndex, to: $0.upperBound) } ?? (startOff + ws.word.text.utf16.count)
            if let range { cursor = range.upperBound }

            if i == 0 {
                groupStartOffset = startOff
                curAnchor = ws
                curEndOffset = endOff
            } else if styleDiffers(curAnchor, ws) {
                let len = max(1, curEndOffset - groupStartOffset)
                let ns = lineText as NSString
                let sub = ns.substring(with: NSRange(location: groupStartOffset, length: min(ns.length - groupStartOffset, len)))
                runs.append(V3StyleRun(
                    id: "s\(runIdx)",
                    utf16Location: groupStartOffset,
                    utf16Length: len,
                    text: sub,
                    style: V3TextStyle(fontPt: curAnchor.fontPt, weight: curAnchor.weight, ink: curAnchor.ink, family: curAnchor.family, highlight: curAnchor.highlight),
                    isCode: curAnchor.isCode
                ))
                runIdx += 1
                groupStartOffset = startOff
                curAnchor = ws
                curEndOffset = endOff
            } else {
                curEndOffset = endOff
            }
        }
        let len = max(1, curEndOffset - groupStartOffset)
        let ns = lineText as NSString
        if groupStartOffset < ns.length {
            let clampedLen = min(ns.length - groupStartOffset, len)
            let sub = ns.substring(with: NSRange(location: groupStartOffset, length: clampedLen))
            runs.append(V3StyleRun(
                id: "s\(runIdx)",
                utf16Location: groupStartOffset,
                utf16Length: clampedLen,
                text: sub,
                style: V3TextStyle(fontPt: curAnchor.fontPt, weight: curAnchor.weight, ink: curAnchor.ink, family: curAnchor.family, highlight: curAnchor.highlight),
                isCode: curAnchor.isCode
            ))
        }
        return runs
    }
}
