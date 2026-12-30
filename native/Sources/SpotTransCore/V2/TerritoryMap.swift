import CoreGraphics
import Foundation

public struct TerritoryBuildResult: Sendable {
    public var territoryMap: TerritoryLabelMap
    public var obstacleMask: [UInt8]
    public var gutterPt: Double

    public init(territoryMap: TerritoryLabelMap, obstacleMask: [UInt8], gutterPt: Double) {
        self.territoryMap = territoryMap
        self.obstacleMask = obstacleMask
        self.gutterPt = gutterPt
    }
}

/// Mechanism 4: Builds an `ObstacleMask` and runs simultaneous alignment-aware multi-source
/// wavefront expansion with a 2–3 pt gutter margin to produce a disjoint `TerritoryLabelMap`.
public enum TerritoryMapBuilder {

    public static let maxGridEdge: Double = 1200.0
    public static let defaultGutterPt: Double = 2.5

    public static func build(
        units: [LayoutUnit],
        canvasSize: CGSize,
        sourceBuffer: RGBA8Buffer? = nil,
        protectedPixelMask: [UInt8]? = nil,
        gutterPt: Double = defaultGutterPt
    ) -> TerritoryBuildResult {
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        let maxEdge = max(cw, ch)
        let gridScale = min(1.0, maxGridEdge / maxEdge)
        let gridW = max(1, Int((cw * gridScale).rounded()))
        let gridH = max(1, Int((ch * gridScale).rounded()))
        let totalCells = gridW * gridH

        var labels = [Int32](repeating: TerritoryLabelMap.unclaimedLabel, count: totalCells)
        var obstacleGrid = [UInt8](repeating: 0, count: totalCells)

        let unitRectsPt = units.map { $0.quad.boundingRectPt(in: canvasSize) }

        // 1. Downsample pixel-resolution protectedMask onto territory grid using max-pooling
        if let sourceBuffer, let protectedPixelMask,
           protectedPixelMask.count == sourceBuffer.width * sourceBuffer.height {
            let sw = sourceBuffer.width
            let sh = sourceBuffer.height
            for py in 0..<sh {
                let gy = min(gridH - 1, Int(Double(py) / Double(sh) * Double(gridH)))
                let srcRow = py * sw
                let dstRow = gy * gridW
                for px in 0..<sw where protectedPixelMask[srcRow + px] != 0 {
                    let gx = min(gridW - 1, Int(Double(px) / Double(sw) * Double(gridW)))
                    labels[dstRow + gx] = TerritoryLabelMap.obstacleLabel
                    obstacleGrid[dstRow + gx] = 1
                }
            }
        }

        // 2. Detect high-entropy photo / graphic regions outside translatable units
        if let sourceBuffer {
            markHighEntropyObstacles(
                sourceBuffer: sourceBuffer,
                units: units,
                unitRectsPt: unitRectsPt,
                canvasSize: canvasSize,
                gridW: gridW,
                gridH: gridH,
                labels: &labels,
                obstacleGrid: &obstacleGrid
            )
        }

        // 3. Mark non-translatable / preserved units (.preserveOriginal, .lens, formula/code, curved) as -2 obstacles
        let marginCells = max(1, Int(ceil(2.0 * gridScale)))
        for (idx, unit) in units.enumerated() {
            let isObstacleUnit = unit.degradation == .preserveOriginal
                || unit.degradation == .lens
                || unit.isStandaloneFormulaOrCode
                || unit.isCurvedOrWordArt
            guard isObstacleUnit else { continue }
            let r = unitRectsPt[idx]
            let gx0 = max(0, Int(floor(Double(r.minX) * gridScale)) - marginCells)
            let gy0 = max(0, Int(floor(Double(r.minY) * gridScale)) - marginCells)
            let gx1 = min(gridW - 1, Int(ceil(Double(r.maxX) * gridScale)) + marginCells)
            let gy1 = min(gridH - 1, Int(ceil(Double(r.maxY) * gridScale)) + marginCells)
            for gy in gy0...gy1 {
                let row = gy * gridW
                for gx in gx0...gx1 {
                    labels[row + gx] = TerritoryLabelMap.obstacleLabel
                    obstacleGrid[row + gx] = 1
                }
            }
        }

        // 4. Compute per-unit growth bounds (respecting columns, containers, table cells, low alignConfidence)
        let growthBounds = computeGrowthBounds(
            units: units,
            unitRectsPt: unitRectsPt,
            canvasSize: canvasSize,
            gridW: gridW,
            gridH: gridH,
            gridScale: gridScale
        )

        // 5. Seed each translatable unit with its core quad cells (never overwriting -2)
        var frontiers = [[(Int, Int)]](repeating: [], count: units.count)
        for (idx, unit) in units.enumerated() {
            guard unit.degradation == .inPlace || unit.degradation == .elasticCanvas,
                  !unit.isStandaloneFormulaOrCode,
                  !unit.isCurvedOrWordArt else { continue }

            let r = unitRectsPt[idx]
            let corners = unit.quad.cornersInPoints(for: canvasSize)
            let gx0 = max(0, Int(floor(Double(r.minX) * gridScale)))
            let gy0 = max(0, Int(floor(Double(r.minY) * gridScale)))
            let gx1 = min(gridW - 1, Int(ceil(Double(r.maxX) * gridScale)))
            let gy1 = min(gridH - 1, Int(ceil(Double(r.maxY) * gridScale)))
            let isAxisAligned = abs(unit.quad.angleDeg(in: canvasSize)) < 2.0
            let uid = Int32(idx)

            for gy in gy0...gy1 {
                let cyPt = (Double(gy) + 0.5) / gridScale
                let row = gy * gridW
                for gx in gx0...gx1 {
                    guard labels[row + gx] == TerritoryLabelMap.unclaimedLabel else { continue }
                    if !isAxisAligned {
                        let cxPt = (Double(gx) + 0.5) / gridScale
                        if !pointInConvexQuad(CGPoint(x: cxPt, y: cyPt), corners: corners) {
                            continue
                        }
                    }
                    labels[row + gx] = uid
                    frontiers[idx].append((gx, gy))
                }
            }
        }

        // 6. Precompute obstacle gutter buffer (`2-3 pt`) so BFS keeps clean margin from `-2` obstacles
        let gutterCells = max(1, Int((gutterPt * gridScale).rounded()))
        var nearObstacle = [Bool](repeating: false, count: totalCells)
        for gy in 0..<gridH {
            for gx in 0..<gridW where labels[gy * gridW + gx] == TerritoryLabelMap.obstacleLabel {
                let y0 = max(0, gy - gutterCells), y1 = min(gridH - 1, gy + gutterCells)
                let x0 = max(0, gx - gutterCells), x1 = min(gridW - 1, gx + gutterCells)
                for ny in y0...y1 {
                    let row = ny * gridW
                    for nx in x0...x1 {
                        nearObstacle[row + nx] = true
                    }
                }
            }
        }

        // 7. Simultaneous multi-source wavefront BFS with gutter separation & alignment rules
        var active = frontiers.contains { !$0.isEmpty }
        var step = 0
        let maxSteps = max(gridW, gridH)

        while active && step < maxSteps {
            active = false
            step += 1

            // Collect claims per wave so all units expand synchronously
            var nextFrontiers = [[(Int, Int)]](repeating: [], count: units.count)

            for idx in units.indices {
                let frontier = frontiers[idx]
                guard !frontier.isEmpty else { continue }
                let uid = Int32(idx)
                let unit = units[idx]
                let bound = growthBounds[idx]
                let dirs = allowedDirections(for: unit, canvasSize: canvasSize)

                for (cx, cy) in frontier {
                    for (dx, dy) in dirs {
                        let nx = cx + dx
                        let ny = cy + dy
                        guard nx >= bound.minGX, nx <= bound.maxGX,
                              ny >= bound.minGY, ny <= bound.maxGY else { continue }
                        let nIdx = ny * gridW + nx
                        guard labels[nIdx] == TerritoryLabelMap.unclaimedLabel,
                              !nearObstacle[nIdx] else { continue }

                        // Enforce 2-3 pt gutter against any OTHER unit's territory
                        if hasForeignOwnerNear(
                            gx: nx, gy: ny,
                            unitID: uid,
                            radius: gutterCells,
                            gridW: gridW,
                            gridH: gridH,
                            labels: labels
                        ) {
                            continue
                        }

                        labels[nIdx] = uid
                        nextFrontiers[idx].append((nx, ny))
                        active = true
                    }
                }
            }

            frontiers = nextFrontiers
        }

        let map = TerritoryLabelMap(
            gridWidth: gridW,
            gridHeight: gridH,
            canvasSize: canvasSize,
            labels: labels
        )
        return TerritoryBuildResult(
            territoryMap: map,
            obstacleMask: obstacleGrid,
            gutterPt: gutterPt
        )
    }

    // MARK: - Growth Bounds & Column / Container Protection

    private struct GridBounds {
        let minGX: Int
        let maxGX: Int
        let minGY: Int
        let maxGY: Int
    }

    private static func allowedDirections(for unit: LayoutUnit, canvasSize: CGSize) -> [(Int, Int)] {
        if abs(unit.quad.angleDeg(in: canvasSize)) >= 2.0 {
            return [(1, 0), (-1, 0), (0, 1), (0, -1)]
        }
        if unit.isTableCell || unit.alignConfidence < 0.6 {
            return [(1, 0), (-1, 0), (0, 1)]
        }
        switch unit.align {
        case .leading:
            return [(1, 0), (0, 1)]
        case .center:
            return [(-1, 0), (1, 0), (0, 1)]
        case .trailing:
            return [(-1, 0), (0, 1)]
        }
    }

    private static func computeGrowthBounds(
        units: [LayoutUnit],
        unitRectsPt: [CGRect],
        canvasSize: CGSize,
        gridW: Int,
        gridH: Int,
        gridScale: Double
    ) -> [GridBounds] {
        let cw = Double(canvasSize.width)
        let ch = Double(canvasSize.height)
        let edgePadPt = 4.0

        return units.enumerated().map { idx, unit in
            let r = unitRectsPt[idx]
            let safeMinEdgeX = min(edgePadPt, Double(r.minX))
            let safeMaxEdgeX = max(cw - edgePadPt, Double(r.maxX))
            let safeMinEdgeY = min(edgePadPt, Double(r.minY))
            let safeMaxEdgeY = max(ch - edgePadPt, Double(r.maxY))

            var minXPt = max(safeMinEdgeX, Double(r.minX))
            var maxXPt = min(safeMaxEdgeX, Double(r.maxX))
            var minYPt = max(safeMinEdgeY, Double(r.minY))
            var maxYPt = min(safeMaxEdgeY, Double(r.maxY))

            if unit.isTableCell {
                // Keep within cell (+3.0 pt micro-padding horizontally; hasForeignOwnerNear protects neighbors)
                minXPt = max(safeMinEdgeX, Double(r.minX) - 3.0)
                maxXPt = min(safeMaxEdgeX, Double(r.maxX) + 3.0)
                minYPt = max(safeMinEdgeY, Double(r.minY) - 1.0)
                maxYPt = min(safeMaxEdgeY, Double(r.maxY) + 3.0)
            } else if abs(unit.quad.angleDeg(in: canvasSize)) >= 2.0 {
                // Tilted labels (e.g. chart axis ticks at -30/-45 deg) may extend upward/horizontally along baseline
                let wPt = unit.quad.widthPt(in: canvasSize)
                let pad = max(8.0, wPt * 0.30)
                minXPt = max(safeMinEdgeX, Double(r.minX) - pad)
                maxXPt = min(safeMaxEdgeX, Double(r.maxX) + pad)
                minYPt = max(safeMinEdgeY, Double(r.minY) - pad)
                maxYPt = min(safeMaxEdgeY, Double(r.maxY) + pad)
            } else if unit.alignConfidence < 0.6 {
                // Low alignment confidence -> tight bounds around original quad
                minXPt = max(safeMinEdgeX, Double(r.minX) - 4.0)
                maxXPt = min(safeMaxEdgeX, Double(r.maxX) + 4.0)
                minYPt = max(safeMinEdgeY, Double(r.minY) - 2.0)
                maxYPt = min(safeMaxEdgeY, Double(r.maxY) + 6.0)
            } else {
                // Compute directional horizontal ceiling
                switch unit.align {
                case .leading:
                    minXPt = max(safeMinEdgeX, Double(r.minX))
                    maxXPt = safeMaxEdgeX
                case .trailing:
                    minXPt = safeMinEdgeX
                    maxXPt = min(safeMaxEdgeX, Double(r.maxX))
                case .center:
                    minXPt = safeMinEdgeX
                    maxXPt = safeMaxEdgeX
                }
                minYPt = max(safeMinEdgeY, Double(r.minY))
                maxYPt = safeMaxEdgeY

                // Respect container boundaries & sibling column boundaries so prose never crosses column gutters
                for (oIdx, other) in units.enumerated() where oIdx != idx {
                    let oRect = unitRectsPt[oIdx]
                    let vOverlap = min(r.maxY, oRect.maxY) - max(r.minY, oRect.minY)
                    let minH = max(1.0, min(r.height, oRect.height))
                    let sharesRowBand = vOverlap > -minH * 0.5

                    // Sibling in a distinct column / container on the right
                    if sharesRowBand && oRect.minX >= r.maxX - 1.0 {
                        let gutterMid = Double(r.maxX + oRect.minX) * 0.5
                        if unit.isProse || unit.containerID != other.containerID {
                            maxXPt = min(maxXPt, max(Double(r.maxX), gutterMid - 1.5))
                        } else {
                            maxXPt = min(maxXPt, max(Double(r.maxX), Double(oRect.minX) - 3.0))
                        }
                    }

                    // Sibling in a distinct column / container on the left
                    if sharesRowBand && oRect.maxX <= r.minX + 1.0 {
                        let gutterMid = Double(oRect.maxX + r.minX) * 0.5
                        if unit.isProse || unit.containerID != other.containerID {
                            minXPt = max(minXPt, min(Double(r.minX), gutterMid + 1.5))
                        } else {
                            minXPt = max(minXPt, min(Double(r.minX), Double(oRect.maxX) + 3.0))
                        }
                    }

                    // For prose columns: also respect vertical column neighbors (never cross into adjacent column's X-band)
                    if unit.isProse && other.isProse && unit.containerID == other.containerID {
                        let hOverlap = min(r.maxX, oRect.maxX) - max(r.minX, oRect.minX)
                        if hOverlap <= 0 {
                            // Disjoint horizontally -> separate columns! Never cross halfway into sibling column's X span
                            if oRect.minX > r.maxX {
                                let colLimit = max(Double(r.maxX), Double(oRect.minX) - 4.0)
                                maxXPt = min(maxXPt, colLimit)
                            } else if oRect.maxX < r.minX {
                                let colLimit = min(Double(r.minX), Double(oRect.maxX) + 4.0)
                                minXPt = max(minXPt, colLimit)
                            }
                        }
                    }

                    // Sibling directly below in overlapping X band
                    let hOverlap = min(maxXPt, Double(oRect.maxX)) - max(minXPt, Double(oRect.minX))
                    if hOverlap > 4.0 && oRect.minY >= r.maxY - 1.0 {
                        maxYPt = min(maxYPt, max(Double(r.maxY), Double(oRect.minY) - 3.0))
                    }
                }

                // For centered units, keep horizontal growth symmetric around unit center
                if unit.align == .center {
                    let center = Double(r.midX)
                    let leftRoom = max(Double(r.width) * 0.5, center - minXPt)
                    let rightRoom = max(Double(r.width) * 0.5, maxXPt - center)
                    let symHalf = min(leftRoom, rightRoom)
                    minXPt = max(minXPt, center - symHalf)
                    maxXPt = min(maxXPt, center + symHalf)
                }
            }

            return GridBounds(
                minGX: max(0, min(gridW - 1, Int(floor(minXPt * gridScale)))),
                maxGX: max(0, min(gridW - 1, Int(ceil(maxXPt * gridScale)) - 1)),
                minGY: max(0, min(gridH - 1, Int(floor(minYPt * gridScale)))),
                maxGY: max(0, min(gridH - 1, Int(ceil(maxYPt * gridScale)) - 1))
            )
        }
    }

    // MARK: - High-Entropy Photo / Graphic Obstacle Detection

    private static func markHighEntropyObstacles(
        sourceBuffer: RGBA8Buffer,
        units: [LayoutUnit],
        unitRectsPt: [CGRect],
        canvasSize: CGSize,
        gridW: Int,
        gridH: Int,
        labels: inout [Int32],
        obstacleGrid: inout [UInt8]
    ) {
        let sw = sourceBuffer.width
        let sh = sourceBuffer.height
        guard sw >= 16, sh >= 16 else { return }

        let scaleX = Double(sw) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(sh) / max(1.0, Double(canvasSize.height))
        let padX = max(4, Int(ceil(4.0 * scaleX)))
        let padY = max(4, Int(ceil(4.0 * scaleY)))
        let translatableUnitSrcBoxes = zip(units, unitRectsPt).compactMap { (unit, r) -> (x0: Int, y0: Int, x1: Int, y1: Int)? in
            guard unit.degradation == .inPlace || unit.degradation == .elasticCanvas,
                  !unit.isStandaloneFormulaOrCode,
                  !unit.isCurvedOrWordArt else { return nil }
            return (
                max(0, Int(floor(Double(r.minX) * scaleX)) - padX),
                max(0, Int(floor(Double(r.minY) * scaleY)) - padY),
                min(sw - 1, Int(ceil(Double(r.maxX) * scaleX)) + padX),
                min(sh - 1, Int(ceil(Double(r.maxY) * scaleY)) + padY)
            )
        }

        let tileSize = max(6, min(sw, sh) / 64)
        let tilesX = max(1, sw / tileSize)
        let tilesY = max(1, sh / tileSize)

        for ty in 0..<tilesY {
            let py0 = ty * tileSize
            let py1 = min(sh - 2, py0 + tileSize - 1)
            for tx in 0..<tilesX {
                let px0 = tx * tileSize
                let px1 = min(sw - 2, px0 + tileSize - 1)

                // Only mark high-entropy tiles that are genuinely >= 4 pt away from any translatable unit box
                let nearTranslatableUnit = translatableUnitSrcBoxes.contains { b in
                    px1 >= b.x0 && px0 <= b.x1 && py1 >= b.y0 && py0 <= b.y1
                }
                if nearTranslatableUnit { continue }

                var gradSum = 0.0
                var rMean = 0.0, gMean = 0.0, bMean = 0.0
                var count = 0.0
                for py in stride(from: max(1, py0), through: py1, by: 2) {
                    for px in stride(from: max(1, px0), through: px1, by: 2) {
                        let c = sourceBuffer.pixelRGB(x: px, y: py)
                        let cR = sourceBuffer.pixelRGB(x: px + 1, y: py)
                        let cD = sourceBuffer.pixelRGB(x: px, y: py + 1)
                        let gx = hypot(Double(cR.r - c.r), hypot(Double(cR.g - c.g), Double(cR.b - c.b)))
                        let gy = hypot(Double(cD.r - c.r), hypot(Double(cD.g - c.g), Double(cD.b - c.b)))
                        gradSum += hypot(gx, gy)
                        rMean += Double(c.r); gMean += Double(c.g); bMean += Double(c.b)
                        count += 1.0
                    }
                }
                guard count > 0 else { continue }
                let meanGrad = gradSum / count
                rMean /= count; gMean /= count; bMean /= count

                var varSum = 0.0
                for py in stride(from: max(1, py0), through: py1, by: 2) {
                    for px in stride(from: max(1, px0), through: px1, by: 2) {
                        let c = sourceBuffer.pixelRGB(x: px, y: py)
                        varSum += (Double(c.r) - rMean) * (Double(c.r) - rMean)
                            + (Double(c.g) - gMean) * (Double(c.g) - gMean)
                            + (Double(c.b) - bMean) * (Double(c.b) - bMean)
                    }
                }
                let colorStd = sqrt(varSum / (count * 3.0))

                if meanGrad >= 18.0 && colorStd >= 18.0 {
                    let gx0 = max(0, Int(floor(Double(px0) / Double(sw) * Double(gridW))))
                    let gx1 = min(gridW - 1, Int(ceil(Double(px1) / Double(sw) * Double(gridW))))
                    let gy0 = max(0, Int(floor(Double(py0) / Double(sh) * Double(gridH))))
                    let gy1 = min(gridH - 1, Int(ceil(Double(py1) / Double(sh) * Double(gridH))))
                    for gy in gy0...gy1 {
                        let row = gy * gridW
                        for gx in gx0...gx1 {
                            labels[row + gx] = TerritoryLabelMap.obstacleLabel
                            obstacleGrid[row + gx] = 1
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    @inline(__always)
    private static func hasForeignOwnerNear(
        gx: Int,
        gy: Int,
        unitID: Int32,
        radius: Int,
        gridW: Int,
        gridH: Int,
        labels: [Int32]
    ) -> Bool {
        let y0 = max(0, gy - radius), y1 = min(gridH - 1, gy + radius)
        let x0 = max(0, gx - radius), x1 = min(gridW - 1, gx + radius)
        for ny in y0...y1 {
            let row = ny * gridW
            for nx in x0...x1 {
                let lbl = labels[row + nx]
                if lbl >= 0 && lbl != unitID {
                    return true
                }
            }
        }
        return false
    }

    private static func pointInConvexQuad(
        _ p: CGPoint,
        corners: (tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint)
    ) -> Bool {
        // Clockwise order in top-left coords: tl -> tr -> br -> bl
        let poly = [corners.tl, corners.tr, corners.br, corners.bl]
        var hasPos = false
        var hasNeg = false
        for i in 0..<4 {
            let a = poly[i]
            let b = poly[(i + 1) % 4]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if cross > 1e-6 { hasPos = true }
            else if cross < -1e-6 { hasNeg = true }
            if hasPos && hasNeg { return false }
        }
        return true
    }
}

// MARK: - TerritoryLabelMap Local-Coordinate Span Queries

public extension TerritoryLabelMap {
    /// Returns contiguous `(minX, maxX)` intervals in the rectified local coordinate system of `quad`
    /// across `[localY, localY + lineHeightPt]`.
    func availableLocalSpans(
        forUnitIndex unitIndex: Int32,
        quad: Quad,
        atLocalY localY: Double,
        lineHeightPt: Double
    ) -> [(minX: Double, maxX: Double)] {
        let angle = quad.angleDeg(in: canvasSize)
        if abs(angle) < 2.0 {
            let r = quad.boundingRectPt(in: canvasSize)
            let canvasSpans = availableSpans(
                forUnitIndex: unitIndex,
                atCanvasY: Double(r.minY) + localY,
                lineHeightPt: lineHeightPt
            )
            return canvasSpans.map { (minX: $0.minX - Double(r.minX), maxX: $0.maxX - Double(r.minX)) }
        }

        let hCanvasToLocal = quad.homographyMatrix(forCanvasSize: canvasSize)
        guard let hLocalToCanvas = hCanvasToLocal.inverted() else { return [] }
        let localW = quad.widthPt(in: canvasSize)
        let localH = quad.heightPt(in: canvasSize)
        let sweepHalf = max(localW, Double(max(canvasSize.width, canvasSize.height)))
        let stepPt = max(1.0, Double(canvasSize.width) / Double(max(1, gridWidth)))
        let yTop = localY
        let effectiveLineH = (localY < localH * 0.5) ? min(max(1.0, lineHeightPt), max(2.0, localH)) : max(1.0, lineHeightPt)
        let yBot = localY + effectiveLineH
        let ySamples = [yTop + 0.25, (yTop + yBot) * 0.5, max(yTop + 0.25, yBot - 0.25)]

        var spans: [(minX: Double, maxX: Double)] = []
        var runStart: Double? = nil
        var x = -sweepHalf
        while x <= sweepHalf {
            var allOwned = true
            for ys in ySamples {
                let cPt = hLocalToCanvas.apply(to: CGPoint(x: x, y: ys))
                if owner(atCanvasPoint: cPt) != unitIndex {
                    allOwned = false
                    break
                }
            }
            if allOwned {
                if runStart == nil { runStart = x }
            } else if let s = runStart {
                spans.append((s, x))
                runStart = nil
            }
            x += stepPt
        }
        if let s = runStart {
            spans.append((s, sweepHalf))
        }
        return spans
    }

    /// Returns the enclosing canvas-point bounding box of all cells owned by `unitIndex`.
    func territoryBoundsPt(forUnitIndex unitIndex: Int32) -> CGRect? {
        guard gridWidth > 0, gridHeight > 0 else { return nil }
        var minGX = gridWidth, maxGX = -1, minGY = gridHeight, maxGY = -1
        for gy in 0..<gridHeight {
            let row = gy * gridWidth
            for gx in 0..<gridWidth where labels[row + gx] == unitIndex {
                minGX = min(minGX, gx); maxGX = max(maxGX, gx)
                minGY = min(minGY, gy); maxGY = max(maxGY, gy)
            }
        }
        guard maxGX >= minGX, maxGY >= minGY else { return nil }
        let sx = Double(canvasSize.width) / Double(gridWidth)
        let sy = Double(canvasSize.height) / Double(gridHeight)
        return CGRect(
            x: Double(minGX) * sx,
            y: Double(minGY) * sy,
            width: Double(maxGX - minGX + 1) * sx,
            height: Double(maxGY - minGY + 1) * sy
        )
    }
}
