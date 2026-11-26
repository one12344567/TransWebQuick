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
    private let dominantBgRGB: (r: Int, g: Int, b: Int)

    public init?(image: CGImage) {
        let maxDim = 2400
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
        } else {
            let rgb = self.overallTheme == .dark ? (30, 31, 36) : (255, 255, 255)
            self.dominantBgRGB = rgb
            self.dominantBgHex = Self.hex(rgb.0, rgb.1, rgb.2)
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
    public func estimateFontPt(in box: NormalizedBox, text: String, canvasHeight: CGFloat, lines: Int = 1) -> Double? {
        let px = pixelRect(forNormalizedBox: box)
        return estimateFontPt(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1, text: text, canvasHeight: canvasHeight, lines: lines)
    }

    public func estimateFontPt(visionRect: CGRect, text: String, canvasHeight: CGFloat, lines: Int = 1) -> Double? {
        let px = pixelRect(forVisionRect: visionRect)
        return estimateFontPt(x0: px.x0, y0: px.y0, x1: px.x1, y1: px.y1, text: text, canvasHeight: canvasHeight, lines: lines)
    }

    private func estimateFontPt(
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int,
        text: String,
        canvasHeight: CGFloat,
        lines: Int
    ) -> Double? {
        guard canvasHeight > 0, height > 0 else { return nil }
        let (bgR, bgG, bgB) = dominantBackground(x0: x0, y0: y0, x1: x1, y1: y1)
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

        var rawLines: [RegionBlockMerger.RawLine] = []
        rawLines.reserveCapacity(observations.count)
        for observation in observations {
            try Task.checkCancellation()
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence >= 0.30 else { continue }
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let vRect = observation.boundingBox
            let box = NormalizedBox.fromVision(vRect)
            let colors = sampler?.sampleColors(visionRect: vRect)
            let fontPt = sampler?.estimateFontPt(visionRect: vRect, text: trimmed, canvasHeight: canvasSize.height)
            let visualCompanion = sampler?.hasVisualRowCompanion(for: vRect, canvasSize: canvasSize) ?? false
            let clearance = sampler?.obstacleFreeClearance(for: vRect, canvasSize: canvasSize)
            rawLines.append(RegionBlockMerger.RawLine(
                box: box,
                text: trimmed,
                bgHex: colors?.bgHex,
                fgHex: colors?.fgHex,
                fontPt: fontPt,
                visionRect: vRect,
                hasVisualCompanion: visualCompanion,
                clearance: clearance
            ))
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
            mode: .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(canvasSize),
            theme: theme,
            blocks: blocks
        )
    }

    private static func performRecognition(
        on image: CGImage,
        languages: [String],
        languageCorrection: Bool,
        autoDetect: Bool
    ) async throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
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
