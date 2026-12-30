import AppKit
import CoreGraphics
import Foundation
import Vision

// MARK: - Independent Evaluation Types (ZERO PressTransCore dependency)

struct EvalRect: Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct EvalPoint: Codable {
    var x: Double
    var y: Double
}

struct EvalSolvedLine: Codable {
    var text: String
    var framePt: EvalRect
    var baselineY: Double
}

struct EvalUnit: Codable {
    var id: String
    var mode: String
    var anchorEdge: String
    var backgroundKind: String
    var styleGroupID: String
    var source: String
    var translation: String
    var isTranslatable: Bool
    var translatableSourceChars: Int
    var degradation: String
    var drawnAsTranslation: Bool
    var sourceBoxPt: EvalRect
    var sourceAnchorPt: EvalPoint
    var sourceAngleDeg: Double
    var solvedFramePt: EvalRect
    var solvedAnchorPt: EvalPoint
    var solvedAngleDeg: Double
    var finalFontPt: Double
    var inkHex: String
    var territoryRectsPt: [EvalRect]
    var lines: [EvalSolvedLine]
}

struct EvalLayoutDocument: Codable {
    var caseID: String
    var engine: String
    var canvasWidthPt: Double
    var canvasHeightPt: Double
    var pixelScale: Double
    var localPrepMs: Int
    var units: [EvalUnit]
}

struct CaseMetrics: Codable {
    var caseID: String
    var engine: String
    var unitCount: Int
    var drawnCount: Int
    var hoverDegradedCount: Int
    var calloutCount: Int
    var m1ResidualWords: Int
    var m2ObstacleMaskArea: Int
    var m2MutatedPixels: Int
    var m2MutationRatio: Double
    var m2MaxContiguousRun: Int
    var m2Pass: Bool
    var m3Coverage: Double
    var m3TranslatableChars: Int
    var m3DrawnChars: Int
    var m4FontPtViolations: Int
    var m4InkHeightCVMax: Double
    var m4ColorDeltaEMax: Double
    var m4Pass: Bool
    var m5AnchorViolations: Int
    var m5MaxAnchorShiftPt: Double
    var m5MaxAngleDiffDeg: Double
    var m6TruncationViolations: Int
    var m7OutOfTerritoryViolations: Int
    var m7TerritoryOverlapViolations: Int
    var m8LocalPrepMs: Int
    var m9PixelDiffCount: Int
}

struct EvalSummary: Codable {
    var engine: String
    var cases: [CaseMetrics]
    var totalM1ResidualWords: Int
    var m2PassCount: Int
    var overallM3Coverage: Double
    var m4PassCount: Int
    var totalM5Violations: Int
    var totalM6Violations: Int
    var totalM7Violations: Int
    var medianM8LocalPrepMs: Int
    var m9PassCount: Int
}

// MARK: - Color & Image Helpers

struct RGB {
    var r: Double
    var g: Double
    var b: Double
}

struct Lab {
    var l: Double
    var a: Double
    var b: Double
}

func srgbToLab(_ c: RGB) -> Lab {
    func lin(_ v: Double) -> Double {
        let u = v / 255.0
        return u <= 0.04045 ? (u / 12.92) : pow((u + 0.055) / 1.055, 2.4)
    }
    let rl = lin(c.r), gl = lin(c.g), bl = lin(c.b)
    let x = (0.4124564 * rl + 0.3575761 * gl + 0.1804375 * bl) / 0.95047
    let y = (0.2126729 * rl + 0.7151522 * gl + 0.0721750 * bl) / 1.00000
    let z = (0.0193339 * rl + 0.1191920 * gl + 0.9503041 * bl) / 1.08883
    func f(_ t: Double) -> Double {
        t > 0.008856 ? cbrt(t) : (7.787 * t + 16.0 / 116.0)
    }
    let fx = f(x), fy = f(y), fz = f(z)
    return Lab(l: 116.0 * fy - 16.0, a: 500.0 * (fx - fy), b: 200.0 * (fy - fz))
}

func deltaE(_ x: Lab, _ y: Lab) -> Double {
    let dl = x.l - y.l, da = x.a - y.a, db = x.b - y.b
    return sqrt(dl * dl + da * da + db * db)
}

struct ImagePixels {
    let width: Int
    let height: Int
    let data: [UInt8]

    init?(cgImage: CGImage) {
        let w = cgImage.width, h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.width = w
        self.height = h
        self.data = buf
    }

    @inline(__always)
    func rgb(x: Int, y: Int) -> RGB {
        let cx = max(0, min(width - 1, x))
        let cy = max(0, min(height - 1, y))
        let i = (cy * width + cx) * 4
        return RGB(r: Double(data[i]), g: Double(data[i + 1]), b: Double(data[i + 2]))
    }
}

func loadCGImage(_ path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

struct OCRWord {
    let text: String
    let rectPt: CGRect
}

func runIndependentOCR(on image: CGImage, canvasSize: CGSize) -> [OCRWord] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.minimumTextHeight = min(req.minimumTextHeight, 8.0 / Float(max(1, image.height)))
    req.usesLanguageCorrection = true
    req.automaticallyDetectsLanguage = true
    req.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]
    do {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    } catch {
        return []
    }
    var words: [OCRWord] = []
    for obs in req.results ?? [] {
        guard let cand = obs.topCandidates(1).first, cand.confidence >= 0.30 else { continue }
        let s = cand.string
        var idx = s.startIndex
        while idx < s.endIndex {
            while idx < s.endIndex && s[idx].isWhitespace { idx = s.index(after: idx) }
            guard idx < s.endIndex else { break }
            let start = idx
            while idx < s.endIndex && !s[idx].isWhitespace { idx = s.index(after: idx) }
            let range = start..<idx
            let word = String(s[range])
            let box: CGRect
            if let r = try? cand.boundingBox(for: range) {
                let vr = r.boundingBox
                box = CGRect(
                    x: vr.minX * canvasSize.width,
                    y: (1.0 - vr.maxY) * canvasSize.height,
                    width: vr.width * canvasSize.width,
                    height: vr.height * canvasSize.height
                )
            } else {
                let vr = obs.boundingBox
                box = CGRect(
                    x: vr.minX * canvasSize.width,
                    y: (1.0 - vr.maxY) * canvasSize.height,
                    width: vr.width * canvasSize.width,
                    height: vr.height * canvasSize.height
                )
            }
            words.append(OCRWord(text: word, rectPt: box))
        }
    }
    return words
}

// MARK: - Independent Obstacle Mask & M2

func computeLocalTileBg(pixels: ImagePixels, tileSize: Int = 32) -> (tilesX: Int, tilesY: Int, labs: [Lab]) {
    let txCount = max(1, (pixels.width + tileSize - 1) / tileSize)
    let tyCount = max(1, (pixels.height + tileSize - 1) / tileSize)
    var labs = [Lab](repeating: Lab(l: 100, a: 0, b: 0), count: txCount * tyCount)

    for ty in 0..<tyCount {
        for tx in 0..<txCount {
            let x0 = tx * tileSize, x1 = min(pixels.width - 1, x0 + tileSize - 1)
            let y0 = ty * tileSize, y1 = min(pixels.height - 1, y0 + tileSize - 1)
            var rs: [Double] = [], gs: [Double] = [], bs: [Double] = []
            for y in stride(from: y0, through: y1, by: 2) {
                for x in stride(from: x0, through: x1, by: 2) {
                    let c = pixels.rgb(x: x, y: y)
                    rs.append(c.r); gs.append(c.g); bs.append(c.b)
                }
            }
            rs.sort(); gs.sort(); bs.sort()
            let mid = rs.count / 2
            let med = RGB(r: rs[mid], g: gs[mid], b: bs[mid])
            labs[ty * txCount + tx] = srgbToLab(med)
        }
    }
    return (txCount, tyCount, labs)
}

func evaluateCase(
    origCG: CGImage,
    outCG: CGImage,
    run2CG: CGImage?,
    doc: EvalLayoutDocument
) -> CaseMetrics {
    let canvasSize = CGSize(width: doc.canvasWidthPt, height: doc.canvasHeightPt)
    let scale = max(1.0, doc.pixelScale)

    guard let origPx = ImagePixels(cgImage: origCG),
          let outPx = ImagePixels(cgImage: outCG) else {
        fatalError("Failed to read pixels for \(doc.caseID)")
    }

    let origWords = runIndependentOCR(on: origCG, canvasSize: canvasSize)
    let outWords = runIndependentOCR(on: outCG, canvasSize: canvasSize)

    // M9: Pixel-identical stability
    var pixelDiffCount = 0
    if let run2CG, let run2Px = ImagePixels(cgImage: run2CG),
       run2Px.width == outPx.width && run2Px.height == outPx.height {
        for i in stride(from: 0, to: outPx.data.count, by: 4) {
            if outPx.data[i] != run2Px.data[i] || outPx.data[i + 1] != run2Px.data[i + 1] || outPx.data[i + 2] != run2Px.data[i + 2] {
                pixelDiffCount += 1
            }
        }
    } else if run2CG != nil {
        pixelDiffCount = outPx.width * outPx.height
    }

    // M2: Independent obstacle mask on origPx
    let tileSize = 32
    let tileBg = computeLocalTileBg(pixels: origPx, tileSize: tileSize)
    let w = origPx.width, h = origPx.height
    var glyphMask = [Bool](repeating: false, count: w * h)

    for word in origWords {
        let x0 = max(0, Int(floor(word.rectPt.minX * scale)))
        let y0 = max(0, Int(floor(word.rectPt.minY * scale)))
        let x1 = min(w - 1, Int(ceil(word.rectPt.maxX * scale)))
        let y1 = min(h - 1, Int(ceil(word.rectPt.maxY * scale)))
        guard x1 > x0, y1 > y0 else { continue }
        let midTx = min(tileBg.tilesX - 1, ((x0 + x1) / 2) / tileSize)
        let midTy = min(tileBg.tilesY - 1, ((y0 + y1) / 2) / tileSize)
        let bgLab = tileBg.labs[midTy * tileBg.tilesX + midTx]
        for y in y0...y1 {
            var rowInkCount = 0
            for x in x0...x1 {
                let d = deltaE(srgbToLab(origPx.rgb(x: x, y: y)), bgLab)
                if d > 8.0 { rowInkCount += 1 }
            }
            let boxW = x1 - x0 + 1
            // Exclude full-width thin horizontal rules from glyph mask so they stay in obstacle mask
            if boxW >= 16 && Double(rowInkCount) / Double(boxW) >= 0.85 {
                continue
            }
            for x in x0...x1 {
                let d = deltaE(srgbToLab(origPx.rgb(x: x, y: y)), bgLab)
                if d > 8.0 {
                    glyphMask[y * w + x] = true
                }
            }
        }
    }

    // Dilate glyphMask by 2px
    var dilatedGlyph = glyphMask
    for _ in 0..<2 {
        let prev = dilatedGlyph
        for y in 0..<h {
            for x in 0..<w where !prev[y * w + x] {
                if (x > 0 && prev[y * w + x - 1]) || (x + 1 < w && prev[y * w + x + 1]) ||
                    (y > 0 && prev[(y - 1) * w + x]) || (y + 1 < h && prev[(y + 1) * w + x]) {
                    dilatedGlyph[y * w + x] = true
                }
            }
        }
    }

    var obstacleMask = [Bool](repeating: false, count: w * h)
    var maskArea = 0
    for y in 0..<h {
        let ty = min(tileBg.tilesY - 1, y / tileSize)
        for x in 0..<w {
            if dilatedGlyph[y * w + x] { continue }
            let tx = min(tileBg.tilesX - 1, x / tileSize)
            let bgLab = tileBg.labs[ty * tileBg.tilesX + tx]
            if deltaE(srgbToLab(origPx.rgb(x: x, y: y)), bgLab) > 8.0 {
                obstacleMask[y * w + x] = true
                maskArea += 1
            }
        }
    }

    var mutatedPixels = 0
    var maxContiguousRun = 0
    let sizeMatch = (origPx.width == outPx.width && origPx.height == outPx.height)
    if !sizeMatch {
        mutatedPixels = max(1, maskArea)
        maxContiguousRun = 999
    } else {
        var mutatedMask = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w where obstacleMask[y * w + x] {
                let d = deltaE(srgbToLab(origPx.rgb(x: x, y: y)), srgbToLab(outPx.rgb(x: x, y: y)))
                if d > 3.0 {
                    mutatedPixels += 1
                    mutatedMask[y * w + x] = true
                }
            }
        }
        // Horizontal and vertical max contiguous run
        for y in 0..<h {
            var run = 0
            for x in 0..<w {
                if mutatedMask[y * w + x] { run += 1; maxContiguousRun = max(maxContiguousRun, run) } else { run = 0 }
            }
        }
        for x in 0..<w {
            var run = 0
            for y in 0..<h {
                if mutatedMask[y * w + x] { run += 1; maxContiguousRun = max(maxContiguousRun, run) } else { run = 0 }
            }
        }
    }
    let mutationRatio = maskArea > 0 ? (Double(mutatedPixels) / Double(maskArea)) : 0.0
    let m2Pass = sizeMatch && mutationRatio <= 0.001 && maxContiguousRun < 4

    // M1 & M3 & M5 & M6 & M7
    var m1ResidualWords = 0
    var translatableChars = 0
    var drawnChars = 0
    var hoverDegradedCount = 0
    var calloutCount = 0
    var drawnUnits: [EvalUnit] = []
    var m5Violations = 0
    var m5MaxShift = 0.0
    var m5MaxAngle = 0.0
    var m6Violations = 0
    var m7OutViolations = 0
    var m7OverlapViolations = 0

    for u in doc.units {
        if u.degradation == "hoverCard" { hoverDegradedCount += 1 }
        if u.degradation == "callout" { calloutCount += 1 }
        if u.isTranslatable { translatableChars += u.translatableSourceChars }

        if u.drawnAsTranslation {
            // Verify pixels actually changed inside solvedFramePt vs orig (unless identical color)
            let sf = u.solvedFramePt.cgRect
            let sx0 = max(0, Int(floor(sf.minX * scale))), sy0 = max(0, Int(floor(sf.minY * scale)))
            let sx1 = min(outPx.width - 1, Int(ceil(sf.maxX * scale))), sy1 = min(outPx.height - 1, Int(ceil(sf.maxY * scale)))
            var changedInFrame = 0
            if sizeMatch && sx1 >= sx0 && sy1 >= sy0 {
                for py in stride(from: sy0, through: sy1, by: 2) {
                    for px in stride(from: sx0, through: sx1, by: 2) {
                        if deltaE(srgbToLab(origPx.rgb(x: px, y: py)), srgbToLab(outPx.rgb(x: px, y: py))) > 3.0 {
                            changedInFrame += 1
                        }
                    }
                }
            }
            if changedInFrame > 0 || !sizeMatch {
                drawnUnits.append(u)
                if u.isTranslatable { drawnChars += u.translatableSourceChars }
            }

            // M1: Residual English words inside sourceBoxPt
            let srcBox = u.sourceBoxPt.cgRect
            for ow in outWords {
                let mid = CGPoint(x: ow.rectPt.midX, y: ow.rectPt.midY)
                guard srcBox.insetBy(dx: -2, dy: -2).contains(mid) else { continue }
                let letters = ow.text.unicodeScalars.filter { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) }
                let hasCJK = ow.text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                if !hasCJK && letters.count >= 3 {
                    let cleanWord = ow.text.trimmingCharacters(in: .punctuationCharacters)
                    if !u.translation.localizedCaseInsensitiveContains(cleanWord) {
                        m1ResidualWords += 1
                    }
                }
            }

            // M5: Anchor stability
            if u.mode == "anchor" {
                let shift = hypot(u.solvedAnchorPt.x - u.sourceAnchorPt.x, u.solvedAnchorPt.y - u.sourceAnchorPt.y)
                let angDiff = abs(u.solvedAngleDeg - u.sourceAngleDeg)
                m5MaxShift = max(m5MaxShift, shift)
                m5MaxAngle = max(m5MaxAngle, angDiff)
                if shift > 2.0 || angDiff > 1.0 {
                    m5Violations += 1
                }
            }

            // M6: No ellipsis truncation + OCR / rendered line count check
            if !u.source.contains("...") && !u.source.contains("…") {
                if u.lines.contains(where: { $0.text.contains("…") || $0.text.contains("...") }) {
                    m6Violations += 1
                } else {
                    let sf = u.solvedFramePt.cgRect
                    let hasOcrEllipsis = outWords.contains { ow in
                        sf.insetBy(dx: -2, dy: -2).contains(CGPoint(x: ow.rectPt.midX, y: ow.rectPt.midY))
                            && (ow.text.contains("…") || ow.text.contains("..."))
                    }
                    if hasOcrEllipsis { m6Violations += 1 }
                }
            }
            if abs(u.solvedAngleDeg) < 2.0 && u.lines.count >= 2 {
                let sf = u.solvedFramePt.cgRect
                let lx0 = max(0, Int(floor(sf.minX * scale)))
                let ly0 = max(0, Int(floor(sf.minY * scale)))
                let lx1 = min(outPx.width - 1, Int(ceil(sf.maxX * scale)))
                let ly1 = min(outPx.height - 1, Int(ceil(sf.maxY * scale)))
                if lx1 > lx0 + 2 && ly1 > ly0 + 2 {
                    var bRs: [Double] = [], bGs: [Double] = [], bBs: [Double] = []
                    for x in lx0...lx1 {
                        let t = outPx.rgb(x: x, y: ly0), b = outPx.rgb(x: x, y: ly1)
                        bRs.append(t.r); bGs.append(t.g); bBs.append(t.b)
                        bRs.append(b.r); bGs.append(b.g); bBs.append(b.b)
                    }
                    bRs.sort(); bGs.sort(); bBs.sort()
                    let mid = bRs.count / 2
                    let bgLab = srgbToLab(RGB(r: bRs[mid], g: bGs[mid], b: bBs[mid]))
                    var activeRows: [Int] = []
                    for y in ly0...ly1 {
                        var hits = 0
                        for x in lx0...lx1 {
                            if deltaE(srgbToLab(outPx.rgb(x: x, y: y)), bgLab) > 12.0 {
                                hits += 1
                                if hits >= 2 { break }
                            }
                        }
                        if hits >= 2 { activeRows.append(y) }
                    }
                    var bandCount = 0
                    if !activeRows.isEmpty {
                        var bStart = activeRows[0], bEnd = activeRows[0]
                        for r in activeRows.dropFirst() {
                            if r - bEnd <= 2 {
                                bEnd = r
                            } else {
                                if bEnd - bStart + 1 >= 3 { bandCount += 1 }
                                bStart = r; bEnd = r
                            }
                        }
                        if bEnd - bStart + 1 >= 3 { bandCount += 1 }
                    }
                    var expectedRowBands = 0
                    var prevBaseY: Double? = nil
                    for l in u.lines.sorted(by: { $0.baselineY < $1.baselineY }) {
                        if let p = prevBaseY, abs(l.baselineY - p) <= 4.0 {
                            continue
                        }
                        expectedRowBands += 1
                        prevBaseY = l.baselineY
                    }
                    if bandCount > 0 && bandCount != max(1, expectedRowBands) {
                        m6Violations += 1
                    }
                }
            }

            // M7: Lines inside territory
            let territories = u.territoryRectsPt.map(\.cgRect)
            for l in u.lines {
                let lf = l.framePt.cgRect
                let inside = territories.contains { t in
                    lf.minX >= t.minX - 0.5 && lf.maxX <= t.maxX + 0.5 && lf.minY >= t.minY - 0.5 && lf.maxY <= t.maxY + 0.5
                }
                if !inside {
                    m7OutViolations += 1
                }
            }
        }
    }

    // M7: Disjoint territories across units
    for i in doc.units.indices {
        for j in doc.units.indices where j > i {
            let tA = doc.units[i].territoryRectsPt.map(\.cgRect)
            let tB = doc.units[j].territoryRectsPt.map(\.cgRect)
            var hit = false
            for a in tA where !hit {
                for b in tB {
                    let inter = a.intersection(b)
                    if !inter.isNull && inter.width > 0.5 && inter.height > 0.5 {
                        hit = true
                        break
                    }
                }
            }
            if hit { m7OverlapViolations += 1 }
        }
    }

    // M4: Style consistency by styleGroupID
    var groups: [String: [EvalUnit]] = [:]
    for u in drawnUnits {
        groups[u.styleGroupID, default: []].append(u)
    }
    var m4FontPtViolations = 0
    var m4InkHeightCVMax = 0.0
    var m4ColorDeltaEMax = 0.0

    func measureUnitInkStyle(_ u: EvalUnit, in px: ImagePixels, rectPt: CGRect) -> (inkHeightPt: Double?, inkLab: Lab?) {
        let x0 = max(0, Int(floor(rectPt.minX * scale)))
        let y0 = max(0, Int(floor(rectPt.minY * scale)))
        let x1 = min(px.width - 1, Int(ceil(rectPt.maxX * scale)))
        let y1 = min(px.height - 1, Int(ceil(rectPt.maxY * scale)))
        guard x1 > x0 + 2, y1 > y0 + 2 else { return (nil, nil) }
        // Sample border for local bg
        var bRs: [Double] = [], bGs: [Double] = [], bBs: [Double] = []
        for x in x0...x1 {
            let t = px.rgb(x: x, y: y0), b = px.rgb(x: x, y: y1)
            bRs.append(t.r); bGs.append(t.g); bBs.append(t.b)
            bRs.append(b.r); bGs.append(b.g); bBs.append(b.b)
        }
        bRs.sort(); bGs.sort(); bBs.sort()
        let mid = bRs.count / 2
        let bgLab = srgbToLab(RGB(r: bRs[mid], g: bGs[mid], b: bBs[mid]))

        var firstRow: Int? = nil, lastRow = 0
        var inkSamples: [(dE: Double, r: Double, g: Double, b: Double)] = []
        for y in y0...y1 {
            var hits = 0
            for x in x0...x1 {
                let c = px.rgb(x: x, y: y)
                let d = deltaE(srgbToLab(c), bgLab)
                if d > 12.0 {
                    hits += 1
                    inkSamples.append((d, c.r, c.g, c.b))
                }
            }
            if hits >= 2 {
                if firstRow == nil { firstRow = y }
                lastRow = y
            }
        }
        guard !inkSamples.isEmpty else { return (nil, nil) }
        inkSamples.sort { $0.dE > $1.dE }
        let takeCount = min(inkSamples.count, max(3, Int((Double(inkSamples.count) * 0.20).rounded(.up))))
        let top = Array(inkSamples.prefix(takeCount))
        let inkRs = top.map(\.r).sorted()
        let inkGs = top.map(\.g).sorted()
        let inkBs = top.map(\.b).sorted()
        let im = takeCount / 2
        let inkLab = srgbToLab(RGB(r: inkRs[im], g: inkGs[im], b: inkBs[im]))
        let hPt = firstRow.map { Double(lastRow - $0 + 1) / scale }
        return (hPt, inkLab)
    }

    for (_, members) in groups where members.count >= 2 {
        let pts = members.map(\.finalFontPt)
        if (pts.max()! - pts.min()!) > 0.01 {
            m4FontPtViolations += 1
        }
        var heights: [Double] = []
        for m in members {
            let preferredLine = m.lines.first { l in
                let trimmed = l.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.count >= 2 && trimmed.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
            } ?? m.lines.first
            let lineRect = preferredLine?.framePt.cgRect ?? m.solvedFramePt.cgRect
            let outStyle = measureUnitInkStyle(m, in: outPx, rectPt: lineRect)
            if let hPt = outStyle.inkHeightPt { heights.append(hPt) }
            let origStyle = measureUnitInkStyle(m, in: origPx, rectPt: m.sourceBoxPt.cgRect)
            if let oLab = origStyle.inkLab, let nLab = outStyle.inkLab {
                m4ColorDeltaEMax = max(m4ColorDeltaEMax, deltaE(oLab, nLab))
            }
        }
        if heights.count >= 2 {
            let mean = heights.reduce(0, +) / Double(heights.count)
            if mean > 0 {
                let variance = heights.reduce(0.0) { $0 + pow($1 - mean, 2) } / Double(heights.count)
                let cv = sqrt(variance) / mean
                m4InkHeightCVMax = max(m4InkHeightCVMax, cv)
            }
        }
    }
    let m4Pass = (m4FontPtViolations == 0) && (m4InkHeightCVMax <= 0.05) && (m4ColorDeltaEMax <= 6.0)

    let coverage = translatableChars > 0 ? (Double(drawnChars) / Double(translatableChars)) : 1.0
    return CaseMetrics(
        caseID: doc.caseID,
        engine: doc.engine,
        unitCount: doc.units.count,
        drawnCount: drawnUnits.count,
        hoverDegradedCount: hoverDegradedCount,
        calloutCount: calloutCount,
        m1ResidualWords: m1ResidualWords,
        m2ObstacleMaskArea: maskArea,
        m2MutatedPixels: mutatedPixels,
        m2MutationRatio: mutationRatio,
        m2MaxContiguousRun: maxContiguousRun,
        m2Pass: m2Pass,
        m3Coverage: coverage,
        m3TranslatableChars: translatableChars,
        m3DrawnChars: drawnChars,
        m4FontPtViolations: m4FontPtViolations,
        m4InkHeightCVMax: m4InkHeightCVMax,
        m4ColorDeltaEMax: m4ColorDeltaEMax,
        m4Pass: m4Pass,
        m5AnchorViolations: m5Violations,
        m5MaxAnchorShiftPt: m5MaxShift,
        m5MaxAngleDiffDeg: m5MaxAngle,
        m6TruncationViolations: m6Violations,
        m7OutOfTerritoryViolations: m7OutViolations,
        m7TerritoryOverlapViolations: m7OverlapViolations,
        m8LocalPrepMs: doc.localPrepMs,
        m9PixelDiffCount: pixelDiffCount
    )
}

// MARK: - Main

var datasetPath = "fixtures/visual-suite"
var evalDirPath = "test-results/eval/v1"
var engineName = "v1"

var argIdx = 1
let args = CommandLine.arguments
while argIdx < args.count {
    switch args[argIdx] {
    case "--dataset":
        if argIdx + 1 < args.count { datasetPath = args[argIdx + 1]; argIdx += 1 }
    case "--dir":
        if argIdx + 1 < args.count { evalDirPath = args[argIdx + 1]; argIdx += 1 }
    case "--engine":
        if argIdx + 1 < args.count { engineName = args[argIdx + 1]; argIdx += 1 }
    default:
        break
    }
    argIdx += 1
}

let evalDir = URL(fileURLWithPath: evalDirPath, isDirectory: true)
let datasetDir = URL(fileURLWithPath: datasetPath, isDirectory: true)
let layoutFiles = (try? FileManager.default.contentsOfDirectory(at: evalDir, includingPropertiesForKeys: nil))?
    .filter { $0.lastPathComponent.hasSuffix("-layout.json") }
    .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

var results: [CaseMetrics] = []
for lf in layoutFiles {
    guard let data = try? Data(contentsOf: lf),
          let doc = try? JSONDecoder().decode(EvalLayoutDocument.self, from: data) else { continue }
    let origURL = datasetDir.appendingPathComponent("\(doc.caseID).png")
    let outURL = evalDir.appendingPathComponent("\(doc.caseID)-output.png")
    let run2URL = evalDir.appendingPathComponent("\(doc.caseID)-output-run2.png")
    guard let origCG = loadCGImage(origURL.path),
          let outCG = loadCGImage(outURL.path) else { continue }
    let run2CG = loadCGImage(run2URL.path)
    let m = evaluateCase(origCG: origCG, outCG: outCG, run2CG: run2CG, doc: doc)
    results.append(m)
    print(String(
        format: "[M1..M9 %@] %-30s M1=%2d M2=%@(%.3f%%,run=%d) M3=%5.1f%%(hov=%d,cal=%d) M4=%@(cv=%.1f%%,dE=%.1f) M5=%d M6=%d M7=%d/%d M8=%dms M9=%d",
        engineName, (m.caseID as NSString).utf8String!,
        m.m1ResidualWords,
        m.m2Pass ? "PASS" : "FAIL", m.m2MutationRatio * 100.0, m.m2MaxContiguousRun,
        m.m3Coverage * 100.0, m.hoverDegradedCount, m.calloutCount,
        m.m4Pass ? "PASS" : "FAIL", m.m4InkHeightCVMax * 100.0, m.m4ColorDeltaEMax,
        m.m5AnchorViolations, m.m6TruncationViolations,
        m.m7OutOfTerritoryViolations, m.m7TerritoryOverlapViolations,
        m.m8LocalPrepMs, m.m9PixelDiffCount
    ))
}

let totalTrans = results.reduce(0) { $0 + $1.m3TranslatableChars }
let totalDrawn = results.reduce(0) { $0 + $1.m3DrawnChars }
let preps = results.map(\.m8LocalPrepMs).sorted()
let medianPrep = preps.isEmpty ? 0 : preps[preps.count / 2]

let summary = EvalSummary(
    engine: engineName,
    cases: results,
    totalM1ResidualWords: results.reduce(0) { $0 + $1.m1ResidualWords },
    m2PassCount: results.filter(\.m2Pass).count,
    overallM3Coverage: totalTrans > 0 ? Double(totalDrawn) / Double(totalTrans) : 1.0,
    m4PassCount: results.filter(\.m4Pass).count,
    totalM5Violations: results.reduce(0) { $0 + $1.m5AnchorViolations },
    totalM6Violations: results.reduce(0) { $0 + $1.m6TruncationViolations },
    totalM7Violations: results.reduce(0) { $0 + $1.m7OutOfTerritoryViolations + $1.m7TerritoryOverlapViolations },
    medianM8LocalPrepMs: medianPrep,
    m9PassCount: results.filter { $0.m9PixelDiffCount == 0 }.count
)

let enc = JSONEncoder()
enc.outputFormatting = [.prettyPrinted, .sortedKeys]
if let summaryData = try? enc.encode(summary) {
    try? summaryData.write(to: evalDir.appendingPathComponent("metrics.json"))
}
print(String(
    format: "SUMMARY [%@]: cases=%d M1=%d M2=%d/%d M3=%.1f%% M4=%d/%d M5=%d M6=%d M7=%d M8_med=%dms M9=%d/%d",
    engineName, results.count, summary.totalM1ResidualWords,
    summary.m2PassCount, results.count, summary.overallM3Coverage * 100.0,
    summary.m4PassCount, results.count, summary.totalM5Violations,
    summary.totalM6Violations, summary.totalM7Violations, summary.medianM8LocalPrepMs,
    summary.m9PassCount, results.count
))
