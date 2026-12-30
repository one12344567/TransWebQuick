import CoreGraphics
import Foundation

// MARK: - Engine & Provider Modes

public enum EngineMode: String, CaseIterable, Codable, Sendable {
    case v3 = "v3"
    case v2 = "v2"
    case legacy = "legacy"
}

public enum TranslationProviderMode: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case appleTranslation = "apple_trans"
    case appleFoundation = "apple_fm"
    case online = "online"
}

// MARK: - Planar Homography & Oriented Quad

/// 3x3 row-major planar homography matrix `[m00, m01, m02, m10, m11, m12, m20, m21, m22]`.
public struct Homography3x3: Codable, Equatable, Sendable {
    public var m00: Double
    public var m01: Double
    public var m02: Double
    public var m10: Double
    public var m11: Double
    public var m12: Double
    public var m20: Double
    public var m21: Double
    public var m22: Double

    public static let identity = Homography3x3(
        m00: 1, m01: 0, m02: 0,
        m10: 0, m11: 1, m12: 0,
        m20: 0, m21: 0, m22: 1
    )

    public init(
        m00: Double, m01: Double, m02: Double,
        m10: Double, m11: Double, m12: Double,
        m20: Double, m21: Double, m22: Double
    ) {
        self.m00 = m00; self.m01 = m01; self.m02 = m02
        self.m10 = m10; self.m11 = m11; self.m12 = m12
        self.m20 = m20; self.m21 = m21; self.m22 = m22
    }

    public var isAffine: Bool {
        abs(m20) < 1e-9 && abs(m21) < 1e-9 && abs(m22 - 1.0) < 1e-9
    }

    public func apply(to point: CGPoint) -> CGPoint {
        let x = Double(point.x)
        let y = Double(point.y)
        let w = m20 * x + m21 * y + m22
        guard abs(w) > 1e-12 else { return point }
        return CGPoint(
            x: (m00 * x + m01 * y + m02) / w,
            y: (m10 * x + m11 * y + m12) / w
        )
    }

    public func inverted() -> Homography3x3? {
        let c00 = m11 * m22 - m12 * m21
        let c01 = -(m10 * m22 - m12 * m20)
        let c02 = m10 * m21 - m11 * m20

        let c10 = -(m01 * m22 - m02 * m21)
        let c11 = m00 * m22 - m02 * m20
        let c12 = -(m00 * m21 - m01 * m20)

        let c20 = m01 * m12 - m02 * m11
        let c21 = -(m00 * m12 - m02 * m10)
        let c22 = m00 * m11 - m01 * m10

        let det = m00 * c00 + m01 * c01 + m02 * c02
        guard abs(det) > 1e-14 else { return nil }

        // Transpose of cofactor matrix divided by det, normalized so inv.m22 == 1 when non-zero.
        let rawM22 = c22 / det
        let norm = abs(rawM22) > 1e-9 ? rawM22 : 1.0
        let scale = 1.0 / (det * norm)
        return Homography3x3(
            m00: c00 * scale, m01: c10 * scale, m02: c20 * scale,
            m10: c01 * scale, m11: c11 * scale, m12: c21 * scale,
            m20: c02 * scale, m21: c12 * scale, m22: c22 * scale
        )
    }

    public func concatenating(_ rhs: Homography3x3) -> Homography3x3 {
        Homography3x3(
            m00: m00 * rhs.m00 + m01 * rhs.m10 + m02 * rhs.m20,
            m01: m00 * rhs.m01 + m01 * rhs.m11 + m02 * rhs.m21,
            m02: m00 * rhs.m02 + m01 * rhs.m12 + m02 * rhs.m22,
            m10: m10 * rhs.m00 + m11 * rhs.m10 + m12 * rhs.m20,
            m11: m10 * rhs.m01 + m11 * rhs.m11 + m12 * rhs.m21,
            m12: m10 * rhs.m02 + m11 * rhs.m12 + m12 * rhs.m22,
            m20: m20 * rhs.m00 + m21 * rhs.m10 + m22 * rhs.m20,
            m21: m20 * rhs.m01 + m21 * rhs.m11 + m22 * rhs.m21,
            m22: m20 * rhs.m02 + m21 * rhs.m12 + m22 * rhs.m22
        )
    }
}

/// Top-left normalized (0...1) oriented 4-corner quad.
public struct Quad: Codable, Equatable, Sendable {
    public var tl: CGPoint
    public var tr: CGPoint
    public var bl: CGPoint
    public var br: CGPoint

    public init(tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint) {
        self.tl = tl
        self.tr = tr
        self.bl = bl
        self.br = br
    }

    public init(topLeftRect rect: CGRect) {
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = clamped.isNull ? CGRect(x: 0, y: 0, width: 0.001, height: 0.001) : clamped
        self.tl = CGPoint(x: r.minX, y: r.minY)
        self.tr = CGPoint(x: r.maxX, y: r.minY)
        self.bl = CGPoint(x: r.minX, y: r.maxY)
        self.br = CGPoint(x: r.maxX, y: r.maxY)
    }

    /// Converts Vision bottom-left normalized (0...1) corners into top-left normalized (0...1) corners.
    public static func fromVision(tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint) -> Quad {
        Quad(
            tl: CGPoint(x: tl.x, y: 1.0 - tl.y),
            tr: CGPoint(x: tr.x, y: 1.0 - tr.y),
            bl: CGPoint(x: bl.x, y: 1.0 - bl.y),
            br: CGPoint(x: br.x, y: 1.0 - br.y)
        )
    }

    public static func fromVisionRect(_ rect: CGRect) -> Quad {
        let topLeft = CGRect(x: rect.minX, y: 1.0 - rect.maxY, width: rect.width, height: rect.height)
        return Quad(topLeftRect: topLeft)
    }

    public var boundingRect: CGRect {
        let minX = min(tl.x, tr.x, bl.x, br.x)
        let maxX = max(tl.x, tr.x, bl.x, br.x)
        let minY = min(tl.y, tr.y, bl.y, br.y)
        let maxY = max(tl.y, tr.y, bl.y, br.y)
        return CGRect(x: minX, y: minY, width: max(1e-5, maxX - minX), height: max(1e-5, maxY - minY))
    }

    public var center: CGPoint {
        CGPoint(
            x: (tl.x + tr.x + bl.x + br.x) * 0.25,
            y: (tl.y + tr.y + bl.y + br.y) * 0.25
        )
    }

    public func cornersInPoints(for canvasSize: CGSize) -> (tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint) {
        let w = Double(canvasSize.width)
        let h = Double(canvasSize.height)
        return (
            tl: CGPoint(x: Double(tl.x) * w, y: Double(tl.y) * h),
            tr: CGPoint(x: Double(tr.x) * w, y: Double(tr.y) * h),
            bl: CGPoint(x: Double(bl.x) * w, y: Double(bl.y) * h),
            br: CGPoint(x: Double(br.x) * w, y: Double(br.y) * h)
        )
    }

    public func boundingRectPt(in canvasSize: CGSize) -> CGRect {
        let r = boundingRect
        return CGRect(
            x: r.minX * canvasSize.width,
            y: r.minY * canvasSize.height,
            width: r.width * canvasSize.width,
            height: r.height * canvasSize.height
        )
    }

    public func widthPt(in canvasSize: CGSize) -> Double {
        let c = cornersInPoints(for: canvasSize)
        let top = hypot(Double(c.tr.x - c.tl.x), Double(c.tr.y - c.tl.y))
        let bot = hypot(Double(c.br.x - c.bl.x), Double(c.br.y - c.bl.y))
        return max(1.0, (top + bot) * 0.5)
    }

    public func heightPt(in canvasSize: CGSize) -> Double {
        let c = cornersInPoints(for: canvasSize)
        let left = hypot(Double(c.bl.x - c.tl.x), Double(c.bl.y - c.tl.y))
        let right = hypot(Double(c.br.x - c.tr.x), Double(c.br.y - c.tr.y))
        return max(1.0, (left + right) * 0.5)
    }

    public func angleDeg(in canvasSize: CGSize) -> Double {
        let c = cornersInPoints(for: canvasSize)
        let dx = Double(c.tr.x - c.tl.x)
        let dy = Double(c.tr.y - c.tl.y)
        return atan2(dy, dx) * 180.0 / .pi
    }

    /// Computes planar homography mapping canvas point coordinates (this quad's corners)
    /// into rectified axis-aligned local coordinates `[0, widthPt] x [0, heightPt]`.
    public func homographyMatrix(forCanvasSize canvasSize: CGSize) -> Homography3x3 {
        let c = cornersInPoints(for: canvasSize)
        let w = widthPt(in: canvasSize)
        let h = heightPt(in: canvasSize)
        let src = [c.tl, c.tr, c.br, c.bl]
        let dst = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: w, y: 0),
            CGPoint(x: w, y: h),
            CGPoint(x: 0, y: h)
        ]
        return HomographySolver.solveHomography(src: src, dst: dst) ?? .identity
    }

    public func toNormalizedBox() -> NormalizedBox {
        let r = boundingRect
        return NormalizedBox(
            x: Int((r.minX * 1000.0).rounded()),
            y: Int((r.minY * 1000.0).rounded()),
            w: Int((r.width * 1000.0).rounded()),
            h: Int((r.height * 1000.0).rounded())
        )
    }

    public func toFloatingQuad(confidence: Double = 1.0, imageWidth: Int? = nil, imageHeight: Int? = nil) -> FloatingQuad {
        FloatingQuad(
            tl: tl,
            tr: tr,
            bl: bl,
            br: br,
            baselineOrigin: bl,
            confidence: confidence,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
    }

    /// Computes an oriented enclosing quad across multiple segments using their mean orientation.
    public static func enclosing(_ quads: [Quad], in canvasSize: CGSize) -> Quad {
        guard let first = quads.first else {
            return Quad(topLeftRect: .zero)
        }
        if quads.count == 1 { return first }
        let angle = first.angleDeg(in: canvasSize)
        if quads.allSatisfy({ abs($0.angleDeg(in: canvasSize) - angle) <= 2.5 }) && abs(angle) >= 2.0 {
            let rad = angle * .pi / 180.0
            let ux = cos(rad), uy = sin(rad)
            let vx = -sin(rad), vy = cos(rad)
            let w = max(1.0, Double(canvasSize.width))
            let h = max(1.0, Double(canvasSize.height))
            var minU = Double.infinity, maxU = -Double.infinity
            var minV = Double.infinity, maxV = -Double.infinity
            for q in quads {
                for pt in [q.tl, q.tr, q.bl, q.br] {
                    let px = Double(pt.x) * w
                    let py = Double(pt.y) * h
                    let u = px * ux + py * uy
                    let v = px * vx + py * vy
                    minU = min(minU, u); maxU = max(maxU, u)
                    minV = min(minV, v); maxV = max(maxV, v)
                }
            }
            func toNorm(_ u: Double, _ v: Double) -> CGPoint {
                let px = u * ux + v * vx
                let py = u * uy + v * vy
                return CGPoint(x: px / w, y: py / h)
            }
            return Quad(
                tl: toNorm(minU, minV),
                tr: toNorm(maxU, minV),
                bl: toNorm(minU, maxV),
                br: toNorm(maxU, maxV)
            )
        }

        var rect = first.boundingRect
        for q in quads.dropFirst() {
            rect = rect.union(q.boundingRect)
        }
        return Quad(topLeftRect: rect)
    }
}

// MARK: - Core SceneIR Types

public struct TableCoord: Codable, Equatable, Hashable, Sendable {
    public var tableID: String
    public var row: Int
    public var col: Int
    public var rowSpan: Int
    public var colSpan: Int

    public init(tableID: String, row: Int, col: Int, rowSpan: Int = 1, colSpan: Int = 1) {
        self.tableID = tableID
        self.row = row
        self.col = col
        self.rowSpan = max(1, rowSpan)
        self.colSpan = max(1, colSpan)
    }
}

public struct WordSegment: Identifiable, Codable, Equatable, Sendable {
    public let id: String                  // "s1", "s2", ...
    public var quad: Quad
    public var text: String
    public var confidence: Double
    public var fontPt: Double
    public var fgHex: String
    public var bgHex: String
    public var strokePx: Double?
    public var isBold: Bool
    public var isVertical: Bool
    public var angleDeg: Double
    public var isCurvedOrWordArt: Bool
    public var isCodeIdentifier: Bool
    public var isStandaloneFormula: Bool
    public var containerID: String?
    public var tableCell: TableCoord?

    public init(
        id: String,
        quad: Quad,
        text: String,
        confidence: Double = 1.0,
        fontPt: Double = 12.0,
        fgHex: String = "#18181B",
        bgHex: String = "#FFFFFF",
        strokePx: Double? = nil,
        isBold: Bool = false,
        isVertical: Bool = false,
        angleDeg: Double = 0.0,
        isCurvedOrWordArt: Bool = false,
        isCodeIdentifier: Bool = false,
        isStandaloneFormula: Bool = false,
        containerID: String? = nil,
        tableCell: TableCoord? = nil
    ) {
        self.id = id
        self.quad = quad
        self.text = text
        self.confidence = confidence
        self.fontPt = fontPt
        self.fgHex = fgHex
        self.bgHex = bgHex
        self.strokePx = strokePx
        self.isBold = isBold
        self.isVertical = isVertical
        self.angleDeg = angleDeg
        self.isCurvedOrWordArt = isCurvedOrWordArt
        self.isCodeIdentifier = isCodeIdentifier
        self.isStandaloneFormula = isStandaloneFormula
        self.containerID = containerID
        self.tableCell = tableCell
    }
}

public struct CandidateEdge: Codable, Equatable, Sendable {
    public let a: String
    public let b: String
    public let weight: Double
    public let reason: String

    public init(a: String, b: String, weight: Double, reason: String) {
        self.a = a
        self.b = b
        self.weight = weight
        self.reason = reason
    }
}

public struct Atom: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case inlineMath
        case icon
        case keycap
    }

    public let id: String                  // "A0", "A1", ... -> placeholder "⟦A0⟧"
    public let kind: Kind
    public let quad: Quad
    public let sourceHint: String
    public let baselineOffsetPt: Double    // Positive raises atom above text baseline
    public let advanceWidthPt: Double
    public let heightPt: Double
    public let isAmbiguous: Bool

    public init(
        id: String,
        kind: Kind,
        quad: Quad,
        sourceHint: String,
        baselineOffsetPt: Double,
        advanceWidthPt: Double,
        heightPt: Double,
        isAmbiguous: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.quad = quad
        self.sourceHint = sourceHint
        self.baselineOffsetPt = baselineOffsetPt
        self.advanceWidthPt = advanceWidthPt
        self.heightPt = heightPt
        self.isAmbiguous = isAmbiguous
    }

    public var placeholder: String { "⟦\(id)⟧" }
}

public enum LocalBackgroundModel: Codable, Equatable, Sendable {
    case solid(r: UInt8, g: UInt8, b: UInt8)
    case linearGradient2D(
        r0: Double, rx: Double, ry: Double,
        g0: Double, gx: Double, gy: Double,
        b0: Double, bx: Double, by: Double
    )
    case textured

    public var approximateHex: String? {
        switch self {
        case .solid(let r, let g, let b):
            return String(format: "#%02X%02X%02X", r, g, b)
        case .linearGradient2D(let r0, _, _, let g0, _, _, let b0, _, _):
            let r = max(0, min(255, Int(r0.rounded())))
            let g = max(0, min(255, Int(g0.rounded())))
            let b = max(0, min(255, Int(b0.rounded())))
            return String(format: "#%02X%02X%02X", r, g, b)
        case .textured:
            return nil
        }
    }
}

public enum DegradationMode: String, Codable, Equatable, Sendable {
    case inPlace
    case elasticCanvas
    case lens
    case preserveOriginal
}

public struct StyleGroup: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var unitIDs: [String]
    public var baseFontPt: Double
    public var resolvedScale: Double
    public var fgHex: String
    public var weight: LayoutTextBlock.FontWeight

    public init(
        id: String,
        unitIDs: [String],
        baseFontPt: Double,
        resolvedScale: Double = 1.0,
        fgHex: String = "#18181B",
        weight: LayoutTextBlock.FontWeight = .regular
    ) {
        self.id = id
        self.unitIDs = unitIDs
        self.baseFontPt = baseFontPt
        self.resolvedScale = resolvedScale
        self.fgHex = fgHex
        self.weight = weight
    }

    public var minScaleFloor: Double {
        guard baseFontPt > 0 else { return 0.80 }
        return min(1.0, max(0.80, 9.0 / baseFontPt))
    }
}

public struct SolvedAtomPlacement: Codable, Equatable, Sendable {
    public var atomID: String
    public var frameInLocalPt: CGRect
    public var baselineOffsetPt: Double

    public init(atomID: String, frameInLocalPt: CGRect, baselineOffsetPt: Double) {
        self.atomID = atomID
        self.frameInLocalPt = frameInLocalPt
        self.baselineOffsetPt = baselineOffsetPt
    }
}

public struct SolvedLineRun: Codable, Equatable, Sendable {
    public var utf16Start: Int
    public var utf16Length: Int
    public var text: String
    public var originPt: CGPoint
    public var boundsPt: CGRect
    public var ascentPt: Double
    public var descentPt: Double
    public var atomPlacements: [SolvedAtomPlacement]

    public init(
        utf16Start: Int,
        utf16Length: Int,
        text: String,
        originPt: CGPoint,
        boundsPt: CGRect,
        ascentPt: Double,
        descentPt: Double,
        atomPlacements: [SolvedAtomPlacement] = []
    ) {
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.text = text
        self.originPt = originPt
        self.boundsPt = boundsPt
        self.ascentPt = ascentPt
        self.descentPt = descentPt
        self.atomPlacements = atomPlacements
    }
}

public struct SolvedUnitLayout: Codable, Equatable, Sendable {
    public var localBoundsPt: CGRect
    public var canvasFramePt: CGRect
    public var fontPt: Double
    public var lineSpacingPt: Double
    public var lines: [SolvedLineRun]

    public init(
        localBoundsPt: CGRect,
        canvasFramePt: CGRect,
        fontPt: Double,
        lineSpacingPt: Double,
        lines: [SolvedLineRun]
    ) {
        self.localBoundsPt = localBoundsPt
        self.canvasFramePt = canvasFramePt
        self.fontPt = fontPt
        self.lineSpacingPt = lineSpacingPt
        self.lines = lines
    }
}

public struct LayoutUnit: Identifiable, Codable, Equatable, Sendable {
    public let id: String                  // "u1", "u2", ...
    public var groupID: String
    public var segmentIDs: [String]
    public var quad: Quad
    public var source: String
    public var styledSource: String?
    public var translation: String?
    public var atoms: [Atom]
    public var styleGroupID: String
    public var align: LayoutTextBlock.TextAlign
    public var alignConfidence: Double
    public var role: LayoutTextBlock.BlockRole
    public var fgHex: String
    public var bgModel: LocalBackgroundModel
    public var isStandaloneFormulaOrCode: Bool
    public var isCurvedOrWordArt: Bool
    public var isProse: Bool
    public var isTableCell: Bool
    public var containerID: String?
    public var degradation: DegradationMode
    public var resolvedFontPt: Double
    public var resolvedScale: Double
    public var erasureResidual: Double
    public var solvedLayout: SolvedUnitLayout?
    public var verified: Bool

    public init(
        id: String,
        groupID: String,
        segmentIDs: [String],
        quad: Quad,
        source: String,
        styledSource: String? = nil,
        translation: String? = nil,
        atoms: [Atom] = [],
        styleGroupID: String,
        align: LayoutTextBlock.TextAlign = .leading,
        alignConfidence: Double = 0.8,
        role: LayoutTextBlock.BlockRole = .body,
        fgHex: String = "#18181B",
        bgModel: LocalBackgroundModel = .solid(r: 255, g: 255, b: 255),
        isStandaloneFormulaOrCode: Bool = false,
        isCurvedOrWordArt: Bool = false,
        isProse: Bool = false,
        isTableCell: Bool = false,
        containerID: String? = nil,
        degradation: DegradationMode = .inPlace,
        resolvedFontPt: Double = 12.0,
        resolvedScale: Double = 1.0,
        erasureResidual: Double = 0.0,
        solvedLayout: SolvedUnitLayout? = nil,
        verified: Bool = false
    ) {
        self.id = id
        self.groupID = groupID
        self.segmentIDs = segmentIDs
        self.quad = quad
        self.source = source
        self.styledSource = styledSource
        self.translation = translation
        self.atoms = atoms
        self.styleGroupID = styleGroupID
        self.align = align
        self.alignConfidence = alignConfidence
        self.role = role
        self.fgHex = fgHex
        self.bgModel = bgModel
        self.isStandaloneFormulaOrCode = isStandaloneFormulaOrCode
        self.isCurvedOrWordArt = isCurvedOrWordArt
        self.isProse = isProse
        self.isTableCell = isTableCell
        self.containerID = containerID
        self.degradation = degradation
        self.resolvedFontPt = resolvedFontPt
        self.resolvedScale = resolvedScale
        self.erasureResidual = erasureResidual
        self.solvedLayout = solvedLayout
        self.verified = verified
    }
}

public struct ElasticCutSeam: Identifiable, Codable, Equatable, Sendable {
    public enum Axis: String, Codable, Equatable, Sendable {
        case horizontal
        case vertical
    }

    public let id: String
    public var axis: Axis
    public var positionPt: Double
    public var deltaPt: Double
    public var spanRangePt: ClosedRange<Double>?

    public init(
        id: String,
        axis: Axis,
        positionPt: Double,
        deltaPt: Double,
        spanRangePt: ClosedRange<Double>? = nil
    ) {
        self.id = id
        self.axis = axis
        self.positionPt = positionPt
        self.deltaPt = deltaPt
        self.spanRangePt = spanRangePt
    }
}

/// Disjoint pixel-aligned grid recording ownership (`-2` obstacle, `-1` unclaimed, `0..<N` unit index).
public struct TerritoryLabelMap: Equatable, Sendable {
    public static let obstacleLabel: Int32 = -2
    public static let unclaimedLabel: Int32 = -1

    public let gridWidth: Int
    public let gridHeight: Int
    public let canvasSize: CGSize
    public var labels: [Int32]

    public init(gridWidth: Int, gridHeight: Int, canvasSize: CGSize, labels: [Int32]? = nil) {
        self.gridWidth = max(1, gridWidth)
        self.gridHeight = max(1, gridHeight)
        self.canvasSize = canvasSize
        let total = self.gridWidth * self.gridHeight
        if let labels, labels.count == total {
            self.labels = labels
        } else {
            self.labels = [Int32](repeating: Self.unclaimedLabel, count: total)
        }
    }

    public func owner(atCanvasPoint pt: CGPoint) -> Int32 {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return Self.obstacleLabel }
        let gx = max(0, min(gridWidth - 1, Int((Double(pt.x) / Double(canvasSize.width) * Double(gridWidth)).rounded(.down))))
        let gy = max(0, min(gridHeight - 1, Int((Double(pt.y) / Double(canvasSize.height) * Double(gridHeight)).rounded(.down))))
        return labels[gy * gridWidth + gx]
    }

    /// Returns contiguous horizontal `(minXPt, maxXPt)` intervals owned by `unitIndex` across `[yPt, yPt + lineHeightPt]`.
    public func availableSpans(
        forUnitIndex unitIndex: Int32,
        atCanvasY yPt: Double,
        lineHeightPt: Double
    ) -> [(minX: Double, maxX: Double)] {
        guard canvasSize.width > 0, canvasSize.height > 0, gridWidth > 0, gridHeight > 0 else { return [] }
        let py0 = max(0, min(gridHeight - 1, Int(floor(yPt / Double(canvasSize.height) * Double(gridHeight)))))
        let py1 = max(py0, min(gridHeight - 1, Int(ceil((yPt + max(1.0, lineHeightPt)) / Double(canvasSize.height) * Double(gridHeight))) - 1))
        let ptPerCellX = Double(canvasSize.width) / Double(gridWidth)

        var spans: [(minX: Double, maxX: Double)] = []
        var runStart: Int? = nil
        for gx in 0..<gridWidth {
            var allOwned = true
            for gy in py0...py1 {
                if labels[gy * gridWidth + gx] != unitIndex {
                    allOwned = false
                    break
                }
            }
            if allOwned {
                if runStart == nil { runStart = gx }
            } else if let start = runStart {
                spans.append((Double(start) * ptPerCellX, Double(gx) * ptPerCellX))
                runStart = nil
            }
        }
        if let start = runStart {
            spans.append((Double(start) * ptPerCellX, Double(gridWidth) * ptPerCellX))
        }
        return spans
    }
}

public struct SceneDiagnostics: Codable, Equatable, Sendable {
    public var proseCallouts: Int
    public var tableCallouts: Int
    public var crossContainerOverlaps: Int
    public var rawLatexLeakage: Int
    public var halfErasedParagraphs: Int
    public var tableHeaderCols: Int
    public var tableDataCols: Int
    public var overlapCount: Int
    public var truncationCount: Int
    public var lostAtomCount: Int
    public var underMinScaleCount: Int
    public var residualRollbackCount: Int
    public var obstacleMutationCount: Int
    public var translatedCharCount: Int
    public var totalTranslatableCharCount: Int
    public var coverageRatio: Double

    public init(
        proseCallouts: Int = 0,
        tableCallouts: Int = 0,
        crossContainerOverlaps: Int = 0,
        rawLatexLeakage: Int = 0,
        halfErasedParagraphs: Int = 0,
        tableHeaderCols: Int = 0,
        tableDataCols: Int = 0,
        overlapCount: Int = 0,
        truncationCount: Int = 0,
        lostAtomCount: Int = 0,
        underMinScaleCount: Int = 0,
        residualRollbackCount: Int = 0,
        obstacleMutationCount: Int = 0,
        translatedCharCount: Int = 0,
        totalTranslatableCharCount: Int = 0,
        coverageRatio: Double = 0.0
    ) {
        self.proseCallouts = proseCallouts
        self.tableCallouts = tableCallouts
        self.crossContainerOverlaps = crossContainerOverlaps
        self.rawLatexLeakage = rawLatexLeakage
        self.halfErasedParagraphs = halfErasedParagraphs
        self.tableHeaderCols = tableHeaderCols
        self.tableDataCols = tableDataCols
        self.overlapCount = overlapCount
        self.truncationCount = truncationCount
        self.lostAtomCount = lostAtomCount
        self.underMinScaleCount = underMinScaleCount
        self.residualRollbackCount = residualRollbackCount
        self.obstacleMutationCount = obstacleMutationCount
        self.translatedCharCount = translatedCharCount
        self.totalTranslatableCharCount = totalTranslatableCharCount
        self.coverageRatio = coverageRatio
    }
}

public struct SceneIR: Codable, Equatable, Sendable {
    public var version: Int
    public var canvasSize: CGSize
    public var theme: RegionTranslationDocument.SurfaceTheme
    public var canvasBgHex: String?
    public var bgUniformity: Double?
    public var segments: [WordSegment]
    public var candidateEdges: [CandidateEdge]
    public var units: [LayoutUnit]
    public var styleGroups: [StyleGroup]
    public var elasticSeams: [ElasticCutSeam]
    public var diagnostics: SceneDiagnostics

    public init(
        version: Int = 2,
        canvasSize: CGSize,
        theme: RegionTranslationDocument.SurfaceTheme = .light,
        canvasBgHex: String? = nil,
        bgUniformity: Double? = nil,
        segments: [WordSegment] = [],
        candidateEdges: [CandidateEdge] = [],
        units: [LayoutUnit] = [],
        styleGroups: [StyleGroup] = [],
        elasticSeams: [ElasticCutSeam] = [],
        diagnostics: SceneDiagnostics = SceneDiagnostics()
    ) {
        self.version = version
        self.canvasSize = canvasSize
        self.theme = theme
        self.canvasBgHex = canvasBgHex
        self.bgUniformity = bgUniformity
        self.segments = segments
        self.candidateEdges = candidateEdges
        self.units = units
        self.styleGroups = styleGroups
        self.elasticSeams = elasticSeams
        self.diagnostics = diagnostics
    }

    public func toLegacyDocument() -> RegionTranslationDocument {
        let styleMap = Dictionary(uniqueKeysWithValues: styleGroups.map { ($0.id, $0) })
        let segmentMap = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })

        let hasAnyTranslation = units.contains { unit in
            guard let t = unit.translation else { return false }
            return t != unit.source && !t.isEmpty
        }

        let blocks: [LayoutTextBlock] = units.map { unit in
            let segs = unit.segmentIDs.compactMap { segmentMap[$0] }
            let isVert = segs.first?.isVertical ?? false
            let angle = segs.first?.angleDeg ?? unit.quad.angleDeg(in: canvasSize)
            let normalizedAngle = abs(angle) >= 2.0 ? angle : (isVert ? -90.0 : 0.0)
            let lineCount = max(1, unit.solvedLayout?.lines.count ?? max(1, unit.source.components(separatedBy: .newlines).count))
            let styleWeight = styleMap[unit.styleGroupID]?.weight ?? (segs.allSatisfy(\.isBold) ? .bold : .regular)
            let bgHex = unit.bgModel.approximateHex ?? segs.first?.bgHex
            let wPt = unit.quad.widthPt(in: canvasSize)
            let hPt = unit.quad.heightPt(in: canvasSize)

            return LayoutTextBlock(
                id: unit.id,
                box: unit.quad.toNormalizedBox(),
                source: unit.source,
                styledSource: unit.styledSource,
                translation: unit.translation ?? unit.source,
                align: unit.align,
                weight: styleWeight,
                role: unit.role,
                lines: lineCount,
                bgHex: bgHex,
                fgHex: unit.fgHex,
                fontPt: unit.resolvedFontPt,
                clearance: nil,
                isVertical: isVert,
                angleDeg: normalizedAngle,
                orientedWidthPt: abs(normalizedAngle) >= 2.0 ? wPt : nil,
                orientedHeightPt: abs(normalizedAngle) >= 2.0 ? hPt : nil,
                hasLeftIcon: false,
                isCodeIdentifier: unit.isStandaloneFormulaOrCode,
                concise: !unit.isProse,
                needsMathVLM: unit.isStandaloneFormulaOrCode,
                runs: nil,
                quad: unit.quad.toFloatingQuad()
            )
        }

        return RegionTranslationDocument(
            version: RegionTranslationDocument.quadRecordVersion,
            mode: hasAnyTranslation ? .textLLM : .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(canvasSize),
            theme: theme,
            canvasBgHex: canvasBgHex,
            bgUniformity: bgUniformity,
            blocks: blocks
        )
    }
}

/// Non-Codable in-memory image & mask artifacts produced by v2 local pipeline & solver.
public struct SceneRenderAssets: @unchecked Sendable {
    public var erasedBaseImage: CGImage
    public var renderedOverlayImage: CGImage?
    public var elasticBaseImage: CGImage?
    public var elasticRenderedImage: CGImage?
    public var elasticCanvasSize: CGSize?
    public var atomCutouts: [String: CGImage]
    public var territoryMap: TerritoryLabelMap?
    public var obstacleMask: [UInt8]?

    public init(
        erasedBaseImage: CGImage,
        renderedOverlayImage: CGImage? = nil,
        elasticBaseImage: CGImage? = nil,
        elasticRenderedImage: CGImage? = nil,
        elasticCanvasSize: CGSize? = nil,
        atomCutouts: [String: CGImage] = [:],
        territoryMap: TerritoryLabelMap? = nil,
        obstacleMask: [UInt8]? = nil
    ) {
        self.erasedBaseImage = erasedBaseImage
        self.renderedOverlayImage = renderedOverlayImage
        self.elasticBaseImage = elasticBaseImage
        self.elasticRenderedImage = elasticRenderedImage
        self.elasticCanvasSize = elasticCanvasSize
        self.atomCutouts = atomCutouts
        self.territoryMap = territoryMap
        self.obstacleMask = obstacleMask
    }
}

// MARK: - Vision Document Structure & Grouping Adjudication Types

public struct DocumentHint: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case paragraph
        case table
        case tableCell
        case listItem
    }

    public let id: String
    public let kind: Kind
    public let quad: Quad
    public let segmentIDs: [String]
    public let tableCoord: TableCoord?
    public let alignment: LayoutTextBlock.TextAlign?

    public init(
        id: String,
        kind: Kind,
        quad: Quad,
        segmentIDs: [String] = [],
        tableCoord: TableCoord? = nil,
        alignment: LayoutTextBlock.TextAlign? = nil
    ) {
        self.id = id
        self.kind = kind
        self.quad = quad
        self.segmentIDs = segmentIDs
        self.tableCoord = tableCoord
        self.alignment = alignment
    }
}

public struct AdjudicatedGroup: Codable, Equatable, Sendable {
    public let id: String
    public let segmentIDs: [String]
    public let translation: String?
    public let isProse: Bool?
    public let role: LayoutTextBlock.BlockRole?
    public let align: LayoutTextBlock.TextAlign?

    public init(
        id: String,
        segmentIDs: [String],
        translation: String? = nil,
        isProse: Bool? = nil,
        role: LayoutTextBlock.BlockRole? = nil,
        align: LayoutTextBlock.TextAlign? = nil
    ) {
        self.id = id
        self.segmentIDs = segmentIDs
        self.translation = translation
        self.isProse = isProse
        self.role = role
        self.align = align
    }
}

public struct GroupingAdjudicationResult: Codable, Equatable, Sendable {
    public let groups: [AdjudicatedGroup]

    public init(groups: [AdjudicatedGroup]) {
        self.groups = groups
    }
}

// MARK: - Backend Dependency-Inversion Protocols

public protocol V2TextTranslationBackend: Sendable {
    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String]
}

public protocol V2AdjudicationBackend: Sendable {
    func adjudicateGrouping(
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        documentHints: [DocumentHint],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> GroupingAdjudicationResult?
}

public protocol V2ConciseRewriteBackend: Sendable {
    func rewriteConcise(
        unit: LayoutUnit,
        currentTranslation: String,
        maxEmWidthRatio: Double,
        effectiveTarget: String
    ) async throws -> String?
}
