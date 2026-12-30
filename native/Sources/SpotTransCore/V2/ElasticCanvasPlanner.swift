import CoreGraphics
import Foundation

public struct ElasticSpliceResult: Sendable {
    public var elasticBaseImage: CGImage
    public var elasticBuffer: RGBA8Buffer
    public var elasticCanvasSize: CGSize
    public var units: [LayoutUnit]
    public var appliedSeams: [ElasticCutSeam]

    public init(
        elasticBaseImage: CGImage,
        elasticBuffer: RGBA8Buffer,
        elasticCanvasSize: CGSize,
        units: [LayoutUnit],
        appliedSeams: [ElasticCutSeam]
    ) {
        self.elasticBaseImage = elasticBaseImage
        self.elasticBuffer = elasticBuffer
        self.elasticCanvasSize = elasticCanvasSize
        self.units = units
        self.appliedSeams = appliedSeams
    }
}

/// Degradation Planner: Detects legal full-width and column/container-scoped `ElasticCutSeam`s,
/// splices clean strip extensions into `elasticBaseImage`, and shifts downstream unit/atom
/// coordinates without distorting sibling columns.
public enum ElasticCanvasPlanner {

    /// Determines the safe horizontal X-span (`nil` for full-width, or `ClosedRange<Double>` for
    /// column/container-scoped splicing) for an overflowing unit.
    public static func inferColumnOrContainerSpan(
        for unit: LayoutUnit,
        among allUnits: [LayoutUnit],
        canvasSize: CGSize
    ) -> ClosedRange<Double>? {
        let cw = Double(canvasSize.width)
        let uRect = unit.quad.boundingRectPt(in: canvasSize)

        // 1. Container-scoped span if unit belongs to a non-nil container
        if let cid = unit.containerID {
            let sameContainer = allUnits.filter { $0.containerID == cid }
            let minX = sameContainer.map { Double($0.quad.boundingRectPt(in: canvasSize).minX) }.min() ?? Double(uRect.minX)
            let maxX = sameContainer.map { Double($0.quad.boundingRectPt(in: canvasSize).maxX) }.max() ?? Double(uRect.maxX)
            let otherContainers = allUnits.filter { $0.containerID != cid }
            let hasSiblingHorizontalColumn = otherContainers.contains { other in
                let oRect = other.quad.boundingRectPt(in: canvasSize)
                let hOver = min(Double(oRect.maxX), maxX) - max(Double(oRect.minX), minX)
                return hOver <= 2.0
            }
            if hasSiblingHorizontalColumn {
                let leftBound = otherContainers
                    .map { Double($0.quad.boundingRectPt(in: canvasSize).maxX) }
                    .filter { $0 <= minX + 1.0 }
                    .max()
                let rightBound = otherContainers
                    .map { Double($0.quad.boundingRectPt(in: canvasSize).minX) }
                    .filter { $0 >= maxX - 1.0 }
                    .min()
                let lo = leftBound.map { ($0 + minX) * 0.5 } ?? 0.0
                let hi = rightBound.map { ($0 + maxX) * 0.5 } ?? cw
                if hi - lo < cw * 0.92 {
                    return max(0.0, lo)...min(cw, hi)
                }
            }
        }

        // 2. Column-scoped span: find horizontal intervals separated by clean vertical gutters
        var leftSiblingMaxX: Double? = nil
        var rightSiblingMinX: Double? = nil

        for other in allUnits where other.id != unit.id {
            let oRect = other.quad.boundingRectPt(in: canvasSize)
            if Double(oRect.maxX) <= Double(uRect.minX) - 6.0 {
                // Check that no third unit bridges across [oRect.maxX, uRect.minX]
                let gapLo = Double(oRect.maxX)
                let gapHi = Double(uRect.minX)
                let bridged = allUnits.contains { cand in
                    let cr = cand.quad.boundingRectPt(in: canvasSize)
                    return Double(cr.minX) < gapLo + 2.0 && Double(cr.maxX) > gapHi - 2.0
                }
                if !bridged {
                    leftSiblingMaxX = max(leftSiblingMaxX ?? 0.0, gapLo)
                }
            } else if Double(oRect.minX) >= Double(uRect.maxX) + 6.0 {
                let gapLo = Double(uRect.maxX)
                let gapHi = Double(oRect.minX)
                let bridged = allUnits.contains { cand in
                    let cr = cand.quad.boundingRectPt(in: canvasSize)
                    return Double(cr.minX) < gapLo + 2.0 && Double(cr.maxX) > gapHi - 2.0
                }
                if !bridged {
                    rightSiblingMinX = min(rightSiblingMinX ?? cw, gapHi)
                }
            }
        }

        if leftSiblingMaxX != nil || rightSiblingMinX != nil {
            let lo = leftSiblingMaxX.map { ($0 + Double(uRect.minX)) * 0.5 } ?? 0.0
            let hi = rightSiblingMinX.map { ($0 + Double(uRect.maxX)) * 0.5 } ?? cw
            if hi > lo + 12.0 && (hi - lo) < cw * 0.90 {
                return max(0.0, lo)...min(cw, hi)
            }
        }

        return nil
    }

    /// Checks whether a horizontal seam at `yPt` across `spanRangePt` (`nil` = full width)
    /// is legal: zero unit/atom intersections and every pixel matches flat background or `y-1`/`y+1` vertical continuity.
    public static func isLegalHorizontalSeam(
        atYPt yPt: Double,
        spanRangePt: ClosedRange<Double>?,
        units: [LayoutUnit],
        buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) -> Bool {
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        guard yPt >= 2.0, yPt <= ch - 2.0 else { return false }

        let span = spanRangePt ?? (0.0...cw)
        guard span.upperBound > span.lowerBound + 4.0 else { return false }

        // 1. Intersects zero LayoutUnit quads and zero Atom quads in that span
        for u in units {
            let r = u.quad.boundingRectPt(in: canvasSize)
            let overlapsX = Double(r.maxX) > span.lowerBound + 0.5 && Double(r.minX) < span.upperBound - 0.5
            if overlapsX && yPt >= Double(r.minY) - 0.5 && yPt <= Double(r.maxY) + 0.5 {
                return false
            }
            for atom in u.atoms {
                let ar = atom.quad.boundingRectPt(in: canvasSize)
                let aOverX = Double(ar.maxX) > span.lowerBound + 0.5 && Double(ar.minX) < span.upperBound - 0.5
                if aOverX && yPt >= Double(ar.minY) - 0.5 && yPt <= Double(ar.maxY) + 0.5 {
                    return false
                }
            }
        }

        // 2. Pixel-level vertical continuity check: every pixel x in span at row py
        //    must match py-1 and py+1 within tolerance (passes flat background & straight vertical lines).
        let scaleX = Double(buffer.width) / cw
        let scaleY = Double(buffer.height) / ch
        let py = max(1, min(buffer.height - 2, Int((yPt * scaleY).rounded())))
        let px0 = max(0, min(buffer.width - 1, Int(floor(span.lowerBound * scaleX))))
        let px1 = max(px0, min(buffer.width - 1, Int(ceil(span.upperBound * scaleX)) - 1))

        for px in px0...px1 {
            let c = buffer.pixelRGB(x: px, y: py)
            let cUp = buffer.pixelRGB(x: px, y: py - 1)
            let cDn = buffer.pixelRGB(x: px, y: py + 1)
            let dUp = max(abs(c.r - cUp.r), max(abs(c.g - cUp.g), abs(c.b - cUp.b)))
            let dDn = max(abs(c.r - cDn.r), max(abs(c.g - cDn.g), abs(c.b - cDn.b)))
            if dUp > 12 || dDn > 12 {
                return false
            }
        }
        return true
    }

    /// Finds the best legal horizontal `ElasticCutSeam` just below `unit` to give it `requiredDeltaPt` extra height.
    public static func detectLegalHorizontalSeam(
        below unit: LayoutUnit,
        allUnits: [LayoutUnit],
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        requiredDeltaPt: Double,
        seamID: String = "seam1",
        forceFullWidth: Bool = false
    ) -> ElasticCutSeam? {
        guard requiredDeltaPt > 0.5 else { return nil }
        let ch = Double(canvasSize.height)
        let uRect = unit.quad.boundingRectPt(in: canvasSize)
        let span: ClosedRange<Double>? = forceFullWidth
            ? nil
            : inferColumnOrContainerSpan(for: unit, among: allUnits, canvasSize: canvasSize)

        let searchStart = Double(uRect.maxY) + 1.5
        let searchEnd = min(ch - 2.5, searchStart + 44.0)
        guard searchEnd >= searchStart else { return nil }

        var y = searchStart
        while y <= searchEnd {
            if isLegalHorizontalSeam(
                atYPt: y,
                spanRangePt: span,
                units: allUnits,
                buffer: buffer,
                canvasSize: canvasSize
            ) {
                return ElasticCutSeam(
                    id: seamID,
                    axis: .horizontal,
                    positionPt: y,
                    deltaPt: ceil(requiredDeltaPt),
                    spanRangePt: span
                )
            }
            y += 1.0
        }
        return nil
    }

    /// Splices the given `seams` into `buffer` and shifts all downstream `LayoutUnit` & `Atom` coordinates.
    public static func applySeams(
        _ seams: [ElasticCutSeam],
        to buffer: RGBA8Buffer,
        units: [LayoutUnit],
        canvasSize: CGSize
    ) -> ElasticSpliceResult {
        guard !seams.isEmpty else {
            let img = buffer.makeCGImage() ?? makeEmptyCGImage(width: buffer.width, height: buffer.height)
            return ElasticSpliceResult(
                elasticBaseImage: img,
                elasticBuffer: buffer,
                elasticCanvasSize: canvasSize,
                units: units,
                appliedSeams: []
            )
        }

        let horizontalSeams = seams.filter { $0.axis == .horizontal && $0.deltaPt > 0 }
            .sorted { $0.positionPt < $1.positionPt }
        let verticalSeams = seams.filter { $0.axis == .vertical && $0.deltaPt > 0 }
            .sorted { $0.positionPt < $1.positionPt }

        var curBuffer = buffer
        var curCanvas = canvasSize
        var curUnits = units
        var applied: [ElasticCutSeam] = []

        // Apply horizontal seams from bottom to top so earlier positions don't shift later ones
        // (and accumulate total canvas height expansion cleanly)
        if !horizontalSeams.isEmpty {
            let res = applyHorizontalSeams(
                horizontalSeams,
                to: curBuffer,
                units: curUnits,
                canvasSize: curCanvas
            )
            curBuffer = res.buffer
            curCanvas = res.canvasSize
            curUnits = res.units
            applied.append(contentsOf: horizontalSeams)
        }

        if !verticalSeams.isEmpty {
            let res = applyVerticalSeams(
                verticalSeams,
                to: curBuffer,
                units: curUnits,
                canvasSize: curCanvas
            )
            curBuffer = res.buffer
            curCanvas = res.canvasSize
            curUnits = res.units
            applied.append(contentsOf: verticalSeams)
        }

        let finalImage = curBuffer.makeCGImage() ?? makeEmptyCGImage(width: curBuffer.width, height: curBuffer.height)
        return ElasticSpliceResult(
            elasticBaseImage: finalImage,
            elasticBuffer: curBuffer,
            elasticCanvasSize: curCanvas,
            units: curUnits,
            appliedSeams: applied
        )
    }

    // MARK: - Horizontal & Vertical Splicing Implementation

    private static func applyHorizontalSeams(
        _ seams: [ElasticCutSeam],
        to buffer: RGBA8Buffer,
        units: [LayoutUnit],
        canvasSize: CGSize
    ) -> (buffer: RGBA8Buffer, canvasSize: CGSize, units: [LayoutUnit]) {
        let oldW = buffer.width
        let oldH = buffer.height
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        let scaleX = Double(oldW) / cw
        let scaleY = Double(oldH) / ch

        // Compute per-pixel-column total inserted height so canvas expands by the max column expansion
        var colMaxAddedPt = [Double](repeating: 0.0, count: oldW)
        for seam in seams {
            let span = seam.spanRangePt ?? (0.0...cw)
            let px0 = max(0, min(oldW - 1, Int(floor(span.lowerBound * scaleX))))
            let px1 = max(px0, min(oldW - 1, Int(ceil(span.upperBound * scaleX)) - 1))
            for px in px0...px1 {
                colMaxAddedPt[px] += seam.deltaPt
            }
        }
        let maxAddedPt = colMaxAddedPt.max() ?? 0.0
        guard maxAddedPt > 0.0 else {
            return (buffer, canvasSize, units)
        }

        let newCanvas = CGSize(width: cw, height: ch + maxAddedPt)
        let addedPxTotal = max(1, Int((maxAddedPt * scaleY).rounded()))
        let newH = oldH + addedPxTotal
        var out = RGBA8Buffer(width: oldW, height: newH)

        // Precompute pixel-level seam specs
        struct PxHSeam {
            let py: Int
            let deltaPx: Int
            let px0: Int
            let px1: Int
            let positionPt: Double
            let deltaPt: Double
            let span: ClosedRange<Double>?
        }
        let pxSeams = seams.map { s -> PxHSeam in
            let span = s.spanRangePt ?? (0.0...cw)
            let px0 = max(0, min(oldW - 1, Int(floor(span.lowerBound * scaleX))))
            let px1 = max(px0, min(oldW - 1, Int(ceil(span.upperBound * scaleX)) - 1))
            let py = max(0, min(oldH - 1, Int((s.positionPt * scaleY).rounded())))
            let dPx = max(1, Int((s.deltaPt * scaleY).rounded()))
            return PxHSeam(py: py, deltaPx: dPx, px0: px0, px1: px1, positionPt: s.positionPt, deltaPt: s.deltaPt, span: s.spanRangePt)
        }

        let cleanBg = sampleCleanBorderColor(in: buffer)

        // Fill column by column
        for px in 0..<oldW {
            let activeSeams = pxSeams.filter { px >= $0.px0 && px <= $0.px1 }.sorted { $0.py < $1.py }
            var dstY = 0
            var srcY = 0
            for s in activeSeams {
                while srcY < s.py && dstY < newH && srcY < oldH {
                    copyPixel(from: buffer, sx: px, sy: srcY, to: &out, dx: px, dy: dstY)
                    srcY += 1
                    dstY += 1
                }
                let repeatSrcY = max(0, min(oldH - 1, s.py))
                for _ in 0..<s.deltaPx where dstY < newH {
                    copyPixel(from: buffer, sx: px, sy: repeatSrcY, to: &out, dx: px, dy: dstY)
                    dstY += 1
                }
            }
            while srcY < oldH && dstY < newH {
                copyPixel(from: buffer, sx: px, sy: srcY, to: &out, dx: px, dy: dstY)
                srcY += 1
                dstY += 1
            }
            if dstY < newH {
                let bottomSrcY = oldH - 1
                let cLast = buffer.pixelRGB(x: px, y: bottomSrcY)
                let cPrev1 = buffer.pixelRGB(x: px, y: max(0, bottomSrcY - 1))
                let cPrev3 = buffer.pixelRGB(x: px, y: max(0, bottomSrcY - 3))
                let d1 = max(abs(cLast.r - cPrev1.r), max(abs(cLast.g - cPrev1.g), abs(cLast.b - cPrev1.b)))
                let d3 = max(abs(cLast.r - cPrev3.r), max(abs(cLast.g - cPrev3.g), abs(cLast.b - cPrev3.b)))
                let dBg = max(abs(cLast.r - cleanBg.r), max(abs(cLast.g - cleanBg.g), abs(cLast.b - cleanBg.b)))
                let isNonFlatBottomShadow = (d1 > 6) || (d3 > 10 && dBg > 12)
                if isNonFlatBottomShadow {
                    while dstY < newH {
                        let di = (dstY * oldW + px) * 4
                        out.pixels[di] = UInt8(max(0, min(255, cleanBg.r)))
                        out.pixels[di + 1] = UInt8(max(0, min(255, cleanBg.g)))
                        out.pixels[di + 2] = UInt8(max(0, min(255, cleanBg.b)))
                        out.pixels[di + 3] = 255
                        dstY += 1
                    }
                } else {
                    while dstY < newH {
                        copyPixel(from: buffer, sx: px, sy: bottomSrcY, to: &out, dx: px, dy: dstY)
                        dstY += 1
                    }
                }
            }
        }

        // Update all units' normalized coordinates (and solvedLayout if present) for newCanvas height
        let newH_pt = Double(newCanvas.height)
        let updatedUnits: [LayoutUnit] = units.map { unit in
            var u = unit
            u.quad = shiftQuadHorizontallySliced(u.quad, oldHeightPt: ch, newHeightPt: newH_pt, canvasWidthPt: cw, seams: seams)
            u.atoms = u.atoms.map { atom in
                Atom(
                    id: atom.id,
                    kind: atom.kind,
                    quad: shiftQuadHorizontallySliced(atom.quad, oldHeightPt: ch, newHeightPt: newH_pt, canvasWidthPt: cw, seams: seams),
                    sourceHint: atom.sourceHint,
                    baselineOffsetPt: atom.baselineOffsetPt,
                    advanceWidthPt: atom.advanceWidthPt,
                    heightPt: atom.heightPt,
                    isAmbiguous: atom.isAmbiguous
                )
            }
            if var solved = u.solvedLayout {
                let midXPt = Double(solved.canvasFramePt.midX)
                var dyShift = 0.0
                for s in seams {
                    let inSpan = s.spanRangePt.map { $0.contains(midXPt) } ?? true
                    if inSpan && Double(solved.canvasFramePt.minY) >= s.positionPt - 0.5 {
                        dyShift += s.deltaPt
                    }
                }
                solved.canvasFramePt.origin.y += CGFloat(dyShift)
                u.solvedLayout = solved
            }
            return u
        }

        return (out, newCanvas, updatedUnits)
    }

    private static func shiftQuadHorizontallySliced(
        _ quad: Quad,
        oldHeightPt: Double,
        newHeightPt: Double,
        canvasWidthPt: Double,
        seams: [ElasticCutSeam]
    ) -> Quad {
        func mapPt(_ p: CGPoint) -> CGPoint {
            let xPt = Double(p.x) * canvasWidthPt
            let yPt = Double(p.y) * oldHeightPt
            var shift = 0.0
            for s in seams {
                let inSpan = s.spanRangePt.map { $0.contains(xPt) } ?? true
                if inSpan && yPt >= s.positionPt - 0.5 {
                    shift += s.deltaPt
                }
            }
            return CGPoint(x: p.x, y: CGFloat((yPt + shift) / newHeightPt))
        }
        return Quad(
            tl: mapPt(quad.tl),
            tr: mapPt(quad.tr),
            bl: mapPt(quad.bl),
            br: mapPt(quad.br)
        )
    }

    private static func applyVerticalSeams(
        _ seams: [ElasticCutSeam],
        to buffer: RGBA8Buffer,
        units: [LayoutUnit],
        canvasSize: CGSize
    ) -> (buffer: RGBA8Buffer, canvasSize: CGSize, units: [LayoutUnit]) {
        let oldW = buffer.width
        let oldH = buffer.height
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        let scaleX = Double(oldW) / cw
        let scaleY = Double(oldH) / ch

        var rowMaxAddedPt = [Double](repeating: 0.0, count: oldH)
        for seam in seams {
            let span = seam.spanRangePt ?? (0.0...ch)
            let py0 = max(0, min(oldH - 1, Int(floor(span.lowerBound * scaleY))))
            let py1 = max(py0, min(oldH - 1, Int(ceil(span.upperBound * scaleY)) - 1))
            for py in py0...py1 {
                rowMaxAddedPt[py] += seam.deltaPt
            }
        }
        let maxAddedPt = rowMaxAddedPt.max() ?? 0.0
        guard maxAddedPt > 0.0 else {
            return (buffer, canvasSize, units)
        }

        let newCanvas = CGSize(width: cw + maxAddedPt, height: ch)
        let addedPxTotal = max(1, Int((maxAddedPt * scaleX).rounded()))
        let newW = oldW + addedPxTotal
        var out = RGBA8Buffer(width: newW, height: oldH)

        struct PxVSeam {
            let px: Int
            let deltaPx: Int
            let py0: Int
            let py1: Int
        }
        let pxSeams = seams.map { s -> PxVSeam in
            let span = s.spanRangePt ?? (0.0...ch)
            let py0 = max(0, min(oldH - 1, Int(floor(span.lowerBound * scaleY))))
            let py1 = max(py0, min(oldH - 1, Int(ceil(span.upperBound * scaleY)) - 1))
            let px = max(0, min(oldW - 1, Int((s.positionPt * scaleX).rounded())))
            let dPx = max(1, Int((s.deltaPt * scaleX).rounded()))
            return PxVSeam(px: px, deltaPx: dPx, py0: py0, py1: py1)
        }

        for py in 0..<oldH {
            let activeSeams = pxSeams.filter { py >= $0.py0 && py <= $0.py1 }.sorted { $0.px < $1.px }
            var dstX = 0
            var srcX = 0
            for s in activeSeams {
                while srcX < s.px && dstX < newW && srcX < oldW {
                    copyPixel(from: buffer, sx: srcX, sy: py, to: &out, dx: dstX, dy: py)
                    srcX += 1
                    dstX += 1
                }
                let repeatSrcX = max(0, min(oldW - 1, s.px))
                for _ in 0..<s.deltaPx where dstX < newW {
                    copyPixel(from: buffer, sx: repeatSrcX, sy: py, to: &out, dx: dstX, dy: py)
                    dstX += 1
                }
            }
            while srcX < oldW && dstX < newW {
                copyPixel(from: buffer, sx: srcX, sy: py, to: &out, dx: dstX, dy: py)
                srcX += 1
                dstX += 1
            }
            let rightSrcX = oldW - 1
            while dstX < newW {
                copyPixel(from: buffer, sx: rightSrcX, sy: py, to: &out, dx: dstX, dy: py)
                dstX += 1
            }
        }

        let newW_pt = Double(newCanvas.width)
        let updatedUnits: [LayoutUnit] = units.map { unit in
            var u = unit
            func mapPt(_ p: CGPoint) -> CGPoint {
                let xPt = Double(p.x) * cw
                let yPt = Double(p.y) * ch
                var shift = 0.0
                for s in seams {
                    let inSpan = s.spanRangePt.map { $0.contains(yPt) } ?? true
                    if inSpan && xPt >= s.positionPt - 0.5 {
                        shift += s.deltaPt
                    }
                }
                return CGPoint(x: CGFloat((xPt + shift) / newW_pt), y: p.y)
            }
            u.quad = Quad(tl: mapPt(u.quad.tl), tr: mapPt(u.quad.tr), bl: mapPt(u.quad.bl), br: mapPt(u.quad.br))
            u.atoms = u.atoms.map { atom in
                Atom(
                    id: atom.id,
                    kind: atom.kind,
                    quad: Quad(tl: mapPt(atom.quad.tl), tr: mapPt(atom.quad.tr), bl: mapPt(atom.quad.bl), br: mapPt(atom.quad.br)),
                    sourceHint: atom.sourceHint,
                    baselineOffsetPt: atom.baselineOffsetPt,
                    advanceWidthPt: atom.advanceWidthPt,
                    heightPt: atom.heightPt,
                    isAmbiguous: atom.isAmbiguous
                )
            }
            if var solved = u.solvedLayout {
                let midYPt = Double(solved.canvasFramePt.midY)
                var dxShift = 0.0
                for s in seams {
                    let inSpan = s.spanRangePt.map { $0.contains(midYPt) } ?? true
                    if inSpan && Double(solved.canvasFramePt.minX) >= s.positionPt - 0.5 {
                        dxShift += s.deltaPt
                    }
                }
                solved.canvasFramePt.origin.x += CGFloat(dxShift)
                u.solvedLayout = solved
            }
            return u
        }

        return (out, newCanvas, updatedUnits)
    }

    /// Splices `seams` into a pixel-resolution `protectedPixelMask` so protection coordinates
    /// remain aligned with `elasticBuffer`.
    public static func applySeamsToMask(
        _ seams: [ElasticCutSeam],
        mask: [UInt8],
        width: Int,
        height: Int,
        canvasSize: CGSize
    ) -> [UInt8] {
        guard !seams.isEmpty, width > 0, height > 0, mask.count == width * height else {
            return mask
        }
        var curMask = mask
        let curW = width
        var curH = height
        var curCanvas = canvasSize

        let horizontalSeams = seams.filter { $0.axis == .horizontal && $0.deltaPt > 0 }
            .sorted { $0.positionPt < $1.positionPt }
        if !horizontalSeams.isEmpty {
            let cw = max(1.0, Double(curCanvas.width))
            let ch = max(1.0, Double(curCanvas.height))
            let scaleX = Double(curW) / cw
            let scaleY = Double(curH) / ch
            var colMaxAddedPt = [Double](repeating: 0.0, count: curW)
            for s in horizontalSeams {
                let span = s.spanRangePt ?? (0.0...cw)
                let px0 = max(0, min(curW - 1, Int(floor(span.lowerBound * scaleX))))
                let px1 = max(px0, min(curW - 1, Int(ceil(span.upperBound * scaleX)) - 1))
                for px in px0...px1 { colMaxAddedPt[px] += s.deltaPt }
            }
            let maxAddedPt = colMaxAddedPt.max() ?? 0.0
            if maxAddedPt > 0.0 {
                let newH = curH + max(1, Int((maxAddedPt * scaleY).rounded()))
                var outMask = [UInt8](repeating: 0, count: curW * newH)
                let pxSeams = horizontalSeams.map { s -> (py: Int, dPx: Int, px0: Int, px1: Int) in
                    let span = s.spanRangePt ?? (0.0...cw)
                    return (
                        max(0, min(curH - 1, Int((s.positionPt * scaleY).rounded()))),
                        max(1, Int((s.deltaPt * scaleY).rounded())),
                        max(0, min(curW - 1, Int(floor(span.lowerBound * scaleX)))),
                        max(0, min(curW - 1, Int(ceil(span.upperBound * scaleX)) - 1))
                    )
                }
                for px in 0..<curW {
                    let active = pxSeams.filter { px >= $0.px0 && px <= $0.px1 }.sorted { $0.py < $1.py }
                    var dstY = 0
                    var srcY = 0
                    for s in active {
                        while srcY < s.py && dstY < newH && srcY < curH {
                            outMask[dstY * curW + px] = curMask[srcY * curW + px]
                            srcY += 1; dstY += 1
                        }
                        let val = curMask[max(0, min(curH - 1, s.py)) * curW + px]
                        for _ in 0..<s.dPx where dstY < newH {
                            outMask[dstY * curW + px] = val
                            dstY += 1
                        }
                    }
                    while srcY < curH && dstY < newH {
                        outMask[dstY * curW + px] = curMask[srcY * curW + px]
                        srcY += 1; dstY += 1
                    }
                }
                curMask = outMask
                curH = newH
                curCanvas = CGSize(width: cw, height: ch + maxAddedPt)
            }
        }

        let verticalSeams = seams.filter { $0.axis == .vertical && $0.deltaPt > 0 }
            .sorted { $0.positionPt < $1.positionPt }
        if !verticalSeams.isEmpty {
            let cw = max(1.0, Double(curCanvas.width))
            let ch = max(1.0, Double(curCanvas.height))
            let scaleX = Double(curW) / cw
            let scaleY = Double(curH) / ch
            var rowMaxAddedPt = [Double](repeating: 0.0, count: curH)
            for s in verticalSeams {
                let span = s.spanRangePt ?? (0.0...ch)
                let py0 = max(0, min(curH - 1, Int(floor(span.lowerBound * scaleY))))
                let py1 = max(py0, min(curH - 1, Int(ceil(span.upperBound * scaleY)) - 1))
                for py in py0...py1 { rowMaxAddedPt[py] += s.deltaPt }
            }
            let maxAddedPt = rowMaxAddedPt.max() ?? 0.0
            if maxAddedPt > 0.0 {
                let newW = curW + max(1, Int((maxAddedPt * scaleX).rounded()))
                var outMask = [UInt8](repeating: 0, count: newW * curH)
                let pxSeams = verticalSeams.map { s -> (px: Int, dPx: Int, py0: Int, py1: Int) in
                    let span = s.spanRangePt ?? (0.0...ch)
                    return (
                        max(0, min(curW - 1, Int((s.positionPt * scaleX).rounded()))),
                        max(1, Int((s.deltaPt * scaleX).rounded())),
                        max(0, min(curH - 1, Int(floor(span.lowerBound * scaleY)))),
                        max(0, min(curH - 1, Int(ceil(span.upperBound * scaleY)) - 1))
                    )
                }
                for py in 0..<curH {
                    let active = pxSeams.filter { py >= $0.py0 && py <= $0.py1 }.sorted { $0.px < $1.px }
                    var dstX = 0
                    var srcX = 0
                    for s in active {
                        while srcX < s.px && dstX < newW && srcX < curW {
                            outMask[py * newW + dstX] = curMask[py * curW + srcX]
                            srcX += 1; dstX += 1
                        }
                        let val = curMask[py * curW + max(0, min(curW - 1, s.px))]
                        for _ in 0..<s.dPx where dstX < newW {
                            outMask[py * newW + dstX] = val
                            dstX += 1
                        }
                    }
                    while srcX < curW && dstX < newW {
                        outMask[py * newW + dstX] = curMask[py * curW + srcX]
                        srcX += 1; dstX += 1
                    }
                }
                curMask = outMask
            }
        }

        return curMask
    }

    private static func sampleCleanBorderColor(in buffer: RGBA8Buffer) -> (r: Int, g: Int, b: Int) {
        let w = buffer.width
        let h = buffer.height
        var rs: [Int] = []
        var gs: [Int] = []
        var bs: [Int] = []
        let marginX = min(12, max(1, w / 16))
        let marginY = min(4, max(1, h / 16))

        let yRows = Array(0..<marginY) + Array(max(0, h - marginY)..<h)
        let xCols = Array(0..<marginX) + Array(max(0, w - marginX)..<w)
        for y in yRows {
            for x in xCols {
                let c = buffer.pixelRGB(x: x, y: y)
                rs.append(c.r); gs.append(c.g); bs.append(c.b)
            }
        }
        guard !rs.isEmpty else { return (255, 255, 255) }
        rs.sort(); gs.sort(); bs.sort()
        let mid = rs.count / 2
        return (rs[mid], gs[mid], bs[mid])
    }

    @inline(__always)
    private static func copyPixel(
        from src: RGBA8Buffer,
        sx: Int,
        sy: Int,
        to dst: inout RGBA8Buffer,
        dx: Int,
        dy: Int
    ) {
        let si = (sy * src.width + sx) * 4
        let di = (dy * dst.width + dx) * 4
        dst.pixels[di] = src.pixels[si]
        dst.pixels[di + 1] = src.pixels[si + 1]
        dst.pixels[di + 2] = src.pixels[si + 2]
        dst.pixels[di + 3] = src.pixels[si + 3]
    }

    private static func makeEmptyCGImage(width: Int, height: Int) -> CGImage {
        RGBA8Buffer(width: max(1, width), height: max(1, height)).makeCGImage()!
    }
}
