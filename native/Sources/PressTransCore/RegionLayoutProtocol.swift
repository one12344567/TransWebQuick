import Foundation
import CoreGraphics

/// Versioned wire protocol describing 1:1 spatially positioned text blocks inside a selected screen region.
public struct RegionTranslationDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public enum SourceMode: String, Codable, Equatable, Sendable {
        case localOCRPreview = "local_ocr_preview"
        case mockTemplate = "mock_template"
        case textLLM = "text_llm"
        case visionLLM = "vision_llm"
    }

    public struct CanvasSize: Codable, Equatable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }

        public init(_ size: CGSize) {
            self.width = Double(size.width)
            self.height = Double(size.height)
        }
    }

    public enum SurfaceTheme: String, Codable, Equatable, Sendable {
        case light
        case dark
    }

    public var version: Int
    public var mode: SourceMode
    public var canvas: CanvasSize
    public var theme: SurfaceTheme
    public var blocks: [LayoutTextBlock]

    public init(
        version: Int = RegionTranslationDocument.currentVersion,
        mode: SourceMode,
        canvas: CanvasSize,
        theme: SurfaceTheme = .light,
        blocks: [LayoutTextBlock]
    ) {
        self.version = version
        self.mode = mode
        self.canvas = canvas
        self.theme = theme
        self.blocks = blocks
    }

    /// Formats the protocol payload as deterministic, human-readable JSON for inspection or LLM transport.
    public func prettyJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

/// Top-left normalized bounding box on a 0...1000 integer grid.
public struct NormalizedBox: Codable, Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int

    public init(x: Int, y: Int, w: Int, h: Int) {
        let clampedX = max(0, min(999, x))
        let clampedY = max(0, min(999, y))
        self.x = clampedX
        self.y = clampedY
        self.w = max(1, min(1000 - clampedX, w))
        self.h = max(1, min(1000 - clampedY, h))
    }

    public var right: Int { min(1000, x + w) }
    public var bottom: Int { min(1000, y + h) }
    public var midX: Int { x + w / 2 }
    public var midY: Int { y + h / 2 }

    /// Converts Vision's bottom-left normalized rect (0...1) into top-left 0...1000 coordinates.
    public static func fromVision(_ rect: CGRect) -> NormalizedBox {
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            return NormalizedBox(x: 0, y: 0, w: 1, h: 1)
        }
        let x = Int((clamped.minX * 1000).rounded())
        let y = Int(((1 - clamped.maxY) * 1000).rounded())
        let w = Int((clamped.width * 1000).rounded())
        let h = Int((clamped.height * 1000).rounded())
        return NormalizedBox(x: x, y: y, w: w, h: h)
    }

    /// Projects this normalized box into top-left point coordinates inside `size`.
    public func rect(in size: CGSize) -> CGRect {
        CGRect(
            x: CGFloat(x) / 1000.0 * size.width,
            y: CGFloat(y) / 1000.0 * size.height,
            width: CGFloat(w) / 1000.0 * size.width,
            height: CGFloat(h) / 1000.0 * size.height
        )
    }

    public func union(_ other: NormalizedBox) -> NormalizedBox {
        let minX = min(x, other.x)
        let minY = min(y, other.y)
        let maxX = max(right, other.right)
        let maxY = max(bottom, other.bottom)
        return NormalizedBox(x: minX, y: minY, w: maxX - minX, h: maxY - minY)
    }
}

public struct LayoutTextBlock: Identifiable, Codable, Equatable, Sendable {
    public enum TextAlign: String, Codable, Equatable, Sendable {
        case leading, center, trailing
    }

    public enum FontWeight: String, Codable, Equatable, Sendable {
        case regular, medium, semibold, bold
    }

    public enum BlockRole: String, Codable, Equatable, Sendable {
        case heading, body, caption, badge, button
    }

    public var id: String
    public var box: NormalizedBox
    public var source: String
    public var translation: String
    public var align: TextAlign
    public var weight: FontWeight
    public var role: BlockRole
    public var lines: Int
    public var bgHex: String?
    public var fgHex: String?
    public var fontPt: Double?
    public var clearance: NormalizedBox?

    public init(
        id: String,
        box: NormalizedBox,
        source: String,
        translation: String,
        align: TextAlign = .leading,
        weight: FontWeight = .regular,
        role: BlockRole = .body,
        lines: Int = 1,
        bgHex: String? = nil,
        fgHex: String? = nil,
        fontPt: Double? = nil,
        clearance: NormalizedBox? = nil
    ) {
        self.id = id
        self.box = box
        self.source = source
        self.translation = translation
        self.align = align
        self.weight = weight
        self.role = role
        self.lines = max(1, lines)
        self.bgHex = bgHex
        self.fgHex = fgHex
        self.fontPt = fontPt
        self.clearance = clearance
    }
}

/// Merges vertically stacked OCR lines into paragraphs while preserving spatially distinct UI zones.
public enum RegionBlockMerger {
    public struct RawLine: Equatable, Sendable {
        public var box: NormalizedBox
        public var text: String
        public var bgHex: String?
        public var fgHex: String?
        public var fontPt: Double?
        public var visionRect: CGRect?
        public var hasVisualCompanion: Bool
        public var clearance: NormalizedBox?

        public init(
            box: NormalizedBox,
            text: String,
            bgHex: String? = nil,
            fgHex: String? = nil,
            fontPt: Double? = nil,
            visionRect: CGRect? = nil,
            hasVisualCompanion: Bool = false,
            clearance: NormalizedBox? = nil
        ) {
            self.box = box
            self.text = text
            self.bgHex = bgHex
            self.fgHex = fgHex
            self.fontPt = fontPt
            self.visionRect = visionRect
            self.hasVisualCompanion = hasVisualCompanion
            self.clearance = clearance
        }
    }

    private struct Cluster {
        var box: NormalizedBox
        var lastLine: RawLine
        var hasCompanion: Bool
        var hasNumericCompanion: Bool
        var lines: [RawLine]
    }

    /// Returns true for pure numbers, punctuation, symbols, and ranges (no alphabetic letters).
    public static func isNumericOrSymbolic(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "¿", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        return cleaned.unicodeScalars.allSatisfy { !CharacterSet.letters.contains($0) }
    }

    public static func merge(
        _ rawLines: [RawLine],
        canvasBgHex: String? = nil,
        canvasHeight: CGFloat? = nil,
        dividerCheck: ((RawLine, RawLine) -> Bool)? = nil
    ) -> [LayoutTextBlock] {
        let cleanedRaw = rawLines
            .map {
                RawLine(
                    box: $0.box,
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    bgHex: $0.bgHex,
                    fgHex: $0.fgHex,
                    fontPt: $0.fontPt,
                    visionRect: $0.visionRect,
                    hasVisualCompanion: $0.hasVisualCompanion,
                    clearance: $0.clearance
                )
            }
            .filter { !$0.text.isEmpty }

        // Drop tall vertical OCR splice artifacts (e.g. stacked years across multiple rows read as "2025120251").
        let cleaned = cleanedRaw.enumerated().compactMap { idx, item -> RawLine? in
            if isNumericOrSymbolic(item.text) && item.box.h > item.box.w {
                let overlappingRows = cleanedRaw.indices.filter { otherIdx in
                    guard otherIdx != idx else { return false }
                    let o = cleanedRaw[otherIdx].box
                    let vOver = min(item.box.bottom, o.bottom) - max(item.box.y, o.y)
                    let hOver = min(item.box.right, o.right) - max(item.box.x, o.x)
                    return vOver > 2 && hOver > 2 && !isNumericOrSymbolic(cleanedRaw[otherIdx].text)
                }.count
                if overlappingRows >= 2 { return nil }
            }
            return item
        }
        guard !cleaned.isEmpty else { return [] }

        let sorted = cleaned.sorted {
            if abs($0.box.y - $1.box.y) > min($0.box.h, $1.box.h) / 2 {
                return $0.box.y < $1.box.y
            }
            return $0.box.x < $1.box.x
        }

        // Pre-detect lines that share a horizontal row with another column (OCR text, numbers, or non-text icons).
        var hasRowCompanion = Set<Int>()
        var hasNumericCompanion = Set<Int>()
        for i in sorted.indices {
            if sorted[i].hasVisualCompanion {
                hasRowCompanion.insert(i)
            }
            for j in sorted.indices where i != j {
                let a = sorted[i].box, b = sorted[j].box
                let minH = max(1, min(a.h, b.h))
                let vOverlap = min(a.bottom, b.bottom) - max(a.y, b.y)
                let hOverlap = min(a.right, b.right) - max(a.x, b.x)
                if Double(vOverlap) / Double(minH) >= 0.38 && hOverlap <= 0 {
                    hasRowCompanion.insert(i)
                    if isNumericOrSymbolic(sorted[j].text) || (b.right >= 880 && b.w <= 220) {
                        hasNumericCompanion.insert(i)
                    }
                }
            }
        }

        var clusters: [Cluster] = []
        for (lineIdx, line) in sorted.enumerated() {
            let lineHasCompanion = hasRowCompanion.contains(lineIdx)
            let lineHasNumericCompanion = hasNumericCompanion.contains(lineIdx)
            if let index = bestClusterIndex(
                for: line,
                hasCompanion: lineHasCompanion,
                hasNumericCompanion: lineHasNumericCompanion,
                in: clusters,
                dividerCheck: dividerCheck
            ) {
                clusters[index].lines.append(line)
                clusters[index].box = clusters[index].box.union(line.box)
                clusters[index].lastLine = line
                clusters[index].hasCompanion = clusters[index].hasCompanion || lineHasCompanion
                clusters[index].hasNumericCompanion = clusters[index].hasNumericCompanion || lineHasNumericCompanion
            } else {
                clusters.append(Cluster(
                    box: line.box,
                    lastLine: line,
                    hasCompanion: lineHasCompanion,
                    hasNumericCompanion: lineHasNumericCompanion,
                    lines: [line]
                ))
            }
        }

        let ordered = clusters.sorted {
            if abs($0.box.y - $1.box.y) > 24 { return $0.box.y < $1.box.y }
            return $0.box.x < $1.box.x
        }

        let heights = ordered.flatMap { $0.lines.map(\.box.h) }.sorted()
        let medianH = heights[heights.count / 2]

        let clusterTexts = ordered.map { joinLines($0.lines.map(\.text)) }
        let clusterAvgHeights = ordered.map { $0.lines.map(\.box.h).reduce(0, +) / max(1, $0.lines.count) }
        let clusterMeasuredPts: [Double?] = ordered.enumerated().map { idx, cluster in
            let pts = cluster.lines.compactMap(\.fontPt).sorted()
            if !pts.isEmpty { return pts[pts.count / 2] }
            if let canvasHeight {
                let hPt = Double(clusterAvgHeights[idx]) / 1000.0 * Double(canvasHeight)
                return min(48.0, max(8.5, hPt * 0.72))
            }
            return nil
        }

        // Character-weighted median baseline body font size across non-numeric blocks.
        let bodyRefPt: Double? = {
            var weightedPts: [Double] = []
            let nonNumeric = ordered.indices.filter { !isNumericOrSymbolic(clusterTexts[$0]) && clusterMeasuredPts[$0] != nil }
            let longNonNumeric = nonNumeric.filter { clusterTexts[$0].count >= 16 }
            let chosen = longNonNumeric.isEmpty ? nonNumeric : longNonNumeric
            for idx in chosen {
                guard let pt = clusterMeasuredPts[idx] else { continue }
                let rep = max(1, min(8, clusterTexts[idx].count / 12))
                for _ in 0..<rep { weightedPts.append(pt) }
            }
            if weightedPts.isEmpty {
                weightedPts = clusterMeasuredPts.compactMap { $0 }
            }
            guard !weightedPts.isEmpty else { return nil }
            weightedPts.sort()
            return weightedPts[weightedPts.count / 2]
        }()

        // Precompute preliminary surface flags to distinguish plain list columns from isolated colored pills.
        let clusterBgs = ordered.map { medianHex($0.lines.compactMap(\.bgHex)) }
        let rawDistinctSurface: [Bool] = ordered.indices.map { idx in
            guard let canvasBgHex, let bgHex = clusterBgs[idx] else { return false }
            return !colorsSimilar(bgHex, canvasBgHex, maxChannelDelta: 40)
        }

        return ordered.enumerated().map { index, cluster in
            let text = clusterTexts[index]
            let avgLineH = clusterAvgHeights[index]
            let clusterPt = clusterMeasuredPts[index]

            let endsWithSentencePunct: Bool = {
                guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
                return [".", "。", "!", "！", "?", "？"].contains(last)
            }()

            let isHeading: Bool
            if let clusterPt, let bodyRefPt {
                isHeading = cluster.lines.count <= 2 && text.count <= 90 && !endsWithSentencePunct
                    && clusterPt >= max(15.5, bodyRefPt * 1.28)
            } else {
                isHeading = cluster.lines.count <= 2 && text.count <= 90 && !endsWithSentencePunct
                    && avgLineH >= Int(Double(medianH) * 1.35) + 4
            }

            let intraCentered: Bool = {
                guard cluster.lines.count >= 2 else { return false }
                let mids = cluster.lines.map(\.box.midX)
                let xs = cluster.lines.map(\.box.x)
                let midSpread = (mids.max() ?? 0) - (mids.min() ?? 0)
                let xSpread = (xs.max() ?? 0) - (xs.min() ?? 0)
                return midSpread <= 12 && xSpread >= 4 && midSpread <= xSpread
            }()
            let isCentered = intraCentered || (cluster.box.w < 700 && abs(cluster.box.midX - 500) <= 35)
            let isRightEdge = cluster.lines.count == 1 && cluster.box.right >= 880 && cluster.box.w <= 220
            let wordCount = text.split(whereSeparator: \.isWhitespace).count
            let bgHex = clusterBgs[index]
            let fgHex = medianHex(cluster.lines.compactMap(\.fgHex))

            let plainListSiblings = ordered.indices.filter { otherIdx in
                otherIdx != index && !rawDistinctSurface[otherIdx] && abs(ordered[otherIdx].box.x - cluster.box.x) <= 20
            }.count
            let hasDistinctSurface = rawDistinctSurface[index] && plainListSiblings < 2

            let isSmall: Bool
            if let clusterPt, let bodyRefPt {
                isSmall = clusterPt <= bodyRefPt * 0.84 || (isRightEdge && !hasDistinctSurface && clusterPt < bodyRefPt * 0.96)
            } else {
                isSmall = avgLineH <= Int(Double(medianH) * 0.78) || (isRightEdge && !hasDistinctSurface && avgLineH < medianH)
            }

            let role: LayoutTextBlock.BlockRole
            let weight: LayoutTextBlock.FontWeight
            if isHeading {
                role = .heading
                weight = .semibold
            } else if hasDistinctSurface && cluster.lines.count == 1 && wordCount <= 3 && cluster.box.w <= 340 {
                role = isSmall ? .badge : .button
                weight = .medium
            } else if isSmall {
                role = .caption
                weight = .regular
            } else {
                role = .body
                weight = .regular
            }

            let align: LayoutTextBlock.TextAlign = (role == .badge || role == .button)
                ? .center
                : (isRightEdge ? .trailing : (isCentered ? .center : .leading))

            let clearance: NormalizedBox? = {
                let cs = cluster.lines.compactMap(\.clearance)
                guard !cs.isEmpty else { return nil }
                let minX = min(cluster.box.x, cs.map(\.x).max() ?? cluster.box.x)
                let maxR = max(cluster.box.right, cs.map(\.right).min() ?? cluster.box.right)
                let minY = min(cluster.box.y, cs.first?.y ?? cluster.box.y)
                let maxB = max(cluster.box.bottom, cs.last?.bottom ?? cluster.box.bottom)
                return NormalizedBox(x: minX, y: minY, w: max(1, maxR - minX), h: max(1, maxB - minY))
            }()

            return LayoutTextBlock(
                id: "b\(index + 1)",
                box: cluster.box,
                source: text,
                translation: text,
                align: align,
                weight: weight,
                role: role,
                lines: cluster.lines.count,
                bgHex: bgHex,
                fgHex: fgHex,
                fontPt: clusterPt,
                clearance: clearance
            )
        }
    }

    private static func bestClusterIndex(
        for line: RawLine,
        hasCompanion: Bool,
        hasNumericCompanion: Bool,
        in clusters: [Cluster],
        dividerCheck: ((RawLine, RawLine) -> Bool)?
    ) -> Int? {
        var bestIndex: Int?
        var bestGap = Int.max

        for (index, cluster) in clusters.enumerated() {
            // 0. Never merge across pure numeric/symbolic cells or horizontal divider lines.
            if isNumericOrSymbolic(cluster.lastLine.text) || isNumericOrSymbolic(line.text) { continue }
            if dividerCheck?(cluster.lastLine, line) == true { continue }

            let prev = cluster.lastLine.box
            let minH = max(1, min(prev.h, line.box.h))
            let maxH = max(prev.h, line.box.h)

            // 1. Similar line height & measured point size.
            guard maxH <= Int(Double(minH) * 1.38) + 2 else { continue }
            if let pA = cluster.lastLine.fontPt, let pB = line.fontPt,
               max(pA, pB) > min(pA, pB) * 1.45 {
                continue
            }

            // 2. Reject lines sitting on the same horizontal row.
            let verticalOverlap = min(prev.bottom, line.box.bottom) - max(prev.y, line.box.y)
            if Double(verticalOverlap) / Double(minH) >= 0.45 { continue }

            // 2b. Never leapfrog over another unmerged cluster sitting in the same vertical column.
            let midTop = prev.bottom
            let midBottom = line.box.y
            if midBottom > midTop {
                let blockedByIntermediate = clusters.indices.contains { otherIdx in
                    guard otherIdx != index else { return false }
                    let o = clusters[otherIdx].box
                    let horiz = min(o.right, line.box.right) - max(o.x, line.box.x)
                    return horiz > min(o.w, line.box.w) / 3 && o.midY > midTop && o.midY < midBottom
                }
                if blockedByIntermediate { continue }
            }

            // 3. Vertical spacing: tight wraps always merge; prose continuation wraps merge across wider line spacing.
            let gap = line.box.y - prev.bottom
            let minGap = -max(4, minH / 4)
            let tightLimit = max(6, Int(Double(maxH) * 0.50))
            let proseLimit = max(10, Int(Double(maxH) * 1.02))
            guard gap >= minGap && gap <= proseLimit else { continue }

            if cluster.hasCompanion || hasCompanion {
                if cluster.hasCompanion && hasCompanion && (cluster.hasNumericCompanion || hasNumericCompanion) {
                    continue
                }
                if isStandaloneRecordEnd(cluster.lastLine.text) { continue }
                if cluster.lines.count >= 2 { continue }
                guard gap <= max(4, Int(Double(maxH) * 0.42)) else { continue }
            }

            if prev.w < 460 && isStandaloneRecordEnd(cluster.lastLine.text) {
                continue
            }

            if gap > tightLimit {
                guard isProseContinuation(prevText: cluster.lastLine.text, prevBox: prev, nextText: line.text, nextBox: line.box) else {
                    continue
                }
            } else if Double(prev.w) < Double(line.box.w) * 0.65 && gap > Int(Double(maxH) * 0.25) {
                continue
            }

            // 4. Same column: horizontal overlap plus left-edge or center alignment.
            let horizOverlap = min(cluster.box.right, line.box.right) - max(cluster.box.x, line.box.x)
            guard horizOverlap > 0 else { continue }
            let alignTol = (cluster.hasCompanion || hasCompanion) ? max(26, minH * 2) : max(35, minH * 2)
            let leftAligned = abs(cluster.box.x - line.box.x) <= alignTol
            let centerAligned = abs(cluster.box.midX - line.box.midX) <= alignTol
            guard leftAligned || centerAligned else { continue }

            // 5. Do not merge across starkly different background patches.
            if let prevBg = cluster.lines.last?.bgHex, let curBg = line.bgHex,
               !colorsSimilar(prevBg, curBg, maxChannelDelta: 65) {
                continue
            }

            if gap < bestGap {
                bestGap = gap
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func isStandaloneRecordEnd(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        if ["]", ")", ".", "。", ";", "；", ":", "：", "!", "！", "?", "？"].contains(last) {
            return true
        }
        if trimmed.count >= 4 {
            let tail = trimmed.suffix(4)
            if tail.allSatisfy(\.isNumber), let year = Int(tail), (1900...2099).contains(year) {
                return true
            }
        }
        return false
    }

    private static func medianHex(_ hexes: [String]) -> String? {
        let rgbs = hexes.compactMap(parseHexRGB)
        guard !rgbs.isEmpty else { return nil }
        if rgbs.count == 1 {
            let c = rgbs[0]
            return String(format: "#%02X%02X%02X", c.r, c.g, c.b)
        }
        let rs = rgbs.map(\.r).sorted()
        let gs = rgbs.map(\.g).sorted()
        let bs = rgbs.map(\.b).sorted()
        let mid = rgbs.count / 2
        return String(format: "#%02X%02X%02X", rs[mid], gs[mid], bs[mid])
    }

    private static func isProseContinuation(
        prevText: String,
        prevBox: NormalizedBox,
        nextText: String,
        nextBox: NormalizedBox
    ) -> Bool {
        let trimmedPrev = prevText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNext = nextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastChar = trimmedPrev.last, let firstChar = trimmedNext.first else { return false }
        let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？", ":", "：", ";", "；"]
        if sentenceEnders.contains(lastChar) { return false }

        let startsContinuation = firstChar.isLowercase || [",", ")", "]", "，", "）"].contains(firstChar)
        let fullWidthWrap = prevBox.w >= 450 && Double(prevBox.w) >= Double(nextBox.w) * 0.85
        return startsContinuation || fullWidthWrap
    }

    private static func joinLines(_ lines: [String]) -> String {
        guard var joined = lines.first else { return "" }
        for next in lines.dropFirst() {
            guard !next.isEmpty else { continue }
            if joined.hasSuffix("-"), let nextFirst = next.first, nextFirst.isLowercase,
               let beforeHyphen = joined.dropLast().last, beforeHyphen.isASCII && beforeHyphen.isLetter {
                joined.removeLast()
                joined += next
            } else if let prevLast = joined.unicodeScalars.last, let nextFirst = next.unicodeScalars.first,
                      isCJK(prevLast) && isCJK(nextFirst) {
                joined += next
            } else {
                joined += " " + next
            }
        }
        return joined
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3040...0x30FF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }

    static func colorsSimilar(_ aHex: String, _ bHex: String, maxChannelDelta: Int) -> Bool {
        guard let a = parseHexRGB(aHex), let b = parseHexRGB(bHex) else { return true }
        return abs(a.r - b.r) <= maxChannelDelta
            && abs(a.g - b.g) <= maxChannelDelta
            && abs(a.b - b.b) <= maxChannelDelta
    }

    public static func parseHexRGB(_ hex: String) -> (r: Int, g: Int, b: Int)? {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = Int(cleaned, radix: 16) else { return nil }
        return ((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF)
    }
}

/// Solves concrete point rects, erase patches, balanced spacing, and harmonized font sizes inside a 1:1 canvas.
public enum RegionLayoutSolver {
    public struct SolvedBlock: Identifiable, Equatable, Sendable {
        public let block: LayoutTextBlock
        public let frame: CGRect
        public let eraseFrame: CGRect
        public let fontSize: CGFloat
        public let lineSpacing: CGFloat
        public let tracking: CGFloat
        public let centerVertically: Bool

        public var id: String { block.id }
    }

    public static func solve(document: RegionTranslationDocument, canvasSize: CGSize) -> [SolvedBlock] {
        guard canvasSize.width > 4, canvasSize.height > 4, !document.blocks.isEmpty else { return [] }
        let baseFrames = document.blocks.map { block in
            clamped(block.box.rect(in: canvasSize), within: canvasSize)
        }
        let clearRects: [CGRect?] = document.blocks.map { block in
            block.clearance.map { clamped($0.rect(in: canvasSize), within: canvasSize) }
        }

        // Compute each block's raw typographical size (preferring pixel ink-height when measured).
        let rawLineHeights = zip(document.blocks, baseFrames).map { block, rect in
            rect.height / CGFloat(max(1, block.lines))
        }
        let rawSizes: [CGFloat] = zip(document.blocks, rawLineHeights).map { block, lineH in
            if let measured = block.fontPt, measured >= 8.5, measured <= 48.0 {
                return CGFloat(measured)
            }
            return min(34, max(9.5, lineH * 0.72))
        }

        // Disjoint 1D clustering scoped by role tier so captions/timestamps never distort body rows.
        var clusteredSizes = rawSizes
        let roleTiers: [[LayoutTextBlock.BlockRole]] = [
            [.heading],
            [.body],
            [.caption],
            [.badge, .button]
        ]

        var harmonizedBlocks = document.blocks

        for tier in roleTiers {
            let tierIndices = document.blocks.indices
                .filter { tier.contains(document.blocks[$0].role) }
                .sorted { rawSizes[$0] < rawSizes[$1] }
            var cluster: [Int] = []
            var anchorSize: CGFloat = 0

            func flushCluster() {
                guard !cluster.isEmpty else { return }
                let sortedCluster = cluster.map { rawSizes[$0] }.sorted()
                let median = sortedCluster[sortedCluster.count / 2]
                let snapped = (median * 2).rounded() / 2.0
                for idx in cluster {
                    clusteredSizes[idx] = snapped
                }
                cluster.removeAll(keepingCapacity: true)
            }

            for idx in tierIndices {
                let size = rawSizes[idx]
                if cluster.isEmpty {
                    cluster = [idx]
                    anchorSize = size
                } else if size <= anchorSize * 1.18 + 0.8 {
                    cluster.append(idx)
                } else {
                    flushCluster()
                    cluster = [idx]
                    anchorSize = size
                }
            }
            flushCluster()

            // Harmonize sibling fgHex ink colors within each role tier when RGBs are within perceptual noise.
            let rgbPairs: [(idx: Int, rgb: (r: Int, g: Int, b: Int))] = tierIndices.compactMap { idx in
                guard let hex = document.blocks[idx].fgHex,
                      let rgb = RegionBlockMerger.parseHexRGB(hex) else { return nil }
                return (idx, rgb)
            }
            var visitedInk = Set<Int>()
            for i in rgbPairs.indices where !visitedInk.contains(i) {
                let anchor = rgbPairs[i].rgb
                var group = [i]
                visitedInk.insert(i)
                for j in rgbPairs.indices where !visitedInk.contains(j) {
                    let cand = rgbPairs[j].rgb
                    let delta = max(abs(anchor.r - cand.r), abs(anchor.g - cand.g), abs(anchor.b - cand.b))
                    if delta <= 45 {
                        group.append(j)
                        visitedInk.insert(j)
                    }
                }
                if group.count > 1 {
                    let rs = group.map { rgbPairs[$0].rgb.r }.sorted()
                    let gs = group.map { rgbPairs[$0].rgb.g }.sorted()
                    let bs = group.map { rgbPairs[$0].rgb.b }.sorted()
                    let mid = group.count / 2
                    let snappedHex = String(format: "#%02X%02X%02X", rs[mid], gs[mid], bs[mid])
                    for gIdx in group {
                        harmonizedBlocks[rgbPairs[gIdx].idx].fgHex = snappedHex
                    }
                }
            }
        }

        // Column harmonization: left-aligned body siblings in the same column share their column median size.
        let bodyIndices = harmonizedBlocks.indices.filter { harmonizedBlocks[$0].role == .body }
        var visitedBody = Set<Int>()
        for i in bodyIndices where !visitedBody.contains(i) {
            let colGroup = bodyIndices.filter { j in
                abs(baseFrames[i].minX - baseFrames[j].minX) <= 10
                    && max(clusteredSizes[i], clusteredSizes[j]) <= min(clusteredSizes[i], clusteredSizes[j]) * 1.25 + 0.5
            }
            for j in colGroup { visitedBody.insert(j) }
            if colGroup.count > 1 {
                let colSizes = colGroup.map { clusteredSizes[$0] }.sorted()
                let colMedian = colSizes[colSizes.count / 2]
                for j in colGroup { clusteredSizes[j] = colMedian }
            }
        }

        // Same-row harmonization: same-role blocks sharing a horizontal row share their row median size.
        var visitedRow = Set<Int>()
        for i in harmonizedBlocks.indices where !visitedRow.contains(i) {
            let rowGroup = harmonizedBlocks.indices.filter { j in
                guard harmonizedBlocks[i].role == harmonizedBlocks[j].role else { return false }
                let minH = max(1, min(baseFrames[i].height, baseFrames[j].height))
                let vOverlap = min(baseFrames[i].maxY, baseFrames[j].maxY) - max(baseFrames[i].minY, baseFrames[j].minY)
                return Double(vOverlap) / Double(minH) >= 0.45
                    && max(clusteredSizes[i], clusteredSizes[j]) <= min(clusteredSizes[i], clusteredSizes[j]) * 1.22 + 0.5
            }
            for j in rowGroup { visitedRow.insert(j) }
            if rowGroup.count > 1 {
                let rowSizes = rowGroup.map { clusteredSizes[$0] }.sorted()
                let rowMedian = rowSizes[rowSizes.count / 2]
                for j in rowGroup { clusteredSizes[j] = rowMedian }
            }
        }

        struct MutableSolve {
            var block: LayoutTextBlock
            var frame: CGRect
            var minBoundX: CGFloat
            var maxBoundX: CGFloat
            var minBoundY: CGFloat
            var maxBoundY: CGFloat
            var fontSize: CGFloat
            var lineSpacing: CGFloat
            var tracking: CGFloat
            var centerVertically: Bool
            var pillPad: CGFloat
        }

        var working: [MutableSolve] = []
        working.reserveCapacity(harmonizedBlocks.count)

        for (index, block) in harmonizedBlocks.enumerated() {
            let orig = baseFrames[index]
            let clear = clearRects[index]
            let lineCount = max(1, block.lines)
            let floorPt: CGFloat = rawSizes[index] < 10.5 ? 7.5 : 10.0
            var fontSize = min(34, max(floorPt, clusteredSizes[index]))

            let sameRowNeighbors = baseFrames.enumerated().compactMap { otherIndex, other -> CGRect? in
                guard otherIndex != index else { return nil }
                let overlapY = min(orig.maxY, other.maxY) - max(orig.minY, other.minY)
                return overlapY > 2 ? other : nil
            }
            let rawMinX = sameRowNeighbors
                .filter { $0.maxX <= orig.minX + 2 }
                .map { $0.maxX + 6 }
                .max() ?? 4
            let rawMaxX = sameRowNeighbors
                .filter { $0.minX >= orig.maxX - 2 }
                .map { $0.minX - 6 }
                .min() ?? max(orig.maxX, canvasSize.width - 4)

            let minBoundX = min(orig.minX, max(rawMinX, clear?.minX ?? 4))
            let maxBoundX = max(orig.maxX, min(rawMaxX, clear?.maxX ?? max(orig.maxX, canvasSize.width - 4)))

            let sameColNeighbors = baseFrames.enumerated().compactMap { otherIndex, other -> CGRect? in
                guard otherIndex != index else { return nil }
                let overlapX = min(orig.maxX, other.maxX) - max(orig.minX, other.minX)
                let minW = max(1, min(orig.width, other.width))
                let minH = max(1, min(orig.height, other.height))
                return overlapX > minW * 0.20 && abs(other.midY - orig.midY) > minH * 0.45 ? other : nil
            }
            let rawMinY = sameColNeighbors
                .filter { $0.midY < orig.midY }
                .map { $0.maxY <= orig.minY ? ($0.maxY + 1.5) : orig.minY }
                .max() ?? 1
            let rawMaxY = sameColNeighbors
                .filter { $0.midY > orig.midY }
                .map { $0.minY >= orig.maxY ? ($0.minY - 1.5) : orig.maxY }
                .min() ?? max(orig.maxY, canvasSize.height - 1)

            let minBoundY = min(orig.minY, max(rawMinY, clear?.minY ?? 1))
            let maxBoundY = max(orig.maxY, min(rawMaxY, clear?.maxY ?? max(orig.maxY, canvasSize.height - 1)))

            let pillPad: CGFloat = (block.role == .button || block.role == .badge) ? 12 : 4
            let neededWidth = estimatedEmLength(block.translation) * fontSize + pillPad + 8

            var x = orig.minX
            var w = orig.width

            if lineCount == 1 {
                switch block.align {
                case .leading:
                    let availW = max(orig.width, maxBoundX - orig.minX)
                    if neededWidth > orig.width {
                        w = min(availW, neededWidth)
                    }
                case .trailing:
                    let rightAnchor = orig.maxX
                    let availW = max(orig.width, rightAnchor - minBoundX)
                    if neededWidth > orig.width {
                        w = min(availW, neededWidth)
                    }
                    x = max(minBoundX, rightAnchor - w)
                case .center:
                    let halfSpan = min(orig.midX - minBoundX, maxBoundX - orig.midX)
                    let availW = max(orig.width, halfSpan * 2)
                    if neededWidth > orig.width {
                        w = min(availW, neededWidth)
                    }
                    x = max(minBoundX, min(maxBoundX - w, orig.midX - w / 2))
                }
            } else {
                // Multi-line blocks wrap inside their original column width so sibling columns stay untouched.
                switch block.align {
                case .leading:
                    let availW = max(orig.width, maxBoundX - orig.minX)
                    w = min(availW, orig.width + 6)
                case .trailing:
                    let rightAnchor = orig.maxX
                    let availW = max(orig.width, rightAnchor - minBoundX)
                    w = min(availW, orig.width + 6)
                    x = max(minBoundX, rightAnchor - w)
                case .center:
                    let halfSpan = min(orig.midX - minBoundX, maxBoundX - orig.midX)
                    let availW = max(orig.width, halfSpan * 2)
                    w = min(availW, orig.width + 10)
                    x = max(minBoundX, min(maxBoundX - w, orig.midX - w / 2))
                }
            }

            let minLineHeight = ceil(fontSize * 1.38)
            var h: CGFloat
            var y: CGFloat
            var lineSpacing: CGFloat = lineCount > 1 ? 3.5 : 0
            var tracking: CGFloat = 0
            var centerVertically = lineCount == 1

            if lineCount == 1 {
                let availH = max(orig.height, maxBoundY - minBoundY)
                if availH < ceil(fontSize * 1.24) {
                    fontSize = max(7.5, min(fontSize, availH / 1.20))
                }
                let lineMult: CGFloat = availH < 14 ? 1.22 : 1.40
                var desiredH = max(orig.height, ceil(fontSize * lineMult))
                h = min(availH, desiredH)
                y = max(minBoundY, min(maxBoundY - h, orig.midY - h / 2))

                if neededWidth > w * 1.04 {
                    let ratio = max(0.70, w / neededWidth)
                    fontSize = max(7.5, fontSize * ratio)
                    desiredH = max(orig.height, ceil(fontSize * lineMult))
                    h = min(availH, desiredH)
                    y = max(minBoundY, min(maxBoundY - h, orig.midY - h / 2))
                }
            } else {
                // Anchor multi-line blocks at orig.minY so expansion never pushes rows upward into headers.
                y = orig.minY
                let availDownH = max(orig.height, maxBoundY - orig.minY)
                let desiredH = max(orig.height, minLineHeight * CGFloat(lineCount))
                h = min(availDownH, desiredH)

                let textEm = estimatedEmLength(block.translation)
                let estLines = ceil((textEm * 1.02) / max(1.0, (w - pillPad) / max(1, fontSize)))
                let maxLinesFit = max(1.0, floor(h / max(10.5, fontSize * 1.24)))
                if estLines > maxLinesFit {
                    let capacity = max(1.0, (w - pillPad) * h / 1.32)
                    let neededArea = max(1.0, textEm * 1.02) * fontSize * fontSize
                    if neededArea > capacity {
                        let ratio = sqrt(capacity / neededArea)
                        fontSize = max(9.0, fontSize * max(0.70, ratio))
                        h = min(availDownH, max(orig.height, ceil(fontSize * 1.36) * CGFloat(lineCount)))
                    }
                } else if estLines < CGFloat(lineCount) && !sameRowNeighbors.contains(where: { $0.height >= orig.height * 0.5 }) {
                    // Denser prose translation: gently open tracking & line spacing when height allows.
                    let densityRatio = estLines / CGFloat(lineCount)
                    tracking = min(0.80, max(0.25, (1.0 - densityRatio) * 1.6))
                    let wrappedWithTracking = max(1.0, ceil((textEm * fontSize) / max(1.0, w - pillPad - tracking * 4)))
                    let wrappedLines = min(CGFloat(lineCount), max(estLines, wrappedWithTracking))
                    let baseGlyphHeight = wrappedLines * fontSize * 1.18
                    let spareVertical = max(0, orig.height - baseGlyphHeight)
                    if wrappedLines > 1 {
                        lineSpacing = min(10.0, max(3.5, spareVertical / (wrappedLines - 1)))
                    }
                    let renderedHeight = baseGlyphHeight + max(0, wrappedLines - 1) * lineSpacing
                    centerVertically = renderedHeight < orig.height - 2
                }
            }

            let frame = clamped(CGRect(x: x, y: y, width: w, height: h), within: canvasSize)
            working.append(MutableSolve(
                block: block,
                frame: frame,
                minBoundX: minBoundX,
                maxBoundX: maxBoundX,
                minBoundY: minBoundY,
                maxBoundY: maxBoundY,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                tracking: tracking,
                centerVertically: centerVertically,
                pillPad: pillPad
            ))
        }

        // Align multi-line same-row header groups (e.g. table column headers) to a level horizontal band.
        var visitedHeaders = Set<Int>()
        for i in working.indices where !visitedHeaders.contains(i) && working[i].block.lines >= 2 {
            let group = working.indices.filter { j in
                guard working[j].block.lines >= 2 else { return false }
                let a = baseFrames[i], b = baseFrames[j]
                let minH = max(1, min(a.height, b.height))
                let vOverlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                let hOverlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                return Double(vOverlap) / Double(minH) >= 0.50 && (i == j || hOverlap <= 0)
            }
            for j in group { visitedHeaders.insert(j) }
            if group.count > 1 {
                let rowTop = group.map { baseFrames[$0].minY }.min() ?? baseFrames[i].minY
                let rowBottomOrig = group.map { baseFrames[$0].maxY }.max() ?? baseFrames[i].maxY
                let rowMaxBoundY = group.map { working[$0].maxBoundY }.min() ?? canvasSize.height
                let targetH = max(4, min(rowMaxBoundY - rowTop, rowBottomOrig - rowTop))
                for j in group {
                    let h = max(baseFrames[j].height, targetH)
                    working[j].frame = clamped(
                        CGRect(x: working[j].frame.minX, y: rowTop, width: working[j].frame.width, height: h),
                        within: canvasSize
                    )
                    let textEm = estimatedEmLength(working[j].block.translation)
                    let linesEst = ceil((textEm * 1.05) / max(1.0, (working[j].frame.width - working[j].pillPad) / max(1, working[j].fontSize)))
                    let estH = linesEst * working[j].fontSize * 1.25
                    working[j].centerVertically = estH < working[j].frame.height - 1
                }
            }
        }

        // Strict post-solve 2D non-overlap pass for pairs whose original frames were disjoint
        // or only grazed by minor OCR bounding-box padding.
        for i in working.indices {
            for j in working.indices where j > i {
                let origI = baseFrames[i], origJ = baseFrames[j]
                let inter = origI.intersection(origJ)
                let minorPadOverlap = !inter.isNull
                    && inter.height / max(1, min(origI.height, origJ.height)) < 0.35
                    && abs(origI.midY - origJ.midY) > min(origI.height, origJ.height) * 0.55
                guard origI.intersects(origJ) == false || minorPadOverlap else { continue }
                let fI = working[i].frame, fJ = working[j].frame
                guard fI.intersects(fJ) else { continue }

                let gapH = max(origJ.minX - origI.maxX, origI.minX - origJ.maxX)
                let gapV = max(origJ.minY - origI.maxY, origI.minY - origJ.maxY)
                let gutter: CGFloat = 2.0

                if gapH >= 0 && (origI.maxY > origJ.minY && origJ.maxY > origI.minY || gapH >= gapV) {
                    let leftIdx = origI.maxX <= origJ.minX ? i : j
                    let rightIdx = leftIdx == i ? j : i
                    let origLeft = baseFrames[leftIdx], origRight = baseFrames[rightIdx]
                    let split = (origLeft.maxX + origRight.minX) / 2.0
                    let maxLeftRight = max(origLeft.maxX, split - gutter / 2.0)
                    let minRightLeft = min(origRight.minX, split + gutter / 2.0)

                    if working[leftIdx].frame.maxX > maxLeftRight {
                        let newW = max(16, maxLeftRight - working[leftIdx].frame.minX)
                        let oldW = working[leftIdx].frame.width
                        working[leftIdx].frame.size.width = newW
                        if newW < oldW && working[leftIdx].block.lines == 1 {
                            working[leftIdx].fontSize = max(9.0, working[leftIdx].fontSize * max(0.75, newW / oldW))
                        }
                    }
                    if working[rightIdx].frame.minX < minRightLeft {
                        let oldRight = working[rightIdx].frame.maxX
                        let oldW = working[rightIdx].frame.width
                        let newX = minRightLeft
                        let newW = max(16, oldRight - newX)
                        working[rightIdx].frame.origin.x = newX
                        working[rightIdx].frame.size.width = newW
                        if newW < oldW && working[rightIdx].block.lines == 1 {
                            working[rightIdx].fontSize = max(9.0, working[rightIdx].fontSize * max(0.75, newW / oldW))
                        }
                    }
                } else if gapV >= 0 || minorPadOverlap {
                    let topIdx = origI.midY <= origJ.midY ? i : j
                    let botIdx = topIdx == i ? j : i
                    let origTop = baseFrames[topIdx], origBot = baseFrames[botIdx]
                    let vGutter = gapV >= 0 ? min(2.0, max(0.25, gapV * 0.4)) : 0.25
                    let boundary = min(
                        max(origTop.maxY - 2, (origTop.maxY + origBot.minY) / 2.0),
                        max(origTop.midY + 2, origBot.minY - vGutter * 0.5)
                    )
                    if working[topIdx].frame.maxY > boundary {
                        let newH = max(6, boundary - working[topIdx].frame.minY)
                        working[topIdx].frame.size.height = newH
                        if newH < working[topIdx].fontSize * 1.18 {
                            working[topIdx].fontSize = max(7.5, newH / 1.18)
                        }
                    }
                    if working[botIdx].frame.minY < boundary + vGutter {
                        let shift = (boundary + vGutter) - working[botIdx].frame.minY
                        working[botIdx].frame.origin.y += shift
                        let newH = max(6, working[botIdx].frame.size.height - shift)
                        working[botIdx].frame.size.height = newH
                        if newH < working[botIdx].fontSize * 1.18 {
                            working[botIdx].fontSize = max(7.5, newH / 1.18)
                        }
                    }
                }
            }
        }

        // Build final solved blocks with obstacle-aware and sibling-safe erase patches.
        return working.indices.map { idx in
            let item = working[idx]
            let orig = baseFrames[idx]
            let clear = clearRects[idx]

            var erase = CGRect(
                x: orig.minX - 2.0,
                y: orig.minY - 2.0,
                width: orig.width + 5.0,
                height: orig.height + 4.5
            ).union(item.frame.insetBy(dx: -1.5, dy: -1.5))

            if let clear {
                let minX = min(orig.minX, clear.minX)
                let minY = min(orig.minY, clear.minY)
                let maxX = max(orig.maxX, clear.maxX)
                let maxY = max(orig.maxY, clear.maxY)
                let nx = max(minX, erase.minX)
                let ny = max(minY, erase.minY)
                let nr = min(maxX, erase.maxX)
                let nb = min(maxY, erase.maxY)
                if nr > nx && nb > ny {
                    erase = CGRect(x: nx, y: ny, width: nr - nx, height: nb - ny)
                }
            }

            // Never let one block's erase patch swallow another block's original glyphs.
            for otherIdx in baseFrames.indices where otherIdx != idx {
                let other = baseFrames[otherIdx]
                guard !orig.intersects(other), erase.intersects(other) else { continue }
                if orig.maxX <= other.minX {
                    let capRight = max(orig.maxX, other.minX - 1.5)
                    erase.size.width = max(orig.width, capRight - erase.minX)
                } else if orig.minX >= other.maxX {
                    let capLeft = min(orig.minX, other.maxX + 1.5)
                    if capLeft > erase.minX {
                        let rightEdge = erase.maxX
                        erase.origin.x = capLeft
                        erase.size.width = max(orig.width, rightEdge - capLeft)
                    }
                } else if orig.maxY <= other.minY {
                    let capBottom = max(orig.maxY, other.minY - 1.5)
                    erase.size.height = max(orig.height, capBottom - erase.minY)
                } else if orig.minY >= other.maxY {
                    let capTop = min(orig.minY, other.maxY + 1.5)
                    if capTop > erase.minY {
                        let botEdge = erase.maxY
                        erase.origin.y = capTop
                        erase.size.height = max(orig.height, botEdge - capTop)
                    }
                }
            }

            let finalFrame = clamped(item.frame, within: canvasSize)
            let finalErase = clamped(erase, within: canvasSize)
            return SolvedBlock(
                block: item.block,
                frame: finalFrame,
                eraseFrame: finalErase,
                fontSize: item.fontSize,
                lineSpacing: item.lineSpacing,
                tracking: item.tracking,
                centerVertically: item.centerVertically
            )
        }
    }

    private static func clamped(_ rect: CGRect, within size: CGSize) -> CGRect {
        let minW: CGFloat = min(size.width, 6)
        let minH: CGFloat = min(size.height, 6)
        let x = max(0, min(size.width - minW, rect.minX))
        let y = max(0, min(size.height - minH, rect.minY))
        let w = max(minW, min(size.width - x, rect.width))
        let h = max(minH, min(size.height - y, rect.height))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func estimatedEmLength(_ text: String) -> CGFloat {
        var total: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" { continue }
            if scalar.value >= 0x2E80 {
                total += 1.0
            } else if scalar.value == 0x20 {
                total += 0.30
            } else if CharacterSet.uppercaseLetters.contains(scalar) {
                total += 0.64
            } else {
                total += 0.51
            }
        }
        return total
    }
}

/// Snaps VLM-detected blocks to pixel-accurate local OCR boxes when matching source text is available.
public enum RegionLayoutSnapper {
    public static func snap(vlmBlocks: [LayoutTextBlock], to ocrBlocks: [LayoutTextBlock]) -> [LayoutTextBlock] {
        guard !ocrBlocks.isEmpty else { return vlmBlocks }
        var usedOCR = Set<Int>()
        return vlmBlocks.map { block in
            let vSrc = normalize(block.source)
            guard !vSrc.isEmpty else { return block }
            var bestIdx: Int?
            var bestScore = 0.0

            for (idx, ocr) in ocrBlocks.enumerated() where !usedOCR.contains(idx) {
                let oSrc = normalize(ocr.source)
                guard !oSrc.isEmpty else { continue }
                let textScore: Double
                if vSrc == oSrc {
                    textScore = 1.0
                } else if vSrc.contains(oSrc) || oSrc.contains(vSrc) {
                    let ratio = Double(min(vSrc.count, oSrc.count)) / Double(max(vSrc.count, oSrc.count))
                    textScore = 0.7 * ratio
                } else {
                    continue
                }
                let dx = Double(abs(block.box.midX - ocr.box.midX)) / 1000.0
                let dy = Double(abs(block.box.midY - ocr.box.midY)) / 1000.0
                let distPenalty = (dx + dy * 1.5) * 0.4
                let score = textScore - distPenalty
                if score > bestScore && score >= 0.45 {
                    bestScore = score
                    bestIdx = idx
                }
            }

            guard let matchIdx = bestIdx else { return block }
            usedOCR.insert(matchIdx)
            let matched = ocrBlocks[matchIdx]
            var snapped = block
            snapped.box = matched.box
            snapped.lines = matched.lines
            snapped.bgHex = matched.bgHex ?? snapped.bgHex
            snapped.fgHex = matched.fgHex ?? snapped.fgHex
            snapped.fontPt = matched.fontPt ?? snapped.fontPt
            snapped.clearance = matched.clearance ?? snapped.clearance
            return snapped
        }
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

/// Built-in 1:1 multi-zone mock layouts for zero-permission or empty-area preview testing.
public enum RegionMockTemplates {
    public static func build(
        for size: CGSize,
        theme: RegionTranslationDocument.SurfaceTheme = .light
    ) -> RegionTranslationDocument {
        let bg = theme == .dark ? "#1E1F24" : "#F8FAFC"
        let fg = theme == .dark ? "#F4F4F5" : "#18181B"
        let mutedFg = theme == .dark ? "#A1A1AA" : "#52525B"
        let badgeBg = theme == .dark ? "#2E3440" : "#E0ECFF"
        let badgeFg = theme == .dark ? "#93C5FD" : "#1D4ED8"
        let buttonBg = "#2563EB"
        let buttonFg = "#FFFFFF"

        let blocks: [LayoutTextBlock]
        if size.width >= 260 && size.height >= 150 {
            blocks = [
                LayoutTextBlock(
                    id: "b1",
                    box: NormalizedBox(x: 40, y: 45, w: 540, h: 120),
                    source: "Quick Start Guide",
                    translation: "快速开始指南",
                    align: .leading,
                    weight: .semibold,
                    role: .heading,
                    lines: 1,
                    bgHex: bg,
                    fgHex: fg
                ),
                LayoutTextBlock(
                    id: "b2",
                    box: NormalizedBox(x: 740, y: 55, w: 220, h: 95),
                    source: "Beta 2.0",
                    translation: "测试版 2.0",
                    align: .center,
                    weight: .medium,
                    role: .badge,
                    lines: 1,
                    bgHex: badgeBg,
                    fgHex: badgeFg
                ),
                LayoutTextBlock(
                    id: "b3",
                    box: NormalizedBox(x: 110, y: 310, w: 780, h: 320),
                    source: "Drag to select any region on your screen. PressTrans maps each block back to its original 1:1 position.",
                    translation: "拖动框选屏幕上的任意区域。PressTrans 会将每个文本块近乎 1:1 还原到原图对应位置。",
                    align: .leading,
                    weight: .regular,
                    role: .body,
                    lines: 3,
                    bgHex: bg,
                    fgHex: fg
                ),
                LayoutTextBlock(
                    id: "b4",
                    box: NormalizedBox(x: 40, y: 815, w: 460, h: 105),
                    source: "Press Space to compare · Esc to close",
                    translation: "按空格对照原图 · 按 Esc 关闭",
                    align: .leading,
                    weight: .regular,
                    role: .caption,
                    lines: 1,
                    bgHex: bg,
                    fgHex: mutedFg
                ),
                LayoutTextBlock(
                    id: "b5",
                    box: NormalizedBox(x: 680, y: 795, w: 280, h: 135),
                    source: "Get Started →",
                    translation: "立即开始 →",
                    align: .center,
                    weight: .semibold,
                    role: .button,
                    lines: 1,
                    bgHex: buttonBg,
                    fgHex: buttonFg
                )
            ]
        } else {
            blocks = [
                LayoutTextBlock(
                    id: "b1",
                    box: NormalizedBox(x: 50, y: 90, w: 560, h: 260),
                    source: "Selected Area",
                    translation: "框选区域",
                    align: .leading,
                    weight: .semibold,
                    role: .heading,
                    lines: 1,
                    bgHex: bg,
                    fgHex: fg
                ),
                LayoutTextBlock(
                    id: "b2",
                    box: NormalizedBox(x: 50, y: 460, w: 900, h: 410),
                    source: "1:1 layout translation preview",
                    translation: "1:1 原位排版翻译预览",
                    align: .leading,
                    weight: .regular,
                    role: .body,
                    lines: 1,
                    bgHex: bg,
                    fgHex: mutedFg
                )
            ]
        }

        return RegionTranslationDocument(
            mode: .mockTemplate,
            canvas: RegionTranslationDocument.CanvasSize(size),
            theme: theme,
            blocks: blocks
        )
    }
}
