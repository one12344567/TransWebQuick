import CoreGraphics
import Foundation

public struct V3ModeDecision: Sendable {
    public var mode: LayoutMode
    public var reason: String
    public var isUIControl: Bool

    public init(mode: LayoutMode, reason: String, isUIControl: Bool = false) {
        self.mode = mode
        self.reason = reason
        self.isUIControl = isUIControl
    }
}

/// S4 Mode Classification (Spec Section 2.3):
/// Strictly ordered 7-rule decision chain, recording diagnostic `reason` per unit.
public enum V3ModeClassifier {
    public static func classify(
        unionRect: CGRect,
        lineCount: Int,
        sourceText: String,
        angleDeg: Double,
        isVertical: Bool,
        align: AnchorEdge,
        background: BackgroundKind,
        container: V3Container?,
        canvasSize: CGSize,
        obstacleMask: V3RegionMask,
        lineHeightPt: Double
    ) -> V3ModeDecision {
        // 1. Textured / photo background -> Anchor + hoverCard
        if case .textured = background {
            return V3ModeDecision(mode: .anchor(align), reason: "r1_textured")
        }

        // 2. Tilted (|angle| >= 2 deg) or vertical -> Anchor (center-pinned)
        if abs(angleDeg) >= 2.0 || isVertical {
            return V3ModeDecision(mode: .anchor(.center), reason: "r2_tilted_or_vertical")
        }

        let cKind = container?.kind ?? .page
        let cBounds = container?.boundsPt ?? CGRect(origin: .zero, size: canvasSize)

        // 3. High graphic obstacle density within 3x lineHeight neighborhood (charts, maps, flowcharts)
        let obsRatio = surroundingObstacleRatio(
            around: unionRect,
            radiusPt: max(18.0, lineHeightPt * 3.0),
            canvasSize: canvasSize,
            obstacleMask: obstacleMask
        )
        if obsRatio >= 0.16 && lineCount == 1 && Double(unionRect.width) < Double(cBounds.width) * 0.45 {
            return V3ModeDecision(mode: .anchor(align), reason: "r3_graphic_container")
        }

        // 4. UI control (pill/button/badge/tab: distinct bubble container or short single-line in tight bar/card)
        let trimmedCount = sourceText.trimmingCharacters(in: .whitespacesAndNewlines).count
        if cKind == .bubble && lineCount == 1 {
            return V3ModeDecision(mode: .anchor(align), reason: "r4_ui_control", isUIControl: true)
        }
        if (cKind == .card || cKind == .panel) && lineCount == 1 && trimmedCount <= 32
            && Double(cBounds.height) <= max(84.0, lineHeightPt * 3.2) {
            return V3ModeDecision(mode: .anchor(align), reason: "r4_ui_control", isUIControl: true)
        }

        // 5. Table cell -> Anchor (bounded to cell)
        if cKind == .tableCell {
            return V3ModeDecision(mode: .anchor(align), reason: "r5_table_cell")
        }

        // 6. Multi-line paragraph OR wide single-line (>= 40% of container width) on flat/gradient -> Flow
        //    (excluding centered standalone chart/diagram titles sitting directly above a graphic plot)
        let belowObsRatio = belowObstacleRatio(
            below: unionRect,
            depthPt: max(28.0, lineHeightPt * 3.0),
            canvasSize: canvasSize,
            obstacleMask: obstacleMask
        )
        let isCenteredChartTitle = (align == .center && lineCount == 1 && belowObsRatio >= 0.10)
        let trimmedSource = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordCount = trimmedSource.split(whereSeparator: { $0.isWhitespace }).count
        let isLongProseSingleLine = Double(unionRect.width) >= Double(cBounds.width) * 0.40
            && Double(unionRect.width) >= 200.0
            && (wordCount >= 7 || trimmedSource.count >= 42)
        if !isCenteredChartTitle && (lineCount >= 2 || isLongProseSingleLine) {
            return V3ModeDecision(mode: .flow, reason: "r6_prose_flow")
        }

        // 7. Isolated short label -> Anchor
        return V3ModeDecision(mode: .anchor(align), reason: "r7_isolated_short")
    }

    private static func surroundingObstacleRatio(
        around rectPt: CGRect,
        radiusPt: Double,
        canvasSize: CGSize,
        obstacleMask: V3RegionMask
    ) -> Double {
        let region = rectPt.insetBy(dx: -radiusPt, dy: -radiusPt)
            .intersection(CGRect(origin: .zero, size: canvasSize))
        guard !region.isNull else { return 0 }
        let x0 = max(0, Int(floor(Double(region.minX) * obstacleMask.scaleX)))
        let y0 = max(0, Int(floor(Double(region.minY) * obstacleMask.scaleY)))
        let x1 = min(obstacleMask.width - 1, Int(ceil(Double(region.maxX) * obstacleMask.scaleX)) - 1)
        let y1 = min(obstacleMask.height - 1, Int(ceil(Double(region.maxY) * obstacleMask.scaleY)) - 1)

        let ix0 = max(0, Int(floor(Double(rectPt.minX - 2.0) * obstacleMask.scaleX)))
        let iy0 = max(0, Int(floor(Double(rectPt.minY - 2.0) * obstacleMask.scaleY)))
        let ix1 = min(obstacleMask.width - 1, Int(ceil(Double(rectPt.maxX + 2.0) * obstacleMask.scaleX)) - 1)
        let iy1 = min(obstacleMask.height - 1, Int(ceil(Double(rectPt.maxY + 2.0) * obstacleMask.scaleY)) - 1)

        var total = 0
        var obs = 0
        for y in y0...y1 {
            let row = y * obstacleMask.width
            for x in x0...x1 {
                if x >= ix0 && x <= ix1 && y >= iy0 && y <= iy1 { continue }
                total += 1
                if obstacleMask.data[row + x] != 0 { obs += 1 }
            }
        }
        return total > 0 ? (Double(obs) / Double(total)) : 0.0
    }

    private static func belowObstacleRatio(
        below rectPt: CGRect,
        depthPt: Double,
        canvasSize: CGSize,
        obstacleMask: V3RegionMask
    ) -> Double {
        let region = CGRect(
            x: rectPt.minX,
            y: rectPt.maxY + 4.0,
            width: rectPt.width,
            height: depthPt
        ).intersection(CGRect(origin: .zero, size: canvasSize))
        guard !region.isNull, region.width > 4, region.height > 4 else { return 0 }
        let x0 = max(0, Int(floor(Double(region.minX) * obstacleMask.scaleX)))
        let y0 = max(0, Int(floor(Double(region.minY) * obstacleMask.scaleY)))
        let x1 = min(obstacleMask.width - 1, Int(ceil(Double(region.maxX) * obstacleMask.scaleX)) - 1)
        let y1 = min(obstacleMask.height - 1, Int(ceil(Double(region.maxY) * obstacleMask.scaleY)) - 1)
        guard x1 >= x0, y1 >= y0 else { return 0 }
        var total = 0, obs = 0
        for y in y0...y1 {
            let row = y * obstacleMask.width
            for x in x0...x1 {
                total += 1
                if obstacleMask.data[row + x] != 0 { obs += 1 }
            }
        }
        return total > 0 ? (Double(obs) / Double(total)) : 0.0
    }
}
