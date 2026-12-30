import CoreGraphics
import Foundation

public struct InkLayeringResult: Sendable {
    public var erasedBaseImage: CGImage
    public var erasedBuffer: RGBA8Buffer
    public var units: [LayoutUnit]
    /// Pixel-resolution protection mask (`buffer.width * buffer.height`).
    /// `0` = unprotected, `1` = protected gridline/curve/color-band/border, `2` = preserved/textured obstacle.
    public var protectedMask: [UInt8]
    public var obstacleMutationCount: Int
    public var residualRollbackCount: Int

    public init(
        erasedBaseImage: CGImage,
        erasedBuffer: RGBA8Buffer,
        units: [LayoutUnit],
        protectedMask: [UInt8],
        obstacleMutationCount: Int,
        residualRollbackCount: Int
    ) {
        self.erasedBaseImage = erasedBaseImage
        self.erasedBuffer = erasedBuffer
        self.units = units
        self.protectedMask = protectedMask
        self.obstacleMutationCount = obstacleMutationCount
        self.residualRollbackCount = residualRollbackCount
    }
}

/// Mechanism 3: Polarity-agnostic stroke-only alpha erasure, background plane fitting
/// (`.solid`, `.linearGradient2D`, `.textured`), gridline/color-band protection, and
/// residual stroke self-check with clean per-unit rollback.
public enum InkLayering {

    public static let residualRollbackThreshold: Double = 0.42

    public static func process(
        image: CGImage,
        units: [LayoutUnit],
        canvasSize: CGSize
    ) -> InkLayeringResult {
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        guard let sourceBuffer = RGBA8Buffer(cgImage: srgb) else {
            return InkLayeringResult(
                erasedBaseImage: srgb,
                erasedBuffer: RGBA8Buffer(width: max(1, srgb.width), height: max(1, srgb.height)),
                units: units,
                protectedMask: [],
                obstacleMutationCount: 0,
                residualRollbackCount: 0
            )
        }

        let w = sourceBuffer.width
        let h = sourceBuffer.height
        let unitPixelBoxes = units.map { unitRectPx(for: $0.quad, width: w, height: h) }

        // 1. Detect straight 1-3 px gridlines, dashed lines, chart curves, and color bands extending beyond unit quads.
        var protectedMask = detectProtectedStructures(
            in: sourceBuffer,
            unitRectsPx: unitPixelBoxes
        )

        // Also mark non-erasable units (.preserveOriginal, .lens, standalone formula/code, curved) in protectedMask (`2`).
        for (idx, unit) in units.enumerated() {
            if unit.degradation == .preserveOriginal
                || unit.degradation == .lens
                || unit.isStandaloneFormulaOrCode
                || unit.isCurvedOrWordArt {
                let r = unitPixelBoxes[idx]
                for py in r.y0...r.y1 {
                    let rowOff = py * w
                    for px in r.x0...r.x1 where protectedMask[rowOff + px] == 0 {
                        protectedMask[rowOff + px] = 2
                    }
                }
            }
        }

        var workingBuffer = sourceBuffer
        var updatedUnits = units
        var rollbackCount = 0

        // 2. Per-unit rectified background fitting, polarity-agnostic alpha erasure, and residual self-check.
        for idx in updatedUnits.indices {
            var unit = updatedUnits[idx]
            if unit.degradation == .preserveOriginal
                || unit.degradation == .lens
                || unit.isStandaloneFormulaOrCode
                || unit.isCurvedOrWordArt {
                updatedUnits[idx] = unit
                continue
            }

            let outcome = eraseSingleUnit(
                unit: unit,
                unitIndex: idx,
                sourceBuffer: sourceBuffer,
                workingBuffer: &workingBuffer,
                protectedMask: protectedMask,
                unitPixelBoxes: unitPixelBoxes,
                canvasSize: canvasSize
            )
            unit.bgModel = outcome.bgModel
            unit.erasureResidual = outcome.residual
            if outcome.rolledBack {
                unit.degradation = .lens
                unit.verified = false
                rollbackCount += 1
            } else if outcome.bgModel == .textured {
                unit.degradation = .lens
                unit.verified = false
            }
            updatedUnits[idx] = unit
        }

        // 3. Enforce hard invariant: zero mutations on protected structure pixels (`protectedMask == 1`).
        var obstacleMutationCount = 0
        for i in 0..<(w * h) where protectedMask[i] == 1 {
            let p = i * 4
            if workingBuffer.pixels[p] != sourceBuffer.pixels[p]
                || workingBuffer.pixels[p + 1] != sourceBuffer.pixels[p + 1]
                || workingBuffer.pixels[p + 2] != sourceBuffer.pixels[p + 2]
                || workingBuffer.pixels[p + 3] != sourceBuffer.pixels[p + 3] {
                obstacleMutationCount += 1
                workingBuffer.pixels[p] = sourceBuffer.pixels[p]
                workingBuffer.pixels[p + 1] = sourceBuffer.pixels[p + 1]
                workingBuffer.pixels[p + 2] = sourceBuffer.pixels[p + 2]
                workingBuffer.pixels[p + 3] = sourceBuffer.pixels[p + 3]
            }
        }

        let erasedImage = workingBuffer.makeCGImage() ?? srgb
        return InkLayeringResult(
            erasedBaseImage: erasedImage,
            erasedBuffer: workingBuffer,
            units: updatedUnits,
            protectedMask: protectedMask,
            obstacleMutationCount: obstacleMutationCount,
            residualRollbackCount: rollbackCount
        )
    }

    /// Evaluates a `LocalBackgroundModel` at normalized `[0, 1] x [0, 1]` local unit coordinates.
    public static func evaluateBackground(
        _ model: LocalBackgroundModel,
        normX: Double,
        normY: Double
    ) -> (r: Double, g: Double, b: Double) {
        switch model {
        case .solid(let r, let g, let b):
            return (Double(r), Double(g), Double(b))
        case .linearGradient2D(let r0, let rx, let ry, let g0, let gx, let gy, let b0, let bx, let by):
            let r = max(0.0, min(255.0, r0 + rx * normX + ry * normY))
            let g = max(0.0, min(255.0, g0 + gx * normX + gy * normY))
            let b = max(0.0, min(255.0, b0 + bx * normX + by * normY))
            return (r, g, b)
        case .textured:
            return (255.0, 255.0, 255.0)
        }
    }

    // MARK: - Gridline, Dashed-Line, Curve & Color-Band Protection

    private struct PixelBox {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int

        func contains(x: Int, y: Int, margin: Int = 0) -> Bool {
            x >= (x0 - margin) && x <= (x1 + margin) && y >= (y0 - margin) && y <= (y1 + margin)
        }
    }

    private static func unitRectPx(for quad: Quad, width: Int, height: Int) -> PixelBox {
        let r = quad.boundingRect
        let x0 = max(0, min(width - 1, Int(floor(Double(r.minX) * Double(width)))))
        let y0 = max(0, min(height - 1, Int(floor(Double(r.minY) * Double(height)))))
        let x1 = max(x0, min(width - 1, Int(ceil(Double(r.maxX) * Double(width))) - 1))
        let y1 = max(y0, min(height - 1, Int(ceil(Double(r.maxY) * Double(height))) - 1))
        return PixelBox(x0: x0, y0: y0, x1: x1, y1: y1)
    }

    private static func detectProtectedStructures(
        in buffer: RGBA8Buffer,
        unitRectsPx: [PixelBox]
    ) -> [UInt8] {
        let w = buffer.width
        let h = buffer.height
        var mask = [UInt8](repeating: 0, count: w * h)
        guard w >= 12, h >= 12 else { return mask }

        @inline(__always)
        func isInsideAnyUnit(x: Int, y: Int, margin: Int = 1) -> Bool {
            for box in unitRectsPx {
                if box.contains(x: x, y: y, margin: margin) { return true }
            }
            return false
        }

        // A. Detect 1-3 px horizontal gridlines & dashed lines (including segments passing behind text).
        // A pixel at (x, y) is a horizontal thin-line candidate if it contrasts strongly against vertical
        // neighbors +-2..3 px away while those neighbors agree closely (or mark a color-band boundary).
        var hLineCandidate = [Bool](repeating: false, count: w * h)
        for y in 2..<(h - 2) {
            for x in 0..<w {
                let c = buffer.pixelRGB(x: x, y: y)
                let above = buffer.pixelRGB(x: x, y: max(0, y - 3))
                let below = buffer.pixelRGB(x: x, y: min(h - 1, y + 3))
                let above2 = buffer.pixelRGB(x: x, y: max(0, y - 2))
                let below2 = buffer.pixelRGB(x: x, y: min(h - 1, y + 2))
                let dA = rgbDistance(c, above)
                let dB = rgbDistance(c, below)
                let dAB = rgbDistance(above, below)
                let dA2 = rgbDistance(c, above2)
                let dB2 = rgbDistance(c, below2)
                let dAB2 = rgbDistance(above2, below2)
                let lumC = pixelLuminance(c)
                let lumA = pixelLuminance(above), lumB = pixelLuminance(below)
                let lumA2 = pixelLuminance(above2), lumB2 = pixelLuminance(below2)

                let thinLine = (dA >= 24.0 && dB >= 24.0 && dAB <= 34.0)
                    || (dA2 >= 24.0 && dB2 >= 24.0 && dAB2 <= 34.0)
                    || (lumC > lumA + 4.0 && lumC > lumB + 4.0 && dA >= 16.0 && dB >= 16.0 && dAB <= 26.0)
                    || (lumC > lumA2 + 4.0 && lumC > lumB2 + 4.0 && dA2 >= 16.0 && dB2 >= 16.0 && dAB2 <= 26.0)
                if thinLine {
                    hLineCandidate[y * w + x] = true
                }
            }
        }

        // Group horizontal runs (bridging dashed gaps / glyph crossings up to 14 px) that extend beyond unit quads.
        for y in 2..<(h - 2) {
            let rowOff = y * w
            var x = 0
            while x < w {
                if !hLineCandidate[rowOff + x] { x += 1; continue }
                let runStart = x
                var runEnd = x
                var refColor = buffer.pixelRGB(x: x, y: y)
                var activeCount = 1
                var outsideUnitCount = isInsideAnyUnit(x: x, y: y) ? 0 : 1
                var gap = 0
                x += 1
                while x < w && gap <= 14 {
                    if hLineCandidate[rowOff + x] {
                        let cur = buffer.pixelRGB(x: x, y: y)
                        if rgbDistance(cur, refColor) <= 45.0 {
                            runEnd = x
                            activeCount += 1
                            if !isInsideAnyUnit(x: x, y: y) { outsideUnitCount += 1 }
                            refColor = (
                                (refColor.r * 3 + cur.r) / 4,
                                (refColor.g * 3 + cur.g) / 4,
                                (refColor.b * 3 + cur.b) / 4,
                                255
                            )
                            gap = 0
                            x += 1
                            continue
                        }
                    }
                    // Allow bridging if the pixel at (x, y) itself matches the line color inside a unit quad
                    let cur = buffer.pixelRGB(x: x, y: y)
                    if isInsideAnyUnit(x: x, y: y) && rgbDistance(cur, refColor) <= 28.0 {
                        runEnd = x
                        activeCount += 1
                        gap = 0
                    } else {
                        gap += 1
                    }
                    x += 1
                }

                let span = runEnd - runStart + 1
                let density = Double(activeCount) / Double(max(1, span))
                if span >= 28 && outsideUnitCount >= 8 && density >= 0.40 {
                    for px in runStart...runEnd {
                        let cur = buffer.pixelRGB(x: px, y: y)
                        if hLineCandidate[rowOff + px] || rgbDistance(cur, refColor) <= 30.0 {
                            mask[rowOff + px] = 1
                            // Protect up to +/-1 px vertical thickness if it shares the line color
                            for dy in [-1, 1] {
                                let ny = y + dy
                                if ny >= 0 && ny < h {
                                    let nc = buffer.pixelRGB(x: px, y: ny)
                                    if rgbDistance(nc, refColor) <= 24.0 {
                                        mask[ny * w + px] = 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // B. Detect 1-3 px vertical gridlines & dashed lines.
        var vLineCandidate = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let rowOff = y * w
            for x in 2..<(w - 2) {
                let c = buffer.pixelRGB(x: x, y: y)
                let left = buffer.pixelRGB(x: max(0, x - 3), y: y)
                let right = buffer.pixelRGB(x: min(w - 1, x + 3), y: y)
                let left2 = buffer.pixelRGB(x: max(0, x - 2), y: y)
                let right2 = buffer.pixelRGB(x: min(w - 1, x + 2), y: y)
                let dL = rgbDistance(c, left), dR = rgbDistance(c, right), dLR = rgbDistance(left, right)
                let dL2 = rgbDistance(c, left2), dR2 = rgbDistance(c, right2), dLR2 = rgbDistance(left2, right2)
                let lumC = pixelLuminance(c)
                let lumL = pixelLuminance(left), lumR = pixelLuminance(right)
                let lumL2 = pixelLuminance(left2), lumR2 = pixelLuminance(right2)
                let thinLine = (dL >= 24.0 && dR >= 24.0 && dLR <= 34.0)
                    || (dL2 >= 24.0 && dR2 >= 24.0 && dLR2 <= 34.0)
                    || (lumC > lumL + 4.0 && lumC > lumR + 4.0 && dL >= 16.0 && dR >= 16.0 && dLR <= 26.0)
                    || (lumC > lumL2 + 4.0 && lumC > lumR2 + 4.0 && dL2 >= 16.0 && dR2 >= 16.0 && dLR2 <= 26.0)
                if thinLine {
                    vLineCandidate[rowOff + x] = true
                }
            }
        }

        for x in 2..<(w - 2) {
            var y = 0
            while y < h {
                if !vLineCandidate[y * w + x] { y += 1; continue }
                let runStart = y
                var runEnd = y
                var refColor = buffer.pixelRGB(x: x, y: y)
                var activeCount = 1
                var outsideUnitCount = isInsideAnyUnit(x: x, y: y) ? 0 : 1
                var gap = 0
                y += 1
                while y < h && gap <= 14 {
                    if vLineCandidate[y * w + x] {
                        let cur = buffer.pixelRGB(x: x, y: y)
                        if rgbDistance(cur, refColor) <= 45.0 {
                            runEnd = y
                            activeCount += 1
                            if !isInsideAnyUnit(x: x, y: y) { outsideUnitCount += 1 }
                            refColor = (
                                (refColor.r * 3 + cur.r) / 4,
                                (refColor.g * 3 + cur.g) / 4,
                                (refColor.b * 3 + cur.b) / 4,
                                255
                            )
                            gap = 0
                            y += 1
                            continue
                        }
                    }
                    let cur = buffer.pixelRGB(x: x, y: y)
                    if isInsideAnyUnit(x: x, y: y) && rgbDistance(cur, refColor) <= 28.0 {
                        runEnd = y
                        activeCount += 1
                        gap = 0
                    } else {
                        gap += 1
                    }
                    y += 1
                }

                let span = runEnd - runStart + 1
                let density = Double(activeCount) / Double(max(1, span))
                if span >= 24 && outsideUnitCount >= 6 && density >= 0.40 {
                    for py in runStart...runEnd {
                        let cur = buffer.pixelRGB(x: x, y: py)
                        if vLineCandidate[py * w + x] || rgbDistance(cur, refColor) <= 30.0 {
                            mask[py * w + x] = 1
                            for dx in [-1, 1] {
                                let nx = x + dx
                                if nx >= 0 && nx < w {
                                    let nc = buffer.pixelRGB(x: nx, y: py)
                                    if rgbDistance(nc, refColor) <= 24.0 {
                                        mask[py * w + nx] = 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // C. Detect color-band edges & curved chart/map strokes extending from outside unit quads into unit quads.
        // Compute local contrast against 5x5 coarse neighborhood median-like reference (corner-average).
        var edgePixel = [Bool](repeating: false, count: w * h)
        for y in 1..<(h - 1) {
            let rowOff = y * w
            for x in 1..<(w - 1) {
                let c = buffer.pixelRGB(x: x, y: y)
                let cL = buffer.pixelRGB(x: x - 1, y: y)
                let cR = buffer.pixelRGB(x: x + 1, y: y)
                let cU = buffer.pixelRGB(x: x, y: y - 1)
                let cD = buffer.pixelRGB(x: x, y: y + 1)
                let dL = rgbDistance(c, cL), dR = rgbDistance(c, cR)
                let dU = rgbDistance(c, cU), dD = rgbDistance(c, cD)
                let maxGrad = max(max(dL, dR), max(dU, dD))
                let lumC = pixelLuminance(c)
                let brightRidgeH = lumC > pixelLuminance(cL) + 4.0 && lumC > pixelLuminance(cR) + 4.0
                    && dL >= 16.0 && dR >= 16.0 && rgbDistance(cL, cR) <= 26.0
                let brightRidgeV = lumC > pixelLuminance(cU) + 4.0 && lumC > pixelLuminance(cD) + 4.0
                    && dU >= 16.0 && dD >= 16.0 && rgbDistance(cU, cD) <= 26.0
                if maxGrad >= 26.0 || brightRidgeH || brightRidgeV {
                    edgePixel[rowOff + x] = true
                }
            }
        }

        // Seed connected-component flood from edge pixels strictly OUTSIDE unit quads (margin 2 px),
        // then trace smoothly along matching color (<= 30 RGB) through unit quads when connected!
        // To avoid tracing a background color inside a button/box, only trace pixels that also have local
        // thin-line or boundary contrast (or narrow band <= 6 px thick).
        var visited = [Bool](repeating: false, count: w * h)
        var queue = [(Int, Int)]()
        queue.reserveCapacity(1024)

        for sy in 2..<(h - 2) {
            for sx in 2..<(w - 2) {
                let sIdx = sy * w + sx
                guard edgePixel[sIdx], !visited[sIdx], !isInsideAnyUnit(x: sx, y: sy, margin: 2) else { continue }
                // Check if pixel is part of a distinct foreground stroke/band relative to 7-px outer ring
                let seedC = buffer.pixelRGB(x: sx, y: sy)
                let bgRef = outerRingMedianColor(in: buffer, x: sx, y: sy, radius: 5)
                let seedDist = rgbDistance(seedC, bgRef)
                let isBrightStroke = pixelLuminance(seedC) > pixelLuminance(bgRef) + 6.0 && seedDist >= 16.0
                guard seedDist >= 26.0 || isBrightStroke else { continue }

                visited[sIdx] = true
                queue.removeAll(keepingCapacity: true)
                queue.append((sx, sy))
                var head = 0
                var minX = sx, maxX = sx, minY = sy, maxY = sy
                var outsideCount = 1

                while head < queue.count {
                    let (cx, cy) = queue[head]
                    head += 1
                    minX = min(minX, cx); maxX = max(maxX, cx)
                    minY = min(minY, cy); maxY = max(maxY, cy)

                    for dy in -1...1 {
                        for dx in -1...1 where !(dx == 0 && dy == 0) {
                            let nx = cx + dx
                            let ny = cy + dy
                            guard nx >= 1, nx < w - 1, ny >= 1, ny < h - 1 else { continue }
                            let ni = ny * w + nx
                            guard !visited[ni] else { continue }
                            let nc = buffer.pixelRGB(x: nx, y: ny)
                            guard rgbDistance(nc, seedC) <= 32.0 else { continue }

                            let inside = isInsideAnyUnit(x: nx, y: ny, margin: 0)
                            if !inside || edgePixel[ni] || isThinStrokePixel(in: buffer, x: nx, y: ny, refColor: seedC) {
                                visited[ni] = true
                                queue.append((nx, ny))
                                if !inside { outsideCount += 1 }
                            }
                        }
                    }
                    if queue.count > 25000 { break }
                }

                let span = max(maxX - minX + 1, maxY - minY + 1)
                let bbW = maxX - minX + 1
                let bbH = maxY - minY + 1
                let bbArea = max(1, bbW * bbH)
                let fillRatio = Double(queue.count) / Double(bbArea)
                let isThinOrNarrowBand = min(bbW, bbH) <= 8 || fillRatio <= 0.32
                if span >= 20 && outsideCount >= 10 && isThinOrNarrowBand {
                    for (px, py) in queue {
                        mask[py * w + px] = 1
                    }
                }
            }
        }

        return mask
    }

    private static func isThinStrokePixel(
        in buffer: RGBA8Buffer,
        x: Int,
        y: Int,
        refColor: (r: Int, g: Int, b: Int, a: Int)
    ) -> Bool {
        let r = 4
        var diffCount = 0
        let refLum = pixelLuminance(refColor)
        let probes = [
            (x - r, y), (x + r, y), (x, y - r), (x, y + r)
        ]
        for (px, py) in probes {
            if px >= 0, px < buffer.width, py >= 0, py < buffer.height {
                let probe = buffer.pixelRGB(x: px, y: py)
                let dist = rgbDistance(probe, refColor)
                if dist >= 28.0 || (refLum > pixelLuminance(probe) + 6.0 && dist >= 16.0) {
                    diffCount += 1
                }
            }
        }
        return diffCount >= 2
    }

    private static func outerRingMedianColor(
        in buffer: RGBA8Buffer,
        x: Int,
        y: Int,
        radius: Int
    ) -> (r: Int, g: Int, b: Int, a: Int) {
        let pts = [
            (max(0, x - radius), max(0, y - radius)),
            (min(buffer.width - 1, x + radius), max(0, y - radius)),
            (max(0, x - radius), min(buffer.height - 1, y + radius)),
            (min(buffer.width - 1, x + radius), min(buffer.height - 1, y + radius))
        ]
        var rs: [Int] = []
        var gs: [Int] = []
        var bs: [Int] = []
        for (px, py) in pts {
            let c = buffer.pixelRGB(x: px, y: py)
            rs.append(c.r); gs.append(c.g); bs.append(c.b)
        }
        rs.sort(); gs.sort(); bs.sort()
        return (rs[1], gs[1], bs[1], 255)
    }

    // MARK: - Single-Unit Background Fitting, Alpha Projection & Self-Check

    private struct BgSample {
        let u: Double
        let v: Double
        let r: Double
        let g: Double
        let b: Double
        let isPerimeter: Bool
    }

    private struct SingleUnitErasureOutcome {
        let bgModel: LocalBackgroundModel
        let residual: Double
        let rolledBack: Bool
    }

    private static func eraseSingleUnit(
        unit: LayoutUnit,
        unitIndex: Int,
        sourceBuffer: RGBA8Buffer,
        workingBuffer: inout RGBA8Buffer,
        protectedMask: [UInt8],
        unitPixelBoxes: [PixelBox],
        canvasSize: CGSize
    ) -> SingleUnitErasureOutcome {
        let paddingPt = 5.0
        guard let patch = PatchRectifier.rectifyPatch(
            from: sourceBuffer,
            quad: unit.quad,
            canvasSize: canvasSize,
            paddingPt: paddingPt
        ) else {
            return SingleUnitErasureOutcome(bgModel: unit.bgModel, residual: 1.0, rolledBack: true)
        }

        let pw = patch.buffer.width
        let ph = patch.buffer.height
        let contentRect = patch.localContentRectPx
        let cx0 = max(0, Int(floor(Double(contentRect.minX))))
        let cy0 = max(0, Int(floor(Double(contentRect.minY))))
        let cx1 = min(pw - 1, Int(ceil(Double(contentRect.maxX))) - 1)
        let cy1 = min(ph - 1, Int(ceil(Double(contentRect.maxY))) - 1)
        guard cx1 > cx0, cy1 > cy0 else {
            return SingleUnitErasureOutcome(bgModel: unit.bgModel, residual: 1.0, rolledBack: true)
        }

        let scaleX = Double(sourceBuffer.width) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(sourceBuffer.height) / max(1.0, Double(canvasSize.height))

        // Map protectedMask and neighbor unit exclusion into rectified patch space
        var patchProtected = [Bool](repeating: false, count: pw * ph)
        var patchNeighbor = [Bool](repeating: false, count: pw * ph)
        for py in 0..<ph {
            for px in 0..<pw {
                let cPt = patch.patchPxToCanvas.apply(to: CGPoint(x: Double(px) + 0.5, y: Double(py) + 0.5))
                let sx = Int(floor(Double(cPt.x) * scaleX))
                let sy = Int(floor(Double(cPt.y) * scaleY))
                if sx >= 0, sx < sourceBuffer.width, sy >= 0, sy < sourceBuffer.height {
                    if protectedMask[sy * sourceBuffer.width + sx] != 0 {
                        patchProtected[py * pw + px] = true
                    }
                    for (otherIdx, box) in unitPixelBoxes.enumerated() where otherIdx != unitIndex {
                        if box.contains(x: sx, y: sy, margin: 0) {
                            patchNeighbor[py * pw + px] = true
                            break
                        }
                    }
                }
            }
        }

        // Compute per-pixel gradient magnitude in rectified patch
        var patchGrad = [Double](repeating: 0.0, count: pw * ph)
        for py in 1..<(ph - 1) {
            for px in 1..<(pw - 1) {
                let cL = patch.buffer.pixelRGB(x: px - 1, y: py)
                let cR = patch.buffer.pixelRGB(x: px + 1, y: py)
                let cU = patch.buffer.pixelRGB(x: px, y: py - 1)
                let cD = patch.buffer.pixelRGB(x: px, y: py + 1)
                let gx = rgbDistance(cR, cL) * 0.5
                let gy = rgbDistance(cD, cU) * 0.5
                patchGrad[py * pw + px] = hypot(gx, gy)
            }
        }

        // Sample perimeter + low-gradient interior pixels (avoiding protected lines/neighbor units)
        let cw = max(1.0, Double(contentRect.width))
        let ch = max(1.0, Double(contentRect.height))

        var perimeterSamples: [BgSample] = []
        var interiorLowGradSamples: [BgSample] = []
        var rawPerimCount = 0
        var highGradPerimCount = 0

        for py in 0..<ph {
            for px in 0..<pw {
                let idx = py * pw + px
                if patchProtected[idx] || patchNeighbor[idx] { continue }
                let inContent = px >= cx0 && px <= cx1 && py >= cy0 && py <= cy1
                let gVal = patchGrad[idx]
                let c = patch.buffer.pixelRGB(x: px, y: py)
                let u = (Double(px) + 0.5 - Double(contentRect.minX)) / cw
                let v = (Double(py) + 0.5 - Double(contentRect.minY)) / ch
                if !inContent {
                    rawPerimCount += 1
                    if gVal > 22.0 {
                        highGradPerimCount += 1
                    } else {
                        perimeterSamples.append(BgSample(u: u, v: v, r: Double(c.r), g: Double(c.g), b: Double(c.b), isPerimeter: true))
                    }
                } else if gVal <= 12.0 {
                    interiorLowGradSamples.append(BgSample(u: u, v: v, r: Double(c.r), g: Double(c.g), b: Double(c.b), isPerimeter: false))
                }
            }
        }

        // Compute dominant flat perimeter cluster so inline code-capsule borders touching the tight
        // OCR perimeter don't misclassify a pure solid white/dark page as `.textured`.
        var dominantClusterSamples: [BgSample] = []
        var dominantClusterMed: (r: Double, g: Double, b: Double) = (255, 255, 255)
        var dominantClusterRatio = 0.0
        var dominantClusterStd = 99.0
        if perimeterSamples.count >= 8 {
            let pMedR = median(perimeterSamples.map(\.r))
            let pMedG = median(perimeterSamples.map(\.g))
            let pMedB = median(perimeterSamples.map(\.b))
            let cluster = perimeterSamples.filter { s in
                let d = sqrt((s.r - pMedR) * (s.r - pMedR) + (s.g - pMedG) * (s.g - pMedG) + (s.b - pMedB) * (s.b - pMedB))
                return d <= 18.0
            }
            dominantClusterRatio = Double(cluster.count) / Double(perimeterSamples.count)
            if cluster.count >= 8 {
                let cMedR = median(cluster.map(\.r))
                let cMedG = median(cluster.map(\.g))
                let cMedB = median(cluster.map(\.b))
                dominantClusterMed = (cMedR, cMedG, cMedB)
                dominantClusterStd = bgSampleStdDev(samples: cluster) { _ in (cMedR, cMedG, cMedB) }
                dominantClusterSamples = cluster
            }
        }
        let hasDominantSolidPerimeter = dominantClusterSamples.count >= 12
            && dominantClusterRatio >= 0.65
            && dominantClusterStd <= 5.5

        if rawPerimCount >= 16 {
            let highGradRatio = Double(highGradPerimCount) / Double(rawPerimCount)
            if perimeterSamples.count < 8 || highGradRatio > 0.55 || (highGradRatio > 0.35 && !hasDominantSolidPerimeter) {
                return SingleUnitErasureOutcome(bgModel: .textured, residual: 1.0, rolledBack: false)
            }
        }

        var allSamples = perimeterSamples
        if allSamples.count < 16 {
            allSamples.append(contentsOf: interiorLowGradSamples)
        } else if !interiorLowGradSamples.isEmpty {
            // Keep interior low-gradient samples within reasonable distance of perimeter envelope
            let pRs = perimeterSamples.map(\.r).sorted()
            let pGs = perimeterSamples.map(\.g).sorted()
            let pBs = perimeterSamples.map(\.b).sorted()
            let rRange = (pRs.first! - 28.0)...(pRs.last! + 28.0)
            let gRange = (pGs.first! - 28.0)...(pGs.last! + 28.0)
            let bRange = (pBs.first! - 28.0)...(pBs.last! + 28.0)
            for s in interiorLowGradSamples {
                if rRange.contains(s.r) && gRange.contains(s.g) && bRange.contains(s.b) {
                    allSamples.append(s)
                }
            }
        }

        if allSamples.isEmpty {
            return SingleUnitErasureOutcome(bgModel: .textured, residual: 1.0, rolledBack: false)
        }

        // Fit Model 1: Solid color (median + stdDev, or dominant flat perimeter cluster for pages with inline code pills)
        let medR = median(allSamples.map(\.r))
        let medG = median(allSamples.map(\.g))
        let medB = median(allSamples.map(\.b))
        let solidStd = bgSampleStdDev(samples: allSamples) { _ in (medR, medG, medB) }

        let bgModel: LocalBackgroundModel
        if solidStd <= 6.0 {
            bgModel = .solid(
                r: UInt8(max(0, min(255, Int(medR.rounded())))),
                g: UInt8(max(0, min(255, Int(medG.rounded())))),
                b: UInt8(max(0, min(255, Int(medB.rounded()))))
            )
        } else if hasDominantSolidPerimeter {
            bgModel = .solid(
                r: UInt8(max(0, min(255, Int(dominantClusterMed.r.rounded())))),
                g: UInt8(max(0, min(255, Int(dominantClusterMed.g.rounded())))),
                b: UInt8(max(0, min(255, Int(dominantClusterMed.b.rounded()))))
            )
        } else {
            // Fit Model 2: 2D linear RGB plane via 3x3 least squares with 1 IRLS trimming pass
            let pts = allSamples.map { (u: $0.u, v: $0.v, r: $0.r, g: $0.g, b: $0.b) }
            guard let firstPlane = fitLinearPlane2D(samples: pts) else {
                return SingleUnitErasureOutcome(bgModel: .textured, residual: solidStd, rolledBack: false)
            }
            let errs = allSamples.map { s -> Double in
                let p = evaluateBackground(firstPlane, normX: s.u, normY: s.v)
                return sqrt(((s.r - p.r) * (s.r - p.r) + (s.g - p.g) * (s.g - p.g) + (s.b - p.b) * (s.b - p.b)) / 3.0)
            }
            let medErr = median(errs)
            let cutoff = max(16.0, medErr * 2.5)
            let inliers = zip(allSamples, errs).filter { $0.1 <= cutoff }.map(\.0)
            let finalPlane: LocalBackgroundModel
            if inliers.count >= 9,
               let refit = fitLinearPlane2D(samples: inliers.map { (u: $0.u, v: $0.v, r: $0.r, g: $0.g, b: $0.b) }) {
                finalPlane = refit
            } else {
                finalPlane = firstPlane
            }

            let evalSamples = inliers.count >= 9 ? inliers : allSamples
            let planeStd = bgSampleStdDev(samples: evalSamples) { s in
                evaluateBackground(finalPlane, normX: s.u, normY: s.v)
            }
            // Also verify perimeter fit itself isn't high-variance texture
            let perimStd = perimeterSamples.count >= 8
                ? bgSampleStdDev(samples: perimeterSamples) { s in evaluateBackground(finalPlane, normX: s.u, normY: s.v) }
                : planeStd
            if max(planeStd, perimStd * 0.92) <= 14.0 {
                bgModel = finalPlane
            } else {
                return SingleUnitErasureOutcome(bgModel: .textured, residual: planeStd, rolledBack: false)
            }
        }

        // Two-Tier Erasure Mode:
        // Tier 1 (Seamless Solid Cover): For clean axis-aligned `.solid` document/UI units with ZERO
        // crossing protected lines/curves/borders inside the unit rect, wipe the entire content rect
        // (plus subtle inline-pill padding within 3 px) cleanly with the solid background color.
        // This completely eliminates white-on-gray inline-code-pill ghosting and false rollbacks.
        // Tier 2 (Protected Stroke-Only Alpha): For gradients, tilted units, or any unit crossed by
        // protected gridlines/curves/color-bands, use polarity-agnostic stroke-only alpha projection.
        var protectedInsideCount = 0
        for py in max(0, cy0 - 1)...min(ph - 1, cy1 + 1) {
            let rowOff = py * pw
            for px in max(0, cx0 - 1)...min(pw - 1, cx1 + 1) {
                if patchProtected[rowOff + px] {
                    protectedInsideCount += 1
                }
            }
        }
        let isAxisAligned = abs(unit.quad.angleDeg(in: canvasSize)) < 2.0
        if case .solid(let sr, let sg, let sb) = bgModel,
           protectedInsideCount == 0,
           isAxisAligned {
            // Only use Tier 1 clean solid cover when interior non-background pixels share the same
            // luminance polarity as the primary text (e.g. dark text + subtle gray inline code pills on white,
            // or light text + subtle dark-gray inline code pills on dark). If opposite-polarity bright/dark
            // graphics or vivid multi-color icons sit inside the box, fall through to Tier 2 stroke-only + self-check.
            let bgLum = 0.299 * Double(sr) + 0.587 * Double(sg) + 0.114 * Double(sb)
            let bgRef = (r: Int(sr), g: Int(sg), b: Int(sb), a: 255)
            var darkerCount = 0
            var lighterCount = 0
            var subtleBrightHighlightCount = 0
            var vividGraphicCount = 0
            for py in cy0...cy1 {
                let rowOff = py * pw
                for px in cx0...cx1 {
                    let idx = rowOff + px
                    if patchProtected[idx] || patchNeighbor[idx] { continue }
                    let c = patch.buffer.pixelRGB(x: px, y: py)
                    let dist = rgbDistance(c, bgRef)
                    let pLum = 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
                    if pLum > bgLum + 8.0 && dist >= 12.0 {
                        subtleBrightHighlightCount += 1
                    }
                    if dist < 32.0 { continue }
                    if pLum < bgLum - 28.0 { darkerCount += 1 }
                    else if pLum > bgLum + 28.0 { lighterCount += 1 }
                    let chroma = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b))
                    if chroma >= 95 && dist >= 75.0 { vividGraphicCount += 1 }
                }
            }
            let totalStrong = max(1, darkerCount + lighterCount)
            let minorPolarityRatio = Double(min(darkerCount, lighterCount)) / Double(totalStrong)
            let hasMixedOppositePolarity = min(darkerCount, lighterCount) >= 16 && minorPolarityRatio >= 0.08
            let hasBrightMapLineOnDarkInk = darkerCount > lighterCount * 2 && subtleBrightHighlightCount >= 8
            let hasVividEmbeddedGraphic = vividGraphicCount >= max(24, totalStrong / 5)

            if !hasMixedOppositePolarity && !hasBrightMapLineOnDarkInk && !hasVividEmbeddedGraphic {
                var solidOverlay = RGBA8Buffer(width: pw, height: ph)
                let padY = 3
                let padX = 4
                let fillY0 = max(0, cy0 - padY)
                let fillY1 = min(ph - 1, cy1 + padY)
                let fillX0 = max(0, cx0 - padX)
                let fillX1 = min(pw - 1, cx1 + padX)
                for py in fillY0...fillY1 {
                    let rowOff = py * pw
                    let inCoreY = py >= cy0 && py <= cy1
                    for px in fillX0...fillX1 {
                        let idx = rowOff + px
                        if patchProtected[idx] || patchNeighbor[idx] { continue }
                        let inCore = inCoreY && px >= cx0 && px <= cx1
                        if !inCore {
                            // In the 3-4 px halo around the OCR box, only wipe subtle inline-pill tint or AA halo
                            let c = patch.buffer.pixelRGB(x: px, y: py)
                            let dist = rgbDistance(c, bgRef)
                            if dist > 48.0 { continue }
                        }
                        let p = idx * 4
                        solidOverlay.pixels[p] = sr
                        solidOverlay.pixels[p + 1] = sg
                        solidOverlay.pixels[p + 2] = sb
                        solidOverlay.pixels[p + 3] = 255
                    }
                }
                let solidPatch = RectifiedPatch(
                    buffer: solidOverlay,
                    quad: patch.quad,
                    canvasSize: patch.canvasSize,
                    localWidthPt: patch.localWidthPt,
                    localHeightPt: patch.localHeightPt,
                    paddingPt: patch.paddingPt,
                    scalePxPerPt: patch.scalePxPerPt,
                    canvasToPatchPx: patch.canvasToPatchPx,
                    patchPxToCanvas: patch.patchPxToCanvas
                )
                compositeProtectedPatch(
                    solidPatch,
                    onto: &workingBuffer,
                    protectedMask: protectedMask,
                    allowHaloMarginPx: 4.0
                )
                return SingleUnitErasureOutcome(
                    bgModel: bgModel,
                    residual: 0.0,
                    rolledBack: false
                )
            }
        }

        // Compute background prediction B(px, py) and RGB distance ||I - B|| across contentRect
        var bgR = [Double](repeating: 0, count: pw * ph)
        var bgG = [Double](repeating: 0, count: pw * ph)
        var bgB = [Double](repeating: 0, count: pw * ph)
        var distToBg = [Double](repeating: 0, count: pw * ph)
        var contentDistances: [(idx: Int, dist: Double, r: Double, g: Double, b: Double)] = []
        contentDistances.reserveCapacity((cx1 - cx0 + 1) * (cy1 - cy0 + 1))

        for py in 0..<ph {
            let v = (Double(py) + 0.5 - Double(contentRect.minY)) / ch
            for px in 0..<pw {
                let idx = py * pw + px
                let u = (Double(px) + 0.5 - Double(contentRect.minX)) / cw
                let pred = evaluateBackground(bgModel, normX: u, normY: v)
                bgR[idx] = pred.r; bgG[idx] = pred.g; bgB[idx] = pred.b

                let c = patch.buffer.pixelRGB(x: px, y: py)
                let d = sqrt(
                    (Double(c.r) - pred.r) * (Double(c.r) - pred.r)
                    + (Double(c.g) - pred.g) * (Double(c.g) - pred.g)
                    + (Double(c.b) - pred.b) * (Double(c.b) - pred.b)
                )
                distToBg[idx] = d
                if px >= cx0 && px <= cx1 && py >= cy0 && py <= cy1 && !patchProtected[idx] && !patchNeighbor[idx] {
                    contentDistances.append((idx, d, Double(c.r), Double(c.g), Double(c.b)))
                }
            }
        }

        guard !contentDistances.isEmpty else {
            return SingleUnitErasureOutcome(bgModel: bgModel, residual: 0.0, rolledBack: false)
        }

        // Polarity-agnostic ink color estimation from top contrast pixels ||I - B||
        let maxContrast = contentDistances.map(\.dist).max() ?? 0.0
        if maxContrast < 22.0 {
            return SingleUnitErasureOutcome(bgModel: bgModel, residual: 0.0, rolledBack: false)
        }

        let sortedByContrast = contentDistances.sorted { $0.dist > $1.dist }
        let topCount = max(4, min(sortedByContrast.count, max(12, sortedByContrast.count / 12)))
        let strongThreshold = max(24.0, maxContrast * 0.55)
        let topPixels = sortedByContrast.prefix(topCount).filter { $0.dist >= strongThreshold }
        let inkSamples = topPixels.isEmpty ? Array(sortedByContrast.prefix(min(4, sortedByContrast.count))) : topPixels
        let inkC = (
            r: median(inkSamples.map(\.r)),
            g: median(inkSamples.map(\.g)),
            b: median(inkSamples.map(\.b))
        )

        // Polarity-agnostic alpha projection:
        // alpha(p) = clamp(((I - B) . (C - B)) / ||C - B||^2, 0, 1)
        let tauAlpha = 0.22
        let inkLum = 0.299 * inkC.r + 0.587 * inkC.g + 0.114 * inkC.b
        var glyphMask = [Bool](repeating: false, count: pw * ph)
        var coreInkCount = 0

        @inline(__always)
        func isOppositePolarityBrightHighlight(px: Int, py: Int, idx: Int) -> Bool {
            let c = patch.buffer.pixelRGB(x: px, y: py)
            let localBgLum = 0.299 * bgR[idx] + 0.587 * bgG[idx] + 0.114 * bgB[idx]
            let pLum = 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
            return inkLum < localBgLum - 20.0 && pLum > localBgLum + 8.0
        }

        for py in cy0...cy1 {
            for px in cx0...cx1 {
                let idx = py * pw + px
                if patchProtected[idx] || patchNeighbor[idx] { continue }
                if isOppositePolarityBrightHighlight(px: px, py: py, idx: idx) { continue }
                let c = patch.buffer.pixelRGB(x: px, y: py)
                let br = bgR[idx], bg = bgG[idx], bb = bgB[idx]
                let dr = inkC.r - br, dg = inkC.g - bg, db = inkC.b - bb
                let denom = dr * dr + dg * dg + db * db
                guard denom > 16.0 else { continue }
                let ir = Double(c.r) - br, ig = Double(c.g) - bg, ib = Double(c.b) - bb
                let alpha = max(0.0, min(1.0, (ir * dr + ig * dg + ib * db) / denom))
                if alpha >= tauAlpha {
                    glyphMask[idx] = true
                    coreInkCount += 1
                }
            }
        }

        // Dilate glyph mask by 1 px (excluding protected pixels, neighbor quads, and bright highlights on dark ink)
        var dilatedMask = glyphMask
        for py in max(1, cy0)...min(ph - 2, cy1) {
            for px in max(1, cx0)...min(pw - 2, cx1) {
                let idx = py * pw + px
                guard glyphMask[idx] else { continue }
                for dy in -1...1 {
                    for dx in -1...1 where !(dx == 0 && dy == 0) {
                        let nx = px + dx
                        let ny = py + dy
                        let nIdx = ny * pw + nx
                        if !patchProtected[nIdx] && !patchNeighbor[nIdx]
                            && !isOppositePolarityBrightHighlight(px: nx, py: ny, idx: nIdx) {
                            dilatedMask[nIdx] = true
                        }
                    }
                }
            }
        }

        // Build simulated erased patch for residual stroke self-check + alpha-only overlay patch for compositing
        var simBuffer = patch.buffer
        var overlayBuffer = RGBA8Buffer(width: pw, height: ph) // starts transparent (alpha=0)
        for py in 0..<ph {
            for px in 0..<pw {
                let idx = py * pw + px
                if dilatedMask[idx] && !patchProtected[idx] && !patchNeighbor[idx] {
                    let r = UInt8(max(0, min(255, Int(bgR[idx].rounded()))))
                    let g = UInt8(max(0, min(255, Int(bgG[idx].rounded()))))
                    let b = UInt8(max(0, min(255, Int(bgB[idx].rounded()))))
                    let p = idx * 4
                    simBuffer.pixels[p] = r
                    simBuffer.pixels[p + 1] = g
                    simBuffer.pixels[p + 2] = b
                    simBuffer.pixels[p + 3] = 255

                    overlayBuffer.pixels[p] = r
                    overlayBuffer.pixels[p + 1] = g
                    overlayBuffer.pixels[p + 2] = b
                    overlayBuffer.pixels[p + 3] = 255
                }
            }
        }

        // 4. Residual Stroke Self-Check:
        // Compare remaining gradient energy & un-erased contrast inside contentRect (excluding protected lines)
        // against clean perimeter background.
        let perimGradValues = perimeterSamples.isEmpty ? [0.0] : (0..<ph).flatMap { py in
            (0..<pw).compactMap { px -> Double? in
                let idx = py * pw + px
                let inContent = px >= cx0 && px <= cx1 && py >= cy0 && py <= cy1
                if inContent || patchProtected[idx] || patchNeighbor[idx] { return nil }
                return patchGrad[idx]
            }
        }
        let cleanPerimGrad = perimGradValues.isEmpty ? 2.0 : (perimGradValues.reduce(0, +) / Double(perimGradValues.count))

        var postGradSum = 0.0
        var postCount = 0
        var leftoverStrokePixels = 0
        var residualContrastSum = 0.0

        for py in max(1, cy0)...min(ph - 2, cy1) {
            for px in max(1, cx0)...min(pw - 2, cx1) {
                let idx = py * pw + px
                if patchProtected[idx] || patchNeighbor[idx] { continue }
                let c = simBuffer.pixelRGB(x: px, y: py)
                let cL = simBuffer.pixelRGB(x: px - 1, y: py)
                let cR = simBuffer.pixelRGB(x: px + 1, y: py)
                let cU = simBuffer.pixelRGB(x: px, y: py - 1)
                let cD = simBuffer.pixelRGB(x: px, y: py + 1)
                let gPost = hypot(rgbDistance(cR, cL) * 0.5, rgbDistance(cD, cU) * 0.5)
                postGradSum += gPost
                postCount += 1

                let d = sqrt(
                    (Double(c.r) - bgR[idx]) * (Double(c.r) - bgR[idx])
                    + (Double(c.g) - bgG[idx]) * (Double(c.g) - bgG[idx])
                    + (Double(c.b) - bgB[idx]) * (Double(c.b) - bgB[idx])
                )
                residualContrastSum += d
                if d >= 34.0 && gPost >= max(16.0, cleanPerimGrad * 2.5 + 10.0) {
                    leftoverStrokePixels += 1
                }
            }
        }

        let meanPostGrad = postCount > 0 ? (postGradSum / Double(postCount)) : 0.0
        let meanPostContrast = postCount > 0 ? (residualContrastSum / Double(postCount)) : 0.0
        let leftoverRatio = postCount > 0 ? (Double(leftoverStrokePixels) / Double(postCount)) : 0.0

        // Normalize residual into [0, ...] where < 0.42 is clean and >= 0.42 indicates leftover strokes/halos
        let gradRatio = max(0.0, (meanPostGrad - cleanPerimGrad * 1.45 - 6.0) / 18.0)
        let contrastTerm = max(0.0, (meanPostContrast - 8.5) / 18.0)
        let leftoverTerm = leftoverRatio / 0.018
        let residualScore = max(gradRatio, max(contrastTerm, leftoverTerm))

        if residualScore > residualRollbackThreshold && coreInkCount > 0 {
            return SingleUnitErasureOutcome(
                bgModel: bgModel,
                residual: residualScore,
                rolledBack: true
            )
        }

        // Composite the alpha-masked background fill back via inverse homography/affine,
        // strictly skipping any protected pixel (`protectedMask != 0`) so protected structures
        // are never written in the first place.
        let overlayPatch = RectifiedPatch(
            buffer: overlayBuffer,
            quad: patch.quad,
            canvasSize: patch.canvasSize,
            localWidthPt: patch.localWidthPt,
            localHeightPt: patch.localHeightPt,
            paddingPt: patch.paddingPt,
            scalePxPerPt: patch.scalePxPerPt,
            canvasToPatchPx: patch.canvasToPatchPx,
            patchPxToCanvas: patch.patchPxToCanvas
        )
        compositeProtectedPatch(
            overlayPatch,
            onto: &workingBuffer,
            protectedMask: protectedMask
        )

        return SingleUnitErasureOutcome(
            bgModel: bgModel,
            residual: residualScore,
            rolledBack: false
        )
    }

    private static func compositeProtectedPatch(
        _ patch: RectifiedPatch,
        onto destination: inout RGBA8Buffer,
        protectedMask: [UInt8],
        allowHaloMarginPx: Double = 0.0
    ) {
        let scaleX = Double(destination.width) / Double(max(1.0, patch.canvasSize.width))
        let scaleY = Double(destination.height) / Double(max(1.0, patch.canvasSize.height))
        let dstPxToCanvas = Homography3x3(
            m00: 1.0 / scaleX, m01: 0, m02: 0,
            m10: 0, m11: 1.0 / scaleY, m12: 0,
            m20: 0, m21: 0, m22: 1
        )
        let dstPxToPatchPx = patch.canvasToPatchPx.concatenating(dstPxToCanvas)

        let bbox = patch.quad.boundingRectPt(in: patch.canvasSize)
        let marginPt = 1.5 + allowHaloMarginPx / max(1.0, patch.scalePxPerPt)
        let x0 = max(0, Int(floor((Double(bbox.minX) - marginPt) * scaleX)))
        let y0 = max(0, Int(floor((Double(bbox.minY) - marginPt) * scaleY)))
        let x1 = min(destination.width - 1, Int(ceil((Double(bbox.maxX) + marginPt) * scaleX)))
        let y1 = min(destination.height - 1, Int(ceil((Double(bbox.maxY) + marginPt) * scaleY)))
        guard x1 >= x0, y1 >= y0 else { return }

        let contentRect = patch.localContentRectPx
        let minPatchX = max(0.0, Double(contentRect.minX) - allowHaloMarginPx)
        let minPatchY = max(0.0, Double(contentRect.minY) - allowHaloMarginPx)
        let maxPatchX = min(Double(patch.buffer.width), Double(contentRect.maxX) + allowHaloMarginPx)
        let maxPatchY = min(Double(patch.buffer.height), Double(contentRect.maxY) + allowHaloMarginPx)
        let hasMask = protectedMask.count == destination.width * destination.height

        for dy in y0...y1 {
            let fy = Double(dy) + 0.5
            let rowOff = dy * destination.width
            for dx in x0...x1 {
                if hasMask && protectedMask[rowOff + dx] != 0 {
                    continue
                }
                let fx = Double(dx) + 0.5
                let p = dstPxToPatchPx.apply(to: CGPoint(x: fx, y: fy))
                let px = Double(p.x)
                let py = Double(p.y)
                guard px >= minPatchX, px <= maxPatchX, py >= minPatchY, py <= maxPatchY else {
                    continue
                }
                let sample = patch.buffer.sampleBilinear(x: px - 0.5, y: py - 0.5)
                let srcA = max(0.0, min(1.0, sample.a / 255.0))
                guard srcA > 0.002 else { continue }
                let invA = 1.0 - srcA
                let i = (rowOff + dx) * 4
                let nr = sample.r + Double(destination.pixels[i]) * invA
                let ng = sample.g + Double(destination.pixels[i + 1]) * invA
                let nb = sample.b + Double(destination.pixels[i + 2]) * invA
                let na = sample.a + Double(destination.pixels[i + 3]) * invA
                destination.pixels[i] = UInt8(max(0, min(255, Int(nr.rounded()))))
                destination.pixels[i + 1] = UInt8(max(0, min(255, Int(ng.rounded()))))
                destination.pixels[i + 2] = UInt8(max(0, min(255, Int(nb.rounded()))))
                destination.pixels[i + 3] = UInt8(max(0, min(255, Int(na.rounded()))))
            }
        }
    }

    // MARK: - Math & Color Helpers

    private static func fitLinearPlane2D(
        samples: [(u: Double, v: Double, r: Double, g: Double, b: Double)]
    ) -> LocalBackgroundModel? {
        guard samples.count >= 3 else { return nil }
        var s00 = 0.0, s01 = 0.0, s02 = 0.0
        var s11 = 0.0, s12 = 0.0, s22 = 0.0
        var br0 = 0.0, br1 = 0.0, br2 = 0.0
        var bg0 = 0.0, bg1 = 0.0, bg2 = 0.0
        var bb0 = 0.0, bb1 = 0.0, bb2 = 0.0

        for s in samples {
            let u = s.u, v = s.v
            s00 += 1.0; s01 += u; s02 += v
            s11 += u * u; s12 += u * v; s22 += v * v
            br0 += s.r; br1 += u * s.r; br2 += v * s.r
            bg0 += s.g; bg1 += u * s.g; bg2 += v * s.g
            bb0 += s.b; bb1 += u * s.b; bb2 += v * s.b
        }

        // Mild ridge regularization for collinear 1D sample strips
        let reg = 1e-4
        let mat: [[Double]] = [
            [s00 + reg, s01, s02],
            [s01, s11 + reg, s12],
            [s02, s12, s22 + reg]
        ]
        guard let cr = solve3x3(mat, rhs: [br0, br1, br2]),
              let cg = solve3x3(mat, rhs: [bg0, bg1, bg2]),
              let cb = solve3x3(mat, rhs: [bb0, bb1, bb2]) else {
            return nil
        }
        return .linearGradient2D(
            r0: cr[0], rx: cr[1], ry: cr[2],
            g0: cg[0], gx: cg[1], gy: cg[2],
            b0: cb[0], bx: cb[1], by: cb[2]
        )
    }

    private static func solve3x3(_ a: [[Double]], rhs b: [Double]) -> [Double]? {
        var m = [
            [a[0][0], a[0][1], a[0][2], b[0]],
            [a[1][0], a[1][1], a[1][2], b[1]],
            [a[2][0], a[2][1], a[2][2], b[2]]
        ]
        for col in 0..<3 {
            var pivot = col
            var best = abs(m[col][col])
            for row in (col + 1)..<3 {
                if abs(m[row][col]) > best {
                    best = abs(m[row][col])
                    pivot = row
                }
            }
            guard best > 1e-10 else { return nil }
            if pivot != col { m.swapAt(col, pivot) }
            let div = m[col][col]
            for j in col...3 { m[col][j] /= div }
            for row in 0..<3 where row != col {
                let factor = m[row][col]
                for j in col...3 { m[row][j] -= factor * m[col][j] }
            }
        }
        return [m[0][3], m[1][3], m[2][3]]
    }

    private static func bgSampleStdDev(
        samples: [BgSample],
        predict: (BgSample) -> (r: Double, g: Double, b: Double)
    ) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sumSq = 0.0
        for s in samples {
            let p = predict(s)
            sumSq += (s.r - p.r) * (s.r - p.r)
                + (s.g - p.g) * (s.g - p.g)
                + (s.b - p.b) * (s.b - p.b)
        }
        return sqrt(sumSq / Double(samples.count * 3))
    }

    @inline(__always)
    private static func pixelLuminance(_ c: (r: Int, g: Int, b: Int, a: Int)) -> Double {
        0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
    }

    @inline(__always)
    private static func rgbDistance(
        _ a: (r: Int, g: Int, b: Int, a: Int),
        _ b: (r: Int, g: Int, b: Int, a: Int)
    ) -> Double {
        let dr = Double(a.r - b.r)
        let dg = Double(a.g - b.g)
        let db = Double(a.b - b.b)
        return sqrt(dr * dr + dg * dg + db * db)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
