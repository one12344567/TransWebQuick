import CoreGraphics
import Foundation
import Vision

// MARK: - Pure-Swift 8-DOF Planar Homography & Affine Fast-Path

public enum HomographySolver {
    /// Computes a 3x3 planar homography `H` mapping `src[i]` -> `dst[i]` for 4 point pairs.
    /// Uses a 2x3 affine fast-path when opposite-edge parallelism / collinearity deviation is `< 0.5 pt`.
    public static func solveHomography(src: [CGPoint], dst: [CGPoint]) -> Homography3x3? {
        guard src.count == 4, dst.count == 4 else { return nil }

        // Affine fast-path check: in any parallelogram, p0 + p2 == p1 + p3.
        let srcParaErr = hypot(
            Double(src[2].x - (src[1].x + src[3].x - src[0].x)),
            Double(src[2].y - (src[1].y + src[3].y - src[0].y))
        )
        let dstParaErr = hypot(
            Double(dst[2].x - (dst[1].x + dst[3].x - dst[0].x)),
            Double(dst[2].y - (dst[1].y + dst[3].y - dst[0].y))
        )
        if srcParaErr < 0.5 && dstParaErr < 0.5,
           let affine = solveAffine(src: [src[0], src[1], src[3]], dst: [dst[0], dst[1], dst[3]]) {
            let err2 = hypot(
                Double(affine.apply(to: src[2]).x - dst[2].x),
                Double(affine.apply(to: src[2]).y - dst[2].y)
            )
            if err2 < 0.5 {
                return affine
            }
        }

        // Normalized DLT / 8x8 Gaussian elimination for numerical stability across arbitrary scales.
        guard let (tSrc, nSrc) = normalizePoints(src),
              let (tDst, nDst) = normalizePoints(dst),
              let tDstInv = tDst.inverted() else {
            return nil
        }

        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let x = Double(nSrc[i].x)
            let y = Double(nSrc[i].y)
            let u = Double(nDst[i].x)
            let v = Double(nDst[i].y)

            let r0 = i * 2
            a[r0][0] = x; a[r0][1] = y; a[r0][2] = 1
            a[r0][6] = -x * u; a[r0][7] = -y * u; a[r0][8] = u

            let r1 = r0 + 1
            a[r1][3] = x; a[r1][4] = y; a[r1][5] = 1
            a[r1][6] = -x * v; a[r1][7] = -y * v; a[r1][8] = v
        }

        guard let h = solveLinearSystem8x8(a) else { return nil }
        let hNorm = Homography3x3(
            m00: h[0], m01: h[1], m02: h[2],
            m10: h[3], m11: h[4], m12: h[5],
            m20: h[6], m21: h[7], m22: 1.0
        )
        let combined = tDstInv.concatenating(hNorm.concatenating(tSrc))
        if abs(combined.m22) > 1e-12 {
            let s = 1.0 / combined.m22
            return Homography3x3(
                m00: combined.m00 * s, m01: combined.m01 * s, m02: combined.m02 * s,
                m10: combined.m10 * s, m11: combined.m11 * s, m12: combined.m12 * s,
                m20: combined.m20 * s, m21: combined.m21 * s, m22: 1.0
            )
        }
        return combined
    }

    public static func solveAffine(src: [CGPoint], dst: [CGPoint]) -> Homography3x3? {
        guard src.count == 3, dst.count == 3 else { return nil }
        let x0 = Double(src[0].x), y0 = Double(src[0].y)
        let x1 = Double(src[1].x), y1 = Double(src[1].y)
        let x2 = Double(src[2].x), y2 = Double(src[2].y)

        let det = x0 * (y1 - y2) - y0 * (x1 - x2) + (x1 * y2 - x2 * y1)
        guard abs(det) > 1e-10 else { return nil }
        let invDet = 1.0 / det

        // Inverse of [[x0, y0, 1], [x1, y1, 1], [x2, y2, 1]]
        let b00 = (y1 - y2) * invDet, b01 = (y2 - y0) * invDet, b02 = (y0 - y1) * invDet
        let b10 = (x2 - x1) * invDet, b11 = (x0 - x2) * invDet, b12 = (x1 - x0) * invDet
        let b20 = (x1 * y2 - x2 * y1) * invDet, b21 = (x2 * y0 - x0 * y2) * invDet, b22 = (x0 * y1 - x1 * y0) * invDet

        let u0 = Double(dst[0].x), u1 = Double(dst[1].x), u2 = Double(dst[2].x)
        let v0 = Double(dst[0].y), v1 = Double(dst[1].y), v2 = Double(dst[2].y)

        return Homography3x3(
            m00: b00 * u0 + b01 * u1 + b02 * u2,
            m01: b10 * u0 + b11 * u1 + b12 * u2,
            m02: b20 * u0 + b21 * u1 + b22 * u2,
            m10: b00 * v0 + b01 * v1 + b02 * v2,
            m11: b10 * v0 + b11 * v1 + b12 * v2,
            m12: b20 * v0 + b21 * v1 + b22 * v2,
            m20: 0, m21: 0, m22: 1
        )
    }

    private static func normalizePoints(_ pts: [CGPoint]) -> (Homography3x3, [CGPoint])? {
        let cx = pts.reduce(0.0) { $0 + Double($1.x) } / Double(pts.count)
        let cy = pts.reduce(0.0) { $0 + Double($1.y) } / Double(pts.count)
        var meanDist = 0.0
        for p in pts {
            meanDist += hypot(Double(p.x) - cx, Double(p.y) - cy)
        }
        meanDist /= Double(pts.count)
        guard meanDist > 1e-10 else { return nil }
        let s = sqrt(2.0) / meanDist
        let t = Homography3x3(
            m00: s, m01: 0, m02: -s * cx,
            m10: 0, m11: s, m12: -s * cy,
            m20: 0, m21: 0, m22: 1
        )
        let norm = pts.map { CGPoint(x: (Double($0.x) - cx) * s, y: (Double($0.y) - cy) * s) }
        return (t, norm)
    }

    private static func solveLinearSystem8x8(_ matrix: [[Double]]) -> [Double]? {
        var m = matrix
        let n = 8
        for col in 0..<n {
            var pivot = col
            var best = abs(m[col][col])
            for row in (col + 1)..<n {
                let val = abs(m[row][col])
                if val > best {
                    best = val
                    pivot = row
                }
            }
            guard best > 1e-12 else { return nil }
            if pivot != col {
                m.swapAt(col, pivot)
            }
            let div = m[col][col]
            for j in col...n {
                m[col][j] /= div
            }
            for row in 0..<n where row != col {
                let factor = m[row][col]
                if abs(factor) < 1e-15 { continue }
                for j in col...n {
                    m[row][j] -= factor * m[col][j]
                }
            }
        }
        return (0..<n).map { m[$0][n] }
    }
}

// MARK: - RGBA8 Pixel Buffer & Patch Rectification

public struct RGBA8Buffer: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8] // RGBA big-endian premultipliedLast

    public init(width: Int, height: Int, pixels: [UInt8]? = nil) {
        self.width = max(1, width)
        self.height = max(1, height)
        let count = self.width * self.height * 4
        if let pixels, pixels.count == count {
            self.pixels = pixels
        } else {
            self.pixels = [UInt8](repeating: 0, count: count)
        }
    }

    public init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: info
            ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.width = w
        self.height = h
        self.pixels = buf
    }

    public func makeCGImage() -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: info),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    @inline(__always)
    public func sampleBilinear(x: Double, y: Double) -> (r: Double, g: Double, b: Double, a: Double) {
        let cx = max(0.0, min(Double(width - 1), x))
        let cy = max(0.0, min(Double(height - 1), y))
        let x0 = Int(floor(cx))
        let y0 = Int(floor(cy))
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = cx - Double(x0)
        let fy = cy - Double(y0)

        let i00 = (y0 * width + x0) * 4
        let i10 = (y0 * width + x1) * 4
        let i01 = (y1 * width + x0) * 4
        let i11 = (y1 * width + x1) * 4

        let w00 = (1 - fx) * (1 - fy)
        let w10 = fx * (1 - fy)
        let w01 = (1 - fx) * fy
        let w11 = fx * fy

        let r = Double(pixels[i00]) * w00 + Double(pixels[i10]) * w10 + Double(pixels[i01]) * w01 + Double(pixels[i11]) * w11
        let g = Double(pixels[i00 + 1]) * w00 + Double(pixels[i10 + 1]) * w10 + Double(pixels[i01 + 1]) * w01 + Double(pixels[i11 + 1]) * w11
        let b = Double(pixels[i00 + 2]) * w00 + Double(pixels[i10 + 2]) * w10 + Double(pixels[i01 + 2]) * w01 + Double(pixels[i11 + 2]) * w11
        let a = Double(pixels[i00 + 3]) * w00 + Double(pixels[i10 + 3]) * w10 + Double(pixels[i01 + 3]) * w01 + Double(pixels[i11 + 3]) * w11
        return (r, g, b, a)
    }

    @inline(__always)
    public func pixelRGB(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let cx = max(0, min(width - 1, x))
        let cy = max(0, min(height - 1, y))
        let i = (cy * width + cx) * 4
        return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3]))
    }
}

public struct RectifiedPatch: Sendable {
    public var buffer: RGBA8Buffer
    public let quad: Quad
    public let canvasSize: CGSize
    public let localWidthPt: Double
    public let localHeightPt: Double
    public let paddingPt: Double
    public let scalePxPerPt: Double
    /// Maps canvas point coordinates `(xPt, yPt)` -> rectified patch pixel coordinates `(px, py)`.
    public let canvasToPatchPx: Homography3x3
    /// Maps rectified patch pixel coordinates `(px, py)` -> canvas point coordinates `(xPt, yPt)`.
    public let patchPxToCanvas: Homography3x3

    /// Pixel rectangle inside `buffer` corresponding to the unpadded quad `[0, localWidthPt] x [0, localHeightPt]`.
    public var localContentRectPx: CGRect {
        CGRect(
            x: paddingPt * scalePxPerPt,
            y: paddingPt * scalePxPerPt,
            width: localWidthPt * scalePxPerPt,
            height: localHeightPt * scalePxPerPt
        )
    }
}

public enum PatchRectifier {
    /// Rectifies `quad` from `source` into an axis-aligned RGBA8 patch using inverse-homography bilinear resampling.
    public static func rectifyPatch(
        from source: RGBA8Buffer,
        quad: Quad,
        canvasSize: CGSize,
        paddingPt: Double = 4.0
    ) -> RectifiedPatch? {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let wPt = quad.widthPt(in: canvasSize)
        let hPt = quad.heightPt(in: canvasSize)
        let scaleX = Double(source.width) / Double(canvasSize.width)
        let scaleY = Double(source.height) / Double(canvasSize.height)
        let pxPerPt = max(1.0, max(scaleX, scaleY))

        let totalWPt = wPt + paddingPt * 2.0
        let totalHPt = hPt + paddingPt * 2.0
        let outW = max(2, min(4096, Int(ceil(totalWPt * pxPerPt))))
        let outH = max(2, min(4096, Int(ceil(totalHPt * pxPerPt))))

        let hCanvasToLocal = quad.homographyMatrix(forCanvasSize: canvasSize)
        let localToPatchPx = Homography3x3(
            m00: pxPerPt, m01: 0, m02: paddingPt * pxPerPt,
            m10: 0, m11: pxPerPt, m12: paddingPt * pxPerPt,
            m20: 0, m21: 0, m22: 1
        )
        let canvasToPatchPx = localToPatchPx.concatenating(hCanvasToLocal)
        guard let patchPxToCanvas = canvasToPatchPx.inverted() else { return nil }

        let canvasToSrcPx = Homography3x3(
            m00: scaleX, m01: 0, m02: 0,
            m10: 0, m11: scaleY, m12: 0,
            m20: 0, m21: 0, m22: 1
        )
        let patchPxToSrcPx = canvasToSrcPx.concatenating(patchPxToCanvas)

        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        for py in 0..<outH {
            let fy = Double(py) + 0.5
            for px in 0..<outW {
                let fx = Double(px) + 0.5
                let srcPt = patchPxToSrcPx.apply(to: CGPoint(x: fx, y: fy))
                let s = source.sampleBilinear(x: Double(srcPt.x) - 0.5, y: Double(srcPt.y) - 0.5)
                let i = (py * outW + px) * 4
                out[i] = UInt8(max(0, min(255, Int(s.r.rounded()))))
                out[i + 1] = UInt8(max(0, min(255, Int(s.g.rounded()))))
                out[i + 2] = UInt8(max(0, min(255, Int(s.b.rounded()))))
                out[i + 3] = UInt8(max(0, min(255, Int(s.a.rounded()))))
            }
        }

        return RectifiedPatch(
            buffer: RGBA8Buffer(width: outW, height: outH, pixels: out),
            quad: quad,
            canvasSize: canvasSize,
            localWidthPt: wPt,
            localHeightPt: hPt,
            paddingPt: paddingPt,
            scalePxPerPt: pxPerPt,
            canvasToPatchPx: canvasToPatchPx,
            patchPxToCanvas: patchPxToCanvas
        )
    }

    public static func rectifyPatch(
        from image: CGImage,
        quad: Quad,
        canvasSize: CGSize,
        paddingPt: Double = 4.0
    ) -> RectifiedPatch? {
        guard let buf = RGBA8Buffer(cgImage: image) else { return nil }
        return rectifyPatch(from: buf, quad: quad, canvasSize: canvasSize, paddingPt: paddingPt)
    }

    /// Inverse-homography composites a rectified patch back into `destination` RGBA8 buffer.
    /// When `contentOnly == true`, only pixels within the unpadded `[0, localWidthPt] x [0, localHeightPt]` quad are written.
    public static func compositePatch(
        _ patch: RectifiedPatch,
        onto destination: inout RGBA8Buffer,
        alphaBlend: Bool = true,
        contentOnly: Bool = true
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
        let pad = contentOnly ? 1.5 : (patch.paddingPt + 1.5)
        let x0 = max(0, Int(floor((Double(bbox.minX) - pad) * scaleX)))
        let y0 = max(0, Int(floor((Double(bbox.minY) - pad) * scaleY)))
        let x1 = min(destination.width - 1, Int(ceil((Double(bbox.maxX) + pad) * scaleX)))
        let y1 = min(destination.height - 1, Int(ceil((Double(bbox.maxY) + pad) * scaleY)))
        guard x1 >= x0, y1 >= y0 else { return }

        let contentRect = patch.localContentRectPx
        let minPatchX = contentOnly ? Double(contentRect.minX) : 0.0
        let minPatchY = contentOnly ? Double(contentRect.minY) : 0.0
        let maxPatchX = contentOnly ? Double(contentRect.maxX) : Double(patch.buffer.width)
        let maxPatchY = contentOnly ? Double(contentRect.maxY) : Double(patch.buffer.height)

        for dy in y0...y1 {
            let fy = Double(dy) + 0.5
            for dx in x0...x1 {
                let fx = Double(dx) + 0.5
                let p = dstPxToPatchPx.apply(to: CGPoint(x: fx, y: fy))
                let px = Double(p.x)
                let py = Double(p.y)
                guard px >= minPatchX, px <= maxPatchX, py >= minPatchY, py <= maxPatchY else {
                    continue
                }
                let sample = patch.buffer.sampleBilinear(x: px - 0.5, y: py - 0.5)
                let i = (dy * destination.width + dx) * 4
                if alphaBlend {
                    let srcA = max(0.0, min(1.0, sample.a / 255.0))
                    guard srcA > 0.002 else { continue }
                    let invA = 1.0 - srcA
                    // `sample.r/g/b` are premultiplied in RGBA8Buffer.
                    let nr = sample.r + Double(destination.pixels[i]) * invA
                    let ng = sample.g + Double(destination.pixels[i + 1]) * invA
                    let nb = sample.b + Double(destination.pixels[i + 2]) * invA
                    let na = sample.a + Double(destination.pixels[i + 3]) * invA
                    destination.pixels[i] = UInt8(max(0, min(255, Int(nr.rounded()))))
                    destination.pixels[i + 1] = UInt8(max(0, min(255, Int(ng.rounded()))))
                    destination.pixels[i + 2] = UInt8(max(0, min(255, Int(nb.rounded()))))
                    destination.pixels[i + 3] = UInt8(max(0, min(255, Int(na.rounded()))))
                } else {
                    destination.pixels[i] = UInt8(max(0, min(255, Int(sample.r.rounded()))))
                    destination.pixels[i + 1] = UInt8(max(0, min(255, Int(sample.g.rounded()))))
                    destination.pixels[i + 2] = UInt8(max(0, min(255, Int(sample.b.rounded()))))
                    destination.pixels[i + 3] = UInt8(max(0, min(255, Int(sample.a.rounded()))))
                }
            }
        }
    }
}

// MARK: - Local Coordinate System & Word-Segment Extraction

public enum LocalCoordinateSystem {
    public struct TokenSlice: Equatable, Sendable {
        public let text: String
        public let range: Range<String.Index>
        public let quad: Quad
        public let angleDeg: Double
        public let fgHex: String
        public let bgHex: String
        public let strokePx: Double?
        public let fontPt: Double
        public let confidence: Double
    }

    /// Converts wide-gamut / IOSurface images into an 8-bit sRGB bitmap.
    public static func normalizeSRGB(_ image: CGImage) -> CGImage {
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

    /// Extracts oriented `WordSegment`s from Vision text observations, splitting on ink gaps,
    /// vertical gridlines/borders, color/style transitions, and baseline angle deltas, plus
    /// 90°/270° rotated crop recovery for vertical strips.
    public static func extractWordSegments(
        from image: CGImage,
        canvasSize: CGSize,
        observations: [VNRecognizedTextObservation],
        sampler: RegionColorSampler? = nil,
        enableVerticalRecovery: Bool = true
    ) async -> [WordSegment] {
        let srgb = normalizeSRGB(image)
        let colorSampler = sampler ?? RegionColorSampler(image: srgb)
        let buffer = RGBA8Buffer(cgImage: srgb)

        var rawSegments: [WordSegment] = []
        var nextIndex = 1
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))

        for obs in observations {
            guard let candidate = obs.topCandidates(1).first,
                  candidate.confidence >= 0.30 else { continue }
            let rawStr = candidate.string
            let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let lineQuad = Quad.fromVision(
                tl: obs.topLeft, tr: obs.topRight,
                bl: obs.bottomLeft, br: obs.bottomRight
            )
            let lineAngle = lineQuad.angleDeg(in: canvasSize)
            let lineHeightPt = lineQuad.heightPt(in: canvasSize)
            let lineWidthPt = lineQuad.widthPt(in: canvasSize)

            // Vertical observation handling
            let isVerticalObs = (obs.boundingBox.height * ch > obs.boundingBox.width * cw * 2.2 && trimmed.count >= 3)
                || (abs(lineAngle) >= 75 && trimmed.count >= 2)
            if isVerticalObs {
                var resolvedText = trimmed
                var resolvedConf = Double(candidate.confidence)
                var resolvedAngle = abs(lineAngle) >= 75 ? lineAngle : -90.0
                if resolvedConf < 0.85, let recovered = reOCRVerticalStrip(
                    image: srgb,
                    topLeftNormRect: lineQuad.boundingRect
                ) {
                    if recovered.confidence > resolvedConf || resolvedText.count < 3 {
                        resolvedText = recovered.text
                        resolvedConf = recovered.confidence
                        resolvedAngle = recovered.angleDeg
                    }
                }
                let colors = colorSampler?.sampleOrientedColors(
                    tl: obs.topLeft, tr: obs.topRight,
                    bl: obs.bottomLeft, br: obs.bottomRight
                )
                let fontPt = min(48.0, max(8.0, lineHeightPt * 0.72))
                let seg = WordSegment(
                    id: "s\(nextIndex)",
                    quad: lineQuad,
                    text: resolvedText,
                    confidence: resolvedConf,
                    fontPt: fontPt,
                    fgHex: colors?.fgHex ?? "#18181B",
                    bgHex: colors?.bgHex ?? "#FFFFFF",
                    strokePx: nil,
                    isBold: false,
                    isVertical: true,
                    angleDeg: resolvedAngle,
                    isCurvedOrWordArt: false,
                    isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(resolvedText),
                    isStandaloneFormula: isStandaloneFormulaText(resolvedText),
                    containerID: nil,
                    tableCell: nil
                )
                nextIndex += 1
                rawSegments.append(seg)
                continue
            }

            // Tokenize into words / CJK runs
            let ranges = tokenizeRanges(in: rawStr)
            guard !ranges.isEmpty else { continue }

            var tokenQuads: [Quad?] = []
            tokenQuads.reserveCapacity(ranges.count)
            var missingAny = false
            for r in ranges {
                if let rectObs = try? candidate.boundingBox(for: r) {
                    tokenQuads.append(Quad.fromVision(
                        tl: rectObs.topLeft, tr: rectObs.topRight,
                        bl: rectObs.bottomLeft, br: rectObs.bottomRight
                    ))
                } else {
                    tokenQuads.append(nil)
                    missingAny = true
                }
            }

            if missingAny {
                let fallbackQuads = fallbackTokenBoxes(
                    rawString: rawStr,
                    tokenRanges: ranges,
                    lineQuad: lineQuad,
                    buffer: buffer,
                    canvasSize: canvasSize
                )
                for idx in ranges.indices where tokenQuads[idx] == nil {
                    tokenQuads[idx] = fallbackQuads[idx]
                }
            }

            let resolvedQuads = tokenQuads.enumerated().map { idx, q in
                q ?? lineQuad
            }

            let isShortCandidate = ranges.count <= 4 && trimmed.count <= 36
            var forcedInkGapSplit = false
            var workingQuads = resolvedQuads

            // Fallback ink-gap split for short 2-word lines (e.g. "Grove Hill", "Jetty Knoll")
            // when Vision boundingBox(for:) returns touching/inflated boxes.
            if ranges.count == 2,
               trimmed.count <= 24,
               !trimmed.contains("/"), !trimmed.contains("—"), !trimmed.contains("-") {
                let q0 = workingQuads[0], q1 = workingQuads[1]
                let h0 = q0.heightPt(in: canvasSize), h1 = q1.heightPt(in: canvasSize)
                let estH = max(6.0, min(h0, h1))
                let rad0 = (abs(q0.angleDeg(in: canvasSize)) >= 2.0 ? q0.angleDeg(in: canvasSize) : lineAngle) * .pi / 180.0
                let ux0 = cos(rad0), uy0 = sin(rad0)
                let p0R = max((Double(q0.tr.x) * cw) * ux0 + (Double(q0.tr.y) * ch) * uy0,
                              (Double(q0.br.x) * cw) * ux0 + (Double(q0.br.y) * ch) * uy0)
                let p1L = min((Double(q1.tl.x) * cw) * ux0 + (Double(q1.tl.y) * ch) * uy0,
                              (Double(q1.bl.x) * cw) * ux0 + (Double(q1.bl.y) * ch) * uy0)
                let boxGapPt = p1L - p0R
                if boxGapPt < max(8.0, estH * 0.65) {
                    let obsH = Double(obs.boundingBox.height) * ch
                    if let inkGap = colorSampler?.maxHorizontalInkGap(in: obs.boundingBox, canvasSize: canvasSize),
                       inkGap.gapPt >= max(10.0, obsH * 0.65),
                       inkGap.splitVisionX > obs.boundingBox.minX + 0.005,
                       inkGap.splitVisionX < obs.boundingBox.maxX - 0.005 {
                        let r0 = CGRect(
                            x: obs.boundingBox.minX,
                            y: obs.boundingBox.minY,
                            width: inkGap.splitVisionX - obs.boundingBox.minX,
                            height: obs.boundingBox.height
                        )
                        let r1 = CGRect(
                            x: inkGap.splitVisionX,
                            y: obs.boundingBox.minY,
                            width: obs.boundingBox.maxX - inkGap.splitVisionX,
                            height: obs.boundingBox.height
                        )
                        workingQuads[0] = Quad.fromVisionRect(r0)
                        workingQuads[1] = Quad.fromVisionRect(r1)
                        forcedInkGapSplit = true
                    }
                }
            }

            let curved = isCurvedOrWordArt(
                tokenQuads: workingQuads,
                lineQuad: lineQuad,
                lineText: trimmed,
                buffer: buffer,
                canvasSize: canvasSize
            )

            // Measure per-token color & stroke for splitting decisions
            var slices: [TokenSlice] = []
            slices.reserveCapacity(ranges.count)
            for (i, r) in ranges.enumerated() {
                let tok = String(rawStr[r])
                let tq = workingQuads[i]
                let vRect = CGRect(
                    x: tq.boundingRect.minX,
                    y: 1.0 - tq.boundingRect.maxY,
                    width: tq.boundingRect.width,
                    height: tq.boundingRect.height
                )
                let colors = colorSampler?.sampleColors(visionRect: vRect) ?? (bgHex: "#FFFFFF", fgHex: "#18181B")
                let tAngle = tq.angleDeg(in: canvasSize)
                let tHeight = tq.heightPt(in: canvasSize)
                let tFontPt = colorSampler?.estimateFontPt(
                    visionRect: vRect,
                    text: tok,
                    canvasHeight: canvasSize.height,
                    canvasWidth: canvasSize.width
                ) ?? min(48.0, max(8.0, tHeight * 0.72))
                let tStroke = colorSampler?.measureStrokePx(visionRect: vRect)
                slices.append(TokenSlice(
                    text: tok,
                    range: r,
                    quad: tq,
                    angleDeg: abs(tAngle) >= 2.0 ? tAngle : (abs(lineAngle) >= 2.0 ? lineAngle : 0.0),
                    fgHex: colors.fgHex,
                    bgHex: colors.bgHex,
                    strokePx: tStroke,
                    fontPt: tFontPt,
                    confidence: Double(candidate.confidence)
                ))
            }

            let isShortOrTilted = isShortCandidate || abs(lineAngle) >= 2.0

            // Group adjacent tokens unless split criteria fire
            var runs: [[TokenSlice]] = []
            var currentRun: [TokenSlice] = [slices[0]]
            for idx in 1..<slices.count {
                let prev = slices[idx - 1]
                let cur = slices[idx]
                let shouldSplit = forcedInkGapSplit || shouldSplitAdjacentTokens(
                    prev: prev,
                    cur: cur,
                    isShortOrTilted: isShortOrTilted,
                    lineHeightPt: lineHeightPt,
                    lineWidthPt: lineWidthPt,
                    buffer: buffer,
                    canvasSize: canvasSize
                )
                if shouldSplit {
                    runs.append(currentRun)
                    currentRun = [cur]
                } else {
                    currentRun.append(cur)
                }
            }
            if !currentRun.isEmpty {
                runs.append(currentRun)
            }

            let wasSplitFromShortLine = isShortCandidate && runs.count > 1
            for run in runs {
                rawSegments.append(makeWordSegment(
                    id: "s\(nextIndex)",
                    run: run,
                    rawStr: rawStr,
                    canvasSize: canvasSize,
                    isCurvedOrWordArt: curved,
                    wasSplitFromShortLine: wasSplitFromShortLine,
                    buffer: buffer,
                    colorSampler: colorSampler
                ))
                nextIndex += 1
            }
        }

        if enableVerticalRecovery, let buffer {
            let recovered = recoverMissingVerticalStrips(
                image: srgb,
                buffer: buffer,
                existingSegments: rawSegments,
                canvasSize: canvasSize,
                startIndex: nextIndex
            )
            rawSegments.append(contentsOf: recovered)
        }

        // Boldness normalization across same-size horizontal segments
        return assignBoldnessFlags(rawSegments, canvasSize: canvasSize)
    }

    // MARK: - Tokenization & Fallback Interpolation + Ink-Gap Column Scan

    /// Splits a string into whitespace-delimited tokens, further separating contiguous CJK runs
    /// from adjacent Latin/ASCII runs so mixed-script lines tokenize cleanly.
    public static func tokenizeRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex && text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let chunkStart = idx
            while idx < text.endIndex && !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let chunkRange = chunkStart..<idx
            let subRanges = splitMixedScriptRuns(in: text, range: chunkRange)
            ranges.append(contentsOf: subRanges)
        }
        return ranges
    }

    private static func splitMixedScriptRuns(in text: String, range: Range<String.Index>) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var runStart = range.lowerBound
        var prevIsCJK = isCJKScalar(text[runStart].unicodeScalars.first)

        var i = text.index(after: runStart)
        while i < range.upperBound {
            let curIsCJK = isCJKScalar(text[i].unicodeScalars.first)
            if curIsCJK != prevIsCJK {
                result.append(runStart..<i)
                runStart = i
                prevIsCJK = curIsCJK
            }
            i = text.index(after: i)
        }
        if runStart < range.upperBound {
            result.append(runStart..<range.upperBound)
        }
        return result
    }

    /// Computes fallback token quads when `VNRecognizedText.boundingBox(for:)` returns `nil`,
    /// combining proportional character-width interpolation with pixel ink-gap column scanning.
    public static func fallbackTokenBoxes(
        rawString: String,
        tokenRanges: [Range<String.Index>],
        lineQuad: Quad,
        buffer: RGBA8Buffer?,
        canvasSize: CGSize
    ) -> [Quad] {
        guard !tokenRanges.isEmpty else { return [] }
        if tokenRanges.count == 1 { return [lineQuad] }

        // Proportional visual weight per character (CJK ~= 1.75x Latin char)
        func visualWeight(_ sub: Substring) -> Double {
            var w = 0.0
            for ch in sub {
                if ch.isWhitespace {
                    w += 0.45
                } else if let s = ch.unicodeScalars.first, isCJKScalar(s) {
                    w += 1.75
                } else {
                    w += 1.0
                }
            }
            return max(0.5, w)
        }

        let totalCharsWeight = max(1.0, visualWeight(rawString[rawString.startIndex..<rawString.endIndex]))
        var propBounds: [(u0: Double, u1: Double)] = []
        propBounds.reserveCapacity(tokenRanges.count)

        for r in tokenRanges {
            let prefixW = visualWeight(rawString[rawString.startIndex..<r.lowerBound])
            let tokW = visualWeight(rawString[r])
            let u0 = max(0.0, min(1.0, prefixW / totalCharsWeight))
            let u1 = max(u0 + 0.01, min(1.0, (prefixW + tokW) / totalCharsWeight))
            propBounds.append((u0, u1))
        }

        // Refine split positions using ink-gap column scan inside the line quad if buffer is provided.
        if let buffer, canvasSize.width > 0, canvasSize.height > 0 {
            let gaps = findNormalizedInkGaps(in: buffer, lineQuad: lineQuad, canvasSize: canvasSize)
            if !gaps.isEmpty {
                for k in 0..<(propBounds.count - 1) {
                    let midProp = (propBounds[k].u1 + propBounds[k + 1].u0) * 0.5
                    if let nearestGap = gaps.min(by: { abs($0.uCenter - midProp) < abs($1.uCenter - midProp) }),
                       abs(nearestGap.uCenter - midProp) <= 0.16 {
                        propBounds[k].u1 = max(propBounds[k].u0 + 0.01, nearestGap.uStart)
                        propBounds[k + 1].u0 = min(propBounds[k + 1].u1 - 0.01, nearestGap.uEnd)
                    }
                }
            }
        }

        return propBounds.map { b in
            interpolateQuad(lineQuad, u0: b.u0, u1: b.u1)
        }
    }

    private static func interpolateQuad(_ q: Quad, u0: Double, u1: Double) -> Quad {
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
            CGPoint(x: Double(a.x) + (Double(b.x) - Double(a.x)) * t,
                    y: Double(a.y) + (Double(b.y) - Double(a.y)) * t)
        }
        return Quad(
            tl: lerp(q.tl, q.tr, u0),
            tr: lerp(q.tl, q.tr, u1),
            bl: lerp(q.bl, q.br, u0),
            br: lerp(q.bl, q.br, u1)
        )
    }

    private static func findNormalizedInkGaps(
        in buffer: RGBA8Buffer,
        lineQuad: Quad,
        canvasSize: CGSize
    ) -> [(uStart: Double, uCenter: Double, uEnd: Double, gapPt: Double)] {
        guard let patch = PatchRectifier.rectifyPatch(from: buffer, quad: lineQuad, canvasSize: canvasSize, paddingPt: 0.0) else {
            return []
        }
        let w = patch.buffer.width
        let h = patch.buffer.height
        guard w >= 8, h >= 4 else { return [] }

        // Estimate background from perimeter rows
        var bgR = 0, bgG = 0, bgB = 0, bgCount = 0
        for px in 0..<w {
            for py in [0, max(0, h - 1)] {
                let c = patch.buffer.pixelRGB(x: px, y: py)
                bgR += c.r; bgG += c.g; bgB += c.b; bgCount += 1
            }
        }
        guard bgCount > 0 else { return [] }
        bgR /= bgCount; bgG /= bgCount; bgB /= bgCount

        var colHasInk = [Bool](repeating: false, count: w)
        for px in 0..<w {
            var hits = 0
            for py in 0..<h {
                let c = patch.buffer.pixelRGB(x: px, y: py)
                let delta = max(abs(c.r - bgR), abs(c.g - bgG), abs(c.b - bgB))
                if delta >= 42 { hits += 1 }
            }
            if hits >= max(1, h / 8) { colHasInk[px] = true }
        }

        var gaps: [(Double, Double, Double, Double)] = []
        var px = 0
        while px < w {
            if !colHasInk[px] {
                let start = px
                while px < w && !colHasInk[px] { px += 1 }
                let end = px
                let lenPt = Double(end - start) / patch.scalePxPerPt
                if start > 0 && end < w && lenPt >= 3.0 {
                    gaps.append((
                        Double(start) / Double(w),
                        Double(start + end) * 0.5 / Double(w),
                        Double(end) / Double(w),
                        lenPt
                    ))
                }
            } else {
                px += 1
            }
        }
        return gaps
    }

    // MARK: - Word-Segment Splitting Criteria

    private static func shouldSplitAdjacentTokens(
        prev: TokenSlice,
        cur: TokenSlice,
        isShortOrTilted: Bool,
        lineHeightPt: Double,
        lineWidthPt: Double,
        buffer: RGBA8Buffer?,
        canvasSize: CGSize
    ) -> Bool {
        let cw = Double(canvasSize.width), ch = Double(canvasSize.height)
        let rad = prev.angleDeg * .pi / 180.0
        let ux = cos(rad), uy = sin(rad)
        func proj(_ pt: CGPoint) -> Double {
            (Double(pt.x) * cw) * ux + (Double(pt.y) * ch) * uy
        }
        let prevRight = max(proj(prev.quad.tr), proj(prev.quad.br))
        let curLeft = min(proj(cur.quad.tl), proj(cur.quad.bl))
        let gapPt = curLeft - prevRight
        _ = lineWidthPt

        let prevH = prev.quad.heightPt(in: canvasSize)
        let curH = cur.quad.heightPt(in: canvasSize)
        let tokenHeightPt = max(6.0, min(min(prevH, curH), min(prev.fontPt, cur.fontPt) / 0.72))
        let shortGapThreshold = max(8.0, tokenHeightPt * 0.65)

        // 1. Distinct tilted baseline delta (do not split on noisy per-token angle deltas across narrow spaces)
        let angleLimit = isShortOrTilted ? 2.0 : 3.0
        if gapPt >= shortGapThreshold && abs(prev.angleDeg - cur.angleDeg) > angleLimit {
            return true
        }

        // 2. Horizontal ink gap
        if isShortOrTilted {
            if gapPt >= shortGapThreshold {
                return true
            }
        } else {
            let gapThreshold = max(16.0, 1.45 * max(1.0, lineHeightPt))
            if gapPt >= gapThreshold {
                return true
            }
        }

        // 3. Vertical line / grid border between tokens
        if let buffer, hasVerticalLineBetween(prev: prev.quad, cur: cur.quad, in: buffer, canvasSize: canvasSize) {
            return true
        }

        // 4. Genuine background color transition.
        // On normal horizontal prose lines, do NOT split on subtle neutral inline-code-pill backgrounds
        // (e.g. light-gray #EEF1F6 badge on white #FFFFFF page, or #2D2D30 on #1E1E1E dark page);
        // only split on genuine panel boundaries (large light/dark jump) or vivid colored badges/buttons.
        if !RegionBlockMerger.colorsSimilar(prev.bgHex, cur.bgHex, maxChannelDelta: 24) {
            if isShortOrTilted {
                return true
            }
            if let a = RegionBlockMerger.parseHexRGB(prev.bgHex),
               let b = RegionBlockMerger.parseHexRGB(cur.bgHex) {
                let lumA = 0.299 * Double(a.r) + 0.587 * Double(a.g) + 0.114 * Double(a.b)
                let lumB = 0.299 * Double(b.r) + 0.587 * Double(b.g) + 0.114 * Double(b.b)
                let chromaA = max(a.r, a.g, a.b) - min(a.r, a.g, a.b)
                let chromaB = max(b.r, b.g, b.b) - min(b.r, b.g, b.b)
                let isMajorPanelShift = abs(lumA - lumB) >= 52.0
                let isVividBadgeShift = max(chromaA, chromaB) >= 40 && abs(chromaA - chromaB) >= 24
                if isMajorPanelShift || isVividBadgeShift {
                    return true
                }
            } else {
                return true
            }
        }

        // 5. Deliberate non-achromatic hue/role transition (ignore dark-gray vs black AA noise,
        // and never split short < 4 char stopwords or neutral inline code tokens inside a prose sentence)
        if isShortOrTilted,
           prev.text.count >= 4,
           cur.text.count >= 4,
           let a = RegionBlockMerger.parseHexRGB(prev.fgHex),
           let b = RegionBlockMerger.parseHexRGB(cur.fgHex) {
            let chromaA = max(a.r, a.g, a.b) - min(a.r, a.g, a.b)
            let chromaB = max(b.r, b.g, b.b) - min(b.r, b.g, b.b)
            let maxChan = max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
            if max(chromaA, chromaB) >= 32 && (abs(chromaA - chromaB) >= 28 || maxChan >= 75) {
                return true
            }
        }

        return false
    }

    public static func hasVerticalLineBetween(
        prev: Quad,
        cur: Quad,
        in buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) -> Bool {
        let pRect = prev.boundingRect
        let cRect = cur.boundingRect
        let normX0 = min(pRect.maxX, cRect.minX)
        let normX1 = max(pRect.maxX, cRect.minX)
        guard normX1 > normX0 + 1e-4 else { return false }

        let x0 = max(0, min(buffer.width - 1, Int(floor(Double(normX0) * Double(buffer.width)))))
        let x1 = max(x0, min(buffer.width - 1, Int(ceil(Double(normX1) * Double(buffer.width)))))
        let normY0 = min(pRect.minY, cRect.minY)
        let normY1 = max(pRect.maxY, cRect.maxY)
        let lineH = max(4, Int(((normY1 - normY0) * Double(buffer.height)).rounded()))
        let y0 = max(0, Int(floor(Double(normY0) * Double(buffer.height))) - lineH / 2)
        let y1 = min(buffer.height - 1, Int(ceil(Double(normY1) * Double(buffer.height))) + lineH / 2)
        guard y1 - y0 >= 6 else { return false }

        // A true vertical divider/border at column `ix` must:
        // (1) have consistent pixel color along y0...y1 (not crossing unrelated text lines), AND
        // (2) contrast sharply (>= 38 RGB) against BOTH its left (ix - 2) and right (ix + 2) neighbors
        //     across >= 78% of the vertical span (eliminating false positives on plain white spaces
        //     where a single top corner sample accidentally landed on text ink from the line above).
        let total = y1 - y0 + 1
        for ix in x0...x1 {
            let lx = max(0, ix - 2)
            let rx = min(buffer.width - 1, ix + 2)
            guard lx < ix && rx > ix else { continue }
            let midC = buffer.pixelRGB(x: ix, y: (y0 + y1) / 2)
            var contrastHits = 0
            var coherentHits = 0
            for iy in y0...y1 {
                let c = buffer.pixelRGB(x: ix, y: iy)
                if max(abs(c.r - midC.r), abs(c.g - midC.g), abs(c.b - midC.b)) <= 32 {
                    coherentHits += 1
                }
                let cL = buffer.pixelRGB(x: lx, y: iy)
                let cR = buffer.pixelRGB(x: rx, y: iy)
                let dL = max(abs(c.r - cL.r), abs(c.g - cL.g), abs(c.b - cL.b))
                let dR = max(abs(c.r - cR.r), abs(c.g - cR.g), abs(c.b - cR.b))
                if dL >= 36 && dR >= 36 {
                    contrastHits += 1
                }
            }
            if Double(coherentHits) / Double(total) >= 0.80 && Double(contrastHits) / Double(total) >= 0.78 {
                return true
            }
        }
        return false
    }

    // MARK: - Curved / Word-Art Detection

    public static func isCurvedOrWordArt(
        tokenQuads: [Quad],
        lineQuad: Quad,
        lineText: String,
        buffer: RGBA8Buffer?,
        canvasSize: CGSize
    ) -> Bool {
        let lineHeightPt = max(1.0, lineQuad.heightPt(in: canvasSize))
        if tokenQuads.count >= 3 {
            let angles = tokenQuads.map { $0.angleDeg(in: canvasSize) }
            if let minA = angles.min(), let maxA = angles.max(), (maxA - minA) > 12.0 {
                return true
            }
            // Check collinearity of token baseline centers
            let pts = tokenQuads.map { q -> CGPoint in
                let c = q.cornersInPoints(for: canvasSize)
                return CGPoint(x: (c.bl.x + c.br.x) * 0.5, y: (c.bl.y + c.br.y) * 0.5)
            }
            if let first = pts.first, let last = pts.last {
                let dx = Double(last.x - first.x), dy = Double(last.y - first.y)
                let len = hypot(dx, dy)
                if len > 12.0 {
                    var maxPerp = 0.0
                    for p in pts {
                        let d = abs(dy * Double(p.x - first.x) - dx * Double(p.y - first.y)) / len
                        if d > maxPerp { maxPerp = d }
                    }
                    if maxPerp > lineHeightPt * 0.35 {
                        return true
                    }
                }
            }
        }
        _ = lineText; _ = buffer
        return false
    }

    // MARK: - Vertical Text Recovery (90° & 270° Rotated Crop Re-OCR)

    public struct VerticalRecoveryResult: Sendable {
        public let text: String
        public let confidence: Double
        public let angleDeg: Double
    }

    /// Crops `topLeftNormRect` from `image`, rotates by both 90° and 270°, runs Vision OCR,
    /// and adopts the higher-confidence orientation when valid.
    public static func reOCRVerticalStrip(
        image: CGImage,
        topLeftNormRect: CGRect,
        languages: [String] = ["en-US", "zh-Hans", "zh-Hant", "ja-JP"]
    ) -> VerticalRecoveryResult? {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW > 8, imgH > 8 else { return nil }

        let pad: CGFloat = 10
        let x0 = max(0, topLeftNormRect.minX * imgW - pad)
        let y0 = max(0, topLeftNormRect.minY * imgH - pad)
        let x1 = min(imgW, topLeftNormRect.maxX * imgW + pad)
        let y1 = min(imgH, topLeftNormRect.maxY * imgH + pad)
        let cropRect = CGRect(x: x0, y: y0, width: max(8, x1 - x0), height: max(8, y1 - y0)).integral
        guard let cropped = image.cropping(to: cropRect) else { return nil }

        var best: VerticalRecoveryResult? = nil
        // Test 90° CCW (text reading bottom-to-top -> -90°) and 270° CCW / 90° CW (text reading top-to-bottom -> +90°)
        for (rad, angleDeg) in [(CGFloat.pi / 2.0, -90.0), (-CGFloat.pi / 2.0, 90.0)] {
            guard let rotated = rotate90(cropped, radians: rad) else { continue }
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            req.automaticallyDetectsLanguage = true
            req.recognitionLanguages = languages
            try? VNImageRequestHandler(cgImage: rotated, options: [:]).perform([req])
            guard let results = req.results, !results.isEmpty else { continue }

            let candidates = results.compactMap { $0.topCandidates(1).first }
            let joined = candidates.map { $0.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !joined.isEmpty else { continue }
            let avgConf = candidates.map { Double($0.confidence) }.reduce(0, +) / Double(candidates.count)

            // Conservative CJK check: require higher confidence for CJK vertical strips to avoid hallucinations
            let hasCJK = joined.unicodeScalars.contains { isCJKScalar($0) }
            if hasCJK && avgConf < 0.55 { continue }

            if best == nil || avgConf > best!.confidence {
                best = VerticalRecoveryResult(text: joined, confidence: avgConf, angleDeg: angleDeg)
            }
        }

        // Stacked upright vertical letters fallback (e.g. "S\nT\nA\nG\nE" on photo rocket body)
        if best == nil || best!.confidence < 0.65 {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            req.automaticallyDetectsLanguage = false
            req.recognitionLanguages = ["en-US"]
            try? VNImageRequestHandler(cgImage: cropped, options: [:]).perform([req])
            if let results = req.results, results.count >= 3 {
                let ordered = results.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                let parts = ordered.compactMap { obs -> (str: String, conf: Double)? in
                    guard let c = obs.topCandidates(1).first else { return nil }
                    let s = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return s.isEmpty ? nil : (s, Double(c.confidence))
                }
                if parts.count >= 3,
                   parts.allSatisfy({ $0.str.count <= 2 && $0.str.unicodeScalars.allSatisfy { CharacterSet.uppercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0) } }) {
                    let joined = parts.map(\.str).joined()
                    let avgConf = parts.map(\.conf).reduce(0, +) / Double(parts.count)
                    if joined.count >= 3 && avgConf >= 0.45 && (best == nil || avgConf > best!.confidence) {
                        best = VerticalRecoveryResult(text: joined, confidence: avgConf, angleDeg: 0.0)
                    }
                }
            }
        }
        return best
    }

    private static func recoverMissingVerticalStrips(
        image: CGImage,
        buffer: RGBA8Buffer,
        existingSegments: [WordSegment],
        canvasSize: CGSize,
        startIndex: Int
    ) -> [WordSegment] {
        // Scan coarse grid using local horizontal surround contrast so textured/photo backgrounds
        // (e.g. rocket body in case07) still isolate narrow vertical text columns without noise.
        let w = buffer.width, h = buffer.height
        guard w >= 40, h >= 60 else { return [] }

        let cellSize = max(4, min(w, h) / 80)
        let gw = max(1, w / cellSize)
        let gh = max(1, h / cellSize)
        let pxPerPtX = Double(w) / max(1.0, Double(canvasSize.width))
        let surroundDx = max(8, Int((14.0 * pxPerPtX).rounded()))
        var gridInk = [Bool](repeating: false, count: gw * gh)
        let colorSampler = RegionColorSampler(image: image)

        for gy in 0..<gh {
            for gx in 0..<gw {
                let px = min(w - 1, gx * cellSize + cellSize / 2)
                let py = min(h - 1, gy * cellSize + cellSize / 2)
                let lx = max(0, px - surroundDx)
                let rx = min(w - 1, px + surroundDx)
                guard rx - lx >= 8 else { continue }
                let leftC = buffer.pixelRGB(x: lx, y: py)
                let rightC = buffer.pixelRGB(x: rx, y: py)
                let surroundDiff = max(abs(leftC.r - rightC.r), abs(leftC.g - rightC.g), abs(leftC.b - rightC.b))
                guard surroundDiff <= 42 else { continue }

                let c = buffer.pixelRGB(x: px, y: py)
                let midR = (leftC.r + rightC.r) / 2
                let midG = (leftC.g + rightC.g) / 2
                let midB = (leftC.b + rightC.b) / 2
                let delta = max(abs(c.r - midR), abs(c.g - midG), abs(c.b - midB))
                if delta >= 48 {
                    let nx = Double(px) / Double(w)
                    let ny = Double(py) / Double(h)
                    let covered = existingSegments.contains { $0.quad.boundingRect.insetBy(dx: -0.01, dy: -0.01).contains(CGPoint(x: nx, y: ny)) }
                    if !covered {
                        gridInk[gy * gw + gx] = true
                    }
                }
            }
        }

        // Connected components of uncovered ink cells
        var visited = [Bool](repeating: false, count: gw * gh)
        var recovered: [WordSegment] = []
        var nextIdx = startIndex

        for sy in 0..<gh {
            for sx in 0..<gw {
                let start = sy * gw + sx
                guard gridInk[start], !visited[start] else { continue }
                var queue = [(sx, sy)]
                visited[start] = true
                var minX = sx, maxX = sx, minY = sy, maxY = sy
                var head = 0
                while head < queue.count {
                    let (cx, cy) = queue[head]; head += 1
                    minX = min(minX, cx); maxX = max(maxX, cx)
                    minY = min(minY, cy); maxY = max(maxY, cy)
                    for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)] {
                        let nx = cx + dx, ny = cy + dy
                        if nx >= 0 && nx < gw && ny >= 0 && ny < gh {
                            let ni = ny * gw + nx
                            if gridInk[ni] && !visited[ni] {
                                visited[ni] = true
                                queue.append((nx, ny))
                            }
                        }
                    }
                }
                let compW = Double((maxX - minX + 1) * cellSize) / Double(w) * Double(canvasSize.width)
                let compH = Double((maxY - minY + 1) * cellSize) / Double(h) * Double(canvasSize.height)
                if compH > compW * 2.1 && compH >= 24.0 && compW >= 6.0 && compW <= 48.0 {
                    let normRect = CGRect(
                        x: Double(minX * cellSize) / Double(w),
                        y: Double(minY * cellSize) / Double(h),
                        width: Double((maxX - minX + 1) * cellSize) / Double(w),
                        height: Double((maxY - minY + 1) * cellSize) / Double(h)
                    )
                    if let rec = reOCRVerticalStrip(image: image, topLeftNormRect: normRect),
                       rec.confidence >= 0.55,
                       rec.text.count >= 3,
                       rec.text.allSatisfy({ $0.isLetter || $0.isNumber || " -%()".contains($0) }) {
                        let quad = Quad(topLeftRect: normRect)
                        let vRect = CGRect(
                            x: normRect.minX,
                            y: 1.0 - normRect.maxY,
                            width: normRect.width,
                            height: normRect.height
                        )
                        let colors = colorSampler?.sampleColors(visionRect: vRect)
                        recovered.append(WordSegment(
                            id: "s\(nextIdx)",
                            quad: quad,
                            text: rec.text,
                            confidence: rec.confidence,
                            fontPt: min(48.0, max(8.0, compW * 0.72)),
                            fgHex: colors?.fgHex ?? "#18181B",
                            bgHex: colors?.bgHex ?? "#FFFFFF",
                            isVertical: true,
                            angleDeg: rec.angleDeg,
                            isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(rec.text),
                            isStandaloneFormula: isStandaloneFormulaText(rec.text)
                        ))
                        nextIdx += 1
                    }
                }
            }
        }
        return recovered
    }

    private static func rotate90(_ image: CGImage, radians: CGFloat) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let outW = max(8, Int(h))
        let outH = max(8, Int(w))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH,
            bitsPerComponent: 8, bytesPerRow: outW * 4,
            space: space, bitmapInfo: info
        ) else { return nil }
        ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
        ctx.rotate(by: radians)
        ctx.draw(image, in: CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: - Helpers

    private static func makeWordSegment(
        id: String,
        run: [TokenSlice],
        rawStr: String,
        canvasSize: CGSize,
        isCurvedOrWordArt: Bool,
        wasSplitFromShortLine: Bool = false,
        buffer: RGBA8Buffer? = nil,
        colorSampler: RegionColorSampler? = nil
    ) -> WordSegment {
        let first = run[0]
        let last = run[run.count - 1]
        let sliceRange = first.range.lowerBound..<last.range.upperBound
        let text = String(rawStr[sliceRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        var quad = Quad.enclosing(run.map(\.quad), in: canvasSize)
        var avgFont = run.map(\.fontPt).reduce(0, +) / Double(run.count)
        let strokes = run.compactMap(\.strokePx)
        let avgStroke = strokes.isEmpty ? nil : (strokes.reduce(0, +) / Double(strokes.count))
        let avgSliceAngle = run.map(\.angleDeg).reduce(0, +) / Double(run.count)
        let avgConf = run.map(\.confidence).reduce(0, +) / Double(run.count)

        let rawQuadAngle = quad.angleDeg(in: canvasSize)
        let seedAngle = abs(rawQuadAngle) >= 2.0 ? rawQuadAngle : (abs(avgSliceAngle) >= 2.0 ? avgSliceAngle : rawQuadAngle)
        let trueW = quad.widthPt(in: canvasSize)
        let trueH = quad.heightPt(in: canvasSize)

        var resolvedAngle = (abs(seedAngle) >= 2.0 && trueW >= 8.0 && !isStandaloneFormulaText(text)) ? seedAngle : 0.0
        let vRect = CGRect(
            x: quad.boundingRect.minX,
            y: 1.0 - quad.boundingRect.maxY,
            width: quad.boundingRect.width,
            height: quad.boundingRect.height
        )

        if abs(seedAngle) < 60.0,
           trueW >= 8.0,
           !RegionBlockMerger.isNumericOrSymbolic(text),
           !isStandaloneFormulaText(text),
           ((abs(seedAngle) >= 2.0 && (trueW < 65.0 || text.count <= 7)) || wasSplitFromShortLine || (abs(seedAngle) < 2.0 && trueW < 65.0)) {
            let searchRadius = abs(seedAngle) < 2.0 ? 48.0 : 18.0
            if let ink = colorSampler?.estimateInkAngleDeg(
                visionRect: vRect,
                canvasSize: canvasSize,
                centerAngleDeg: seedAngle,
                searchRadiusDeg: searchRadius
            ) {
                if abs(ink.angleDeg) >= 2.0 && (abs(seedAngle) >= 2.0 || ink.heightReductionRatio <= 0.92) {
                    resolvedAngle = ink.angleDeg
                    // Dual-envelope + Radon refinement removes descender bias on short tilted words
                    if let dual = refineInkAngleDualEnvelope(
                        buffer: buffer,
                        visionRect: vRect,
                        canvasSize: canvasSize,
                        centerAngleDeg: resolvedAngle,
                        searchRadiusDeg: 6.0,
                        requireBeatsZero: false
                    ) {
                        resolvedAngle = dual
                    }
                } else if abs(seedAngle) < 2.0 {
                    // Shallow tilts (e.g. +4° Grove) can tie in single-envelope uMax count; check dual-envelope vs 0°
                    let probeCenter = abs(ink.angleDeg) >= 2.0 ? ink.angleDeg : 0.0
                    let probeRadius = abs(ink.angleDeg) >= 2.0 ? 6.0 : 12.0
                    if let dual = refineInkAngleDualEnvelope(
                        buffer: buffer,
                        visionRect: vRect,
                        canvasSize: canvasSize,
                        centerAngleDeg: probeCenter,
                        searchRadiusDeg: probeRadius,
                        requireBeatsZero: true
                    ), abs(dual) >= 2.0 {
                        resolvedAngle = dual
                    }
                }
            }
        }

        var fgHex = first.fgHex
        var bgHex = first.bgHex
        var resolvedText = text

        if abs(resolvedAngle) >= 2.0 {
            let oriented = buildOrientedQuadAndMetrics(
                from: quad,
                angleDeg: resolvedAngle,
                estimatedFontPt: avgFont,
                buffer: buffer,
                colorSampler: colorSampler,
                canvasSize: canvasSize
            )
            quad = oriented.quad
            avgFont = oriented.fontPt
            if let oColors = oriented.colors {
                fgHex = oColors.fgHex
                bgHex = oColors.bgHex
            }
            if abs(resolvedAngle) >= 3.0,
               abs(resolvedAngle) <= 60.0,
               (avgConf < 0.78 || resolvedText.count <= 8),
               let buffer,
               let deskewed = deskewedReOCR(
                   from: buffer,
                   quad: quad,
                   canvasSize: canvasSize,
                   originalText: resolvedText
               ) {
                resolvedText = deskewed
            }
            _ = trueH
        }

        return WordSegment(
            id: id,
            quad: quad,
            text: resolvedText,
            confidence: avgConf,
            fontPt: avgFont,
            fgHex: fgHex,
            bgHex: bgHex,
            strokePx: avgStroke,
            isBold: false,
            isVertical: false,
            angleDeg: abs(resolvedAngle) >= 2.0 ? resolvedAngle : 0.0,
            isCurvedOrWordArt: isCurvedOrWordArt,
            isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(resolvedText),
            isStandaloneFormula: isStandaloneFormulaText(resolvedText),
            containerID: nil,
            tableCell: nil
        )
    }

    private static func deskewedReOCR(
        from buffer: RGBA8Buffer,
        quad: Quad,
        canvasSize: CGSize,
        originalText: String
    ) -> String? {
        guard let patch = PatchRectifier.rectifyPatch(
            from: buffer,
            quad: quad,
            canvasSize: canvasSize,
            paddingPt: 6.0
        ), let rectifiedImg = patch.buffer.makeCGImage() else {
            return nil
        }

        // Upscale small 1x patches for reliable Vision OCR
        let ocrImage: CGImage
        if rectifiedImg.height < 48 {
            let scale = 2
            let uw = rectifiedImg.width * scale
            let uh = rectifiedImg.height * scale
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            if let ctx = CGContext(data: nil, width: uw, height: uh, bitsPerComponent: 8, bytesPerRow: uw * 4, space: space, bitmapInfo: info) {
                ctx.interpolationQuality = .high
                ctx.draw(rectifiedImg, in: CGRect(x: 0, y: 0, width: uw, height: uh))
                ocrImage = ctx.makeImage() ?? rectifiedImg
            } else {
                ocrImage = rectifiedImg
            }
        } else {
            ocrImage = rectifiedImg
        }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.recognitionLanguages = ["en-US", "zh-Hans"]
        try? VNImageRequestHandler(cgImage: ocrImage, options: [:]).perform([req])
        guard let top = req.results?.first?.topCandidates(1).first, top.confidence >= 0.65 else {
            return nil
        }
        let cleaned = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2 else { return nil }
        if !originalText.contains(" ") && cleaned.contains(" ") {
            return nil
        }
        return cleaned
    }

    private static func refineInkAngleDualEnvelope(
        buffer: RGBA8Buffer?,
        visionRect: CGRect,
        canvasSize: CGSize,
        centerAngleDeg: Double,
        searchRadiusDeg: Double = 6.0,
        requireBeatsZero: Bool = false
    ) -> Double? {
        guard let buffer, canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        let clamped = visionRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }

        let x0 = max(0, Int((Double(clamped.minX) * Double(buffer.width)).rounded(.down)) - 2)
        let y0 = max(0, Int(((1.0 - Double(clamped.maxY)) * Double(buffer.height)).rounded(.down)) - 2)
        let x1 = min(buffer.width, Int((Double(clamped.maxX) * Double(buffer.width)).rounded(.up)) + 2)
        let y1 = min(buffer.height, Int(((1.0 - Double(clamped.minY)) * Double(buffer.height)).rounded(.up)) + 2)
        guard x1 - x0 >= 6, y1 - y0 >= 6 else { return nil }

        // Estimate background from border pixels of the box
        var bgR = 0, bgG = 0, bgB = 0, bgN = 0
        for ix in x0..<x1 {
            for iy in [y0, y1 - 1] {
                let c = buffer.pixelRGB(x: ix, y: iy)
                bgR += c.r; bgG += c.g; bgB += c.b; bgN += 1
            }
        }
        guard bgN > 0 else { return nil }
        bgR /= bgN; bgG /= bgN; bgB /= bgN

        let ptPerPxX = Double(canvasSize.width) / Double(buffer.width)
        let ptPerPxY = Double(canvasSize.height) / Double(buffer.height)
        let cx = Double(x0 + x1) * 0.5
        let cy = Double(y0 + y1) * 0.5

        var pts: [(x: Double, y: Double)] = []
        pts.reserveCapacity((x1 - x0) * (y1 - y0) / 3)
        for iy in y0..<y1 {
            for ix in x0..<x1 {
                let c = buffer.pixelRGB(x: ix, y: iy)
                let delta = max(abs(c.r - bgR), abs(c.g - bgG), abs(c.b - bgB))
                if delta >= 42 {
                    pts.append(((Double(ix) - cx) * ptPerPxX, (Double(iy) - cy) * ptPerPxY))
                }
            }
        }
        guard pts.count >= 16 else { return nil }

        func maxInliers(_ values: [Double], tol: Double) -> (count: Int, spread: Double) {
            let s = values.sorted()
            var bestCount = 0
            var bestSpread = Double.infinity
            var r = 0
            for l in s.indices {
                while r < s.count && s[r] - s[l] <= tol { r += 1 }
                let cnt = r - l
                let sp = s[r - 1] - s[l]
                if cnt > bestCount || (cnt == bestCount && sp < bestSpread) {
                    bestCount = cnt
                    bestSpread = sp
                }
            }
            return (bestCount, bestSpread)
        }

        func evalAngle(_ deg: Double) -> (score: Double, spread: Double)? {
            let rad = deg * .pi / 180.0
            let cosA = cos(rad), sinA = sin(rad)
            var cols: [Int: (uMin: Double, uMax: Double)] = [:]
            var minU = Double.infinity
            var maxU = -Double.infinity
            for p in pts {
                let v = p.x * cosA + p.y * sinA
                let u = -p.x * sinA + p.y * cosA
                if u < minU { minU = u }
                if u > maxU { maxU = u }
                let bin = Int(floor(v))
                if var cur = cols[bin] {
                    if u < cur.uMin { cur.uMin = u }
                    if u > cur.uMax { cur.uMax = u }
                    cols[bin] = cur
                } else {
                    cols[bin] = (u, u)
                }
            }
            guard cols.count >= 6 else { return nil }
            let bot = maxInliers(cols.values.map(\.uMax), tol: 0.75)
            let botRatio = Double(bot.count) / Double(cols.count)
            let caliperH = maxU - minU
            return (botRatio, bot.spread + caliperH * 0.25)
        }

        var bestAngle = centerAngleDeg
        var bestScore = -Double.infinity
        var bestSpread = Double.infinity

        let steps = Int(((searchRadiusDeg * 2.0) / 0.2).rounded())
        for sIdx in 0...steps {
            let deg = (centerAngleDeg - searchRadiusDeg) + Double(sIdx) * 0.2
            if let res = evalAngle(deg) {
                if res.score > bestScore + 1e-6 || (abs(res.score - bestScore) <= 1e-6 && res.spread < bestSpread) {
                    bestScore = res.score
                    bestSpread = res.spread
                    bestAngle = (deg * 10.0).rounded() / 10.0
                }
            }
        }
        guard bestScore > 0 else { return nil }
        if requireBeatsZero, let zero = evalAngle(0.0) {
            if bestScore > zero.score * 1.02 {
                return bestAngle
            }
            return nil
        }
        return bestAngle
    }

    private static func buildOrientedQuadAndMetrics(
        from quad: Quad,
        angleDeg: Double,
        estimatedFontPt: Double,
        buffer: RGBA8Buffer?,
        colorSampler: RegionColorSampler?,
        canvasSize: CGSize
    ) -> (quad: Quad, fontPt: Double, colors: (bgHex: String, fgHex: String)?) {
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))
        let rawQuadAngle = quad.angleDeg(in: canvasSize)
        let rawW = quad.widthPt(in: canvasSize)
        let rawH = quad.heightPt(in: canvasSize)
        let rad = angleDeg * .pi / 180.0
        let ux = cos(rad), uy = sin(rad)
        let vx = -sin(rad), vy = cos(rad)

        var outQuad: Quad? = nil
        var tightHPt = min(rawH, max(8.0, estimatedFontPt / 0.72))

        // If Vision's quad is already oriented near angleDeg, preserve its tight width/height and rotate cleanly.
        if abs(rawQuadAngle) >= 2.0 && abs(rawQuadAngle - angleDeg) <= 6.0 && rawH <= max(10.0, estimatedFontPt / 0.72) * 1.28 {
            let centerPt = CGPoint(x: Double(quad.center.x) * cw, y: Double(quad.center.y) * ch)
            tightHPt = rawH
            outQuad = orientedQuadAround(centerPt: centerPt, widthPt: rawW, heightPt: rawH, ux: ux, uy: uy, vx: vx, vy: vy, cw: cw, ch: ch)
        } else if let buffer {
            // Measure tight ink extent along (ux, uy) and perpendicular (vx, vy) inside quad's bounding box
            let br = quad.boundingRect
            let x0 = max(0, Int(floor(Double(br.minX) * Double(buffer.width))))
            let y0 = max(0, Int(floor(Double(br.minY) * Double(buffer.height))))
            let x1 = min(buffer.width - 1, Int(ceil(Double(br.maxX) * Double(buffer.width))) - 1)
            let y1 = min(buffer.height - 1, Int(ceil(Double(br.maxY) * Double(buffer.height))) - 1)
            if x1 > x0 + 2 && y1 > y0 + 2 {
                var bgR = 0, bgG = 0, bgB = 0, bgN = 0
                for ix in x0...x1 {
                    for iy in [y0, y1] {
                        let c = buffer.pixelRGB(x: ix, y: iy)
                        bgR += c.r; bgG += c.g; bgB += c.b; bgN += 1
                    }
                }
                if bgN > 0 {
                    bgR /= bgN; bgG /= bgN; bgB /= bgN
                    let ptPerPxX = cw / Double(buffer.width)
                    let ptPerPxY = ch / Double(buffer.height)
                    var pts: [(u: Double, v: Double)] = []
                    pts.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1) / 3)
                    for iy in y0...y1 {
                        for ix in x0...x1 {
                            let c = buffer.pixelRGB(x: ix, y: iy)
                            let delta = max(abs(c.r - bgR), abs(c.g - bgG), abs(c.b - bgB))
                            if delta >= 42 {
                                let px = (Double(ix) + 0.5) * ptPerPxX
                                let py = (Double(iy) + 0.5) * ptPerPxY
                                pts.append((px * ux + py * uy, px * vx + py * vy))
                            }
                        }
                    }
                    if pts.count >= 14 {
                        // Cluster dense v-bins (1 pt bins) to reject stray axis-line pixels at box edges
                        var vHist: [Int: Int] = [:]
                        for p in pts { vHist[Int(floor(p.v)), default: 0] += 1 }
                        if let peakBin = vHist.max(by: { $0.value < $1.value })?.key,
                           let peakCount = vHist[peakBin], peakCount >= 2 {
                            var loBin = peakBin
                            while vHist[loBin - 1, default: 0] >= max(1, peakCount / 6) { loBin -= 1 }
                            var hiBin = peakBin
                            while vHist[hiBin + 1, default: 0] >= max(1, peakCount / 6) { hiBin += 1 }
                            let minV = Double(loBin) - 1.5
                            let maxV = Double(hiBin + 1) + 1.5
                            let coreUs = pts.filter { $0.v >= Double(loBin) && $0.v <= Double(hiBin + 1) }.map(\.u).sorted()
                            if coreUs.count >= 8 {
                                let minU = coreUs.first! - 1.5
                                let maxU = coreUs.last! + 1.5
                                let candW = maxU - minU
                                let candH = maxV - minV
                                if candW >= 8.0 && candH >= 8.0 && candH <= Double(br.height) * ch * 1.15 {
                                    tightHPt = candH
                                    func toNorm(_ u: Double, _ v: Double) -> CGPoint {
                                        CGPoint(x: max(0, min(1, (u * ux + v * vx) / cw)),
                                                y: max(0, min(1, (u * uy + v * vy) / ch)))
                                    }
                                    outQuad = Quad(
                                        tl: toNorm(minU, minV),
                                        tr: toNorm(maxU, minV),
                                        bl: toNorm(minU, maxV),
                                        br: toNorm(maxU, maxV)
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        let finalQuad: Quad
        if let outQuad {
            finalQuad = outQuad
        } else {
            let centerPt = CGPoint(x: Double(quad.center.x) * cw, y: Double(quad.center.y) * ch)
            let boxW = Double(quad.boundingRect.width) * cw
            let estW = abs(rawQuadAngle) < 2.0
                ? max(8.0, (boxW - tightHPt * abs(sin(rad))) / max(0.45, abs(cos(rad))))
                : rawW
            finalQuad = orientedQuadAround(centerPt: centerPt, widthPt: estW, heightPt: tightHPt, ux: ux, uy: uy, vx: vx, vy: vy, cw: cw, ch: ch)
        }

        let fontPt = min(48.0, max(8.0, tightHPt * 0.72))
        let colors = colorSampler?.sampleOrientedColors(
            tl: CGPoint(x: finalQuad.tl.x, y: 1.0 - finalQuad.tl.y),
            tr: CGPoint(x: finalQuad.tr.x, y: 1.0 - finalQuad.tr.y),
            bl: CGPoint(x: finalQuad.bl.x, y: 1.0 - finalQuad.bl.y),
            br: CGPoint(x: finalQuad.br.x, y: 1.0 - finalQuad.br.y)
        )
        return (finalQuad, fontPt, colors)
    }

    private static func orientedQuadAround(
        centerPt: CGPoint,
        widthPt: Double,
        heightPt: Double,
        ux: Double,
        uy: Double,
        vx: Double,
        vy: Double,
        cw: Double,
        ch: Double
    ) -> Quad {
        let hw = max(4.0, widthPt * 0.5)
        let hh = max(4.0, heightPt * 0.5)
        func pt(_ su: Double, _ sv: Double) -> CGPoint {
            let x = Double(centerPt.x) + su * ux + sv * vx
            let y = Double(centerPt.y) + su * uy + sv * vy
            return CGPoint(x: max(0, min(1, x / cw)), y: max(0, min(1, y / ch)))
        }
        return Quad(tl: pt(-hw, -hh), tr: pt(hw, -hh), bl: pt(-hw, hh), br: pt(hw, hh))
    }

    private static func assignBoldnessFlags(_ segments: [WordSegment], canvasSize: CGSize) -> [WordSegment] {
        guard !segments.isEmpty else { return [] }
        let norms: [Double] = segments.compactMap { seg in
            guard !seg.isVertical,
                  !RegionBlockMerger.isNumericOrSymbolic(seg.text),
                  let stroke = seg.strokePx,
                  seg.fontPt >= 6.0 else { return nil }
            return stroke / seg.fontPt
        }.sorted()

        guard !norms.isEmpty else { return segments }
        let baseline = norms[Int(Double(norms.count - 1) * 0.40)]
        guard baseline > 0 else { return segments }

        return segments.map { seg in
            var s = seg
            if !s.isVertical,
               !RegionBlockMerger.isNumericOrSymbolic(s.text),
               let stroke = s.strokePx,
               s.fontPt >= 6.0 {
                let norm = stroke / s.fontPt
                s.isBold = norm >= baseline * 1.26
            }
            _ = canvasSize
            return s
        }
    }

    public static func isStandaloneFormulaText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if RegionBlockMerger.isPureMathOrNumeric(trimmed) && !RegionBlockMerger.isNumericOrSymbolic(trimmed) {
            return true
        }
        if RegionBlockMerger.isFormulaOrFractionLine(trimmed) {
            let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count
            if wordCount <= 5 { return true }
        }
        return false
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        return (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
            || (0x3040...0x30FF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value)
    }
}
