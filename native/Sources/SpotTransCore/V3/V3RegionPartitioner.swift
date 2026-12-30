import CoreGraphics
import Foundation

public struct V3PartitionResult: Sendable {
    public var occupancyMask: V3RegionMask
    public var obstacleMask: V3RegionMask
    public var coverableMask: V3RegionMask
    public var inlineDecorationRectsPt: [CGRect]

    public init(
        occupancyMask: V3RegionMask,
        obstacleMask: V3RegionMask,
        coverableMask: V3RegionMask,
        inlineDecorationRectsPt: [CGRect] = []
    ) {
        self.occupancyMask = occupancyMask
        self.obstacleMask = obstacleMask
        self.coverableMask = coverableMask
        self.inlineDecorationRectsPt = inlineDecorationRectsPt
    }
}

public struct V3TextBgSeed: Sendable {
    public var rectPt: CGRect
    public var background: BackgroundKind
    public var containerBoundsPt: CGRect

    public init(rectPt: CGRect, background: BackgroundKind, containerBoundsPt: CGRect) {
        self.rectPt = rectPt
        self.background = background
        self.containerBoundsPt = containerBoundsPt
    }
}

/// S2b Region Partitioning:
/// - Builds per-container `occupancyMask` (Lab ΔE > 8 from container background).
/// - Flood-fills connected smooth sub-card/pill backgrounds around text seeds so card interiors are coverable.
/// - Computes `obstacleMask = dilate(occupancyMask - dilate(glyphInkMask, 1px), 2px)`.
/// - Classifies each text block's outer 2-4 px ring into `.flat(RGB)`, `.gradient(Plane2D)`, or `.textured`.
/// - Computes `coverableMask` (background-connected pixels minus `obstacleMask`).
public enum V3RegionPartitioner {
    public static func partition(
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        containers: [V3Container],
        glyphInkMask: V3RegionMask,
        textBgSeeds: [V3TextBgSeed] = [],
        lines: [V3ObservedLine] = []
    ) -> V3PartitionResult {
        let w = glyphInkMask.width
        let h = glyphInkMask.height
        var occupancy = V3RegionMask(width: w, height: h, canvasSize: canvasSize)

        let bufScaleX = Double(buffer.width) / Double(w)
        let bufScaleY = Double(buffer.height) / Double(h)
        let ptScaleX = Double(canvasSize.width) / Double(w)
        let ptScaleY = Double(canvasSize.height) / Double(h)

        // Pre-sort containers by area ascending so smallest container wins per pixel
        let orderedContainers = containers.sorted {
            ($0.boundsPt.width * $0.boundsPt.height) < ($1.boundsPt.width * $1.boundsPt.height)
        }
        let containerRGBs = orderedContainers.map(\.estimatedBg)
        let containerLabs = containerRGBs.map { $0.toLab() }

        for my in 0..<h {
            let py0 = max(0, Int(floor(Double(my) * bufScaleY)))
            let py1 = min(buffer.height - 1, max(py0, Int(ceil(Double(my + 1) * bufScaleY)) - 1))
            let ptY = (Double(my) + 0.5) * ptScaleY
            let mRow = my * w
            for mx in 0..<w {
                let px0 = max(0, Int(floor(Double(mx) * bufScaleX)))
                let px1 = min(buffer.width - 1, max(px0, Int(ceil(Double(mx + 1) * bufScaleX)) - 1))
                let ptX = (Double(mx) + 0.5) * ptScaleX
                let pt = CGPoint(x: ptX, y: ptY)

                var bgRGB = containerRGBs.last ?? V3RGB(r: 255, g: 255, b: 255)
                var bgLab = containerLabs.last ?? V3Lab(l: 100, a: 0, b: 0)
                for (cIdx, c) in orderedContainers.enumerated() where c.boundsPt.contains(pt) {
                    bgRGB = containerRGBs[cIdx]
                    bgLab = containerLabs[cIdx]
                    break
                }

                var hit = false
                for py in py0...py1 {
                    for px in px0...px1 {
                        let rgb = buffer.pixelRGB(x: px, y: py)
                        if abs(rgb.r - Int(bgRGB.r)) + abs(rgb.g - Int(bgRGB.g)) + abs(rgb.b - Int(bgRGB.b)) > 12 {
                            let pixLab = V3RGB(r: UInt8(rgb.r), g: UInt8(rgb.g), b: UInt8(rgb.b)).toLab()
                            if pixLab.deltaE(to: bgLab) > 8.0 {
                                hit = true
                                break
                            }
                        }
                    }
                    if hit { break }
                }
                if hit {
                    occupancy.data[mRow + mx] = 1
                }
            }
        }

        // Flood-fill smooth connected sub-card / warning-box / button / pill backgrounds around text seeds
        if !textBgSeeds.isEmpty {
            var visited = [Bool](repeating: false, count: w * h)
            var queue: [(Int, Int)] = []
            queue.reserveCapacity(1024)

            for seed in textBgSeeds {
                let targetLab: V3Lab
                switch seed.background {
                case .flat(let rgb):
                    targetLab = rgb.toLab()
                case .gradient(let plane):
                    targetLab = plane.sample(x: Double(seed.rectPt.midX), y: Double(seed.rectPt.midY)).toLab()
                case .textured:
                    continue
                }

                let bx0 = max(0, Int(floor(Double(seed.containerBoundsPt.minX) * occupancy.scaleX)))
                let by0 = max(0, Int(floor(Double(seed.containerBoundsPt.minY) * occupancy.scaleY)))
                let bx1 = min(w - 1, Int(ceil(Double(seed.containerBoundsPt.maxX) * occupancy.scaleX)) - 1)
                let by1 = min(h - 1, Int(ceil(Double(seed.containerBoundsPt.maxY) * occupancy.scaleY)) - 1)

                let sx0 = max(bx0, Int(floor(Double(seed.rectPt.minX - 3.0) * occupancy.scaleX)))
                let sy0 = max(by0, Int(floor(Double(seed.rectPt.minY - 3.0) * occupancy.scaleY)))
                let sx1 = min(bx1, Int(ceil(Double(seed.rectPt.maxX + 3.0) * occupancy.scaleX)) - 1)
                let sy1 = min(by1, Int(ceil(Double(seed.rectPt.maxY + 3.0) * occupancy.scaleY)) - 1)
                guard sx1 >= sx0, sy1 >= sy0 else { continue }

                queue.removeAll(keepingCapacity: true)
                for my in sy0...sy1 {
                    for mx in sx0...sx1 {
                        let idx = my * w + mx
                        guard occupancy.data[idx] == 1, !visited[idx] else { continue }
                        let px = min(buffer.width - 1, Int((Double(mx) + 0.5) * bufScaleX))
                        let py = min(buffer.height - 1, Int((Double(my) + 0.5) * bufScaleY))
                        let c = buffer.pixelRGB(x: px, y: py)
                        let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                        if lab.deltaE(to: targetLab) <= 5.0 {
                            visited[idx] = true
                            occupancy.data[idx] = 0
                            queue.append((mx, my))
                        }
                    }
                }

                var head = 0
                while head < queue.count {
                    let (cx, cy) = queue[head]
                    head += 1
                    let neighbors = [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
                    for (nx, ny) in neighbors {
                        guard nx >= bx0, nx <= bx1, ny >= by0, ny <= by1 else { continue }
                        let nIdx = ny * w + nx
                        guard !visited[nIdx], occupancy.data[nIdx] == 1 else { continue }
                        let px = min(buffer.width - 1, Int((Double(nx) + 0.5) * bufScaleX))
                        let py = min(buffer.height - 1, Int((Double(ny) + 0.5) * bufScaleY))
                        let c = buffer.pixelRGB(x: px, y: py)
                        let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                        if lab.deltaE(to: targetLab) <= 5.0 {
                            visited[nIdx] = true
                            occupancy.data[nIdx] = 0
                            queue.append((nx, ny))
                        }
                    }
                }
            }
        }

        var rawObstacles = occupancy.subtracting(glyphInkMask)
        var inlineDecorationRectsPt: [CGRect] = []
        do {
            let horizLines: [(rect: CGRect, wordRects: [CGRect])] = lines.compactMap { l in
                guard !l.isVertical, l.words.count >= 5 else { return nil }
                let lr = l.quad.boundingRectPt(in: canvasSize)
                guard lr.width >= 180.0 else { return nil }
                return (lr, l.words.map { $0.quad.boundingRectPt(in: canvasSize) })
            }
            var visited = [Bool](repeating: false, count: w * h)
            var stack: [Int] = []
            stack.reserveCapacity(256)
            var comp: [Int] = []
            comp.reserveCapacity(256)

            for startIdx in 0..<(w * h) where rawObstacles.data[startIdx] != 0 && !visited[startIdx] {
                visited[startIdx] = true
                stack.removeAll(keepingCapacity: true)
                comp.removeAll(keepingCapacity: true)
                stack.append(startIdx)

                var minX = w, maxX = -1, minY = h, maxY = -1
                while let cur = stack.popLast() {
                    comp.append(cur)
                    let cx = cur % w
                    let cy = cur / w
                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }

                    if cx > 0 {
                        let n = cur - 1
                        if rawObstacles.data[n] != 0 && !visited[n] { visited[n] = true; stack.append(n) }
                    }
                    if cx + 1 < w {
                        let n = cur + 1
                        if rawObstacles.data[n] != 0 && !visited[n] { visited[n] = true; stack.append(n) }
                    }
                    if cy > 0 {
                        let n = cur - w
                        if rawObstacles.data[n] != 0 && !visited[n] { visited[n] = true; stack.append(n) }
                    }
                    if cy + 1 < h {
                        let n = cur + w
                        if rawObstacles.data[n] != 0 && !visited[n] { visited[n] = true; stack.append(n) }
                    }
                }

                // Inline hyperref citation/link frames & word underlines inside >=5-word prose lines
                let bboxW = maxX - minX + 1
                let bboxH = maxY - minY + 1
                let cbPt = CGRect(
                    x: Double(minX) * ptScaleX,
                    y: Double(minY) * ptScaleY,
                    width: Double(bboxW) * ptScaleX,
                    height: Double(bboxH) * ptScaleY
                )
                let fillRatio = Double(comp.count) / Double(max(1, bboxW * bboxH))
                if (fillRatio <= 0.45 || min(cbPt.width, cbPt.height) <= 3.2), !horizLines.isEmpty {
                    let hitRect = cbPt.insetBy(dx: -4.0, dy: -3.5)
                    if let matchedLine = horizLines.first(where: { hl in
                        hl.rect.insetBy(dx: -5.0, dy: -5.5).contains(cbPt)
                            && cbPt.width < hl.rect.width * 0.72
                            && cbPt.height <= hl.rect.height + 8.0
                            && hl.wordRects.contains(where: { !$0.intersection(hitRect).isNull })
                            && hl.wordRects.contains(where: { Double($0.midX) < Double(cbPt.minX) - 2.0 || Double($0.midX) > Double(cbPt.maxX) + 2.0 })
                    }) {
                        for idx in comp { rawObstacles.data[idx] = 0 }
                        var decUnion = cbPt
                        for wr in matchedLine.wordRects where !wr.intersection(hitRect).isNull {
                            decUnion = decUnion.union(wr)
                        }
                        inlineDecorationRectsPt.append(decUnion.insetBy(dx: -6.5, dy: -4.5))
                    }
                }
            }
        }
        let obstacleMask = rawObstacles.dilated(byPixels: 2)

        var coverable = V3RegionMask(width: w, height: h, canvasSize: canvasSize)
        for i in coverable.data.indices {
            coverable.data[i] = (obstacleMask.data[i] == 0) ? 1 : 0
        }

        return V3PartitionResult(
            occupancyMask: occupancy,
            obstacleMask: obstacleMask,
            coverableMask: coverable,
            inlineDecorationRectsPt: inlineDecorationRectsPt
        )
    }

    /// Classifies a single text block's background by sampling a 2-4 px ring outside `rectPt`,
    /// ignoring pixels that belong to `glyphInkMask` (neighboring text).
    public static func classifyBackground(
        buffer: RGBA8Buffer,
        rectPt: CGRect,
        canvasSize: CGSize,
        glyphInkMask: V3RegionMask? = nil
    ) -> BackgroundKind {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))

        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)) - 1)
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)) - 1)

        let rx0 = max(0, x0 - 4), ry0 = max(0, y0 - 4)
        let rx1 = min(buffer.width - 1, x1 + 4), ry1 = min(buffer.height - 1, y1 + 4)

        var samples: [(x: Double, y: Double, rgb: V3RGB, lab: V3Lab, isOuterRim: Bool)] = []
        samples.reserveCapacity((rx1 - rx0 + ry1 - ry0) * 6)

        for py in ry0...ry1 {
            for px in rx0...rx1 {
                let inInner = (px >= x0 - 1 && px <= x1 + 1 && py >= y0 - 1 && py <= y1 + 1)
                if inInner { continue }
                if let gMask = glyphInkMask {
                    let mx = min(gMask.width - 1, max(0, Int(Double(px) / Double(buffer.width) * Double(gMask.width))))
                    let my = min(gMask.height - 1, max(0, Int(Double(py) / Double(buffer.height) * Double(gMask.height))))
                    if gMask.data[my * gMask.width + mx] != 0 { continue }
                }
                let c = buffer.pixelRGB(x: px, y: py)
                let rgb = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b))
                let isOuterRim = (px <= rx0 + 1 || px >= rx1 - 1 || py <= ry0 + 1 || py >= ry1 - 1)
                samples.append((Double(px) / sx, Double(py) / sy, rgb, rgb.toLab(), isOuterRim))
            }
        }

        guard samples.count >= 8 else {
            // Fallback to box perimeter inside
            let c = V3ContainerDetector.estimateRegionBg(buffer: buffer, rectPt: rectPt, canvasSize: canvasSize)
            return .flat(c)
        }

        let rs = samples.map { Int($0.rgb.r) }.sorted()
        let gs = samples.map { Int($0.rgb.g) }.sorted()
        let bs = samples.map { Int($0.rgb.b) }.sorted()
        let mid = samples.count / 2
        let medRGB = V3RGB(r: UInt8(rs[mid]), g: UInt8(gs[mid]), b: UInt8(bs[mid]))
        let medLab = medRGB.toLab()

        let flatMatches = samples.filter { $0.lab.deltaE(to: medLab) <= 3.0 }
        let flatRatio = Double(flatMatches.count) / Double(samples.count)
        if flatRatio >= 0.95 {
            return .flat(medRGB)
        }

        // Border-resilient flat check: ignore 1-2px outer-rim border/divider outliers
        let innerRing = samples.filter { !$0.isOuterRim }
        if innerRing.count >= 8 {
            let irs = innerRing.map { Int($0.rgb.r) }.sorted()
            let igs = innerRing.map { Int($0.rgb.g) }.sorted()
            let ibs = innerRing.map { Int($0.rgb.b) }.sorted()
            let im = innerRing.count / 2
            let innerMed = V3RGB(r: UInt8(irs[im]), g: UInt8(igs[im]), b: UInt8(ibs[im]))
            let innerLab = innerMed.toLab()
            let innerRatio = Double(innerRing.filter { $0.lab.deltaE(to: innerLab) <= 3.0 }.count) / Double(innerRing.count)
            if innerRatio >= 0.93 {
                return .flat(innerMed)
            }
        }

        // Fit 2D linear RGB plane over samples, then trim outer-rim outliers if needed
        func fitPlane(_ pts: [(x: Double, y: Double, rgb: V3RGB, lab: V3Lab, isOuterRim: Bool)]) -> Plane2D {
            var s1 = 0.0, sxSum = 0.0, sySum = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0
            var sr = 0.0, sxr = 0.0, syr = 0.0
            var sg = 0.0, sxg = 0.0, syg = 0.0
            var sb = 0.0, sxb = 0.0, syb = 0.0
            for s in pts {
                s1 += 1; sxSum += s.x; sySum += s.y
                sxx += s.x * s.x; sxy += s.x * s.y; syy += s.y * s.y
                let r = Double(s.rgb.r), g = Double(s.rgb.g), b = Double(s.rgb.b)
                sr += r; sxr += s.x * r; syr += s.y * r
                sg += g; sxg += s.x * g; syg += s.y * g
                sb += b; sxb += s.x * b; syb += s.y * b
            }
            func solvePlane(_ sc: Double, _ sxc: Double, _ syc: Double, _ fb: Double) -> (Double, Double, Double) {
                let det = s1 * (sxx * syy - sxy * sxy) - sxSum * (sxSum * syy - sxy * sySum) + sySum * (sxSum * sxy - sxx * sySum)
                guard abs(det) > 1e-6 else { return (fb, 0, 0) }
                let d0 = sc * (sxx * syy - sxy * sxy) - sxSum * (sxc * syy - sxy * syc) + sySum * (sxc * sxy - sxx * syc)
                let dx = s1 * (sxc * syy - sxy * syc) - sc * (sxSum * syy - sxy * sySum) + sySum * (sxSum * syc - sxc * sySum)
                let dy = s1 * (sxx * syc - sxc * sxy) - sxSum * (sxSum * syc - sxc * sySum) + sc * (sxSum * sxy - sxx * sySum)
                return (d0 / det, dx / det, dy / det)
            }
            let pr = solvePlane(sr, sxr, syr, Double(medRGB.r))
            let pg = solvePlane(sg, sxg, syg, Double(medRGB.g))
            let pb = solvePlane(sb, sxb, syb, Double(medRGB.b))
            return Plane2D(r0: pr.0, rx: pr.1, ry: pr.2, g0: pg.0, gx: pg.1, gy: pg.2, b0: pb.0, bx: pb.1, by: pb.2)
        }

        func maxCornerDeltaE(_ plane: Plane2D, rect: CGRect) -> Double {
            let corners = [
                plane.sample(x: Double(rect.minX), y: Double(rect.minY)).toLab(),
                plane.sample(x: Double(rect.maxX), y: Double(rect.minY)).toLab(),
                plane.sample(x: Double(rect.minX), y: Double(rect.maxY)).toLab(),
                plane.sample(x: Double(rect.maxX), y: Double(rect.maxY)).toLab()
            ]
            var best = 0.0
            for a in 0..<corners.count {
                for b in (a + 1)..<corners.count {
                    best = max(best, corners[a].deltaE(to: corners[b]))
                }
            }
            return best
        }

        let plane0 = fitPlane(samples)
        let residuals0 = samples.map { plane0.sample(x: $0.x, y: $0.y).toLab().deltaE(to: $0.lab) }.sorted()
        let medRes0 = residuals0[residuals0.count / 2]
        let p90Res0 = residuals0[min(residuals0.count - 1, Int(Double(residuals0.count) * 0.90))]
        if medRes0 <= 4.0 && p90Res0 <= 6.5 {
            if medRes0 <= 1.5 && p90Res0 <= 2.8 && maxCornerDeltaE(plane0, rect: rectPt) <= 2.5 {
                if innerRing.count >= 8 {
                    let irs = innerRing.map { Int($0.rgb.r) }.sorted()
                    let igs = innerRing.map { Int($0.rgb.g) }.sorted()
                    let ibs = innerRing.map { Int($0.rgb.b) }.sorted()
                    let im = innerRing.count / 2
                    return .flat(V3RGB(r: UInt8(irs[im]), g: UInt8(igs[im]), b: UInt8(ibs[im])))
                }
                return .flat(medRGB)
            }
            return .gradient(plane0)
        }

        // Refit on innerRing if outer rim had a border stroke
        if innerRing.count >= 8 {
            let plane1 = fitPlane(innerRing)
            let res1 = innerRing.map { plane1.sample(x: $0.x, y: $0.y).toLab().deltaE(to: $0.lab) }.sorted()
            let medRes1 = res1[res1.count / 2]
            let p85Res1 = res1[min(res1.count - 1, Int(Double(res1.count) * 0.85))]
            if medRes1 <= 3.8 && p85Res1 <= 5.5 {
                if medRes1 <= 1.5 && p85Res1 <= 2.5 && maxCornerDeltaE(plane1, rect: rectPt) <= 2.5 {
                    let irs = innerRing.map { Int($0.rgb.r) }.sorted()
                    let igs = innerRing.map { Int($0.rgb.g) }.sorted()
                    let ibs = innerRing.map { Int($0.rgb.b) }.sorted()
                    let im = innerRing.count / 2
                    return .flat(V3RGB(r: UInt8(irs[im]), g: UInt8(igs[im]), b: UInt8(ibs[im])))
                }
                return .gradient(plane1)
            }
        }

        return .textured
    }
}
