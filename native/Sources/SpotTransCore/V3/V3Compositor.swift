import CoreGraphics
import Foundation

/// S7 Compositor & Self-Check:
/// - Cleans undrawn unit territories and enforces post-solve disjointness.
/// - Runs Spec S7 post-erasure residual edge self-check on `.gradient` units (fallback to `.flat` or `.hoverCard`).
/// - Renders `.flat` covers with 1 px feathering and pixel-exact obstacle protection.
public enum V3Compositor {
    public static let residualGhostEdgeThreshold: Double = 18.0

    public static func validateAndPrepare(
        scene: inout V3Scene,
        originalImage: CGImage
    ) {
        let groupMap = Dictionary(uniqueKeysWithValues: scene.styleGroups.map { ($0.id, $0) })

        // 1. Post-erasure residual edge self-check on .gradient units (Spec S7)
        for idx in scene.units.indices {
            let u = scene.units[idx]
            guard u.isTranslatable, u.degradation == .none, u.solved != nil else { continue }
            guard case .gradient(let plane) = u.background else { continue }

            let coverRects = coverRects(for: u, canvasSize: scene.canvasSize)
            var maxResidual = 0.0
            for cr in coverRects {
                if let stats = V3SeamlessEraser.makeGradientErasePatchWithStats(
                    in: originalImage,
                    canvasRect: cr,
                    canvasSize: scene.canvasSize,
                    plane: plane,
                    inkHint: groupMap[u.styleGroupID]?.style.ink,
                    obstacleMask: scene.obstacleMask
                ) {
                    maxResidual = max(maxResidual, stats.residualEdgeScore)
                }
            }

            if maxResidual > residualGhostEdgeThreshold {
                let unionRect = u.quad.boundingRectPt(in: scene.canvasSize)
                let corners = [
                    plane.sample(x: Double(unionRect.minX), y: Double(unionRect.minY)).toLab(),
                    plane.sample(x: Double(unionRect.maxX), y: Double(unionRect.minY)).toLab(),
                    plane.sample(x: Double(unionRect.minX), y: Double(unionRect.maxY)).toLab(),
                    plane.sample(x: Double(unionRect.maxX), y: Double(unionRect.maxY)).toLab()
                ]
                var maxCornerDE = 0.0
                for a in 0..<corners.count {
                    for b in (a + 1)..<corners.count {
                        maxCornerDE = max(maxCornerDE, corners[a].deltaE(to: corners[b]))
                    }
                }
                let hitsObs = coverRects.contains { rectHitsObstacle($0, obstacleMask: scene.obstacleMask) }
                if maxCornerDE <= 4.5 && !hitsObs {
                    let centerRGB = plane.sample(x: Double(unionRect.midX), y: Double(unionRect.midY))
                    scene.units[idx].background = .flat(centerRGB)
                } else {
                    scene.units[idx].degradation = .hoverCard
                    scene.units[idx].solved = nil
                }
            }
        }

        // 2. Clear territories on undrawn units & resolve any tilted-unit territory overlaps
        for idx in scene.units.indices {
            let u = scene.units[idx]
            let isDrawn = u.isTranslatable && u.degradation == .none && u.solved != nil
            if !isDrawn {
                scene.units[idx].territory = V3RegionMask(canvasSize: scene.canvasSize)
            }
        }

        for i in scene.units.indices {
            guard scene.units[i].isTranslatable, scene.units[i].degradation == .none, scene.units[i].solved != nil else { continue }
            for j in scene.units.indices where j > i {
                guard scene.units[j].isTranslatable, scene.units[j].degradation == .none, scene.units[j].solved != nil else { continue }
                if scene.units[i].territory.intersects(scene.units[j].territory) {
                    let iFrame = scene.units[i].solved!.canvasFramePt
                    let jFrame = scene.units[j].solved!.canvasFramePt
                    let inter = iFrame.intersection(jFrame)
                    if !inter.isNull && inter.width > 0.4 && inter.height > 0.4 {
                        scene.units[j].degradation = .hoverCard
                        scene.units[j].solved = nil
                        scene.units[j].territory = V3RegionMask(canvasSize: scene.canvasSize)
                        continue
                    }
                    let iKeep = V3RegionMask(canvasSize: scene.canvasSize, filledRects: [iFrame])
                    let jKeep = V3RegionMask(canvasSize: scene.canvasSize, filledRects: [jFrame])
                    if iKeep.intersects(jKeep) {
                        scene.units[j].degradation = .hoverCard
                        scene.units[j].solved = nil
                        scene.units[j].territory = V3RegionMask(canvasSize: scene.canvasSize)
                        continue
                    }
                    var trimmedJ = scene.units[j].territory.subtracting(scene.units[i].territory)
                    for k in trimmedJ.data.indices where jKeep.data[k] != 0 {
                        trimmedJ.data[k] = 1
                    }
                    var trimmedI = scene.units[i].territory.subtracting(jKeep)
                    for k in trimmedJ.data.indices where trimmedI.data[k] != 0 && trimmedJ.data[k] != 0 {
                        if jKeep.data[k] == 0 {
                            trimmedJ.data[k] = 0
                        } else {
                            trimmedI.data[k] = 0
                        }
                    }
                    scene.units[i].territory = trimmedI
                    scene.units[j].territory = trimmedJ
                }
            }
        }
    }

    public static func coverRects(for unit: V3Unit, canvasSize: CGSize) -> [CGRect] {
        let canvasBounds = CGRect(origin: .zero, size: canvasSize)
        if !unit.sourceCoverRectsPt.isEmpty {
            return unit.sourceCoverRectsPt
                .map { $0.intersection(canvasBounds) }
                .filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        }
        let srcRect = unit.quad.boundingRectPt(in: canvasSize)
        let cr = srcRect.insetBy(dx: -1.5, dy: -1.5).intersection(canvasBounds)
        return (!cr.isNull && cr.width > 1 && cr.height > 1) ? [cr] : []
    }

    public static func drawFlatCover(
        in ctx: CGContext,
        coverRect: CGRect,
        rgb: V3RGB,
        canvasHeight: CGFloat,
        scale: CGFloat,
        obstacleMask: V3RegionMask?
    ) {
        let hitsObstacle = rectHitsObstacle(coverRect, obstacleMask: obstacleMask)
        if !hitsObstacle {
            // Smooth vector rounded rectangle cover with 1 px feather border
            ctx.saveGState()
            let cgRect = CGRect(
                x: coverRect.minX * scale,
                y: (canvasHeight - coverRect.maxY) * scale,
                width: coverRect.width * scale,
                height: coverRect.height * scale
            )
            ctx.setFillColor(rgb.cgColor)
            ctx.addPath(CGPath(roundedRect: cgRect, cornerWidth: 1.5 * scale, cornerHeight: 1.5 * scale, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        } else if let obs = obstacleMask {
            // High-res per-pixel cover strictly skipping obstacleMask pixels (with 1-cell safety margin)
            let pw = max(1, Int(ceil(coverRect.width * scale)))
            let ph = max(1, Int(ceil(coverRect.height * scale)))
            var patch = [UInt8](repeating: 0, count: pw * ph * 4)
            for py in 0..<ph {
                let ptY = Double(coverRect.minY) + (Double(py) + 0.5) / Double(scale)
                let my = min(obs.height - 1, max(0, Int(ptY * obs.scaleY)))
                let row = my * obs.width
                for px in 0..<pw {
                    let ptX = Double(coverRect.minX) + (Double(px) + 0.5) / Double(scale)
                    let mx = min(obs.width - 1, max(0, Int(ptX * obs.scaleX)))
                    if obs.data[row + mx] == 0 {
                        let i = (py * pw + px) * 4
                        patch[i] = rgb.r
                        patch[i + 1] = rgb.g
                        patch[i + 2] = rgb.b
                        patch[i + 3] = 255
                    }
                }
            }
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            if let prov = CGDataProvider(data: Data(patch) as CFData),
               let patchImg = CGImage(
                width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: pw * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent
               ) {
                let cgRect = CGRect(
                    x: coverRect.minX * scale,
                    y: (canvasHeight - coverRect.maxY) * scale,
                    width: coverRect.width * scale,
                    height: coverRect.height * scale
                )
                ctx.draw(patchImg, in: cgRect)
            }
        }
    }

    public static func rectHitsObstacle(_ rectPt: CGRect, obstacleMask: V3RegionMask?) -> Bool {
        guard let obs = obstacleMask else { return false }
        let x0 = max(0, Int(floor(Double(rectPt.minX) * obs.scaleX)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * obs.scaleY)))
        let x1 = min(obs.width - 1, Int(ceil(Double(rectPt.maxX) * obs.scaleX)) - 1)
        let y1 = min(obs.height - 1, Int(ceil(Double(rectPt.maxY) * obs.scaleY)) - 1)
        guard x1 >= x0, y1 >= y0 else { return false }
        for y in y0...y1 {
            let row = y * obs.width
            for x in x0...x1 where obs.data[row + x] != 0 {
                return true
            }
        }
        return false
    }

    /// Full-resolution pixel-exact obstacle guard: restores any genuine non-glyph obstacle pixel
    /// (borders, dividers, arrows, chart ticks, icons) that may have been touched by cover/anti-aliasing.
    public static func preserveExactObstaclePixels(
        rendered: CGImage,
        originalBuffer: RGBA8Buffer,
        scene: V3Scene,
        lineStyles: [V3ExtractedLineStyle]
    ) -> CGImage {
        guard var outBuf = RGBA8Buffer(cgImage: rendered),
              outBuf.width == originalBuffer.width,
              outBuf.height == originalBuffer.height else {
            return rendered
        }
        let w = originalBuffer.width
        let h = originalBuffer.height
        let sx = Double(w) / max(1.0, Double(scene.canvasSize.width))
        let sy = Double(h) / max(1.0, Double(scene.canvasSize.height))

        // 1. 32x32 local tile background Lab grid
        let tileSize = 32
        let txCount = max(1, (w + tileSize - 1) / tileSize)
        let tyCount = max(1, (h + tileSize - 1) / tileSize)
        var tileLabs = [V3Lab](repeating: V3Lab(l: 100, a: 0, b: 0), count: txCount * tyCount)
        for ty in 0..<tyCount {
            let y0 = ty * tileSize, y1 = min(h - 1, y0 + tileSize - 1)
            for tx in 0..<txCount {
                let x0 = tx * tileSize, x1 = min(w - 1, x0 + tileSize - 1)
                var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
                for y in stride(from: y0, through: y1, by: 2) {
                    for x in stride(from: x0, through: x1, by: 2) {
                        let c = originalBuffer.pixelRGB(x: x, y: y)
                        rs.append(c.r); gs.append(c.g); bs.append(c.b)
                    }
                }
                rs.sort(); gs.sort(); bs.sort()
                let mid = rs.count / 2
                tileLabs[ty * txCount + tx] = V3RGB(r: UInt8(rs[mid]), g: UInt8(gs[mid]), b: UInt8(bs[mid])).toLab()
            }
        }

        // 2. Full-resolution replaceable glyph-ink & highlight-pill mask
        var replaceable = [Bool](repeating: false, count: w * h)
        for ls in lineStyles {
            for ws in ls.wordStyles {
                let wr = ws.word.quad.boundingRectPt(in: scene.canvasSize)
                if ws.highlight != nil {
                    let hlRect = wr.insetBy(dx: -4.0, dy: -3.0)
                    let hx0 = max(0, Int(floor(Double(hlRect.minX) * sx)))
                    let hy0 = max(0, Int(floor(Double(hlRect.minY) * sy)))
                    let hx1 = min(w - 1, Int(ceil(Double(hlRect.maxX) * sx)) - 1)
                    let hy1 = min(h - 1, Int(ceil(Double(hlRect.maxY) * sy)) - 1)
                    if hx1 >= hx0, hy1 >= hy0 {
                        for py in hy0...hy1 {
                            let row = py * w
                            for px in hx0...hx1 { replaceable[row + px] = true }
                        }
                    }
                }

                let inner = wr
                let exp = wr.insetBy(dx: -2.0, dy: -2.0)
                let x0 = max(0, Int(floor(Double(exp.minX) * sx)))
                let y0 = max(0, Int(floor(Double(exp.minY) * sy)))
                let x1 = min(w - 1, Int(ceil(Double(exp.maxX) * sx)) - 1)
                let y1 = min(h - 1, Int(ceil(Double(exp.maxY) * sy)) - 1)
                let bw = x1 - x0 + 1, bh = y1 - y0 + 1
                guard bw >= 2, bh >= 2 else { continue }

                let ix0 = max(0, Int(floor(Double(inner.minX) * sx)) - x0)
                let iy0 = max(0, Int(floor(Double(inner.minY) * sy)) - y0)
                let ix1 = min(bw - 1, Int(ceil(Double(inner.maxX) * sx)) - 1 - x0)
                let iy1 = min(bh - 1, Int(ceil(Double(inner.maxY) * sy)) - 1 - y0)
                let midTx = min(txCount - 1, ((x0 + x1) / 2) / tileSize)
                let midTy = min(tyCount - 1, ((y0 + y1) / 2) / tileSize)
                let bgLab = tileLabs[midTy * txCount + midTx]

                var inkGrid = [Bool](repeating: false, count: bw * bh)
                for ry in max(0, iy0)...max(0, iy1) {
                    for rx in max(0, ix0)...max(0, ix1) {
                        let c = originalBuffer.pixelRGB(x: x0 + rx, y: y0 + ry)
                        let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                        if lab.deltaE(to: bgLab) > 8.0 {
                            inkGrid[ry * bw + rx] = true
                        }
                    }
                }
                if bw >= 16 {
                    var rowActive = [Bool](repeating: false, count: bh)
                    let wideBox = Double(bw) / sx >= 56.0
                    for ry in 0..<bh {
                        var fullRowHits = 0
                        var leftEdge = false
                        var rightEdge = false
                        for rx in 0..<bw {
                            let c = originalBuffer.pixelRGB(x: x0 + rx, y: y0 + ry)
                            let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                            if lab.deltaE(to: bgLab) > 10.0 {
                                fullRowHits += 1
                                if rx <= 1 { leftEdge = true }
                                if rx >= bw - 2 { rightEdge = true }
                            }
                        }
                        let ratio = Double(fullRowHits) / Double(bw)
                        if (wideBox && ratio >= 0.85) || ((leftEdge || rightEdge) && ratio >= 0.82) {
                            rowActive[ry] = true
                        }
                    }
                    var ry = 0
                    while ry < bh {
                        if rowActive[ry] {
                            var end = ry
                            while end + 1 < bh && rowActive[end + 1] { end += 1 }
                            if (end - ry + 1) <= 4 {
                                for clearY in ry...end {
                                    for rx in 0..<bw { inkGrid[clearY * bw + rx] = false }
                                }
                            }
                            ry = end + 1
                        } else {
                            ry += 1
                        }
                    }
                }
                for _ in 0..<2 {
                    let prev = inkGrid
                    for ry in 0..<bh {
                        for rx in 0..<bw where !prev[ry * bw + rx] {
                            if (rx > 0 && prev[ry * bw + rx - 1])
                                || (rx + 1 < bw && prev[ry * bw + rx + 1])
                                || (ry > 0 && prev[(ry - 1) * bw + rx])
                                || (ry + 1 < bh && prev[(ry + 1) * bw + rx]) {
                                inkGrid[ry * bw + rx] = true
                            }
                        }
                    }
                }
                for ry in 0..<bh {
                    let row = (y0 + ry) * w
                    for rx in 0..<bw where inkGrid[ry * bw + rx] {
                        replaceable[row + x0 + rx] = true
                    }
                }
            }
        }

        // 3. Collect drawn units' smooth cover/solved backgrounds so interior card/pill fills are not treated as obstacles
        for u in scene.units where u.isTranslatable && u.degradation == .none && u.solved != nil {
            if let pr = pillRectPt(for: u, canvasSize: scene.canvasSize) {
                let rx0 = max(0, Int(floor(Double(pr.minX) * sx)))
                let ry0 = max(0, Int(floor(Double(pr.minY) * sy)))
                let rx1 = min(w - 1, Int(ceil(Double(pr.maxX) * sx)) - 1)
                let ry1 = min(h - 1, Int(ceil(Double(pr.maxY) * sy)) - 1)
                if rx1 >= rx0, ry1 >= ry0 {
                    for py in ry0...ry1 {
                        let row = py * w
                        for px in rx0...rx1 { replaceable[row + px] = true }
                    }
                }
            }
            for er in u.extraReplaceableRectsPt {
                let rx0 = max(0, Int(floor(Double(er.minX) * sx)))
                let ry0 = max(0, Int(floor(Double(er.minY) * sy)))
                let rx1 = min(w - 1, Int(ceil(Double(er.maxX) * sx)) - 1)
                let ry1 = min(h - 1, Int(ceil(Double(er.maxY) * sy)) - 1)
                if rx1 >= rx0, ry1 >= ry0 {
                    for py in ry0...ry1 {
                        let row = py * w
                        for px in rx0...rx1 { replaceable[row + px] = true }
                    }
                }
            }
        }
        var smoothUnitRects: [(rect: CGRect, bg: BackgroundKind)] = []
        for u in scene.units where u.isTranslatable && u.degradation == .none && u.solved != nil {
            if case .textured = u.background { continue }
            for cr in coverRects(for: u, canvasSize: scene.canvasSize) {
                smoothUnitRects.append((cr, u.background))
            }
            smoothUnitRects.append((u.solved!.canvasFramePt.insetBy(dx: -1.0, dy: -1.0), u.background))
        }

        // 4. Restore genuine obstacle pixels
        for y in 0..<h {
            let ty = min(tyCount - 1, y / tileSize)
            let ptY = (Double(y) + 0.5) / sy
            let rowOff = y * w
            for x in 0..<w {
                let pIdx = (rowOff + x) * 4
                if outBuf.pixels[pIdx] == originalBuffer.pixels[pIdx]
                    && outBuf.pixels[pIdx + 1] == originalBuffer.pixels[pIdx + 1]
                    && outBuf.pixels[pIdx + 2] == originalBuffer.pixels[pIdx + 2] {
                    continue
                }
                if replaceable[rowOff + x] { continue }

                let origRGB = V3RGB(r: originalBuffer.pixels[pIdx], g: originalBuffer.pixels[pIdx + 1], b: originalBuffer.pixels[pIdx + 2])
                let origLab = origRGB.toLab()
                let tx = min(txCount - 1, x / tileSize)
                if origLab.deltaE(to: tileLabs[ty * txCount + tx]) <= 8.0 { continue }

                let ptX = (Double(x) + 0.5) / sx
                let pt = CGPoint(x: ptX, y: ptY)
                var matchesUnitSmoothBg = false
                for item in smoothUnitRects where item.rect.contains(pt) {
                    let bgLab: V3Lab
                    switch item.bg {
                    case .flat(let rgb): bgLab = rgb.toLab()
                    case .gradient(let plane): bgLab = plane.sample(x: ptX, y: ptY).toLab()
                    case .textured: continue
                    }
                    if origLab.deltaE(to: bgLab) <= 4.5 {
                        matchesUnitSmoothBg = true
                        break
                    }
                }
                if matchesUnitSmoothBg { continue }

                outBuf.pixels[pIdx] = originalBuffer.pixels[pIdx]
                outBuf.pixels[pIdx + 1] = originalBuffer.pixels[pIdx + 1]
                outBuf.pixels[pIdx + 2] = originalBuffer.pixels[pIdx + 2]
                outBuf.pixels[pIdx + 3] = originalBuffer.pixels[pIdx + 3]
            }
        }

        return outBuf.makeCGImage() ?? rendered
    }

    public static func pillRectPt(for unit: V3Unit, canvasSize: CGSize) -> CGRect? {
        guard unit.overflowPillBg != nil, let solved = unit.solved else { return nil }
        var base = solved.canvasFramePt
        if case .textured = unit.background {
            base = base.union(unit.quad.boundingRectPt(in: canvasSize))
            for cr in unit.sourceCoverRectsPt {
                base = base.union(cr)
            }
        }
        return base.insetBy(dx: -3.0, dy: -0.8)
    }

    /// Rescues any translatable unit that degraded to `.hoverCard` or has `.textured` background
    /// by first retrying relaxed scale (`7.5 pt`) and then falling back to outward overflow + solid pill fill.
    public static func applyOverflowAndPillFallback(scene: inout V3Scene, buffer: RGBA8Buffer) {
        let groupMap = Dictionary(uniqueKeysWithValues: scene.styleGroups.map { ($0.id, $0) })
        let containerKinds = Dictionary(uniqueKeysWithValues: scene.containers.map { ($0.id, $0.kind) })
        let cw = Double(scene.canvasSize.width)
        let ch = Double(scene.canvasSize.height)

        for i in scene.units.indices {
            guard scene.units[i].isTranslatable else { continue }
            guard let text = scene.units[i].translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                continue
            }
            let needsRescue: Bool = {
                if scene.units[i].degradation != .none || scene.units[i].solved == nil { return true }
                if case .textured = scene.units[i].background { return true }
                return false
            }()
            guard needsRescue else { continue }

            let origRect = scene.units[i].quad.boundingRectPt(in: scene.canvasSize)
            let baseStyle = groupMap[scene.units[i].styleGroupID]?.style
                ?? V3TextStyle(fontPt: max(8.5, scene.units[i].lineHeightPt * 0.78))
            let cKind = containerKinds[scene.units[i].containerID] ?? .page

            let pillBg: V3RGB = {
                switch scene.units[i].background {
                case .flat(let rgb): return rgb
                case .gradient(let plane): return plane.sample(x: Double(origRect.midX), y: Double(origRect.midY))
                case .textured:
                    return V3ContainerDetector.estimateRegionBg(buffer: buffer, rectPt: origRect, canvasSize: scene.canvasSize)
                }
            }()

            // Tier 1: Relaxed scale (down to 7.5 pt) inside existing territory for non-textured units
            if case .textured = scene.units[i].background {
                // Skip straight to Tier 2 pill fill for textured backgrounds
            } else {
                let minScale = max(0.45, 7.5 / max(1.0, baseStyle.fontPt))
                var tier1Solved: V3SolvedLayout?
                if !scene.units[i].mode.isFlow {
                    var s = min(groupMap[scene.units[i].styleGroupID]?.scale ?? 1.0, 0.85)
                    while s >= minScale - 1e-4 {
                        if let solved = V3AnchorSolver.solve(
                            unit: scene.units[i],
                            text: text,
                            runs: scene.units[i].translatedRuns,
                            baseStyle: baseStyle,
                            scale: s,
                            containerKind: cKind,
                            obstacleMask: scene.obstacleMask,
                            allowTwoLineWrap: true
                        ) {
                            tier1Solved = solved
                            break
                        }
                        s -= 0.08
                    }
                } else {
                    let bounds = scene.units[i].territory.boundingRectPt
                    let res = V3CoreTextTypesetter.typeset(
                        text: text,
                        runs: scene.units[i].translatedRuns,
                        baseStyle: baseStyle,
                        scale: minScale,
                        lineSpacingPt: max(1.5, scene.units[i].lineHeightPt * 0.14),
                        boundsRect: bounds,
                        territory: scene.units[i].territory,
                        mode: scene.units[i].mode,
                        atoms: scene.units[i].atoms
                    )
                    if res.fits, !res.layout.lines.isEmpty {
                        tier1Solved = res.layout
                    }
                }
                if let solved = tier1Solved {
                    scene.units[i].solved = solved
                    scene.units[i].degradation = .none
                    continue
                }
            }

            // Tier 2: Outward overflow + solid color-block pill fill (never leave untranslated)
            let targetFontPt = max(8.5, min(baseStyle.fontPt, max(14.0, baseStyle.fontPt * 0.88)))
            let targetScale = targetFontPt / max(1.0, baseStyle.fontPt)
            let singleW = V3CoreTextTypesetter.measureSingleLineWidth(
                text: text,
                runs: scene.units[i].translatedRuns,
                baseStyle: baseStyle,
                scale: targetScale
            )

            let maxSingleW = max(140.0, cw - 12.0)
            if !scene.units[i].mode.isFlow && singleW <= maxSingleW {
                let lineW = max(1.0, singleW)
                let lineH = max(Double(origRect.height), targetFontPt * 1.45)

                let rawX: Double
                if Double(origRect.midX) > cw * 0.65 {
                    rawX = Double(origRect.maxX) - lineW
                } else if Double(origRect.midX) < cw * 0.35 {
                    rawX = Double(origRect.minX)
                } else {
                    rawX = Double(origRect.midX) - lineW * 0.5
                }
                let x = max(6.0, min(cw - lineW - 6.0, rawX))
                let y = max(3.0, min(ch - lineH - 3.0, Double(origRect.midY) - lineH * 0.5))
                let res = V3CoreTextTypesetter.typeset(
                    text: text,
                    runs: scene.units[i].translatedRuns,
                    baseStyle: baseStyle,
                    scale: targetScale,
                    lineSpacingPt: 2.0,
                    boundsRect: CGRect(x: x, y: y, width: lineW + 6.0, height: lineH + 4.0),
                    territory: nil,
                    mode: .flow,
                    atoms: scene.units[i].atoms
                )
                if !res.layout.lines.isEmpty {
                    scene.units[i].solved = res.layout
                    scene.units[i].degradation = .none
                    scene.units[i].overflowPillBg = pillBg
                    scene.units[i].territory = V3RegionMask(
                        canvasSize: scene.canvasSize,
                        filledRects: [res.layout.canvasFramePt.insetBy(dx: -2.0, dy: -1.0)]
                    )
                }
            } else {
                // Multi-line overflow pill box
                let expW = min(cw - 10.0, max(Double(origRect.width) * 1.45, 240.0))
                let rawX = max(5.0, min(cw - expW - 5.0, Double(origRect.minX)))
                let expH = min(ch - 6.0, max(Double(origRect.height) * 1.6, targetFontPt * 4.5))
                let rawY = max(3.0, min(ch - expH - 3.0, Double(origRect.minY)))
                let expRect = CGRect(x: rawX, y: rawY, width: expW, height: expH)
                var expMask = V3RegionMask(canvasSize: scene.canvasSize, filledRects: [expRect])
                for j in scene.units.indices where j != i && scene.units[j].isTranslatable {
                    let otherRect = scene.units[j].solved?.canvasFramePt
                        ?? scene.units[j].quad.boundingRectPt(in: scene.canvasSize)
                    expMask.fill(rectPt: otherRect.insetBy(dx: -1.0, dy: -1.0), value: 0)
                }
                let spacing = max(1.5, scene.units[i].lineHeightPt * 0.14)
                var chosen: V3CoreTextTypesetter.TypesetResult?
                for s in [targetScale, max(0.45, 7.5 / max(1.0, baseStyle.fontPt))] {
                    let res = V3CoreTextTypesetter.typeset(
                        text: text,
                        runs: scene.units[i].translatedRuns,
                        baseStyle: baseStyle,
                        scale: s,
                        lineSpacingPt: spacing,
                        boundsRect: expRect,
                        territory: expMask,
                        mode: .flow,
                        atoms: scene.units[i].atoms
                    )
                    chosen = res
                    if res.fits && !res.layout.lines.isEmpty { break }
                }
                if let res = chosen, !res.layout.lines.isEmpty {
                    scene.units[i].solved = res.layout
                    scene.units[i].degradation = .none
                    scene.units[i].overflowPillBg = pillBg
                }
            }
        }
    }
}
