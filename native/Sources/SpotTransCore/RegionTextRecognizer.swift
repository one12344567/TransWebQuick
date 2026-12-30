import Foundation
import CoreGraphics
import Vision

/// Samples dominant background and ink colors from a CGImage for 1:1 patch rendering.
public struct RegionColorSampler: Sendable {
    private let width: Int
    private let height: Int
    private let pixels: [UInt8]
    public let overallTheme: RegionTranslationDocument.SurfaceTheme
    public let dominantBgHex: String
    public let backgroundUniformity: Double
    private let dominantBgRGB: (r: Int, g: Int, b: Int)

    public var pixelHeight: Int { height }
    public var pixelWidth: Int { width }

    public struct LineContrast: Sendable {
        public let bgLuma: Double
        public let contrast: Double
    }

    public init?(image: CGImage) {
        let maxDim = 1200
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let w = max(1, Int((Double(srcW) * scale).rounded()))
        let h = max(1, Int((Double(srcH) * scale).rounded()))
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        let drawn = buffer.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(
                data: bytes.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: info
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        self.width = w
        self.height = h
        self.pixels = buffer

        var lumSum = 0.0
        var count = 0
        var bgHist: [Int: Int] = [:]
        var bgSamples: [Int: (r: Int, g: Int, b: Int, n: Int)] = [:]
        let step = max(1, (w * h) / 600)
        var idx = 0
        while idx < w * h {
            let p = idx * 4
            let r = Int(buffer[p]), g = Int(buffer[p + 1]), b = Int(buffer[p + 2])
            let lum = 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
            lumSum += lum
            count += 1
            let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
            bgHist[key, default: 0] += 1
            let cur = bgSamples[key] ?? (0, 0, 0, 0)
            bgSamples[key] = (cur.r + r, cur.g + g, cur.b + b, cur.n + 1)
            idx += step
        }
        self.overallTheme = (lumSum / Double(max(1, count))) < 128 ? .dark : .light
        if let domKey = bgHist.max(by: { $0.value < $1.value })?.key, let acc = bgSamples[domKey], acc.n > 0 {
            let rgb = (acc.r / acc.n, acc.g / acc.n, acc.b / acc.n)
            self.dominantBgRGB = rgb
            self.dominantBgHex = Self.hex(rgb.0, rgb.1, rgb.2)
            let dr = (domKey >> 8) & 0xF
            let dg = (domKey >> 4) & 0xF
            let db = domKey & 0xF
            var nearCount = 0
            for (k, c) in bgHist {
                let kr = (k >> 8) & 0xF
                let kg = (k >> 4) & 0xF
                let kb = k & 0xF
                if abs(kr - dr) <= 1 && abs(kg - dg) <= 1 && abs(kb - db) <= 1 {
                    nearCount += c
                }
            }
            self.backgroundUniformity = count > 0 ? Double(nearCount) / Double(count) : 0
        } else {
            let rgb = self.overallTheme == .dark ? (30, 31, 36) : (255, 255, 255)
            self.dominantBgRGB = rgb
            self.dominantBgHex = Self.hex(rgb.0, rgb.1, rgb.2)
            self.backgroundUniformity = 0
        }
    }

    public func sampleColors(in box: NormalizedBox) -> (bgHex: String, fgHex: String) {
        let px = pixelRect(forNormalizedBox: box)
        return sampleColors(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1)
    }

    public func sampleColors(visionRect: CGRect) -> (bgHex: String, fgHex: String) {
        let px = pixelRect(forVisionRect: visionRect)
        return sampleColors(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1)
    }

    /// Samples background and foreground ink along a bilinear grid inside a 4-corner Vision quad (0...1 bottom-left).
    public func sampleOrientedColors(tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint) -> (bgHex: String, fgHex: String) {
        guard width > 0, height > 0 else { return ("#FFFFFF", "#18181B") }
        var hist: [Int: Int] = [:]
        var bgSamples: [(r: Int, g: Int, b: Int, key: Int)] = []
        var gridRGB: [(r: Int, g: Int, b: Int)] = []
        let cols = 20
        let rows = 7
        gridRGB.reserveCapacity(cols * rows)

        for rIdx in 0..<rows {
            let v = (Double(rIdx) + 0.5) / Double(rows)
            for cIdx in 0..<cols {
                let u = (Double(cIdx) + 0.5) / Double(cols)
                let vx = (1 - v) * ((1 - u) * Double(tl.x) + u * Double(tr.x))
                    + v * ((1 - u) * Double(bl.x) + u * Double(br.x))
                let vy = (1 - v) * ((1 - u) * Double(tl.y) + u * Double(tr.y))
                    + v * ((1 - u) * Double(bl.y) + u * Double(br.y))
                let px = max(0, min(width - 1, Int((vx * Double(width)).rounded())))
                let py = max(0, min(height - 1, Int(((1.0 - vy) * Double(height)).rounded())))
                let i = (py * width + px) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                hist[key, default: 0] += 1
                bgSamples.append((r, g, b, key))
                gridRGB.append((r, g, b))
            }
        }

        let (bgR, bgG, bgB): (Int, Int, Int)
        if let topKey = hist.max(by: { $0.value < $1.value })?.key {
            let matching = bgSamples.filter { $0.key == topKey }
            bgR = matching.map(\.r).reduce(0, +) / max(1, matching.count)
            bgG = matching.map(\.g).reduce(0, +) / max(1, matching.count)
            bgB = matching.map(\.b).reduce(0, +) / max(1, matching.count)
        } else {
            (bgR, bgG, bgB) = dominantBgRGB
        }
        let bgLum = 0.299 * Double(bgR) + 0.587 * Double(bgG) + 0.114 * Double(bgB)
        var inkSamples: [(r: Int, g: Int, b: Int, dist: Int)] = []
        for c in gridRGB {
            let maxChan = max(abs(c.r - bgR), abs(c.g - bgG), abs(c.b - bgB))
            if maxChan >= 36 {
                inkSamples.append((c.r, c.g, c.b, abs(c.r - bgR) + abs(c.g - bgG) + abs(c.b - bgB)))
            }
        }
        let fallback: (Int, Int, Int) = bgLum < 132 ? (244, 244, 245) : (24, 24, 27)
        guard !inkSamples.isEmpty else {
            return (Self.hex(bgR, bgG, bgB), Self.hex(fallback.0, fallback.1, fallback.2))
        }
        inkSamples.sort { $0.dist > $1.dist }
        let takeCount = min(inkSamples.count, max(3, min(30, Int((Double(inkSamples.count) * 0.20).rounded(.up)))))
        let top = inkSamples.prefix(takeCount)
        let fgR = top.map(\.r).sorted()[takeCount / 2]
        let fgG = top.map(\.g).sorted()[takeCount / 2]
        let fgB = top.map(\.b).sorted()[takeCount / 2]
        let fgLum = 0.299 * Double(fgR) + 0.587 * Double(fgG) + 0.114 * Double(fgB)
        if abs(fgLum - bgLum) < 55 {
            return (Self.hex(bgR, bgG, bgB), Self.hex(fallback.0, fallback.1, fallback.2))
        }
        return (Self.hex(bgR, bgG, bgB), Self.hex(fgR, fgG, fgB))
    }

    /// Estimates the true baseline orientation angle (in degrees, top-left canvas coords) from ink pixels inside `visionRect`.
    public func estimateInkAngleDeg(
        visionRect: CGRect,
        canvasSize: CGSize,
        centerAngleDeg: Double = 0,
        searchRadiusDeg: Double = 18.0
    ) -> (angleDeg: Double, heightReductionRatio: Double)? {
        guard width > 0, height > 0, canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let px = pixelRect(forVisionRect: visionRect)
        let x0 = max(0, px.x0 - 2)
        let y0 = max(0, px.y0 - 2)
        let x1 = min(width, px.x1 + 2)
        let y1 = min(height, px.y1 + 2)
        guard x1 - x0 >= 6, y1 - y0 >= 6 else { return nil }

        let (bgR, bgG, bgB) = dominantBackground(x0: x0, y0: y0, x1: x1, y1: y1)
        let bgLum = 0.299 * Double(bgR) + 0.587 * Double(bgG) + 0.114 * Double(bgB)
        let colors = sampleColors(x0: x0, y0: y0, x1: x1, y1: y1)
        let fgRGB = RegionBlockMerger.parseHexRGB(colors.fgHex)
        let fgLum: Double
        if let fgRGB {
            fgLum = 0.299 * Double(fgRGB.r) + 0.587 * Double(fgRGB.g) + 0.114 * Double(fgRGB.b)
        } else {
            fgLum = bgLum < 128 ? 244.0 : 24.0
        }
        let expectDarkInk = fgLum < bgLum

        let ptPerPxX = Double(canvasSize.width) / Double(width)
        let ptPerPxY = Double(canvasSize.height) / Double(height)
        let cx = Double(x0 + x1) * 0.5
        let cy = Double(y0 + y1) * 0.5
        let area = (x1 - x0) * (y1 - y0)
        let step = area > 40000 ? 2 : 1

        var points: [(x: Double, y: Double)] = []
        points.reserveCapacity(min(8000, area / (step * step)))

        var iy = y0
        while iy < y1 {
            var ix = x0
            while ix < x1 {
                let i = (iy * width + ix) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let delta = max(abs(r - bgR), abs(g - bgG), abs(b - bgB))
                if delta >= 42 {
                    let lum = 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
                    let matchesPolarity = expectDarkInk ? (lum < bgLum - 28.0) : (lum > bgLum + 28.0)
                    if matchesPolarity {
                        points.append(((Double(ix) - cx) * ptPerPxX, (Double(iy) - cy) * ptPerPxY))
                    }
                }
                ix += step
            }
            iy += step
        }
        guard points.count >= 16 else { return nil }

        let theta0 = centerAngleDeg * .pi / 180.0
        let cos0 = cos(theta0), sin0 = sin(theta0)
        var sliceMap: [Int: (vSum: Double, count: Int, uMax: Double)] = [:]
        for p in points {
            let v = p.x * cos0 + p.y * sin0
            let u = -p.x * sin0 + p.y * cos0
            let bin = Int(floor(v))
            if var cur = sliceMap[bin] {
                cur.vSum += v
                cur.count += 1
                if u > cur.uMax { cur.uMax = u }
                sliceMap[bin] = cur
            } else {
                sliceMap[bin] = (v, 1, u)
            }
        }
        let slices: [(v: Double, u: Double)] = sliceMap.values.map { ($0.vSum / Double($0.count), $0.uMax) }
        guard slices.count >= 6 else { return nil }

        func score(deltaDeg: Double) -> (inliers: Int, spread: Double) {
            let m = tan(deltaDeg * .pi / 180.0)
            let res = slices.map { $0.u - m * $0.v }.sorted()
            var bestInliers = 0
            var bestSpread = Double.infinity
            var r = 0
            for l in res.indices {
                while r < res.count && res[r] - res[l] <= 1.4 {
                    r += 1
                }
                let cnt = r - l
                let spread = res[r - 1] - res[l]
                if cnt > bestInliers || (cnt == bestInliers && spread < bestSpread) {
                    bestInliers = cnt
                    bestSpread = spread
                }
            }
            return (bestInliers, bestSpread)
        }

        let loDelta = max(-65.0 - centerAngleDeg, -searchRadiusDeg)
        let hiDelta = min(65.0 - centerAngleDeg, searchRadiusDeg)
        var bestCoarse = 0.0
        var bestScore = (-1, Double.infinity)
        var d = loDelta
        while d <= hiDelta + 0.001 {
            let s = score(deltaDeg: d)
            if s.0 > bestScore.0 || (s.0 == bestScore.0 && s.1 < bestScore.1) {
                bestScore = s
                bestCoarse = d
            }
            d += 0.5
        }

        var bestFine = bestCoarse
        var fineScore = bestScore
        let fLo = max(loDelta, bestCoarse - 1.0)
        let fHi = min(hiDelta, bestCoarse + 1.0)
        d = fLo
        while d <= fHi + 0.001 {
            let s = score(deltaDeg: d)
            if s.0 > fineScore.0 || (s.0 == fineScore.0 && s.1 < fineScore.1) {
                fineScore = s
                bestFine = d
            }
            d += 0.1
        }

        let zeroScore = score(deltaDeg: -centerAngleDeg)
        let ratio = fineScore.0 > zeroScore.0 ? 0.80 : 1.0
        return (centerAngleDeg + bestFine, ratio)
    }

    /// Finds the widest horizontal ink-free gap (in canvas points) inside `visionRect` and its normalized X split position.
    public func maxHorizontalInkGap(
        in visionRect: CGRect,
        canvasSize: CGSize
    ) -> (gapPt: Double, splitVisionX: CGFloat)? {
        guard width > 0, height > 0, canvasSize.width > 0 else { return nil }
        let px = pixelRect(forVisionRect: visionRect)
        let x0 = px.x0, y0 = px.y0, x1 = px.x1, y1 = px.y1
        guard x1 - x0 >= 8, y1 - y0 >= 4 else { return nil }
        let (bgR, bgG, bgB) = dominantBackground(x0: x0, y0: y0, x1: x1, y1: y1)
        let bgLum = 0.299 * Double(bgR) + 0.587 * Double(bgG) + 0.114 * Double(bgB)

        var colHasInk = [Bool](repeating: false, count: x1 - x0)
        for ix in x0..<x1 {
            var hits = 0
            for iy in y0..<y1 {
                let i = (iy * width + ix) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let delta = max(abs(r - bgR), abs(g - bgG), abs(b - bgB))
                if delta >= 42 {
                    let lum = 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
                    if abs(lum - bgLum) >= 28.0 { hits += 1 }
                }
            }
            if hits >= 2 { colHasInk[ix - x0] = true }
        }
        guard let firstInk = colHasInk.firstIndex(of: true),
              let lastInk = colHasInk.lastIndex(of: true),
              lastInk > firstInk else { return nil }

        var bestRun = 0
        var bestMidCol = 0
        var run = 0
        var runStart = firstInk
        for c in firstInk...lastInk {
            if !colHasInk[c] {
                if run == 0 { runStart = c }
                run += 1
                if run > bestRun {
                    bestRun = run
                    bestMidCol = runStart + run / 2
                }
            } else {
                run = 0
            }
        }
        guard bestRun > 0 else { return nil }
        let gapPt = Double(bestRun) * (Double(canvasSize.width) / Double(width))
        let splitX = CGFloat(x0 + bestMidCol) / CGFloat(width)
        return (gapPt, splitX)
    }

    private func sampleColors(x0: Int, y0: Int, x1: Int, y1: Int) -> (bgHex: String, fgHex: String) {
        let (bgR, bgG, bgB) = dominantBackground(x0: x0, y0: y0, x1: x1, y1: y1)
        let bgLum = 0.299 * Double(bgR) + 0.587 * Double(bgG) + 0.114 * Double(bgB)

        struct InkSample {
            let r: Int
            let g: Int
            let b: Int
            let dist: Int
        }

        var inkSamples: [InkSample] = []
        let ixStep = max(1, (x1 - x0) / 64)
        let iyStep = max(1, (y1 - y0) / 24)
        var iy = y0
        while iy < y1 {
            var ix = x0
            while ix < x1 {
                let i = (iy * width + ix) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let maxChan = max(abs(r - bgR), abs(g - bgG), abs(b - bgB))
                if maxChan >= 36 {
                    let dist = abs(r - bgR) + abs(g - bgG) + abs(b - bgB)
                    inkSamples.append(InkSample(r: r, g: g, b: b, dist: dist))
                }
                ix += ixStep
            }
            iy += iyStep
        }

        let fallback: (Int, Int, Int) = bgLum < 132 ? (244, 244, 245) : (24, 24, 27)
        guard !inkSamples.isEmpty else {
            return (Self.hex(bgR, bgG, bgB), Self.hex(fallback.0, fallback.1, fallback.2))
        }

        inkSamples.sort { $0.dist > $1.dist }
        let takeCount = min(inkSamples.count, max(3, min(60, Int((Double(inkSamples.count) * 0.15).rounded(.up)))))
        let top = inkSamples.prefix(takeCount)
        let sortedR = top.map(\.r).sorted()
        let sortedG = top.map(\.g).sorted()
        let sortedB = top.map(\.b).sorted()
        let mid = takeCount / 2
        let fgR = sortedR[mid], fgG = sortedG[mid], fgB = sortedB[mid]
        let fgLum = 0.299 * Double(fgR) + 0.587 * Double(fgG) + 0.114 * Double(fgB)

        if abs(fgLum - bgLum) < 55 {
            return (Self.hex(bgR, bgG, bgB), Self.hex(fallback.0, fallback.1, fallback.2))
        }
        return (Self.hex(bgR, bgG, bgB), Self.hex(fgR, fgG, fgB))
    }

    /// Estimates true typographical point size from tight vertical glyph ink pixels inside `box`.
    public func estimateFontPt(
        in box: NormalizedBox,
        text: String,
        canvasHeight: CGFloat,
        canvasWidth: CGFloat? = nil,
        lines: Int = 1,
        isVertical: Bool = false
    ) -> Double? {
        let px = pixelRect(forNormalizedBox: box)
        return estimateFontPt(
            x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1,
            text: text, canvasHeight: canvasHeight, canvasWidth: canvasWidth,
            lines: lines, isVertical: isVertical
        )
    }

    public func estimateFontPt(
        visionRect: CGRect,
        text: String,
        canvasHeight: CGFloat,
        canvasWidth: CGFloat? = nil,
        lines: Int = 1,
        isVertical: Bool = false
    ) -> Double? {
        let px = pixelRect(forVisionRect: visionRect)
        return estimateFontPt(
            x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1,
            text: text, canvasHeight: canvasHeight, canvasWidth: canvasWidth,
            lines: lines, isVertical: isVertical
        )
    }

    private func estimateFontPt(
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int,
        text: String,
        canvasHeight: CGFloat,
        canvasWidth: CGFloat?,
        lines: Int,
        isVertical: Bool
    ) -> Double? {
        guard canvasHeight > 0, height > 0, width > 0 else { return nil }
        let (bgR, bgG, bgB) = dominantBackground(x0: x0, y0: y0, x1: x1, y1: y1)

        if isVertical {
            let scanX0 = max(0, x0)
            let scanX1 = min(width - 1, x1 - 1)
            let scanY0 = max(0, y0)
            let scanY1 = min(height, y1)
            guard scanX1 >= scanX0, scanY1 > scanY0 else { return nil }
            let stepY = max(1, (scanY1 - scanY0) / 300)
            let samplesPerCol = max(1, (scanY1 - scanY0 + stepY - 1) / stepY)

            var colMaxDelta: [Int] = []
            for ix in scanX0...scanX1 {
                var peak = 0
                var iy = scanY0
                while iy < scanY1 {
                    let i = (iy * width + ix) * 4
                    let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                    if delta > peak { peak = delta }
                    iy += stepY
                }
                if peak >= 32 { colMaxDelta.append(peak) }
            }
            guard !colMaxDelta.isEmpty else { return nil }
            let sortedPeaks = colMaxDelta.sorted()
            let p95 = sortedPeaks[min(sortedPeaks.count - 1, Int(Double(sortedPeaks.count - 1) * 0.95))]
            let inkThreshold = max(52, Int((Double(p95) * 0.42).rounded()))
            let minInkRows = max(2, samplesPerCol / 80)

            var activeCols: [Int] = []
            for ix in scanX0...scanX1 {
                var inkCount = 0
                var iy = scanY0
                while iy < scanY1 {
                    let i = (iy * width + ix) * 4
                    let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                    if delta >= inkThreshold { inkCount += 1 }
                    iy += stepY
                }
                if inkCount >= minInkRows { activeCols.append(ix) }
            }
            guard !activeCols.isEmpty else { return nil }
            var bands: [(start: Int, end: Int)] = []
            var bStart = activeCols[0], bEnd = activeCols[0]
            for col in activeCols.dropFirst() {
                if col - bEnd <= 3 { bEnd = col } else { bands.append((bStart, bEnd)); bStart = col; bEnd = col }
            }
            bands.append((bStart, bEnd))
            guard let mainBand = bands.max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) else { return nil }
            let inkPixels = Double(mainBand.end - mainBand.start + 1) / Double(max(1, lines))
            let effectiveCanvasW = Double(canvasWidth ?? (canvasHeight * CGFloat(width) / CGFloat(height)))
            let inkWidthPt = inkPixels * (effectiveCanvasW / Double(width))
            let pt = inkWidthPt / Self.glyphHeightRatio(for: text)
            guard pt >= 8.0, pt <= 48.0 else { return nil }
            return pt
        }

        let scanY0 = max(0, y0)
        let scanY1 = min(height - 1, y1)
        guard scanY1 >= scanY0 else { return nil }
        let stepX = max(1, (x1 - x0) / 300)
        let samplesPerRow = max(1, (x1 - x0 + stepX - 1) / stepX)

        var rowMaxDelta: [Int] = []
        rowMaxDelta.reserveCapacity(scanY1 - scanY0 + 1)
        for iy in scanY0...scanY1 {
            var peak = 0
            var ix = x0
            while ix < x1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta > peak { peak = delta }
                ix += stepX
            }
            if peak >= 32 { rowMaxDelta.append(peak) }
        }
        guard !rowMaxDelta.isEmpty else { return nil }
        let sortedPeaks = rowMaxDelta.sorted()
        let p95Contrast = sortedPeaks[min(sortedPeaks.count - 1, Int(Double(sortedPeaks.count - 1) * 0.95))]
        let inkThreshold = max(52, Int((Double(p95Contrast) * 0.42).rounded()))
        let minInkCols = text.count <= 2 ? 1 : max(2, samplesPerRow / 80)

        var activeRows: [Int] = []
        for iy in scanY0...scanY1 {
            var inkCount = 0
            var ix = x0
            while ix < x1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta >= inkThreshold {
                    inkCount += 1
                }
                ix += stepX
            }
            let nearEdge = (iy - scanY0) < 3 || (scanY1 - iy) < 3
            let isEdgeRule = nearEdge && samplesPerRow >= 16 && Double(inkCount) / Double(samplesPerRow) > 0.80
            if inkCount >= minInkCols && !isEdgeRule {
                activeRows.append(iy)
            }
        }

        // Keep only the largest contiguous vertical ink band (splitting across >= 3px blank gaps)
        // so neighboring line descenders or edge artifacts never inflate glyph height.
        guard !activeRows.isEmpty else { return nil }
        var bands: [(start: Int, end: Int)] = []
        var bandStart = activeRows[0]
        var bandEnd = activeRows[0]
        for row in activeRows.dropFirst() {
            if row - bandEnd <= 3 {
                bandEnd = row
            } else {
                bands.append((bandStart, bandEnd))
                bandStart = row
                bandEnd = row
            }
        }
        bands.append((bandStart, bandEnd))
        guard let mainBand = bands.max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) else { return nil }
        let inkPixels = Double(mainBand.end - mainBand.start + 1) / Double(max(1, lines))
        let inkHeightPt = inkPixels * (Double(canvasHeight) / Double(height))
        let pt = inkHeightPt / Self.glyphHeightRatio(for: text)
        guard pt >= 8.0, pt <= 48.0 else { return nil }
        return pt
    }

    /// Samples background luminance and foreground contrast across `visionRect` so words on a line share one scale.
    public func sampleLineContrast(visionRect: CGRect) -> LineContrast? {
        let px = pixelRect(forVisionRect: visionRect)
        let x0 = px.x0, y0 = px.y0, x1 = px.x1 - 1, y1 = px.y1 - 1
        guard x1 > x0 + 2, y1 > y0 + 2 else { return nil }
        let stepX = max(1, (x1 - x0) / 64)
        let stepY = max(1, (y1 - y0) / 16)
        var lumas: [Double] = []
        var iy = y0
        while iy <= y1 {
            var ix = x0
            while ix <= x1 {
                let i = (iy * width + ix) * 4
                let lum = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
                lumas.append(lum)
                ix += stepX
            }
            iy += stepY
        }
        guard !lumas.isEmpty else { return nil }
        lumas.sort()
        let p05 = lumas[Int(Double(lumas.count - 1) * 0.05)]
        let p50 = lumas[lumas.count / 2]
        let p95 = lumas[Int(Double(lumas.count - 1) * 0.95)]
        let bgLuma = (abs(p50 - p95) < abs(p50 - p05)) ? p95 : p05
        let fgLuma = (abs(bgLuma - p05) > abs(bgLuma - p95)) ? p05 : p95
        let contrast = abs(bgLuma - fgLuma)
        guard contrast > 25 else { return nil }
        return LineContrast(bgLuma: bgLuma, contrast: contrast)
    }

    /// Measures sub-pixel opacity-weighted stroke thickness (trimmed middle 60% of perpendicular ink runs).
    public func measureStrokePx(
        visionRect: CGRect,
        lineContrast: LineContrast? = nil,
        isVertical: Bool = false
    ) -> Double? {
        guard let lc = lineContrast ?? sampleLineContrast(visionRect: visionRect), lc.contrast > 25 else {
            return nil
        }
        let px = pixelRect(forVisionRect: visionRect)
        let x0 = px.x0, y0 = px.y0, x1 = px.x1 - 1, y1 = px.y1 - 1
        guard x1 > x0 + 2, y1 > y0 + 2 else { return nil }

        let thresh = lc.contrast * 0.42
        var runs: [Double] = []
        runs.reserveCapacity(64)

        if isVertical {
            for ix in x0...x1 {
                var runAlpha = 0.0
                var runLen = 0
                for iy in y0...y1 {
                    let i = (iy * width + ix) * 4
                    let lum = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
                    let diff = abs(lum - lc.bgLuma)
                    if diff >= thresh {
                        runAlpha += min(1.0, diff / lc.contrast)
                        runLen += 1
                    } else if runLen > 0 {
                        runs.append(runAlpha)
                        runAlpha = 0
                        runLen = 0
                    }
                }
                if runLen > 0 { runs.append(runAlpha) }
            }
        } else {
            for iy in y0...y1 {
                var runAlpha = 0.0
                var runLen = 0
                for ix in x0...x1 {
                    let i = (iy * width + ix) * 4
                    let lum = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
                    let diff = abs(lum - lc.bgLuma)
                    if diff >= thresh {
                        runAlpha += min(1.0, diff / lc.contrast)
                        runLen += 1
                    } else if runLen > 0 {
                        runs.append(runAlpha)
                        runAlpha = 0
                        runLen = 0
                    }
                }
                if runLen > 0 { runs.append(runAlpha) }
            }
        }

        guard runs.count >= 4 else { return nil }
        runs.sort()
        let lo = Int(Double(runs.count) * 0.20)
        let hi = max(lo + 1, Int(Double(runs.count) * 0.80))
        return runs[lo..<hi].reduce(0, +) / Double(hi - lo)
    }

    /// Detects a horizontal divider or booktabs rule strictly between two vertically adjacent boxes.
    public func hasHorizontalRule(between topVisionRect: CGRect, and bottomVisionRect: CGRect) -> Bool {
        let a = pixelRect(forVisionRect: topVisionRect)
        let b = pixelRect(forVisionRect: bottomVisionRect)
        guard b.y0 > a.y1 + 1 else { return false }
        let rx0 = max(0, min(a.x0, b.x0))
        let rx1 = min(width, max(a.x1, b.x1))
        guard rx1 - rx0 >= 12 else { return false }

        let scanY0 = max(0, a.y1)
        let scanY1 = min(height - 1, b.y0)
        guard scanY1 >= scanY0 else { return false }

        let bgR = dominantBgRGB.r, bgG = dominantBgRGB.g, bgB = dominantBgRGB.b
        let stepX = max(1, (rx1 - rx0) / 80)
        for iy in scanY0...scanY1 {
            var total = 0
            var darkCount = 0
            var ix = rx0
            while ix < rx1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta >= 48 { darkCount += 1 }
                total += 1
                ix += stepX
            }
            if total > 0 && Double(darkCount) / Double(total) >= 0.72 {
                return true
            }
        }
        return false
    }

    /// Detects non-text visual siblings (e.g. checkmarks, crosses, status icons) on the same horizontal band.
    public func hasVisualRowCompanion(for visionRect: CGRect, canvasSize: CGSize) -> Bool {
        guard canvasSize.width > 0 else { return false }
        let px = pixelRect(forVisionRect: visionRect)
        let boxH = px.y1 - px.y0
        guard boxH >= 4 else { return false }

        let coreY0 = max(0, px.y0 + boxH / 5)
        let coreY1 = min(height - 1, px.y1 - boxH / 5)
        guard coreY1 >= coreY0 + 1 else { return false }

        let pxPerPt = Double(width) / Double(canvasSize.width)
        let marginPx = max(6, Int((14.0 * pxPerPt).rounded()))
        let bgR = dominantBgRGB.r, bgG = dominantBgRGB.g, bgB = dominantBgRGB.b

        func scanSpan(startX: Int, endX: Int) -> Bool {
            guard endX - startX >= 6 else { return false }
            let stepX = max(1, Int((2.0 * pxPerPt).rounded()))
            var ix = startX
            while ix < endX {
                var hitRows = 0
                for iy in coreY0...coreY1 {
                    let i = (iy * width + ix) * 4
                    let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                    if delta >= 55 { hitRows += 1 }
                }
                if hitRows >= 2 {
                    // Reject full-height vertical page/container borders by probing just above/below the row band.
                    let spanRows = coreY1 - coreY0 + 1
                    let probeOffset = max(4, boxH)
                    let aboveY = max(0, coreY0 - probeOffset)
                    let belowY = min(height - 1, coreY1 + probeOffset)
                    let aboveI = (aboveY * width + ix) * 4
                    let belowI = (belowY * width + ix) * 4
                    let aboveDelta = max(abs(Int(pixels[aboveI]) - bgR), abs(Int(pixels[aboveI + 1]) - bgG), abs(Int(pixels[aboveI + 2]) - bgB))
                    let belowDelta = max(abs(Int(pixels[belowI]) - bgR), abs(Int(pixels[belowI + 1]) - bgG), abs(Int(pixels[belowI + 2]) - bgB))
                    let continuousBorder = hitRows >= spanRows && aboveDelta >= 48 && belowDelta >= 48
                    if !continuousBorder {
                        return true
                    }
                }
                ix += stepX
            }
            return false
        }

        if px.x1 + marginPx < width - 4, scanSpan(startX: px.x1 + marginPx, endX: width - 4) {
            return true
        }
        if px.x0 - marginPx > 4, scanSpan(startX: 4, endX: px.x0 - marginPx) {
            return true
        }
        return false
    }

    /// Detects a localized graphic icon immediately to the left of a UI row (3..32pt left of `visionRect`).
    public func hasLeftGraphicIcon(for visionRect: CGRect, canvasSize: CGSize) -> Bool {
        guard canvasSize.width > 0, width > 0, height > 0 else { return false }
        let px = pixelRect(forVisionRect: visionRect)
        let boxH = px.y1 - px.y0
        guard boxH >= 5 else { return false }

        let pxPerPt = Double(width) / Double(canvasSize.width)
        let minOffset = max(2, Int((3.0 * pxPerPt).rounded()))
        let maxOffset = max(minOffset + 6, Int((32.0 * pxPerPt).rounded()))
        let scanX0 = max(2, px.x0 - maxOffset)
        let scanX1 = max(scanX0, px.x0 - minOffset)
        guard scanX1 - scanX0 >= 4 else { return false }

        let (bgR, bgG, bgB) = dominantBackground(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1)
        let minSpanRows = max(3, Int((Double(boxH) * 0.35).rounded()))
        var hitCols = 0
        let stepX = max(1, Int((1.5 * pxPerPt).rounded()))
        var ix = scanX0
        while ix <= scanX1 {
            var hitRows = 0
            for iy in px.y0..<px.y1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta >= 42 { hitRows += 1 }
            }
            if hitRows >= minSpanRows {
                let probeOffset = max(4, boxH)
                let aboveY = max(0, px.y0 - probeOffset)
                let belowY = min(height - 1, px.y1 + probeOffset)
                let aboveI = (aboveY * width + ix) * 4
                let belowI = (belowY * width + ix) * 4
                let aboveDelta = max(abs(Int(pixels[aboveI]) - bgR), abs(Int(pixels[aboveI + 1]) - bgG), abs(Int(pixels[aboveI + 2]) - bgB))
                let belowDelta = max(abs(Int(pixels[belowI]) - bgR), abs(Int(pixels[belowI + 1]) - bgG), abs(Int(pixels[belowI + 2]) - bgB))
                if !(aboveDelta >= 48 && belowDelta >= 48) {
                    hitCols += 1
                    if hitCols >= 2 { return true }
                }
            }
            ix += stepX
        }
        return false
    }

    /// Computes a pixel-accurate obstacle-free envelope preserving neighboring symbols and horizontal rules.
    public func obstacleFreeClearance(for visionRect: CGRect, canvasSize: CGSize) -> NormalizedBox {
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            return NormalizedBox.fromVision(visionRect)
        }
        let px = pixelRect(forVisionRect: visionRect)
        let boxH = max(1, px.y1 - px.y0)
        let coreY0 = max(0, px.y0 + Int(Double(boxH) * 0.18))
        let coreY1 = min(height - 1, px.y1 - Int(Double(boxH) * 0.18))
        let pxPerPtX = Double(width) / Double(canvasSize.width)
        let pxPerPtY = Double(height) / Double(canvasSize.height)
        let startPad = max(3, Int((4.0 * pxPerPtX).rounded()))
        let stopGapX = max(2, Int((3.0 * pxPerPtX).rounded()))
        let stopGapY = max(2, Int((2.0 * pxPerPtY).rounded()))
        let (bgR, bgG, bgB) = dominantBackground(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1)

        func isObstacleColumn(_ ix: Int) -> Bool {
            guard coreY1 >= coreY0 else { return false }
            var moderateHits = 0
            for iy in coreY0...coreY1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta >= 75 { return true }
                if delta >= 48 {
                    moderateHits += 1
                    if moderateHits >= 2 { return true }
                }
            }
            return false
        }

        var clearRight = width
        if px.x1 + startPad < width {
            var ix = px.x1 + startPad
            while ix < width {
                if isObstacleColumn(ix) {
                    clearRight = max(px.x1, ix - stopGapX)
                    break
                }
                ix += 1
            }
        }

        var clearLeft = 0
        if px.x0 - startPad >= 0 {
            var ix = px.x0 - startPad
            while ix >= 0 {
                if isObstacleColumn(ix) {
                    clearLeft = min(px.x0, ix + stopGapX + 1)
                    break
                }
                ix -= 1
            }
        }

        let probeSpan = max(1, (px.x1 - px.x0) / 40)
        let maxRuleSearch = max(6, Int((16.0 * pxPerPtY).rounded()))

        func isHorizontalRuleRow(_ iy: Int) -> Bool {
            var hits = 0
            var total = 0
            var ix = px.x0
            while ix < px.x1 {
                let i = (iy * width + ix) * 4
                let delta = max(abs(Int(pixels[i]) - bgR), abs(Int(pixels[i + 1]) - bgG), abs(Int(pixels[i + 2]) - bgB))
                if delta >= 48 { hits += 1 }
                total += 1
                ix += probeSpan
            }
            return total >= 6 && Double(hits) / Double(total) >= 0.70
        }

        var clearTop = 0
        let topLimit = max(0, px.y0 - maxRuleSearch)
        if px.y0 > topLimit {
            var iy = px.y0 - 1
            while iy >= topLimit {
                if isHorizontalRuleRow(iy) {
                    clearTop = min(px.y0, iy + stopGapY + 1)
                    break
                }
                iy -= 1
            }
        }

        var clearBottom = height
        let bottomLimit = min(height - 1, px.y1 + maxRuleSearch)
        if px.y1 <= bottomLimit {
            var iy = px.y1
            while iy <= bottomLimit {
                if isHorizontalRuleRow(iy) {
                    clearBottom = max(px.y1, iy - stopGapY)
                    break
                }
                iy += 1
            }
        }

        let nx = Int((Double(clearLeft) / Double(width) * 1000.0).rounded())
        let ny = Int((Double(clearTop) / Double(height) * 1000.0).rounded())
        let nr = Int((Double(clearRight) / Double(width) * 1000.0).rounded())
        let nb = Int((Double(clearBottom) / Double(height) * 1000.0).rounded())
        return NormalizedBox(x: nx, y: ny, w: max(1, nr - nx), h: max(1, nb - ny))
    }

    private func pixelRect(forVisionRect rect: CGRect) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
            return (0, 0, min(1, width), min(1, height))
        }
        let x0 = max(0, min(width - 1, Int((clamped.minX * Double(width)).rounded(.down))))
        let y0 = max(0, min(height - 1, Int(((1.0 - clamped.maxY) * Double(height)).rounded(.down))))
        let x1 = max(x0 + 1, min(width, Int((clamped.maxX * Double(width)).rounded(.up))))
        let y1 = max(y0 + 1, min(height, Int(((1.0 - clamped.minY) * Double(height)).rounded(.up))))
        return (x0, y0, x1, y1)
    }

    private func pixelRect(forNormalizedBox box: NormalizedBox) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let x0 = max(0, min(width - 1, box.x * width / 1000))
        let y0 = max(0, min(height - 1, box.y * height / 1000))
        let x1 = max(x0 + 1, min(width, box.right * width / 1000))
        let y1 = max(y0 + 1, min(height, box.bottom * height / 1000))
        return (x0, y0, x1, y1)
    }

    private func dominantBackground(x0: Int, y0: Int, x1: Int, y1: Int) -> (r: Int, g: Int, b: Int) {
        var hist: [Int: Int] = [:]
        var samples: [(r: Int, g: Int, b: Int, key: Int)] = []

        func record(_ x: Int, _ y: Int) {
            let i = (y * width + x) * 4
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
            hist[key, default: 0] += 1
            samples.append((r, g, b, key))
        }

        // Sample interior pixels (inset vertically by 1px to avoid nearby table rules/borders).
        let ix0 = max(0, x0)
        let ix1 = min(width - 1, max(ix0, x1 - 1))
        let iy0 = min(height - 1, max(0, y0 + ((y1 - y0 > 6) ? 1 : 0)))
        let iy1 = max(iy0, min(height - 1, y1 - ((y1 - y0 > 6) ? 2 : 1)))
        let stepX = max(1, (ix1 - ix0) / 18)
        let stepY = max(1, (iy1 - iy0) / 7)
        var y = iy0
        while y <= iy1 {
            var x = ix0
            while x <= ix1 {
                record(x, y)
                x += stepX
            }
            y += stepY
        }

        guard let topEntry = hist.max(by: { $0.value < $1.value }) else {
            return dominantBgRGB
        }
        let matching = samples.filter { $0.key == topEntry.key }
        let bgR = matching.map(\.r).reduce(0, +) / max(1, matching.count)
        let bgG = matching.map(\.g).reduce(0, +) / max(1, matching.count)
        let bgB = matching.map(\.b).reduce(0, +) / max(1, matching.count)
        return (bgR, bgG, bgB)
    }

    private static func glyphHeightRatio(for text: String) -> Double {
        let hasCJK = text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        if hasCJK { return 0.95 }
        let hasFullDelimiters = text.contains { "[](){}/|".contains($0) }
        if hasFullDelimiters { return 0.98 }
        let hasDescender = text.contains { "gjpqy".contains($0) }
        let hasAscenderOrCap = text.contains { $0.isUppercase || $0.isNumber || "bdfhklt".contains($0) }
        if hasAscenderOrCap && hasDescender { return 0.96 }
        if hasAscenderOrCap { return 0.78 }
        return 0.56
    }

    private static func hex(_ r: Int, _ g: Int, _ b: Int) -> String {
        String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }
}

/// Extracts all text lines, 0...1000 top-left normalized boxes, and sampled patch colors from a region image.
public enum RegionTextRecognizer {
    public static func recognize(
        image: CGImage,
        canvasSize: CGSize,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> RegionTranslationDocument {
        try Task.checkCancellation()
        let normalizedImage = normalizeSRGB(image)

        let observations: [VNRecognizedTextObservation]
        do {
            observations = try await performRecognition(
                on: normalizedImage,
                languages: ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES", "pt-BR", "it-IT"],
                languageCorrection: true,
                autoDetect: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Retry once on conservative settings if multi-language / IOSurface heuristics fail.
            try Task.checkCancellation()
            observations = try await performRecognition(
                on: normalizedImage,
                languages: ["en-US", "zh-Hans"],
                languageCorrection: false,
                autoDetect: false
            )
        }

        let sampler = RegionColorSampler(image: normalizedImage)
        let theme = sampler?.overallTheme ?? .light

        struct MeasuredLine {
            let box: NormalizedBox
            let text: String
            let bgHex: String?
            let fgHex: String?
            let fontPt: Double?
            let visionRect: CGRect
            let hasVisualCompanion: Bool
            let hasLeftIcon: Bool
            let isCodeIdentifier: Bool
            let clearance: NormalizedBox?
            let isVertical: Bool
            let angleDeg: Double
            let orientedWidthPt: Double?
            let orientedHeightPt: Double?
            let lineStrokePx: Double?
            let words: [(text: String, strokePx: Double?)]
            let quad: FloatingQuad?
        }

        struct PreparedObs {
            let candidate: VNRecognizedText
            let rawStr: String
            let trimmed: String
            let vRect: CGRect
            let box: NormalizedBox
            let tl: CGPoint
            let tr: CGPoint
            let bl: CGPoint
            let br: CGPoint
            let angleDeg: Double
            let trueWidthPt: Double
            let trueHeightPt: Double
            let isVertical: Bool
            let quad: FloatingQuad
        }

        var prepared: [PreparedObs] = []
        prepared.reserveCapacity(observations.count)
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))

        for observation in observations {
            try Task.checkCancellation()
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence >= 0.30 else { continue }
            let rawStr = candidate.string
            let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let vRect = observation.boundingBox
            let tl = observation.topLeft
            let tr = observation.topRight
            let bl = observation.bottomLeft
            let br = observation.bottomRight

            // Split merged adjacent tilted axis ticks (e.g. "Grove Hill") using per-word bounding quads.
            var subItems: [(rawStr: String, trimmed: String, vRect: CGRect, tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint)] = []
            if trimmed.count <= 36 {
                var wRanges: [Range<String.Index>] = []
                var wi = rawStr.startIndex
                while wi < rawStr.endIndex {
                    while wi < rawStr.endIndex && rawStr[wi].isWhitespace { wi = rawStr.index(after: wi) }
                    if wi == rawStr.endIndex { break }
                    let ws = wi
                    while wi < rawStr.endIndex && !rawStr[wi].isWhitespace { wi = rawStr.index(after: wi) }
                    wRanges.append(ws..<wi)
                }
                if wRanges.count >= 2 && wRanges.count <= 4 {
                    var wordBoxes: [(str: String, rect: VNRectangleObservation, angle: Double)] = []
                    for r in wRanges {
                        if let wb = try? candidate.boundingBox(for: r) {
                            let wdx = Double(wb.topRight.x - wb.topLeft.x) * cw
                            let wdy = ((1.0 - Double(wb.topRight.y)) - (1.0 - Double(wb.topLeft.y))) * ch
                            let wa = atan2(wdy, wdx) * 180.0 / .pi
                            wordBoxes.append((String(rawStr[r]), wb, wa))
                        }
                    }
                    if wordBoxes.count == wRanges.count {
                        var largeGap = false
                        for k in 1..<wordBoxes.count {
                            let prevH = hypot(Double(wordBoxes[k - 1].rect.bottomLeft.x - wordBoxes[k - 1].rect.topLeft.x) * cw,
                                              Double(wordBoxes[k - 1].rect.bottomLeft.y - wordBoxes[k - 1].rect.topLeft.y) * ch)
                            let gapPt = Double(wordBoxes[k].rect.boundingBox.minX - wordBoxes[k - 1].rect.boundingBox.maxX) * cw
                            if gapPt >= max(8.0, prevH * 0.65) { largeGap = true }
                        }
                        if largeGap && trimmed.count <= 24 && !trimmed.contains("/") && !trimmed.contains("—") && !trimmed.contains("-") {
                            for wb in wordBoxes {
                                subItems.append((wb.str, wb.str, wb.rect.boundingBox, wb.rect.topLeft, wb.rect.topRight, wb.rect.bottomLeft, wb.rect.bottomRight))
                            }
                        } else if wRanges.count == 2,
                                  trimmed.count <= 24,
                                  !trimmed.contains("/") && !trimmed.contains("—") && !trimmed.contains("-"),
                                  let inkGap = sampler?.maxHorizontalInkGap(in: vRect, canvasSize: canvasSize) {
                            let obsH = vRect.height * ch
                            if inkGap.gapPt >= max(10.0, obsH * 0.65),
                               inkGap.splitVisionX > vRect.minX + 0.005,
                               inkGap.splitVisionX < vRect.maxX - 0.005 {
                                let w0 = String(rawStr[wRanges[0]])
                                let w1 = String(rawStr[wRanges[1]])
                                let r0 = CGRect(x: vRect.minX, y: vRect.minY, width: inkGap.splitVisionX - vRect.minX, height: vRect.height)
                                let r1 = CGRect(x: inkGap.splitVisionX, y: vRect.minY, width: vRect.maxX - inkGap.splitVisionX, height: vRect.height)
                                subItems.append((w0, w0, r0,
                                    CGPoint(x: r0.minX, y: r0.maxY), CGPoint(x: r0.maxX, y: r0.maxY),
                                    CGPoint(x: r0.minX, y: r0.minY), CGPoint(x: r0.maxX, y: r0.minY)))
                                subItems.append((w1, w1, r1,
                                    CGPoint(x: r1.minX, y: r1.maxY), CGPoint(x: r1.maxX, y: r1.maxY),
                                    CGPoint(x: r1.minX, y: r1.minY), CGPoint(x: r1.maxX, y: r1.minY)))
                            }
                        }
                    }
                }
            }
            if subItems.isEmpty {
                subItems = [(rawStr, trimmed, vRect, tl, tr, bl, br)]
            }

            for sub in subItems {
                let subVRect = sub.vRect
                let box = NormalizedBox.fromVision(subVRect)

                // Convert 4 corners to top-left canvas point space so aspect ratio never skews angle/size.
                let tlPt = CGPoint(x: Double(sub.tl.x) * cw, y: (1.0 - Double(sub.tl.y)) * ch)
                let trPt = CGPoint(x: Double(sub.tr.x) * cw, y: (1.0 - Double(sub.tr.y)) * ch)
                let blPt = CGPoint(x: Double(sub.bl.x) * cw, y: (1.0 - Double(sub.bl.y)) * ch)

                let dx = Double(trPt.x - tlPt.x)
                let dy = Double(trPt.y - tlPt.y)
                let rawAngleDeg = atan2(dy, dx) * 180.0 / .pi
                let trueW = hypot(dx, dy)
                let trueH = hypot(Double(blPt.x - tlPt.x), Double(blPt.y - tlPt.y))

                // Normalized width and height use different axes on non-square crops.
                let isVerticalAspect = subVRect.height * ch > subVRect.width * cw * 2.2 && sub.trimmed.count >= 4 && !RegionBlockMerger.isNumericOrSymbolic(sub.trimmed)
                let isVertical = isVerticalAspect || (abs(rawAngleDeg) >= 75 && sub.trimmed.count >= 3 && !RegionBlockMerger.isNumericOrSymbolic(sub.trimmed))

                var angleDeg: Double = {
                    if isVertical { return abs(rawAngleDeg) >= 75 ? rawAngleDeg : -90.0 }
                    if abs(rawAngleDeg) >= 2.0 && trueW >= 8.0 && !RegionBlockMerger.isFormulaOrFractionLine(sub.trimmed) {
                        return rawAngleDeg
                    }
                    return 0.0
                }()
                if !isVertical,
                   abs(rawAngleDeg) < 60.0,
                   trueW >= 8.0,
                   !RegionBlockMerger.isNumericOrSymbolic(sub.trimmed),
                   !RegionBlockMerger.isFormulaOrFractionLine(sub.trimmed),
                   ((abs(angleDeg) >= 2.0 && (trueW < 65.0 || sub.trimmed.count <= 7)) || subItems.count > 1 || (abs(angleDeg) < 2.0 && trueW < 65.0)),
                   let ink = sampler?.estimateInkAngleDeg(visionRect: subVRect, canvasSize: canvasSize, centerAngleDeg: rawAngleDeg) {
                    if abs(ink.angleDeg) >= 2.0 && (abs(angleDeg) >= 2.0 || ink.heightReductionRatio <= 0.92) {
                        angleDeg = ink.angleDeg
                    }
                }

                var resolvedTrimmed = sub.trimmed
                if abs(angleDeg) >= 3.0 && abs(angleDeg) <= 60.0 && (candidate.confidence < 0.75 || sub.trimmed.count <= 8) {
                    if let deskewed = deskewedReOCR(
                        in: normalizedImage,
                        vRect: subVRect,
                        angleDeg: angleDeg,
                        languages: ["en-US", "zh-Hans"]
                    ), !deskewed.isEmpty {
                        resolvedTrimmed = deskewed
                    }
                }

                let quad = FloatingQuad.fromVision(
                    tl: sub.tl, tr: sub.tr, bl: sub.bl, br: sub.br,
                    confidence: Double(candidate.confidence),
                    imageWidth: normalizedImage.width,
                    imageHeight: normalizedImage.height
                )

                prepared.append(PreparedObs(
                    candidate: candidate,
                    rawStr: sub.rawStr,
                    trimmed: resolvedTrimmed,
                    vRect: subVRect,
                    box: box,
                    tl: sub.tl,
                    tr: sub.tr,
                    bl: sub.bl,
                    br: sub.br,
                    angleDeg: angleDeg,
                    trueWidthPt: max(4.0, trueW),
                    trueHeightPt: max(4.0, trueH),
                    isVertical: isVertical,
                    quad: quad
                ))
            }
        }

        final class SlotBox: @unchecked Sendable {
            var lines: [MeasuredLine] = []
        }
        let slots = (0..<prepared.count).map { _ in SlotBox() }

        DispatchQueue.concurrentPerform(iterations: prepared.count) { idx in
            let item = prepared[idx]
            let isOriented = abs(item.angleDeg) >= 2.0

            if isOriented {
                let colors = sampler?.sampleOrientedColors(tl: item.tl, tr: item.tr, bl: item.bl, br: item.br)
                let fontPt: Double?
                if item.isVertical {
                    fontPt = sampler?.estimateFontPt(
                        visionRect: item.vRect,
                        text: item.trimmed,
                        canvasHeight: canvasSize.height,
                        canvasWidth: canvasSize.width,
                        isVertical: true
                    ) ?? min(48.0, max(8.0, item.trueHeightPt * 0.72))
                } else {
                    fontPt = min(48.0, max(8.0, item.trueHeightPt * 0.72))
                }
                slots[idx].lines = [MeasuredLine(
                    box: item.box,
                    text: item.trimmed,
                    bgHex: colors?.bgHex,
                    fgHex: colors?.fgHex,
                    fontPt: fontPt,
                    visionRect: item.vRect,
                    hasVisualCompanion: false,
                    hasLeftIcon: false,
                    isCodeIdentifier: false,
                    clearance: nil,
                    isVertical: item.isVertical,
                    angleDeg: item.angleDeg,
                    orientedWidthPt: item.trueWidthPt,
                    orientedHeightPt: item.trueHeightPt,
                    lineStrokePx: nil,
                    words: [],
                    quad: item.quad
                )]
                return
            }

            let colors = sampler?.sampleColors(visionRect: item.vRect)
            let fontPt = sampler?.estimateFontPt(
                visionRect: item.vRect,
                text: item.trimmed,
                canvasHeight: canvasSize.height,
                canvasWidth: canvasSize.width,
                isVertical: false
            )
            let visualCompanion = sampler?.hasVisualRowCompanion(for: item.vRect, canvasSize: canvasSize) ?? false
            let leftIcon = sampler?.hasLeftGraphicIcon(for: item.vRect, canvasSize: canvasSize) ?? false
            let clearance = sampler?.obstacleFreeClearance(for: item.vRect, canvasSize: canvasSize)
            let lineContrast = sampler?.sampleLineContrast(visionRect: item.vRect)
            let lineStrokePx = sampler?.measureStrokePx(visionRect: item.vRect, lineContrast: lineContrast, isVertical: false)

            // Collect word ranges in rawStr
            var wordRanges: [(range: Range<String.Index>, text: String)] = []
            var wIdx = item.rawStr.startIndex
            while wIdx < item.rawStr.endIndex {
                while wIdx < item.rawStr.endIndex && item.rawStr[wIdx].isWhitespace {
                    wIdx = item.rawStr.index(after: wIdx)
                }
                if wIdx == item.rawStr.endIndex { break }
                let start = wIdx
                while wIdx < item.rawStr.endIndex && !item.rawStr[wIdx].isWhitespace {
                    wIdx = item.rawStr.index(after: wIdx)
                }
                wordRanges.append((start..<wIdx, String(item.rawStr[start..<wIdx])))
            }

            // 2-tone UI row split (e.g. dark command slug + muted gray description on one line)
            if let sampler,
               !RegionBlockMerger.isNumericOrSymbolic(item.trimmed),
               wordRanges.count >= 3 {
                var slugIdx = 0
                if ["•", ">", "◦", "▪", "‣", "®"].contains(wordRanges[0].text),
                   wordRanges.count >= 4 {
                    slugIdx = 1
                }
                let slug = wordRanges[slugIdx].text
                let slugLast = slug.last
                let endsPunct = slugLast.map { [".", ",", ";", "?", "!", ":"].contains($0) } ?? false
                if slug.count <= 32, !endsPunct,
                   let w0Rect = try? item.candidate.boundingBox(for: wordRanges[slugIdx].range)?.boundingBox,
                   let restRect = try? item.candidate.boundingBox(for: wordRanges[slugIdx + 1].range.lowerBound..<wordRanges.last!.range.upperBound)?.boundingBox {
                    let c0 = sampler.sampleColors(visionRect: w0Rect)
                    let cRest = sampler.sampleColors(visionRect: restRect)
                    if let bgRGB = RegionBlockMerger.parseHexRGB(c0.bgHex),
                       let rgb0 = RegionBlockMerger.parseHexRGB(c0.fgHex),
                       let rgbRest = RegionBlockMerger.parseHexRGB(cRest.fgHex) {
                        let bgLum = 0.299 * Double(bgRGB.r) + 0.587 * Double(bgRGB.g) + 0.114 * Double(bgRGB.b)
                        let lum0 = 0.299 * Double(rgb0.r) + 0.587 * Double(rgb0.g) + 0.114 * Double(rgb0.b)
                        let lumRest = 0.299 * Double(rgbRest.r) + 0.587 * Double(rgbRest.g) + 0.114 * Double(rgbRest.b)
                        let twoTone = (bgLum > 128 && lumRest - lum0 >= 42) || (bgLum <= 128 && lum0 - lumRest >= 42)
                        if twoTone {
                            let restText = String(item.rawStr[wordRanges[slugIdx + 1].range.lowerBound..<wordRanges.last!.range.upperBound])
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let slugPt = sampler.estimateFontPt(visionRect: w0Rect, text: slug, canvasHeight: canvasSize.height, canvasWidth: canvasSize.width) ?? fontPt
                            let restPt = sampler.estimateFontPt(visionRect: restRect, text: restText, canvasHeight: canvasSize.height, canvasWidth: canvasSize.width) ?? fontPt
                            let slugLine = MeasuredLine(
                                box: NormalizedBox.fromVision(w0Rect),
                                text: slug,
                                bgHex: c0.bgHex,
                                fgHex: c0.fgHex,
                                fontPt: slugPt,
                                visionRect: w0Rect,
                                hasVisualCompanion: true,
                                hasLeftIcon: leftIcon || slugIdx == 1,
                                isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(slug),
                                clearance: sampler.obstacleFreeClearance(for: w0Rect, canvasSize: canvasSize),
                                isVertical: false,
                                angleDeg: 0,
                                orientedWidthPt: nil,
                                orientedHeightPt: nil,
                                lineStrokePx: lineStrokePx,
                                words: [(slug, lineStrokePx)],
                                quad: nil
                            )
                            let restLine = MeasuredLine(
                                box: NormalizedBox.fromVision(restRect),
                                text: restText,
                                bgHex: cRest.bgHex,
                                fgHex: cRest.fgHex,
                                fontPt: restPt,
                                visionRect: restRect,
                                hasVisualCompanion: true,
                                hasLeftIcon: false,
                                isCodeIdentifier: false,
                                clearance: sampler.obstacleFreeClearance(for: restRect, canvasSize: canvasSize),
                                isVertical: false,
                                angleDeg: 0,
                                orientedWidthPt: nil,
                                orientedHeightPt: nil,
                                lineStrokePx: lineStrokePx,
                                words: [],
                                quad: nil
                            )
                            slots[idx].lines = [slugLine, restLine]
                            return
                        }
                    }
                }
            }

            // Selective per-word stroke scan: only on prose/heading lines (>= 2 words and >= 8 chars)
            var words: [(text: String, strokePx: Double?)] = []
            if wordRanges.count >= 2 && item.trimmed.count >= 8 && !RegionBlockMerger.isNumericOrSymbolic(item.trimmed) {
                words.reserveCapacity(wordRanges.count)
                for wr in wordRanges {
                    let wordStroke: Double?
                    if let wRect = try? item.candidate.boundingBox(for: wr.range)?.boundingBox {
                        wordStroke = sampler?.measureStrokePx(visionRect: wRect, lineContrast: lineContrast) ?? lineStrokePx
                    } else {
                        wordStroke = lineStrokePx
                    }
                    words.append((wr.text, wordStroke))
                }
            } else {
                words = wordRanges.map { ($0.text, lineStrokePx) }
            }

            slots[idx].lines = [MeasuredLine(
                box: item.box,
                text: item.trimmed,
                bgHex: colors?.bgHex,
                fgHex: colors?.fgHex,
                fontPt: fontPt,
                visionRect: item.vRect,
                hasVisualCompanion: visualCompanion,
                hasLeftIcon: leftIcon,
                isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(item.trimmed),
                clearance: clearance,
                isVertical: false,
                angleDeg: 0,
                orientedWidthPt: nil,
                orientedHeightPt: nil,
                lineStrokePx: lineStrokePx,
                words: words,
                quad: item.quad
            )]
        }

        let measuredLines = slots.flatMap(\.lines)

        let pxToPt = (sampler != nil && sampler!.pixelHeight > 0)
            ? Double(canvasSize.height) / Double(sampler!.pixelHeight)
            : 1.0

        func lineStrokeNorm(_ m: MeasuredLine) -> Double? {
            guard !m.isVertical,
                  !RegionBlockMerger.isNumericOrSymbolic(m.text),
                  let ls = m.lineStrokePx,
                  let fp = m.fontPt, fp >= 6.0 else { return nil }
            return (ls * pxToPt) / fp
        }

        var weightedNorms: [Double] = []
        for m in measuredLines {
            if let sn = lineStrokeNorm(m) {
                let rep = max(1, min(6, m.words.count / 2))
                for _ in 0..<rep { weightedNorms.append(sn) }
            }
        }
        weightedNorms.sort()
        let baselineStrokeNorm = weightedNorms.isEmpty
            ? 0.0
            : weightedNorms[Int(Double(weightedNorms.count - 1) * 0.40)]

        func hasAlnum(_ s: String) -> Bool {
            s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        }
        func letterCount(_ s: String) -> Int {
            s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        }

        var rawLines: [RegionBlockMerger.RawLine] = []
        rawLines.reserveCapacity(measuredLines.count)

        for m in measuredLines {
            let strokeNorm = lineStrokeNorm(m)
            var isBoldLine = false
            var hasBoldLeadIn = false
            var styledText: String? = nil

            if !m.isVertical && !RegionBlockMerger.isNumericOrSymbolic(m.text) && !m.words.isEmpty {
                var sameSizeStrokes: [Double] = []
                for other in measuredLines where !other.isVertical && !RegionBlockMerger.isNumericOrSymbolic(other.text) {
                    let sizeMatch: Bool
                    if let p1 = m.fontPt, let p2 = other.fontPt {
                        sizeMatch = max(p1, p2) <= min(p1, p2) * 1.22
                    } else {
                        sizeMatch = max(m.box.h, other.box.h) <= Int(Double(min(m.box.h, other.box.h)) * 1.22) + 1
                    }
                    guard sizeMatch else { continue }
                    for w in other.words where letterCount(w.text) >= 3 {
                        if let ws = w.strokePx { sameSizeStrokes.append(ws) }
                    }
                }
                sameSizeStrokes.sort()
                let hasSameSizeContext = sameSizeStrokes.count >= 8
                let sameSizeBasePx = sameSizeStrokes.isEmpty
                    ? 0.0
                    : sameSizeStrokes[Int(Double(sameSizeStrokes.count - 1) * 0.40)]

                var flags = m.words.map { w -> Bool in
                    guard hasAlnum(w.text), let ws = w.strokePx else { return false }
                    if hasSameSizeContext && sameSizeBasePx > 0 {
                        return ws >= sameSizeBasePx * 1.24
                    } else if baselineStrokeNorm > 0, let fp = m.fontPt, fp >= 6.0 {
                        return ((ws * pxToPt) / fp) >= baselineStrokeNorm * 1.22
                    }
                    return false
                }

                // Single-word short bridge fill (e.g. "as" in "compressor as a preference-conditioned")
                if flags.count >= 3 {
                    for k in 1..<(flags.count - 1) {
                        if !flags[k] && flags[k - 1] && flags[k + 1] && m.words[k].text.count <= 3 {
                            flags[k] = true
                        }
                    }
                }

                // Clear isolated 1-2 letter noise unless it is a leading label ending with '.' or ':'
                for k in flags.indices where flags[k] {
                    let prevBold = k > 0 ? flags[k - 1] : false
                    let nextBold = k + 1 < flags.count ? flags[k + 1] : false
                    if !prevBold && !nextBold && letterCount(m.words[k].text) < 3 {
                        let isLeadLabel = k == 0 && (m.words[k].text.hasSuffix(".") || m.words[k].text.hasSuffix(":"))
                        if !isLeadLabel { flags[k] = false }
                    }
                }

                let alnumIndices = m.words.indices.filter { hasAlnum(m.words[$0].text) }
                let boldCount = alnumIndices.filter { flags[$0] }.count
                let boldRatio = Double(boldCount) / Double(max(1, alnumIndices.count))

                if measuredLines.count >= 2 {
                    isBoldLine = (boldRatio >= 0.78 && !alnumIndices.isEmpty)
                        || (strokeNorm != nil && baselineStrokeNorm > 0 && strokeNorm! >= baselineStrokeNorm * 1.30 && boldRatio >= 0.50)
                } else if let sn = strokeNorm {
                    isBoldLine = sn >= 0.165
                }

                hasBoldLeadIn = !isBoldLine && (flags.first == true)

                if !isBoldLine && boldCount > 0 {
                    var built = ""
                    var inBold = false
                    for (k, w) in m.words.enumerated() {
                        if k > 0 { built += " " }
                        if flags[k] && !inBold {
                            built += "**"
                            inBold = true
                        } else if !flags[k] && inBold {
                            built += "**"
                            inBold = false
                        }
                        built += w.text
                    }
                    if inBold { built += "**" }
                    styledText = built
                }
            }

            let relativeStroke = (baselineStrokeNorm > 0 && strokeNorm != nil)
                ? (strokeNorm! / baselineStrokeNorm)
                : nil

            rawLines.append(RegionBlockMerger.RawLine(
                box: m.box,
                text: m.text,
                bgHex: m.bgHex,
                fgHex: m.fgHex,
                fontPt: m.fontPt,
                visionRect: m.visionRect,
                hasVisualCompanion: m.hasVisualCompanion,
                clearance: m.clearance,
                isBoldLine: isBoldLine,
                hasBoldLeadIn: hasBoldLeadIn,
                relativeStroke: relativeStroke,
                styledText: styledText,
                isVertical: m.isVertical,
                angleDeg: m.angleDeg,
                orientedWidthPt: m.orientedWidthPt,
                orientedHeightPt: m.orientedHeightPt,
                hasLeftIcon: m.hasLeftIcon,
                isCodeIdentifier: m.isCodeIdentifier,
                quad: m.quad
            ))
        }

        // UI Command Column Heuristic: when >= 3 left-icon single-word slugs align in one column
        // and >= half are snake_case/kebab-case identifiers, keep all single-word slugs in that column intact.
        let iconSlugIndices = rawLines.indices.filter {
            rawLines[$0].hasLeftIcon && !rawLines[$0].text.contains(where: \.isWhitespace)
        }
        if iconSlugIndices.count >= 3 {
            let anchorX = iconSlugIndices.map { rawLines[$0].box.x }.sorted()[iconSlugIndices.count / 2]
            let colIndices = iconSlugIndices.filter { abs(rawLines[$0].box.x - anchorX) <= 18 }
            let codeHits = colIndices.filter { rawLines[$0].isCodeIdentifier }.count
            if colIndices.count >= 3 && codeHits * 2 >= colIndices.count {
                for idx in rawLines.indices {
                    if abs(rawLines[idx].box.x - anchorX) <= 18
                        && !rawLines[idx].text.contains(where: \.isWhitespace)
                        && rawLines[idx].text.unicodeScalars.allSatisfy(\.isASCII) {
                        rawLines[idx].isCodeIdentifier = true
                    }
                }
            }
        }

        let blocks = RegionBlockMerger.merge(
            rawLines,
            canvasBgHex: sampler?.dominantBgHex,
            canvasHeight: canvasSize.height
        ) { upper, lower in
            guard let topRect = upper.visionRect, let bottomRect = lower.visionRect else { return false }
            return sampler?.hasHorizontalRule(between: topRect, and: bottomRect) ?? false
        }
        return RegionTranslationDocument(
            version: RegionTranslationDocument.quadRecordVersion,
            mode: .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(canvasSize),
            theme: theme,
            canvasBgHex: sampler?.dominantBgHex,
            bgUniformity: sampler?.backgroundUniformity,
            blocks: blocks
        )
    }

    /// Crops a tilted label's bounding box with padding, deskews it by `-angleDeg`, and re-runs
    /// Vision OCR to improve short-label recognition accuracy.
    private static func deskewedReOCR(
        in image: CGImage,
        vRect: CGRect,
        angleDeg: Double,
        languages: [String]
    ) -> String? {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW > 10, imgH > 10 else { return nil }
        let pad: CGFloat = 12
        let cropX = max(0, vRect.minX * imgW - pad)
        let cropY = max(0, (1.0 - vRect.maxY) * imgH - pad)
        let cropR = min(imgW, vRect.maxX * imgW + pad)
        let cropB = min(imgH, (1.0 - vRect.minY) * imgH + pad)
        let cropRect = CGRect(x: cropX, y: cropY, width: max(8, cropR - cropX), height: max(8, cropB - cropY)).integral
        guard let cropped = image.cropping(to: cropRect) else { return nil }

        let cw = CGFloat(cropped.width)
        let ch = CGFloat(cropped.height)
        let rad = CGFloat(-angleDeg * .pi / 180.0)
        let outW = max(16, Int(ceil(abs(cw * cos(rad)) + abs(ch * sin(rad)))))
        let outH = max(16, Int(ceil(abs(cw * sin(rad)) + abs(ch * cos(rad)))))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4, space: space, bitmapInfo: info) else {
            return nil
        }
        ctx.translateBy(x: CGFloat(outW) / 2.0, y: CGFloat(outH) / 2.0)
        ctx.rotate(by: rad)
        ctx.draw(cropped, in: CGRect(x: -cw / 2.0, y: -ch / 2.0, width: cw, height: ch))
        guard let deskewedImage = ctx.makeImage() else { return nil }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.recognitionLanguages = languages
        try? VNImageRequestHandler(cgImage: deskewedImage, options: [:]).perform([req])
        guard let top = req.results?.first?.topCandidates(1).first, top.confidence >= 0.55 else {
            return nil
        }
        return top.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func performRecognition(
        on image: CGImage,
        languages: [String],
        languageCorrection: Bool,
        autoDetect: Bool
    ) async throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Keep small captions eligible on tall pages without upscaling the entire screenshot.
        request.minimumTextHeight = min(request.minimumTextHeight, 8 / Float(max(1, image.height)))
        request.usesLanguageCorrection = languageCorrection
        request.automaticallyDetectsLanguage = autoDetect
        request.recognitionLanguages = languages

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try autoreleasepool {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                try Task.checkCancellation()
                return request.results ?? []
            }
        } onCancel: {
            request.cancel()
        }
    }

    /// Converts wide-gamut / IOSurface-backed ScreenCaptureKit images into an 8-bit sRGB bitmap for Vision stability.
    private static func normalizeSRGB(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return image }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: info
        ) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }
}
