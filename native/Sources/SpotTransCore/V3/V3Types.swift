import CoreGraphics
import Foundation

// MARK: - Color & Geometry Primitives

public struct V3RGB: Codable, Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(clampedR r: Double, g: Double, b: Double) {
        self.r = UInt8(max(0, min(255, Int(r.rounded()))))
        self.g = UInt8(max(0, min(255, Int(g.rounded()))))
        self.b = UInt8(max(0, min(255, Int(b.rounded()))))
    }

    public init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let val = Int(cleaned, radix: 16) else { return nil }
        self.r = UInt8((val >> 16) & 0xFF)
        self.g = UInt8((val >> 8) & 0xFF)
        self.b = UInt8(val & 0xFF)
    }

    public var hex: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public var luminance: Double {
        0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
    }

    private static let srgbLinearLUT: [Double] = (0..<256).map { i in
        let u = Double(i) / 255.0
        return u <= 0.04045 ? (u / 12.92) : pow((u + 0.055) / 1.055, 2.4)
    }

    public func toLab() -> V3Lab {
        let rl = Self.srgbLinearLUT[Int(r)]
        let gl = Self.srgbLinearLUT[Int(g)]
        let bl = Self.srgbLinearLUT[Int(b)]
        let x = (0.4124564 * rl + 0.3575761 * gl + 0.1804375 * bl) / 0.95047
        let y = (0.2126729 * rl + 0.7151522 * gl + 0.0721750 * bl) / 1.00000
        let z = (0.0193339 * rl + 0.1191920 * gl + 0.9503041 * bl) / 1.08883
        @inline(__always) func f(_ t: Double) -> Double {
            t > 0.008856 ? cbrt(t) : (7.787 * t + 16.0 / 116.0)
        }
        let fx = f(x), fy = f(y), fz = f(z)
        return V3Lab(l: 116.0 * fy - 16.0, a: 500.0 * (fx - fy), b: 200.0 * (fy - fz))
    }
}

public struct V3Lab: Codable, Equatable, Sendable {
    public var l: Double
    public var a: Double
    public var b: Double

    public init(l: Double, a: Double, b: Double) {
        self.l = l
        self.a = a
        self.b = b
    }

    public func deltaE(to other: V3Lab) -> Double {
        let dl = l - other.l
        let da = a - other.a
        let db = b - other.b
        return sqrt(dl * dl + da * da + db * db)
    }
}

public struct Plane2D: Codable, Equatable, Sendable {
    public var r0: Double
    public var rx: Double
    public var ry: Double
    public var g0: Double
    public var gx: Double
    public var gy: Double
    public var b0: Double
    public var bx: Double
    public var by: Double

    public init(
        r0: Double, rx: Double, ry: Double,
        g0: Double, gx: Double, gy: Double,
        b0: Double, bx: Double, by: Double
    ) {
        self.r0 = r0; self.rx = rx; self.ry = ry
        self.g0 = g0; self.gx = gx; self.gy = gy
        self.b0 = b0; self.bx = bx; self.by = by
    }

    public func sample(x: Double, y: Double) -> V3RGB {
        V3RGB(
            clampedR: r0 + rx * x + ry * y,
            g: g0 + gx * x + gy * y,
            b: b0 + bx * x + by * y
        )
    }
}

// MARK: - Core Enums & Style Types

public enum BackgroundKind: Codable, Equatable, Sendable {
    case flat(V3RGB)
    case gradient(Plane2D)
    case textured

    public var label: String {
        switch self {
        case .flat: return "flat"
        case .gradient: return "gradient"
        case .textured: return "textured"
        }
    }
}

public enum AnchorEdge: String, Codable, Equatable, Sendable {
    case leading
    case center
    case trailing
}

public enum LayoutMode: Codable, Equatable, Sendable {
    case flow
    case anchor(AnchorEdge)

    public var isFlow: Bool {
        if case .flow = self { return true }
        return false
    }

    public var anchorEdge: AnchorEdge {
        switch self {
        case .flow: return .leading
        case .anchor(let edge): return edge
        }
    }
}

public enum Degradation: String, Codable, Equatable, Sendable {
    case none
    case hoverCard
}

public enum FontFamilyClass: String, Codable, Equatable, Hashable, Sendable {
    case sans
    case serif
    case mono
}

public struct V3Highlight: Codable, Equatable, Hashable, Sendable {
    public var color: V3RGB
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var verticalPadding: Double

    public init(
        color: V3RGB,
        cornerRadius: Double = 3.0,
        horizontalPadding: Double = 3.0,
        verticalPadding: Double = 1.0
    ) {
        self.color = color
        self.cornerRadius = cornerRadius
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }
}

public struct V3TextStyle: Codable, Equatable, Hashable, Sendable {
    public var fontPt: Double
    public var weight: LayoutTextBlock.FontWeight
    public var ink: V3RGB
    public var family: FontFamilyClass
    public var highlight: V3Highlight?
    public var scriptLevel: Int
    public var isItalic: Bool

    public init(
        fontPt: Double,
        weight: LayoutTextBlock.FontWeight = .regular,
        ink: V3RGB = V3RGB(r: 24, g: 24, b: 27),
        family: FontFamilyClass = .sans,
        highlight: V3Highlight? = nil,
        scriptLevel: Int = 0,
        isItalic: Bool = false
    ) {
        self.fontPt = fontPt
        self.weight = weight
        self.ink = ink
        self.family = family
        self.highlight = highlight
        self.scriptLevel = scriptLevel
        self.isItalic = isItalic
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fontPt = try c.decode(Double.self, forKey: .fontPt)
        self.weight = try c.decode(LayoutTextBlock.FontWeight.self, forKey: .weight)
        self.ink = try c.decode(V3RGB.self, forKey: .ink)
        self.family = try c.decode(FontFamilyClass.self, forKey: .family)
        self.highlight = try c.decodeIfPresent(V3Highlight.self, forKey: .highlight)
        self.scriptLevel = try c.decodeIfPresent(Int.self, forKey: .scriptLevel) ?? 0
        self.isItalic = try c.decodeIfPresent(Bool.self, forKey: .isItalic) ?? false
    }
}

public struct V3StyleRun: Codable, Equatable, Sendable {
    public var id: String          // "s1", "s2", ...
    public var utf16Location: Int
    public var utf16Length: Int
    public var text: String
    public var style: V3TextStyle
    public var isCode: Bool
    public var isMath: Bool

    public init(
        id: String,
        utf16Location: Int,
        utf16Length: Int,
        text: String,
        style: V3TextStyle,
        isCode: Bool = false,
        isMath: Bool = false
    ) {
        self.id = id
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.text = text
        self.style = style
        self.isCode = isCode
        self.isMath = isMath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.utf16Location = try c.decode(Int.self, forKey: .utf16Location)
        self.utf16Length = try c.decode(Int.self, forKey: .utf16Length)
        self.text = try c.decode(String.self, forKey: .text)
        self.style = try c.decode(V3TextStyle.self, forKey: .style)
        self.isCode = try c.decodeIfPresent(Bool.self, forKey: .isCode) ?? false
        self.isMath = try c.decodeIfPresent(Bool.self, forKey: .isMath) ?? false
    }
}

public struct V3Atom: Identifiable, Codable, Equatable, Sendable {
    public var id: String          // "A0", "A1", ...
    public var placeholder: String // "⟦A0⟧"
    public var sourceHint: String
    public var widthPt: Double
    public var heightPt: Double
    public var baselineOffsetPt: Double
    public var quad: Quad

    public init(
        id: String,
        sourceHint: String,
        widthPt: Double,
        heightPt: Double,
        baselineOffsetPt: Double = 0,
        quad: Quad
    ) {
        self.id = id
        self.placeholder = "⟦\(id)⟧"
        self.sourceHint = sourceHint
        self.widthPt = max(2.0, widthPt)
        self.heightPt = max(2.0, heightPt)
        self.baselineOffsetPt = baselineOffsetPt
        self.quad = quad
    }
}

// MARK: - RegionMask (Point-Space Binary Mask)

/// Point-space binary region mask backed by a grid (default maxEdge = 800).
public struct V3RegionMask: Codable, Equatable, Sendable {
    public static let defaultMaxEdge: Int = 800

    public let width: Int
    public let height: Int
    public let canvasSize: CGSize
    public var data: [UInt8] // 0 or 1

    public init(width: Int, height: Int, canvasSize: CGSize, data: [UInt8]? = nil) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.canvasSize = canvasSize
        let count = self.width * self.height
        if let data, data.count == count {
            self.data = data
        } else {
            self.data = [UInt8](repeating: 0, count: count)
        }
    }

    public init(canvasSize: CGSize, maxEdge: Int = V3RegionMask.defaultMaxEdge, filledRects: [CGRect] = []) {
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        let scale = min(1.0, Double(maxEdge) / max(cw, ch))
        let w = max(1, Int((cw * scale).rounded()))
        let h = max(1, Int((ch * scale).rounded()))
        self.init(width: w, height: h, canvasSize: canvasSize)
        for rect in filledRects {
            fill(rectPt: rect, value: 1)
        }
    }

    public var scaleX: Double { Double(width) / max(1.0, Double(canvasSize.width)) }
    public var scaleY: Double { Double(height) / max(1.0, Double(canvasSize.height)) }

    public mutating func fill(rectPt: CGRect, value: UInt8) {
        let x0 = max(0, Int(floor(Double(rectPt.minX) * scaleX)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * scaleY)))
        let x1 = min(width - 1, Int(ceil(Double(rectPt.maxX) * scaleX)) - 1)
        let y1 = min(height - 1, Int(ceil(Double(rectPt.maxY) * scaleY)) - 1)
        guard x1 >= x0, y1 >= y0 else { return }
        for y in y0...y1 {
            let row = y * width
            for x in x0...x1 {
                data[row + x] = value
            }
        }
    }

    public func resampled(width targetW: Int, height targetH: Int) -> V3RegionMask {
        if width == targetW && height == targetH { return self }
        var out = [UInt8](repeating: 0, count: max(1, targetW * targetH))
        for y in 0..<targetH {
            let sy = min(height - 1, max(0, Int((Double(y) + 0.5) / Double(targetH) * Double(height))))
            let sRow = sy * width
            let dRow = y * targetW
            for x in 0..<targetW {
                let sx = min(width - 1, max(0, Int((Double(x) + 0.5) / Double(targetW) * Double(width))))
                out[dRow + x] = data[sRow + sx]
            }
        }
        return V3RegionMask(width: targetW, height: targetH, canvasSize: canvasSize, data: out)
    }

    public func intersects(_ other: V3RegionMask) -> Bool {
        let rhs = (width == other.width && height == other.height) ? other : other.resampled(width: width, height: height)
        for i in data.indices where data[i] != 0 && rhs.data[i] != 0 {
            return true
        }
        return false
    }

    public func subtracting(_ other: V3RegionMask) -> V3RegionMask {
        let rhs = (width == other.width && height == other.height) ? other : other.resampled(width: width, height: height)
        var out = data
        for i in out.indices where rhs.data[i] != 0 {
            out[i] = 0
        }
        return V3RegionMask(width: width, height: height, canvasSize: canvasSize, data: out)
    }

    public func intersecting(_ other: V3RegionMask) -> V3RegionMask {
        let rhs = (width == other.width && height == other.height) ? other : other.resampled(width: width, height: height)
        var out = [UInt8](repeating: 0, count: data.count)
        for i in out.indices where data[i] != 0 && rhs.data[i] != 0 {
            out[i] = 1
        }
        return V3RegionMask(width: width, height: height, canvasSize: canvasSize, data: out)
    }

    public func dilated(byPixels r: Int) -> V3RegionMask {
        guard r > 0 else { return self }
        var cur = data
        for _ in 0..<r {
            let prev = cur
            for y in 0..<height {
                let row = y * width
                for x in 0..<width where prev[row + x] == 0 {
                    let hit = (x > 0 && prev[row + x - 1] != 0)
                        || (x + 1 < width && prev[row + x + 1] != 0)
                        || (y > 0 && prev[(y - 1) * width + x] != 0)
                        || (y + 1 < height && prev[(y + 1) * width + x] != 0)
                    if hit { cur[row + x] = 1 }
                }
            }
        }
        return V3RegionMask(width: width, height: height, canvasSize: canvasSize, data: cur)
    }

    /// Returns contiguous horizontal spans (minXPt, maxXPt) available across [minYPt, maxYPt].
    public func availableSpans(minYPt: Double, maxYPt: Double) -> [(minX: Double, maxX: Double)] {
        let y0 = max(0, Int(floor(minYPt * scaleY)))
        let y1 = min(height - 1, Int(ceil(maxYPt * scaleY)) - 1)
        guard y1 >= y0 else { return [] }
        var spans: [(minX: Double, maxX: Double)] = []
        var runStart: Int? = nil
        for x in 0..<width {
            var allInside = true
            for y in y0...y1 where data[y * width + x] == 0 {
                allInside = false
                break
            }
            if allInside {
                if runStart == nil { runStart = x }
            } else if let s = runStart {
                spans.append((Double(s) / scaleX, Double(x) / scaleX))
                runStart = nil
            }
        }
        if let s = runStart {
            spans.append((Double(s) / scaleX, Double(width) / scaleX))
        }
        return spans
    }

    public var boundingRectPt: CGRect {
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where data[row + x] != 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return .zero }
        return CGRect(
            x: Double(minX) / scaleX,
            y: Double(minY) / scaleY,
            width: Double(maxX - minX + 1) / scaleX,
            height: Double(maxY - minY + 1) / scaleY
        )
    }

    /// Exports compact horizontal-run rectangles in canvas points for territory validation.
    public func toRectsPt() -> [CGRect] {
        var runsPerRow: [[(Int, Int)]] = []
        runsPerRow.reserveCapacity(height)
        for y in 0..<height {
            let row = y * width
            var runs: [(Int, Int)] = []
            var start: Int? = nil
            for x in 0..<width {
                if data[row + x] != 0 {
                    if start == nil { start = x }
                } else if let s = start {
                    runs.append((s, x))
                    start = nil
                }
            }
            if let s = start { runs.append((s, width)) }
            runsPerRow.append(runs)
        }
        // Merge identical consecutive rows
        var rects: [CGRect] = []
        var active: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
        for y in 0..<height {
            let runs = runsPerRow[y]
            var nextActive: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
            for r in runs {
                if let idx = active.firstIndex(where: { $0.x0 == r.0 && $0.x1 == r.1 }) {
                    var item = active.remove(at: idx)
                    item.y1 = y + 1
                    nextActive.append(item)
                } else {
                    nextActive.append((r.0, r.1, y, y + 1))
                }
            }
            for finished in active {
                rects.append(CGRect(
                    x: Double(finished.x0) / scaleX,
                    y: Double(finished.y0) / scaleY,
                    width: Double(finished.x1 - finished.x0) / scaleX,
                    height: Double(finished.y1 - finished.y0) / scaleY
                ))
            }
            active = nextActive
        }
        for finished in active {
            rects.append(CGRect(
                x: Double(finished.x0) / scaleX,
                y: Double(finished.y0) / scaleY,
                width: Double(finished.x1 - finished.x0) / scaleX,
                height: Double(finished.y1 - finished.y0) / scaleY
            ))
        }
        return rects
    }
}

// MARK: - Solved Layout & Scene Structures

public struct V3HighlightFragment: Codable, Equatable, Sendable {
    public var rectPt: CGRect
    public var highlight: V3Highlight

    public init(rectPt: CGRect, highlight: V3Highlight) {
        self.rectPt = rectPt
        self.highlight = highlight
    }
}

public struct V3AtomPlacement: Codable, Equatable, Sendable {
    public var atomID: String
    public var framePt: CGRect

    public init(atomID: String, framePt: CGRect) {
        self.atomID = atomID
        self.framePt = framePt
    }
}

public struct V3SolvedRunSlice: Codable, Equatable, Sendable {
    public var utf16Location: Int
    public var utf16Length: Int
    public var style: V3TextStyle
    public var isCode: Bool
    public var isMath: Bool

    public init(utf16Location: Int, utf16Length: Int, style: V3TextStyle, isCode: Bool, isMath: Bool = false) {
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.style = style
        self.isCode = isCode
        self.isMath = isMath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.utf16Location = try c.decode(Int.self, forKey: .utf16Location)
        self.utf16Length = try c.decode(Int.self, forKey: .utf16Length)
        self.style = try c.decode(V3TextStyle.self, forKey: .style)
        self.isCode = try c.decodeIfPresent(Bool.self, forKey: .isCode) ?? false
        self.isMath = try c.decodeIfPresent(Bool.self, forKey: .isMath) ?? false
    }
}

public struct V3SolvedLine: Codable, Equatable, Sendable {
    public var text: String
    public var baselineOriginPt: CGPoint
    public var framePt: CGRect
    public var ascentPt: Double
    public var descentPt: Double
    public var slices: [V3SolvedRunSlice]
    public var highlights: [V3HighlightFragment]
    public var atoms: [V3AtomPlacement]

    public init(
        text: String,
        baselineOriginPt: CGPoint,
        framePt: CGRect,
        ascentPt: Double,
        descentPt: Double,
        slices: [V3SolvedRunSlice] = [],
        highlights: [V3HighlightFragment] = [],
        atoms: [V3AtomPlacement] = []
    ) {
        self.text = text
        self.baselineOriginPt = baselineOriginPt
        self.framePt = framePt
        self.ascentPt = ascentPt
        self.descentPt = descentPt
        self.slices = slices
        self.highlights = highlights
        self.atoms = atoms
    }
}

public struct V3SolvedLayout: Codable, Equatable, Sendable {
    public var fontPt: Double
    public var lineSpacingPt: Double
    public var canvasFramePt: CGRect
    public var angleDeg: Double
    public var lines: [V3SolvedLine]

    public init(
        fontPt: Double,
        lineSpacingPt: Double,
        canvasFramePt: CGRect,
        angleDeg: Double = 0,
        lines: [V3SolvedLine]
    ) {
        self.fontPt = fontPt
        self.lineSpacingPt = lineSpacingPt
        self.canvasFramePt = canvasFramePt
        self.angleDeg = angleDeg
        self.lines = lines
    }
}

public struct V3Container: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case page
        case panel
        case column
        case card
        case table
        case tableCell
        case plotArea
        case bubble
    }

    public var id: String
    public var parentID: String?
    public var kind: Kind
    public var boundsPt: CGRect
    public var estimatedBg: V3RGB

    public init(id: String, parentID: String? = nil, kind: Kind, boundsPt: CGRect, estimatedBg: V3RGB) {
        self.id = id
        self.parentID = parentID
        self.kind = kind
        self.boundsPt = boundsPt
        self.estimatedBg = estimatedBg
    }
}

public struct V3Unit: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var containerID: String
    public var quad: Quad
    public var mode: LayoutMode
    public var background: BackgroundKind
    public var styleGroupID: String
    public var source: String
    public var sourceRuns: [V3StyleRun]
    public var atoms: [V3Atom]
    public var territory: V3RegionMask
    public var translation: String?
    public var translatedRuns: [V3StyleRun]?
    public var solved: V3SolvedLayout?
    public var degradation: Degradation
    public var isTranslatable: Bool
    public var lineHeightPt: Double
    public var modeReason: String
    public var maxCharBudget: Int?
    public var sourceCoverRectsPt: [CGRect]
    public var extraReplaceableRectsPt: [CGRect]
    public var isUIControl: Bool
    public var overflowPillBg: V3RGB?

    public init(
        id: String,
        containerID: String,
        quad: Quad,
        mode: LayoutMode,
        background: BackgroundKind,
        styleGroupID: String,
        source: String,
        sourceRuns: [V3StyleRun] = [],
        atoms: [V3Atom] = [],
        territory: V3RegionMask,
        translation: String? = nil,
        translatedRuns: [V3StyleRun]? = nil,
        solved: V3SolvedLayout? = nil,
        degradation: Degradation = .none,
        isTranslatable: Bool = true,
        lineHeightPt: Double = 14.0,
        modeReason: String = "",
        maxCharBudget: Int? = nil,
        sourceCoverRectsPt: [CGRect] = [],
        extraReplaceableRectsPt: [CGRect] = [],
        isUIControl: Bool = false,
        overflowPillBg: V3RGB? = nil
    ) {
        self.id = id
        self.containerID = containerID
        self.quad = quad
        self.mode = mode
        self.background = background
        self.styleGroupID = styleGroupID
        self.source = source
        self.sourceRuns = sourceRuns
        self.atoms = atoms
        self.territory = territory
        self.translation = translation
        self.translatedRuns = translatedRuns
        self.solved = solved
        self.degradation = degradation
        self.isTranslatable = isTranslatable
        self.lineHeightPt = lineHeightPt
        self.modeReason = modeReason
        self.maxCharBudget = maxCharBudget
        self.sourceCoverRectsPt = sourceCoverRectsPt
        self.extraReplaceableRectsPt = extraReplaceableRectsPt
        self.isUIControl = isUIControl
        self.overflowPillBg = overflowPillBg
    }
}

public enum V3FallbackPolicy: String, Codable, Equatable, Sendable {
    /// Production/live-app mode: never leave translatable text untranslated;
    /// rescue failing or textured units via relaxed scale, outward overflow, and solid pill fill.
    case overflowAndPillFill
    /// Strict benchmark mode: degrade unsolvable or textured units to hoverCard.
    case hoverCard
}

public struct V3StyleGroup: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var style: V3TextStyle
    public var scale: Double
    public var memberIDs: [String]

    public init(id: String, style: V3TextStyle, scale: Double = 1.0, memberIDs: [String]) {
        self.id = id
        self.style = style
        self.scale = scale
        self.memberIDs = memberIDs
    }

    public var minScaleFloor: Double {
        guard style.fontPt > 0 else { return 0.80 }
        return min(1.0, max(0.80, 9.0 / style.fontPt))
    }
}

public struct V3Scene: Codable, Equatable, Sendable {
    public var canvasSize: CGSize
    public var containers: [V3Container]
    public var units: [V3Unit]
    public var styleGroups: [V3StyleGroup]
    public var obstacleMask: V3RegionMask?
    public var coverableMask: V3RegionMask?
    public var localPrepMs: Int

    public init(
        canvasSize: CGSize,
        containers: [V3Container] = [],
        units: [V3Unit] = [],
        styleGroups: [V3StyleGroup] = [],
        obstacleMask: V3RegionMask? = nil,
        coverableMask: V3RegionMask? = nil,
        localPrepMs: Int = 0
    ) {
        self.canvasSize = canvasSize
        self.containers = containers
        self.units = units
        self.styleGroups = styleGroups
        self.obstacleMask = obstacleMask
        self.coverableMask = coverableMask
        self.localPrepMs = localPrepMs
    }
}

public struct V3RenderAssets: @unchecked Sendable {
    public var renderedOverlayImage: CGImage
    public var debugOverlayImage: CGImage?
    public var atomCutouts: [String: CGImage]

    public init(
        renderedOverlayImage: CGImage,
        debugOverlayImage: CGImage? = nil,
        atomCutouts: [String: CGImage] = [:]
    ) {
        self.renderedOverlayImage = renderedOverlayImage
        self.debugOverlayImage = debugOverlayImage
        self.atomCutouts = atomCutouts
    }
}
