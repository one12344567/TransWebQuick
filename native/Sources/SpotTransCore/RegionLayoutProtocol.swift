import Foundation
import CoreGraphics
import CoreText

/// Versioned wire protocol describing 1:1 spatially positioned text blocks inside a selected screen region.
public struct RegionTranslationDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let quadRecordVersion = 2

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
    public var canvasBgHex: String?
    public var bgUniformity: Double?
    public var blocks: [LayoutTextBlock]

    public init(
        version: Int = RegionTranslationDocument.currentVersion,
        mode: SourceMode,
        canvas: CanvasSize,
        theme: SurfaceTheme = .light,
        canvasBgHex: String? = nil,
        bgUniformity: Double? = nil,
        blocks: [LayoutTextBlock]
    ) {
        self.version = version
        self.mode = mode
        self.canvas = canvas
        self.theme = theme
        self.canvasBgHex = canvasBgHex
        self.bgUniformity = bgUniformity
        self.blocks = blocks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        mode = try c.decodeIfPresent(SourceMode.self, forKey: .mode) ?? .localOCRPreview
        canvas = try c.decodeIfPresent(CanvasSize.self, forKey: .canvas) ?? CanvasSize(width: 1000, height: 1000)
        theme = try c.decodeIfPresent(SurfaceTheme.self, forKey: .theme) ?? .light
        canvasBgHex = try c.decodeIfPresent(String.self, forKey: .canvasBgHex)
        bgUniformity = try c.decodeIfPresent(Double.self, forKey: .bgUniformity)
        blocks = try c.decodeIfPresent([LayoutTextBlock].self, forKey: .blocks) ?? []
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

/// High-precision floating-point quad line record (top-left normalized 0...1 coordinates)
/// preserved prior to semantic merging so internal geometry never quantizes to 0...1000.
public struct FloatingQuad: Codable, Equatable, Sendable {
    public var tl: CGPoint
    public var tr: CGPoint
    public var bl: CGPoint
    public var br: CGPoint
    public var baselineOrigin: CGPoint
    public var confidence: Double
    public var imageWidth: Int?
    public var imageHeight: Int?

    public init(
        tl: CGPoint,
        tr: CGPoint,
        bl: CGPoint,
        br: CGPoint,
        baselineOrigin: CGPoint? = nil,
        confidence: Double = 1.0,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil
    ) {
        self.tl = tl
        self.tr = tr
        self.bl = bl
        self.br = br
        self.baselineOrigin = baselineOrigin ?? bl
        self.confidence = confidence
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }

    /// Converts Vision bottom-left normalized corners (0...1) to top-left normalized corners (0...1).
    public static func fromVision(
        tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint,
        confidence: Double = 1.0, imageWidth: Int? = nil, imageHeight: Int? = nil
    ) -> FloatingQuad {
        FloatingQuad(
            tl: CGPoint(x: tl.x, y: 1.0 - tl.y),
            tr: CGPoint(x: tr.x, y: 1.0 - tr.y),
            bl: CGPoint(x: bl.x, y: 1.0 - bl.y),
            br: CGPoint(x: br.x, y: 1.0 - br.y),
            baselineOrigin: CGPoint(x: bl.x, y: 1.0 - bl.y),
            confidence: confidence,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
    }

    public var angleDegrees: Double {
        let dx = tr.x - tl.x
        let dy = tr.y - tl.y
        return atan2(Double(dy), Double(dx)) * 180.0 / .pi
    }

    public func toNormalizedBox() -> NormalizedBox {
        let minX = min(tl.x, tr.x, bl.x, br.x)
        let maxX = max(tl.x, tr.x, bl.x, br.x)
        let minY = min(tl.y, tr.y, bl.y, br.y)
        let maxY = max(tl.y, tr.y, bl.y, br.y)
        return NormalizedBox(
            x: Int((minX * 1000).rounded()),
            y: Int((minY * 1000).rounded()),
            w: Int(((maxX - minX) * 1000).rounded()),
            h: Int(((maxY - minY) * 1000).rounded())
        )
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

    public struct StyledRun: Codable, Equatable, Sendable {
        public var text: String
        public var weight: FontWeight
        public var fgHex: String?

        public init(text: String, weight: FontWeight = .regular, fgHex: String? = nil) {
            self.text = text
            self.weight = weight
            self.fgHex = fgHex
        }
    }

    public var id: String
    public var box: NormalizedBox
    public var source: String
    public var styledSource: String?
    public var translation: String
    public var align: TextAlign
    public var weight: FontWeight
    public var role: BlockRole
    public var lines: Int
    public var bgHex: String?
    public var fgHex: String?
    public var fontPt: Double?
    public var clearance: NormalizedBox?
    public var isVertical: Bool
    public var angleDeg: Double
    public var orientedWidthPt: Double?
    public var orientedHeightPt: Double?
    public var hasLeftIcon: Bool
    public var isCodeIdentifier: Bool
    public var concise: Bool
    public var needsMathVLM: Bool
    public var runs: [StyledRun]?
    public var quad: FloatingQuad?

    public init(
        id: String,
        box: NormalizedBox,
        source: String,
        styledSource: String? = nil,
        translation: String,
        align: TextAlign = .leading,
        weight: FontWeight = .regular,
        role: BlockRole = .body,
        lines: Int = 1,
        bgHex: String? = nil,
        fgHex: String? = nil,
        fontPt: Double? = nil,
        clearance: NormalizedBox? = nil,
        isVertical: Bool = false,
        angleDeg: Double = 0,
        orientedWidthPt: Double? = nil,
        orientedHeightPt: Double? = nil,
        hasLeftIcon: Bool = false,
        isCodeIdentifier: Bool = false,
        concise: Bool = false,
        needsMathVLM: Bool = false,
        runs: [StyledRun]? = nil,
        quad: FloatingQuad? = nil
    ) {
        self.id = id
        self.box = box
        self.source = source
        self.styledSource = styledSource
        self.translation = translation
        self.align = align
        self.weight = weight
        self.role = role
        self.lines = max(1, lines)
        self.bgHex = bgHex
        self.fgHex = fgHex
        self.fontPt = fontPt
        self.clearance = clearance
        self.isVertical = isVertical
        self.angleDeg = angleDeg
        self.orientedWidthPt = orientedWidthPt
        self.orientedHeightPt = orientedHeightPt
        self.hasLeftIcon = hasLeftIcon
        self.isCodeIdentifier = isCodeIdentifier
        self.concise = concise
        self.needsMathVLM = needsMathVLM
        self.runs = runs
        self.quad = quad
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        box = try c.decode(NormalizedBox.self, forKey: .box)
        source = try c.decode(String.self, forKey: .source)
        styledSource = try c.decodeIfPresent(String.self, forKey: .styledSource)
        translation = try c.decode(String.self, forKey: .translation)
        align = try c.decodeIfPresent(TextAlign.self, forKey: .align) ?? .leading
        weight = try c.decodeIfPresent(FontWeight.self, forKey: .weight) ?? .regular
        role = try c.decodeIfPresent(BlockRole.self, forKey: .role) ?? .body
        lines = max(1, try c.decodeIfPresent(Int.self, forKey: .lines) ?? 1)
        bgHex = try c.decodeIfPresent(String.self, forKey: .bgHex)
        fgHex = try c.decodeIfPresent(String.self, forKey: .fgHex)
        fontPt = try c.decodeIfPresent(Double.self, forKey: .fontPt)
        clearance = try c.decodeIfPresent(NormalizedBox.self, forKey: .clearance)
        isVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        angleDeg = try c.decodeIfPresent(Double.self, forKey: .angleDeg) ?? 0
        orientedWidthPt = try c.decodeIfPresent(Double.self, forKey: .orientedWidthPt)
        orientedHeightPt = try c.decodeIfPresent(Double.self, forKey: .orientedHeightPt)
        hasLeftIcon = try c.decodeIfPresent(Bool.self, forKey: .hasLeftIcon) ?? false
        isCodeIdentifier = try c.decodeIfPresent(Bool.self, forKey: .isCodeIdentifier) ?? false
        concise = try c.decodeIfPresent(Bool.self, forKey: .concise) ?? false
        needsMathVLM = try c.decodeIfPresent(Bool.self, forKey: .needsMathVLM) ?? false
        runs = try c.decodeIfPresent([StyledRun].self, forKey: .runs)
        quad = try c.decodeIfPresent(FloatingQuad.self, forKey: .quad)
    }

    public static func stripBoldMarkers(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "")
    }

    public static func plainCopyText(_ text: String) -> String {
        RegionMathParser.plainText(from: text)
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
        public var isBoldLine: Bool
        public var hasBoldLeadIn: Bool
        public var relativeStroke: Double?
        public var styledText: String?
        public var isVertical: Bool
        public var angleDeg: Double
        public var orientedWidthPt: Double?
        public var orientedHeightPt: Double?
        public var hasLeftIcon: Bool
        public var isCodeIdentifier: Bool
        public var runs: [LayoutTextBlock.StyledRun]?
        public var quad: FloatingQuad?

        public init(
            box: NormalizedBox,
            text: String,
            bgHex: String? = nil,
            fgHex: String? = nil,
            fontPt: Double? = nil,
            visionRect: CGRect? = nil,
            hasVisualCompanion: Bool = false,
            clearance: NormalizedBox? = nil,
            isBoldLine: Bool = false,
            hasBoldLeadIn: Bool = false,
            relativeStroke: Double? = nil,
            styledText: String? = nil,
            isVertical: Bool = false,
            angleDeg: Double = 0,
            orientedWidthPt: Double? = nil,
            orientedHeightPt: Double? = nil,
            hasLeftIcon: Bool = false,
            isCodeIdentifier: Bool = false,
            runs: [LayoutTextBlock.StyledRun]? = nil,
            quad: FloatingQuad? = nil
        ) {
            self.box = box
            self.text = text
            self.bgHex = bgHex
            self.fgHex = fgHex
            self.fontPt = fontPt
            self.visionRect = visionRect
            self.hasVisualCompanion = hasVisualCompanion
            self.clearance = clearance
            self.isBoldLine = isBoldLine
            self.hasBoldLeadIn = hasBoldLeadIn
            self.relativeStroke = relativeStroke
            self.styledText = styledText
            self.isVertical = isVertical
            self.angleDeg = angleDeg
            self.orientedWidthPt = orientedWidthPt
            self.orientedHeightPt = orientedHeightPt
            self.hasLeftIcon = hasLeftIcon
            self.isCodeIdentifier = isCodeIdentifier
            self.runs = runs
            self.quad = quad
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

    public static func isCodeIdentifier(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              trimmed.contains("_") || trimmed.contains("-") else {
            return false
        }
        return trimmed.range(of: #"^[a-z][a-z0-9]*(?:[-_][a-z0-9]+)+$"#, options: .regularExpression) != nil
    }

    public static func isPureMathOrNumeric(_ text: String) -> Bool {
        if isNumericOrSymbolic(text) { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Table cells like "0.310 (Δ=0.506)" or OCR-misread "0.310 (4=0.506)" / "0.310 (A=0.506)"
        if trimmed.range(of: #"^[\d\.\-\+%~≈≤≥<>]+\s*(?:\([Δ∆A4]\s*=\s*[\d\.]+\))?$"#, options: .regularExpression) != nil {
            return true
        }
        // Grid-cell / matrix / slash-separated numeric sequences like "0/1/2", "3/4/5", "6/7/8"
        if trimmed.range(of: #"^[\d\s/\\|,\.\-]+$"#, options: .regularExpression) != nil {
            return true
        }
        // Arrow / subscript / superscript diagram math tokens like "t_1→t_o", "M_{t_0→t_1}", "u_{t_1→t_0}", "m,t_0"
        if trimmed.count <= 24 {
            let hasDiagramArrowOrSubscript = trimmed.contains("→") || trimmed.contains("->")
                || trimmed.contains("←") || trimmed.contains("↔")
                || trimmed.contains("_") || trimmed.contains("^")
            if hasDiagramArrowOrSubscript {
                let words = trimmed.split(whereSeparator: { !$0.isLetter }).map { String($0).lowercased() }
                let hasProseWord = words.contains { $0.count >= 5 }
                if !hasProseWord { return true }
            }
        }
        // Short standalone diagram acronyms / math variables (e.g. "BEV", "3D", "2D", "RGB", "MLP", "CNN", "RoI", "IoU")
        if !trimmed.contains(where: \.isWhitespace) {
            let diagramAcronyms: Set<String> = ["BEV", "3D", "2D", "1D", "RGB", "MLP", "FFN", "CNN", "RNN", "GNN", "ROI", "IOU", "FPS", "LLM", "VLM"]
            if diagramAcronyms.contains(trimmed.uppercased()) {
                return true
            }
            if trimmed == "MeMento"
                || trimmed.range(of: #"^[A-Za-z]+_[A-Za-z0-9]+$"#, options: .regularExpression) != nil
                || trimmed.range(of: #"^MeMento[PTU]$"#, options: .regularExpression) != nil {
                return true
            }
            if isCodeIdentifier(trimmed) { return true }
        }
        // Short pure symbolic equations with no natural-language words
        if trimmed.contains("=") && trimmed.count <= 26 {
            let mathTokens: Set<String> = ["fenc", "jenc", "ptime", "penv", "nsat", "kmax", "rgold", "rchosen", "ee", "xt", "et"]
            let words = trimmed.split(whereSeparator: { !$0.isLetter }).map { String($0).lowercased() }
            let hasProseWord = words.contains { $0.count >= 4 && !mathTokens.contains($0) }
            if !hasProseWord { return true }
        }
        return false
    }

    public static func detectNeedsMathVLM(_ text: String) -> Bool {
        if isPureMathOrNumeric(text) { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let garbledHints = ["Rehosen", "Rchosen", "Rgold", "Kmax", "fenc", "Jenc", "ptime", "penv", "A to Oracle", "4 to Oracle", "ẽ", "embedding 2.", "[R", "|R"]
        if garbledHints.contains(where: { trimmed.contains($0) }) { return true }
        if isFormulaOrFractionLine(trimmed) && trimmed.split(whereSeparator: \.isWhitespace).count >= 4 {
            return true
        }
        return false
    }

    public static func isFormulaOrFractionLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("=") {
            let mathHints = ["∩", "×", "∈", "∑", "{", "}", "|", "_", "^", "+", "−", "nSAT", "EE", "ẽ", "xt =", "et =", "fenc", "Kmax", "Rgold"]
            if mathHints.contains(where: { trimmed.contains($0) }) { return true }
        }
        if trimmed.count <= 24 {
            let lower = trimmed.lowercased()
            if lower.contains("exp(") || lower.contains("log(") || lower.contains("sin(") || lower.contains("cos(") {
                return true
            }
        }
        if trimmed.count <= 18 && !trimmed.contains(".") && !trimmed.contains(":") {
            if trimmed.hasPrefix("|") || trimmed.hasPrefix("[R") || trimmed.hasPrefix("R_") {
                return true
            }
        }
        return false
    }

    public static func startsListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return false }
        if ["•", "◦", "▪", "▫", "‣", "–", "—"].contains(first) { return true }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") { return true }
        if trimmed.range(of: #"^(?:\(\d+\)|\d+\.)\s+"#, options: .regularExpression) != nil {
            return true
        }
        return false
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
                    clearance: $0.clearance,
                    isBoldLine: $0.isBoldLine,
                    hasBoldLeadIn: $0.hasBoldLeadIn,
                    relativeStroke: $0.relativeStroke,
                    styledText: $0.styledText,
                    isVertical: $0.isVertical,
                    angleDeg: $0.angleDeg,
                    orientedWidthPt: $0.orientedWidthPt,
                    orientedHeightPt: $0.orientedHeightPt,
                    hasLeftIcon: $0.hasLeftIcon,
                    isCodeIdentifier: $0.isCodeIdentifier,
                    runs: $0.runs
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

        let initialSorted = readingOrder(cleaned, box: { $0.box })
        let sorted = stitchInlineFragments(initialSorted)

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

        let ordered = readingOrder(clusters, box: { $0.box }, maximumDrift: 24)

        let heights = ordered.flatMap { $0.lines.map(\.box.h) }.sorted()
        let medianH = heights[heights.count / 2]

        let clusterTexts = ordered.map { joinLines($0.lines.map(\.text)) }
        let clusterStyledTexts: [String?] = ordered.map { cluster in
            guard cluster.lines.contains(where: { $0.styledText != nil }) else { return nil }
            let joined = joinLines(cluster.lines.map { $0.styledText ?? $0.text })
            return joined
                .replacingOccurrences(of: "** **", with: " ")
                .replacingOccurrences(of: "**  **", with: " ")
        }
        let clusterAvgHeights = ordered.map { $0.lines.map(\.box.h).reduce(0, +) / max(1, $0.lines.count) }
        var clusterMeasuredPts: [Double?] = ordered.enumerated().map { idx, cluster in
            let pts = cluster.lines.compactMap(\.fontPt).sorted()
            if !pts.isEmpty { return pts[pts.count / 2] }
            if let canvasHeight {
                let hPt = Double(clusterAvgHeights[idx]) / 1000.0 * Double(canvasHeight)
                return min(48.0, max(8.5, hPt * 0.72))
            }
            return nil
        }

        // Prefer wide prose blocks for bodyRefPt so small diagram labels never drag the page baseline down.
        let bodyRefPt: Double? = {
            let wideProse = ordered.indices.filter { idx in
                let c = ordered[idx]
                let t = clusterTexts[idx]
                return c.box.w >= 450
                    && t.count >= 35
                    && !c.lines.allSatisfy(\.isVertical)
                    && !c.lines.contains { abs($0.angleDeg) >= 2.0 }
                    && !isFormulaOrFractionLine(t)
                    && !isNumericOrSymbolic(t)
                    && clusterMeasuredPts[idx] != nil
            }
            var weightedPts: [Double] = []
            let nonNumeric = ordered.indices.filter { !isNumericOrSymbolic(clusterTexts[$0]) && clusterMeasuredPts[$0] != nil }
            let longNonNumeric = nonNumeric.filter { clusterTexts[$0].count >= 16 }
            let chosen = !wideProse.isEmpty ? wideProse : (longNonNumeric.isEmpty ? nonNumeric : longNonNumeric)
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

        // Clamp formula/fraction lines to bodyRefPt so stacked numerators/denominators never inflate them into headings.
        if let bodyRefPt {
            for idx in ordered.indices {
                if isFormulaOrFractionLine(clusterTexts[idx]), let pt = clusterMeasuredPts[idx], pt > bodyRefPt * 1.15 {
                    clusterMeasuredPts[idx] = bodyRefPt
                }
            }
        }

        // Precompute preliminary surface flags to distinguish plain list columns from isolated colored pills.
        let clusterBgs = ordered.map { medianHex($0.lines.compactMap(\.bgHex)) }
        let rawDistinctSurface: [Bool] = ordered.indices.map { idx in
            guard let canvasBgHex, let bgHex = clusterBgs[idx] else { return false }
            return !colorsSimilar(bgHex, canvasBgHex, maxChannelDelta: 40)
        }

        return ordered.enumerated().map { index, cluster in
            let text = clusterTexts[index]
            let styledText = clusterStyledTexts[index]
            let avgLineH = clusterAvgHeights[index]
            let clusterPt = clusterMeasuredPts[index]
            let clusterIsVertical = cluster.lines.allSatisfy { $0.isVertical || abs($0.angleDeg) >= 75 }
            let clusterAngleDeg: Double = {
                if cluster.lines.count == 1 {
                    let a = cluster.lines[0].angleDeg
                    if abs(a) >= 2.0 { return a }
                    return clusterIsVertical ? -90 : 0
                }
                let angles = cluster.lines.map(\.angleDeg).filter { abs($0) >= 2.0 }.sorted()
                if !angles.isEmpty && angles.count == cluster.lines.count {
                    return angles[angles.count / 2]
                }
                return clusterIsVertical ? -90 : 0
            }()
            let clusterOrientedW: Double? = cluster.lines.count == 1 ? cluster.lines[0].orientedWidthPt : nil
            let clusterOrientedH: Double? = cluster.lines.count == 1 ? cluster.lines[0].orientedHeightPt : nil
            let clusterHasLeftIcon = cluster.lines.contains(where: \.hasLeftIcon)
            let clusterIsCodeId = cluster.lines.count == 1 && cluster.lines[0].isCodeIdentifier
            let clusterIsBold = cluster.lines.allSatisfy(\.isBoldLine)
            let relStrokes = cluster.lines.compactMap(\.relativeStroke).sorted()
            let clusterRelStroke: Double? = relStrokes.isEmpty ? nil : relStrokes[relStrokes.count / 2]
            let isFormula = isFormulaOrFractionLine(text)

            let endsWithSentencePunct: Bool = {
                guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
                return [".", "。", "!", "！", "?", "？"].contains(last)
            }()

            let bgHex = clusterBgs[index]
            let fgHex = medianHex(cluster.lines.compactMap(\.fgHex))
            let plainListSiblings = ordered.indices.filter { otherIdx in
                otherIdx != index && !rawDistinctSurface[otherIdx] && abs(ordered[otherIdx].box.x - cluster.box.x) <= 20
            }.count
            let hasDistinctSurface = rawDistinctSurface[index] && plainListSiblings < 2

            let isHeading: Bool
            if clusterIsVertical || isFormula || text.contains("=") {
                isHeading = false
            } else if let clusterPt, let bodyRefPt {
                let largeHeading = cluster.lines.count <= 2 && text.count <= 95 && !endsWithSentencePunct
                    && clusterPt >= max(14.5, bodyRefPt * 1.24)
                    && (clusterIsBold || clusterPt >= max(16.0, bodyRefPt * 1.32))
                let boldSubheading = clusterIsBold && cluster.lines.count == 1 && text.count <= 95
                    && !endsWithSentencePunct && !hasDistinctSurface && !cluster.hasCompanion
                    && clusterPt >= bodyRefPt * 0.94
                isHeading = largeHeading || boldSubheading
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
            let isCentered = !clusterIsVertical && (intraCentered || (cluster.box.w < 700 && abs(cluster.box.midX - 500) <= 35))
            let isRightEdge = !clusterIsVertical && cluster.lines.count == 1 && cluster.box.right >= 880 && cluster.box.w <= 220
            let wordCount = text.split(whereSeparator: \.isWhitespace).count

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
                weight = (clusterIsBold || (clusterRelStroke ?? 0) >= 1.28) ? .bold : .semibold
            } else if hasDistinctSurface && cluster.lines.count == 1 && wordCount <= 3 && cluster.box.w <= 340 {
                role = isSmall ? .badge : .button
                weight = clusterIsBold ? .bold : .medium
            } else if clusterIsBold {
                role = isSmall ? .caption : .body
                weight = ((clusterRelStroke ?? 1.25) >= 1.32) ? .bold : .semibold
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

            let isConcise = abs(clusterAngleDeg) > 4
                || clusterIsVertical
                || role == .badge
                || role == .button
                || clusterHasLeftIcon
                || text.hasSuffix("...")
                || text.hasSuffix("…")
                || (cluster.lines.count <= 2 && cluster.box.w < 420 && (cluster.hasCompanion || text.count < 45))
            let needsMathVLM = detectNeedsMathVLM(text)
            let clusterRuns = cluster.lines.count == 1 ? cluster.lines[0].runs : nil

            return LayoutTextBlock(
                id: "b\(index + 1)",
                box: cluster.box,
                source: text,
                styledSource: styledText,
                translation: text,
                align: align,
                weight: weight,
                role: role,
                lines: cluster.lines.count,
                bgHex: bgHex,
                fgHex: fgHex,
                fontPt: clusterPt,
                clearance: clearance,
                isVertical: clusterIsVertical,
                angleDeg: clusterAngleDeg,
                orientedWidthPt: clusterOrientedW,
                orientedHeightPt: clusterOrientedH,
                hasLeftIcon: clusterHasLeftIcon,
                isCodeIdentifier: clusterIsCodeId,
                concise: isConcise,
                needsMathVLM: needsMathVLM,
                runs: clusterRuns,
                quad: cluster.lines.count == 1 ? cluster.lines[0].quad : nil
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
            // 0. Never merge vertical/tilted text, pure numeric/symbolic cells, list item starts, UI icon rows, truncation lines, bold transitions, or across horizontal dividers.
            if cluster.lastLine.isVertical || line.isVertical { continue }
            if abs(cluster.lastLine.angleDeg) >= 2.0 || abs(line.angleDeg) >= 2.0 || abs(cluster.lastLine.angleDeg - line.angleDeg) > 2.5 { continue }
            if cluster.lastLine.text.hasSuffix("...") || cluster.lastLine.text.hasSuffix("…") { continue }
            let prevTrim = cluster.lastLine.text.trimmingCharacters(in: .whitespaces)
            let curTrim = line.text.trimmingCharacters(in: .whitespaces)
            if line.hasLeftIcon { continue }
            if cluster.lastLine.hasLeftIcon {
                let prevEndsHyphen = prevTrim.hasSuffix("-")
                let curStartsLower = curTrim.first.map { $0.isLowercase || [",", ";", ".", ")"].contains($0) } ?? false
                let prevEndsSentence = prevTrim.last.map { [".", "。", "!", "！", "?", "？"].contains($0) } ?? false
                let wrappedBulletCont = cluster.lines.count == 1
                    && (prevEndsHyphen || curStartsLower || (!prevEndsSentence && cluster.lastLine.box.w >= 460))
                if !wrappedBulletCont { continue }
            }
            if line.isCodeIdentifier || cluster.lastLine.isCodeIdentifier { continue }
            if prevTrim.hasPrefix("# ") != curTrim.hasPrefix("# ") || prevTrim.hasPrefix("// ") != curTrim.hasPrefix("// ") {
                continue
            }
            if isNumericOrSymbolic(cluster.lastLine.text) || isNumericOrSymbolic(line.text) { continue }
            if startsListItem(line.text) { continue }
            if cluster.lastLine.isBoldLine != line.isBoldLine {
                // Allow a bold-lead-in first line (e.g. "• **A standardized evaluation protocol** including normal-")
                // to merge with its regular-weight continuation lines instead of splitting the sentence.
                let prevEndsHyphen = prevTrim.hasSuffix("-")
                let curStartsLower = curTrim.first.map { $0.isLowercase || [",", ";", ".", ")"].contains($0) } ?? false
                let prevEndsSentence = prevTrim.last.map { [".", "。", "!", "！", "?", "？"].contains($0) } ?? false
                let boldLeadContinuation = cluster.lines.count == 1
                    && cluster.lastLine.isBoldLine && !line.isBoldLine
                    && (prevEndsHyphen
                        || curStartsLower
                        || cluster.lastLine.hasBoldLeadIn
                        || (startsListItem(prevTrim) && !prevEndsSentence && cluster.lastLine.box.w >= 340)
                        || (!prevEndsSentence && cluster.lastLine.box.w >= 500))
                if !boldLeadContinuation { continue }
            }
            // Never merge short UI disclosure/metadata headers (e.g. "Worked for 14s >") with body paragraphs.
            let prevIsDisclosure = prevTrim.count <= 40 && (prevTrim.hasSuffix(">") || prevTrim.hasSuffix("›") || prevTrim.hasSuffix("▸") || prevTrim.hasSuffix("▾"))
            let curIsDisclosure = curTrim.count <= 40 && (curTrim.hasSuffix(">") || curTrim.hasSuffix("›") || curTrim.hasSuffix("▸") || curTrim.hasSuffix("▾"))
            if prevIsDisclosure || curIsDisclosure { continue }
            // Never merge distinctly different foreground ink colors (e.g. muted gray header vs black body text).
            if let fgA = cluster.lastLine.fgHex.flatMap(parseHexRGB),
               let fgB = line.fgHex.flatMap(parseHexRGB) {
                let maxChan = max(abs(fgA.r - fgB.r), abs(fgA.g - fgB.g), abs(fgA.b - fgB.b))
                let lumA = 0.299 * Double(fgA.r) + 0.587 * Double(fgA.g) + 0.114 * Double(fgA.b)
                let lumB = 0.299 * Double(fgB.r) + 0.587 * Double(fgB.g) + 0.114 * Double(fgB.b)
                if maxChan > 52 || abs(lumA - lumB) > 45.0 { continue }
            }
            if dividerCheck?(cluster.lastLine, line) == true { continue }

            let prev = cluster.lastLine.box
            let minH = max(1, min(prev.h, line.box.h))
            let maxH = max(prev.h, line.box.h)

            // 0b. Hanging-indent return jump: when a continuation line returns left to start a new paragraph/section.
            if cluster.lastLine.box.x - line.box.x >= 12 { continue }

            // 1. Similar line height & measured point size (relaxed for stacked-fraction formulas & tight-box last lines).
            let eitherIsFormula = isFormulaOrFractionLine(cluster.lastLine.text) || isFormulaOrFractionLine(line.text)
            let sameLeftEdge = abs(cluster.box.x - line.box.x) <= 15
            let maxHLimit = eitherIsFormula
                ? Int(Double(minH) * 2.2) + 4
                : (sameLeftEdge ? Int(Double(minH) * 1.65) + 2 : Int(Double(minH) * 1.38) + 2)
            guard maxH <= maxHLimit else { continue }
            if !eitherIsFormula, let pA = cluster.lastLine.fontPt, let pB = line.fontPt,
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

            // 3b. Bold run-in lead-in header (e.g. "Agent Design.", "Tools.") starts a new paragraph.
            if line.hasBoldLeadIn {
                let prevLast = cluster.lastLine.text.trimmingCharacters(in: .whitespacesAndNewlines).last
                let prevEnded = prevLast.map { [".", "。", ":", "：", "!", "！", "?", "？"].contains($0) } ?? false
                if prevEnded || gap > max(3, Int(Double(maxH) * 0.25)) {
                    continue
                }
            }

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

            // 4. Same column: horizontal overlap plus left-edge or center alignment (allowing bullet hanging indents).
            let horizOverlap = min(cluster.box.right, line.box.right) - max(cluster.box.x, line.box.x)
            guard horizOverlap > 0 else { continue }
            let alignTol = (cluster.hasCompanion || hasCompanion) ? max(26, minH * 2) : max(35, minH * 2)
            let firstX = cluster.lines.first?.box.x ?? cluster.box.x
            let firstHasBulletOrIcon = cluster.lines.first.map { startsListItem($0.text) || $0.hasLeftIcon } ?? false
            let isBulletHangingIndent = firstHasBulletOrIcon
                && line.box.x >= firstX && line.box.x <= firstX + 95
            let isFormulaDenominator = cluster.lastLine.text.contains("=")
                && isFormulaOrFractionLine(line.text)
                && line.text.count <= 16
                && line.box.w <= 200
            let leftAligned = abs(cluster.box.x - line.box.x) <= alignTol || abs(prev.x - line.box.x) <= alignTol || isBulletHangingIndent || isFormulaDenominator
            let centerAligned = abs(cluster.box.midX - line.box.midX) <= alignTol
            guard leftAligned || centerAligned else { continue }

            // 5. Do not merge across different background patches (tighter for single-line UI/table rows to catch hover highlights).
            if let prevBg = cluster.lines.last?.bgHex, let curBg = line.bgHex {
                let bgDelta = (cluster.lines.count == 1 && (cluster.hasCompanion || hasCompanion || line.hasLeftIcon || cluster.lastLine.hasLeftIcon)) ? 10 : 65
                if !colorsSimilar(prevBg, curBg, maxChannelDelta: bgDelta) {
                    continue
                }
            }

            if gap < bestGap {
                bestGap = gap
                bestIndex = index
            }
        }
        return bestIndex
    }

    // Pairwise "same row" comparisons are not transitive. Anchor each row to
    // its first baseline before sorting horizontally, even for staggered columns.
    private static func readingOrder<T>(_ items: [T], box: (T) -> NormalizedBox,
                                        maximumDrift: Int = .max) -> [T] {
        let vertical = items.sorted {
            let a = box($0), b = box($1)
            return (a.y, a.x, a.h, a.w) < (b.y, b.x, b.h, b.w)
        }
        var result: [T] = []
        var start = 0
        while start < vertical.count {
            let anchor = box(vertical[start])
            var end = start + 1
            while end < vertical.count {
                let next = box(vertical[end])
                if next.y - anchor.y > min(maximumDrift, min(anchor.h, next.h) / 2) { break }
                end += 1
            }
            result.append(contentsOf: vertical[start..<end].sorted { box($0).x < box($1).x })
            start = end
        }
        return result
    }

    private static func stitchInlineFragments(_ sorted: [RawLine]) -> [RawLine] {
        guard sorted.count >= 2 else { return sorted }
        var result: [RawLine] = []
        result.reserveCapacity(sorted.count)
        for cur in sorted {
            guard let last = result.last,
                  !last.isVertical, !cur.isVertical,
                  abs(last.angleDeg) < 2.0, abs(cur.angleDeg) < 2.0,
                  !last.hasLeftIcon, !cur.hasLeftIcon,
                  !last.isCodeIdentifier, !cur.isCodeIdentifier,
                  !isNumericOrSymbolic(last.text), !isNumericOrSymbolic(cur.text) else {
                result.append(cur)
                continue
            }
            let fgOk: Bool = {
                if let aHex = last.fgHex, let bHex = cur.fgHex,
                   let a = parseHexRGB(aHex), let b = parseHexRGB(bHex) {
                    let lA = 0.299 * Double(a.r) + 0.587 * Double(a.g) + 0.114 * Double(a.b)
                    let lB = 0.299 * Double(b.r) + 0.587 * Double(b.g) + 0.114 * Double(b.b)
                    return abs(lA - lB) < 40
                }
                return true
            }()
            let minH = max(1, min(last.box.h, cur.box.h))
            let vOverlap = min(last.box.bottom, cur.box.bottom) - max(last.box.y, cur.box.y)
            let hGap = cur.box.x - last.box.right
            let sameRow = Double(vOverlap) / Double(minH) >= 0.55
            let tightGap = hGap >= -minH && hGap <= max(10, Int(Double(minH) * 0.45))
            let bgOk: Bool = {
                if let a = last.bgHex, let b = cur.bgHex { return colorsSimilar(a, b, maxChannelDelta: 45) }
                return true
            }()
            let bothShortHeaders = last.box.w < 160 && cur.box.w < 160 && (last.text.first?.isUppercase ?? false) && (cur.text.first?.isUppercase ?? false) && !last.text.contains("=")
            let firstCur = cur.text.first
            let continuationCue = (firstCur.map { $0.isLowercase || [",", ";", ".", ")"].contains($0) } ?? false)
                || last.text.contains("=") || last.text.contains("+")
                || (last.box.w + cur.box.w >= 450 && hGap <= max(6, Int(Double(minH) * 0.25)))

            if sameRow && tightGap && bgOk && fgOk && !bothShortHeaders && continuationCue {
                let noSpace = firstCur.map { [",", ";", ".", ")"].contains($0) } ?? false
                let sep = noSpace ? "" : " "
                var merged = last
                merged.box = last.box.union(cur.box)
                merged.text = last.text + sep + cur.text
                if last.styledText != nil || cur.styledText != nil {
                    merged.styledText = (last.styledText ?? last.text) + sep + (cur.styledText ?? cur.text)
                }
                if let p1 = last.fontPt, let p2 = cur.fontPt {
                    merged.fontPt = min(p1, p2)
                }
                if let c1 = last.clearance, let c2 = cur.clearance {
                    merged.clearance = c1.union(c2)
                }
                result[result.count - 1] = merged
            } else {
                result.append(cur)
            }
        }
        return result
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
        public let angleDeg: Double
        public let useCallout: Bool
        public let degradeReason: String?
        public let keepOriginalVisual: Bool
        public let refittedLines: [String]?
        public let calloutFrame: CGRect?

        public var id: String { block.id }

        public init(
            block: LayoutTextBlock,
            frame: CGRect,
            eraseFrame: CGRect,
            fontSize: CGFloat,
            lineSpacing: CGFloat,
            tracking: CGFloat,
            centerVertically: Bool,
            angleDeg: Double = 0,
            useCallout: Bool = false,
            degradeReason: String? = nil,
            keepOriginalVisual: Bool = false,
            refittedLines: [String]? = nil,
            calloutFrame: CGRect? = nil
        ) {
            self.block = block
            self.frame = frame
            self.eraseFrame = eraseFrame
            self.fontSize = fontSize
            self.lineSpacing = lineSpacing
            self.tracking = tracking
            self.centerVertically = centerVertically
            self.angleDeg = angleDeg
            self.useCallout = useCallout
            self.degradeReason = degradeReason
            self.keepOriginalVisual = keepOriginalVisual
            self.refittedLines = refittedLines
            self.calloutFrame = calloutFrame
        }
    }

    public static func isCleanDocumentPage(_ document: RegionTranslationDocument, canvasSize: CGSize) -> Bool {
        // Whole-page reflow switching is prohibited; always solve per-block in-place.
        return false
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
            block.isVertical
                ? rect.width / CGFloat(max(1, block.lines))
                : rect.height / CGFloat(max(1, block.lines))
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
            var angleDeg: Double
            var customEraseFrame: CGRect?
        }

        var working: [MutableSolve] = []
        working.reserveCapacity(harmonizedBlocks.count)

        for (index, block) in harmonizedBlocks.enumerated() {
            let orig = baseFrames[index]
            let clear = clearRects[index]
            let lineCount = max(1, block.lines)
            let floorPt: CGFloat = rawSizes[index] < 10.5 ? 7.5 : 10.0
            var fontSize = min(34, max(floorPt, clusteredSizes[index]))
            let latinToCJK = isLatinToCJK(source: block.source, translation: block.translation)
            if latinToCJK && lineCount >= 2 && block.role == .body && abs(block.angleDeg) < 2.0 && !block.isVertical {
                // CJK glyphs fill ~92% of the em-square vs ~70% for Latin serif/sans,
                // so a mild optical normalization keeps dense Chinese paragraphs crisp and balanced.
                fontSize = max(floorPt, ((fontSize * 0.91) * 2).rounded() / 2.0)
            }

            let effectiveAngle = abs(block.angleDeg) >= 2.0 ? block.angleDeg : (block.isVertical ? -90.0 : 0.0)
            if abs(effectiveAngle) > 4 {
                let trueW = CGFloat(block.orientedWidthPt ?? (block.isVertical ? Double(orig.height) : Double(orig.width)))
                let trueH = CGFloat(block.orientedHeightPt ?? (block.isVertical ? Double(orig.width) : Double(orig.height)))
                var oFont = block.fontPt.map { min(34.0, max(7.5, CGFloat($0))) } ?? min(fontSize, max(7.5, trueH * 0.72))
                let textEm = max(1, estimatedEmLength(block.translation))
                let isVert = abs(effectiveAngle) >= 75

                let runLen: CGFloat
                if isVert {
                    let maxRun = max(trueW, canvasSize.height - 6)
                    let maxRunFont = max(7.5, maxRun / (textEm * 1.08))
                    oFont = min(oFont, maxRunFont)
                    runLen = min(maxRun, max(trueW, ceil(textEm * oFont * 1.08) + 4))
                } else {
                    let maxRunW = max(trueW * 1.32, trueW + 18)
                    let neededRunW = ceil(textEm * oFont * 1.05) + 4
                    if neededRunW > maxRunW {
                        oFont = max(7.0, oFont * (maxRunW / neededRunW))
                    }
                    runLen = max(trueW, min(maxRunW, ceil(textEm * oFont * 1.05) + 4))
                }
                let crossLen = max(trueH, ceil(oFont * (isVert ? 1.32 : 1.28)))
                let frame = CGRect(
                    x: orig.midX - runLen / 2,
                    y: orig.midY - crossLen / 2,
                    width: runLen,
                    height: crossLen
                )
                let erase = CGRect(
                    x: orig.midX - (trueW + 2) / 2,
                    y: orig.midY - (trueH + 1.5) / 2,
                    width: trueW + 2,
                    height: trueH + 1.5
                )
                working.append(MutableSolve(
                    block: block,
                    frame: frame,
                    minBoundX: frame.minX,
                    maxBoundX: frame.maxX,
                    minBoundY: frame.minY,
                    maxBoundY: frame.maxY,
                    fontSize: oFont,
                    lineSpacing: 0,
                    tracking: 0,
                    centerVertically: true,
                    pillPad: 2,
                    angleDeg: effectiveAngle,
                    customEraseFrame: erase
                ))
                continue
            }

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

            let minBoundX = block.hasLeftIcon
                ? orig.minX
                : min(orig.minX, max(rawMinX, clear?.minX ?? 4))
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

            let origLinePitch = orig.height / CGFloat(max(1, lineCount))
            let minLineHeight = ceil(fontSize * (latinToCJK ? 1.24 : 1.34))
            var h: CGFloat
            var y: CGFloat
            var lineSpacing: CGFloat = lineCount > 1
                ? min(4.5, max(1.2, origLinePitch - fontSize * 1.18))
                : 0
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
                    let capacity = max(1.0, (w - pillPad) * h / 1.26)
                    let neededArea = max(1.0, textEm * 1.02) * fontSize * fontSize
                    if neededArea > capacity {
                        let ratio = sqrt(capacity / neededArea)
                        fontSize = max(9.0, fontSize * max(0.70, ratio))
                        h = min(availDownH, max(orig.height, ceil(fontSize * 1.28) * CGFloat(lineCount)))
                    }
                } else if estLines < CGFloat(lineCount) && !sameRowNeighbors.contains(where: { $0.height >= orig.height * 0.5 }) {
                    // Denser prose translation: keep spacing natural and matched to original line pitch
                    // instead of over-stretching lines apart in dense documents.
                    let densityRatio = estLines / CGFloat(lineCount)
                    tracking = min(0.45, max(0.0, (1.0 - densityRatio) * 0.9))
                    let wrappedWithTracking = max(1.0, ceil((textEm * fontSize) / max(1.0, w - pillPad - tracking * 4)))
                    let wrappedLines = min(CGFloat(lineCount), max(estLines, wrappedWithTracking))
                    let baseGlyphHeight = wrappedLines * fontSize * 1.18
                    let spareVertical = max(0, orig.height - baseGlyphHeight)
                    if wrappedLines > 1 {
                        let naturalPitchSpacing = max(1.5, origLinePitch - fontSize * 1.16)
                        let balancedSpacing = spareVertical / (wrappedLines - 1)
                        lineSpacing = min(6.0, max(1.5, min(balancedSpacing, naturalPitchSpacing + 1.5)))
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
                pillPad: pillPad,
                angleDeg: 0,
                customEraseFrame: nil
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
            if abs(working[i].angleDeg) >= 2.0 { continue }
            for j in working.indices where j > i {
                if abs(working[j].angleDeg) >= 2.0 { continue }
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

        // Build final solved blocks with system-font Core Text measurement, single-line expansion, callout fallback, and formula preservation.
        var initialSolved: [SolvedBlock] = working.indices.map { idx in
            var item = working[idx]
            let orig = baseFrames[idx]
            let clear = clearRects[idx]
            let origFont = clusteredSizes[idx]
            let plainText = LayoutTextBlock.plainCopyText(item.block.translation)
            let isFormula = item.block.needsMathVLM
                || RegionBlockMerger.isFormulaOrFractionLine(item.block.source)
                || RegionBlockMerger.isPureMathOrNumeric(item.block.source)

            func systemCTFont(_ size: CGFloat) -> CTFont {
                CTFontCreateUIFontForLanguage(.system, max(7.5, size), nil)
                    ?? CTFontCreateWithName("HelveticaNeue" as CFString, max(7.5, size), nil)
            }

            func measureSingleLineWidth(_ text: String, size: CGFloat) -> CGFloat {
                let ctFont = systemCTFont(size)
                let attr = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: ctFont])
                let ctLine = CTLineCreateWithAttributedString(attr)
                return CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            }

            // Expand single-line horizontal blocks into available whitespace before ever degrading to a callout.
            if !isFormula && item.block.lines == 1 && !item.block.isVertical && abs(item.angleDeg) < 2.0 && !plainText.isEmpty {
                var neededW = measureSingleLineWidth(plainText, size: item.fontSize) + item.pillPad + 4
                if neededW > item.frame.width {
                    var maxAllowedRight = canvasSize.width - 4.0
                    var minAllowedLeft = max(4.0, item.frame.minX)
                    if let clear {
                        maxAllowedRight = min(maxAllowedRight, max(item.frame.maxX, clear.maxX))
                        minAllowedLeft = max(minAllowedLeft, min(item.frame.minX, clear.minX))
                    }
                    if item.block.hasLeftIcon {
                        minAllowedLeft = max(minAllowedLeft, orig.minX)
                    }
                    for otherIdx in baseFrames.indices where otherIdx != idx {
                        let other = working[otherIdx].frame
                        if other.minY < item.frame.maxY - 2 && other.maxY > item.frame.minY + 2 {
                            if other.minX >= item.frame.maxX - 2 {
                                maxAllowedRight = min(maxAllowedRight, max(item.frame.maxX, other.minX - 3.0))
                            } else if other.maxX <= item.frame.minX + 2 {
                                minAllowedLeft = max(minAllowedLeft, min(item.frame.minX, other.maxX + 3.0))
                            }
                        }
                    }
                    let growRight = max(0, maxAllowedRight - item.frame.maxX)
                    if growRight > 1 {
                        let add = min(growRight, neededW - item.frame.width)
                        item.frame.size.width += add
                    }
                    if item.frame.width < neededW && item.block.align != .leading {
                        let growLeft = max(0, item.frame.minX - minAllowedLeft)
                        if growLeft > 1 {
                            let add = min(growLeft, neededW - item.frame.width)
                            item.frame.origin.x -= add
                            item.frame.size.width += add
                        }
                    }
                    // Allow mild readable scaling down to 0.78x (min 8.5pt) before falling back to callout.
                    if neededW > item.frame.width * 1.04 {
                        let targetScale = max(0.78, (item.frame.width * 1.02) / max(1, neededW))
                        let candidateFont = max(8.5, ((item.fontSize * targetScale) * 2).rounded() / 2.0)
                        if candidateFont < item.fontSize {
                            item.fontSize = candidateFont
                            neededW = measureSingleLineWidth(plainText, size: item.fontSize) + item.pillPad + 4
                        }
                    }
                }
            }

            let scaleRatio = origFont > 0 ? (item.fontSize / origFont) : 1.0
            let ctFont = systemCTFont(item.fontSize)
            let attr = NSAttributedString(string: plainText, attributes: [kCTFontAttributeName as NSAttributedString.Key: ctFont])
            let framesetter = CTFramesetterCreateWithAttributedString(attr)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: max(12, item.frame.width), height: 4000),
                nil
            )
            let singleLineWidth = measureSingleLineWidth(plainText, size: item.fontSize)
            let isProseParagraph = item.block.lines >= 2 && item.block.role == .body && abs(item.angleDeg) < 2.0 && !item.block.isVertical
            let isWideHorizontalText = !item.block.isVertical && abs(item.angleDeg) < 2.0
                && (orig.width >= canvasSize.width * 0.36 || orig.width >= 180.0 || item.block.role == .heading)

            if (isProseParagraph || isWideHorizontalText) && (measured.height > item.frame.height + 2 || (item.block.lines == 1 && singleLineWidth > item.frame.width * 1.04)) {
                // Keep prose and wide lines cleanly in-place (never turn dense text into flying callout bubbles):
                // grow height into available vertical clearance below before gently tightening font size.
                var maxAllowedBottom = canvasSize.height - 4
                if let clear {
                    maxAllowedBottom = min(maxAllowedBottom, max(item.frame.maxY, clear.maxY))
                }
                for otherIdx in working.indices where otherIdx != idx {
                    let other = working[otherIdx].frame
                    if other.minX < item.frame.maxX - 2 && other.maxX > item.frame.minX + 2 && other.minY >= item.frame.maxY - 2 {
                        maxAllowedBottom = min(maxAllowedBottom, max(item.frame.maxY, other.minY - 3.0))
                    }
                }
                let availH = max(item.frame.height, maxAllowedBottom - item.frame.minY)
                if measured.height > item.frame.height + 1 && availH > item.frame.height + 1 {
                    item.frame.size.height = min(availH, ceil(measured.height) + 2)
                }
                // Re-measure if still tight and shrink font cleanly to fit inside item.frame
                let updatedAttr = NSAttributedString(string: plainText, attributes: [kCTFontAttributeName as NSAttributedString.Key: systemCTFont(item.fontSize)])
                let updatedFS = CTFramesetterCreateWithAttributedString(updatedAttr)
                let updatedMeasured = CTFramesetterSuggestFrameSizeWithConstraints(
                    updatedFS, CFRange(location: 0, length: 0), nil,
                    CGSize(width: max(12, item.frame.width), height: 4000), nil
                )
                if updatedMeasured.height > item.frame.height + 2 {
                    item.lineSpacing = max(0.5, item.lineSpacing * 0.5)
                    let shrink = max(0.68, sqrt(item.frame.height / max(1, updatedMeasured.height)))
                    item.fontSize = max(8.5, ((item.fontSize * shrink) * 2).rounded() / 2.0)
                    item.centerVertically = false
                }
            }
            let singleLineOverflow = item.block.lines == 1 && !isWideHorizontalText && !item.block.isVertical && abs(item.angleDeg) < 2.0
                && singleLineWidth > item.frame.width * 1.18 + 4
            let overflowsHeight = item.block.lines >= 2 && !isProseParagraph && !isWideHorizontalText && abs(item.angleDeg) < 2.0 && !item.block.isVertical
                && measured.height > item.frame.height * 1.25 + 6
            let belowScaleFloor = abs(item.angleDeg) < 2.0 && !isProseParagraph && !isWideHorizontalText && scaleRatio < 0.72 && !plainText.isEmpty && plainText != item.block.source
            let useCallout = !isFormula && !isProseParagraph && !isWideHorizontalText && (belowScaleFloor || overflowsHeight || singleLineOverflow)
            let degradeReason: String? = useCallout
                ? (belowScaleFloor ? "scale<72%" : (singleLineOverflow ? "width-overflow" : "overflow"))
                : nil

            var refitted: [String]? = nil
            if item.block.lines >= 2 && !useCallout && abs(item.angleDeg) < 2.0 {
                let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(12, item.frame.width), height: 4000), transform: nil)
                let frameRef = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
                if let ctLines = CTFrameGetLines(frameRef) as? [CTLine], ctLines.count > 1 {
                    let ns = plainText as NSString
                    refitted = ctLines.map { line in
                        let r = CTLineGetStringRange(line)
                        return ns.substring(with: NSRange(location: r.location, length: r.length))
                            .trimmingCharacters(in: .whitespaces)
                    }.filter { !$0.isEmpty }
                }
            }

            if abs(item.angleDeg) >= 2.0, let customErase = item.customEraseFrame {
                return SolvedBlock(
                    block: item.block,
                    frame: item.frame,
                    eraseFrame: customErase,
                    fontSize: item.fontSize,
                    lineSpacing: item.lineSpacing,
                    tracking: item.tracking,
                    centerVertically: item.centerVertically,
                    angleDeg: item.angleDeg,
                    useCallout: useCallout,
                    degradeReason: degradeReason,
                    keepOriginalVisual: isFormula,
                    refittedLines: refitted
                )
            }

            let leftPad: CGFloat = item.block.hasLeftIcon ? 0.5 : 2.5
            let rightPad: CGFloat = 2.5
            var erase = CGRect(
                x: orig.minX - leftPad,
                y: orig.minY - 2.0,
                width: orig.width + leftPad + rightPad,
                height: orig.height + 4.0
            ).union(item.frame.insetBy(dx: item.block.hasLeftIcon ? 0.0 : -1.5, dy: -1.5))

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
                if abs(working[otherIdx].angleDeg) >= 2.0 { continue }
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
                centerVertically: item.centerVertically,
                angleDeg: item.angleDeg,
                useCallout: useCallout,
                degradeReason: degradeReason,
                keepOriginalVisual: isFormula,
                refittedLines: refitted
            )
        }

        // Dedicated 2D non-overlapping callout placement pass.
        var placedCallouts: [CGRect] = []
        let calloutFont = CTFontCreateUIFontForLanguage(.system, 11.0, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, 11.0, nil)
        let calloutMargin: CGFloat = 4.0

        for idx in initialSolved.indices where initialSolved[idx].useCallout {
            let solved = initialSolved[idx]
            let anchor = solved.frame
            let text = LayoutTextBlock.plainCopyText(solved.block.translation)
            let maxTextW = min(180.0, max(60.0, canvasSize.width - calloutMargin * 2 - 16.0))
            let attr = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: calloutFont])
            let fs = CTFramesetterCreateWithAttributedString(attr)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                fs, CFRange(location: 0, length: 0), nil,
                CGSize(width: maxTextW, height: 60.0), nil
            )
            let badgeW = min(canvasSize.width - calloutMargin * 2, max(36.0, ceil(measured.width) + 16.0))
            let badgeH = min(canvasSize.height - calloutMargin * 2, max(22.0, min(54.0, ceil(measured.height)) + 10.0))

            func clampBadge(_ x: CGFloat, _ y: CGFloat) -> CGRect {
                let cx = max(calloutMargin, min(canvasSize.width - badgeW - calloutMargin, x))
                let cy = max(calloutMargin, min(canvasSize.height - badgeH - calloutMargin, y))
                return CGRect(x: cx, y: cy, width: badgeW, height: badgeH)
            }

            var candidates: [CGRect] = [
                clampBadge(anchor.minX, anchor.maxY + 4),
                clampBadge(anchor.minX, anchor.minY - badgeH - 4),
                clampBadge(anchor.maxX + 6, anchor.midY - badgeH / 2),
                clampBadge(anchor.minX - badgeW - 6, anchor.midY - badgeH / 2)
            ]
            // Generate vertical & horizontal nudge candidates so stacked right-edge callouts never collide.
            for step in 1...8 {
                let dy = CGFloat(step) * (badgeH + 4)
                let dx = CGFloat(step) * (badgeW * 0.55 + 6)
                candidates.append(clampBadge(anchor.minX, anchor.maxY + 4 + dy))
                candidates.append(clampBadge(anchor.minX, anchor.minY - badgeH - 4 - dy))
                candidates.append(clampBadge(anchor.minX - dx, anchor.maxY + 4))
                candidates.append(clampBadge(anchor.minX - dx, anchor.minY - badgeH - 4))
            }

            var bestRect = candidates[0]
            var bestScore = Double.infinity
            var bestContentOverlapArea: CGFloat = .infinity
            for cand in candidates {
                var calloutOverlapArea: CGFloat = 0
                for placed in placedCallouts {
                    let inter = cand.intersection(placed.insetBy(dx: -2, dy: -2))
                    if !inter.isNull { calloutOverlapArea += inter.width * inter.height }
                }
                var contentOverlapArea: CGFloat = 0
                for otherIdx in initialSolved.indices where otherIdx != idx {
                    let otherFrame = initialSolved[otherIdx].frame
                    let inter = cand.intersection(otherFrame)
                    if !inter.isNull { contentOverlapArea += inter.width * inter.height }
                }
                let dist = hypot(cand.midX - anchor.midX, cand.midY - anchor.midY)
                let score = Double(calloutOverlapArea) * 1_000_000.0 + Double(contentOverlapArea) * 20.0 + Double(dist)
                if score < bestScore {
                    bestScore = score
                    bestRect = cand
                    bestContentOverlapArea = contentOverlapArea
                }
            }
            // If every callout candidate would cover another block's readable text in a dense layout,
            // keep this block cleanly in-place instead of floating a colliding callout bubble over text.
            if bestContentOverlapArea > badgeW * badgeH * 0.25 {
                let compactFont = max(8.0, ((solved.fontSize * 0.80) * 2).rounded() / 2.0)
                initialSolved[idx] = SolvedBlock(
                    block: solved.block,
                    frame: solved.frame,
                    eraseFrame: solved.eraseFrame,
                    fontSize: compactFont,
                    lineSpacing: min(solved.lineSpacing, 1.0),
                    tracking: min(solved.tracking, 0.0),
                    centerVertically: solved.centerVertically,
                    angleDeg: solved.angleDeg,
                    useCallout: false,
                    degradeReason: nil,
                    keepOriginalVisual: solved.keepOriginalVisual,
                    refittedLines: solved.refittedLines,
                    calloutFrame: nil
                )
                continue
            }
            placedCallouts.append(bestRect)
            initialSolved[idx] = SolvedBlock(
                block: solved.block,
                frame: solved.frame,
                eraseFrame: solved.eraseFrame,
                fontSize: solved.fontSize,
                lineSpacing: solved.lineSpacing,
                tracking: solved.tracking,
                centerVertically: solved.centerVertically,
                angleDeg: solved.angleDeg,
                useCallout: solved.useCallout,
                degradeReason: solved.degradeReason,
                keepOriginalVisual: solved.keepOriginalVisual,
                refittedLines: solved.refittedLines,
                calloutFrame: bestRect
            )
        }
        return initialSolved
    }

    private static func solveCleanDocumentReflow(
        blocks: [LayoutTextBlock],
        baseFrames: [CGRect],
        clusteredSizes: [CGFloat],
        canvasSize: CGSize
    ) -> [SolvedBlock] {
        var order = blocks.indices.sorted { baseFrames[$0].minY < baseFrames[$1].minY }
        var start = 0
        while start < order.count {
            let y = baseFrames[order[start]].minY
            var end = start + 1
            while end < order.count && baseFrames[order[end]].minY - y <= 2 { end += 1 }
            order[start..<end].sort { baseFrames[$0].minX < baseFrames[$1].minX }
            start = end
        }
        let fullErase = CGRect(origin: .zero, size: canvasSize)

        func layout(scale: CGFloat) -> (items: [(idx: Int, frame: CGRect, fontSize: CGFloat, lineSpacing: CGFloat)], maxY: CGFloat, minTotalH: CGFloat) {
            var items: [(idx: Int, frame: CGRect, fontSize: CGFloat, lineSpacing: CGFloat)] = []
            items.reserveCapacity(order.count)
            var prevMaxY: CGFloat = 0
            var prevRole: LayoutTextBlock.BlockRole?
            var minTotalH: CGFloat = 6

            for (pos, idx) in order.enumerated() {
                let block = blocks[idx]
                if block.box.w <= 150 && RegionBlockMerger.isFormulaOrFractionLine(block.source),
                   pos > 0, RegionMathParser.containsFraction(blocks[order[pos - 1]].translation) {
                    continue
                }
                let orig = baseFrames[idx]
                let fontSize = max(8.5, (clusteredSizes[idx] * scale * 2).rounded() / 2.0)
                let x = max(8.0, min(canvasSize.width - 40, orig.minX))
                let w = max(32.0, min(canvasSize.width - x - 8.0, max(orig.width, canvasSize.width - x - 14.0)))
                let lineSpacing: CGFloat = (block.role == .heading) ? 2.5 : max(3.0, fontSize * 0.28) * scale
                let charsPerLine = max(4.0, (w - 4.0) / max(1.0, fontSize))
                let estLines = max(1.0, ceil((estimatedEmLength(block.translation) * 1.04) / charsPerLine))
                let fractionExtra = RegionMathParser.containsFraction(block.translation) ? (fontSize * 0.95) : 0
                let neededH = ceil(estLines * fontSize * 1.24 + max(0, estLines - 1) * lineSpacing + fractionExtra) + 2.0

                let paraGap: CGFloat = (pos == 0) ? 0 : ((prevRole == .heading) ? max(6.0, fontSize * 0.50) : max(4.5, fontSize * 0.38)) * scale
                let y = (pos == 0) ? max(6.0, orig.minY) : max(orig.minY, prevMaxY + paraGap)
                prevMaxY = y + neededH
                minTotalH += (pos == 0 ? 0 : paraGap) + neededH
                prevRole = block.role
                items.append((idx, CGRect(x: x, y: y, width: w, height: neededH), fontSize, lineSpacing))
            }
            return (items, prevMaxY, minTotalH)
        }

        var pass = layout(scale: 1.0)
        if pass.maxY > canvasSize.height - 6 {
            // 1. First compact spare inter-paragraph whitespace toward tight paraGaps before shrinking font size.
            var compacted: [(idx: Int, frame: CGRect, fontSize: CGFloat, lineSpacing: CGFloat)] = []
            var cursorY: CGFloat = min(6.0, pass.items.first?.frame.minY ?? 6.0)
            var prevRole: LayoutTextBlock.BlockRole?
            for (pos, item) in pass.items.enumerated() {
                let gap: CGFloat = (pos == 0) ? 0 : (prevRole == .heading ? max(5.0, item.fontSize * 0.42) : max(3.5, item.fontSize * 0.30))
                let y = (pos == 0) ? cursorY : cursorY + gap
                var f = item.frame
                f.origin.y = y
                compacted.append((item.idx, f, item.fontSize, item.lineSpacing))
                cursorY = f.maxY
                prevRole = blocks[item.idx].role
            }
            if cursorY <= canvasSize.height - 6 {
                pass = (compacted, cursorY, pass.minTotalH)
            } else {
                // 2. Uniform proportional scale across all blocks so body font sizes stay 100% identical.
                let ratio = max(0.76, (canvasSize.height - 10.0) / max(1.0, pass.minTotalH))
                let scaled = layout(scale: ratio)
                if scaled.maxY > canvasSize.height - 6 {
                    var tight: [(idx: Int, frame: CGRect, fontSize: CGFloat, lineSpacing: CGFloat)] = []
                    var cy: CGFloat = 4.0
                    for (pos, item) in scaled.items.enumerated() {
                        let y = (pos == 0) ? cy : cy + 3.0
                        var f = item.frame
                        f.origin.y = y
                        tight.append((item.idx, f, item.fontSize, item.lineSpacing))
                        cy = f.maxY
                    }
                    pass = (tight, cy, scaled.minTotalH)
                } else {
                    pass = scaled
                }
            }
        }

        var solvedByIdx = [Int: SolvedBlock](minimumCapacity: blocks.count)
        for item in pass.items {
            let block = blocks[item.idx]
            solvedByIdx[item.idx] = SolvedBlock(
                block: block,
                frame: clamped(item.frame, within: canvasSize),
                eraseFrame: fullErase,
                fontSize: item.fontSize,
                lineSpacing: item.lineSpacing,
                tracking: 0,
                centerVertically: false
            )
        }
        return blocks.indices.compactMap { solvedByIdx[$0] }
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
        let plain = LayoutTextBlock.plainCopyText(text)
        var total: CGFloat = 0
        for scalar in plain.unicodeScalars {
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

    private static func isLatinToCJK(source: String, translation: String) -> Bool {
        var cjkInTrans = false
        for s in translation.unicodeScalars {
            let v = s.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x3040...0x30FF).contains(v) {
                cjkInTrans = true
                break
            }
        }
        guard cjkInTrans else { return false }
        var asciiLetters = 0
        for s in source.unicodeScalars {
            let v = s.value
            if (0x4E00...0x9FFF).contains(v) { return false }
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                asciiLetters += 1
            }
        }
        return asciiLetters >= 4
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
                    source: "Drag to select any region on your screen. SpotTrans maps each block back to its original 1:1 position.",
                    translation: "拖动框选屏幕上的任意区域。SpotTrans 会将每个文本块近乎 1:1 还原到原图对应位置。",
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
