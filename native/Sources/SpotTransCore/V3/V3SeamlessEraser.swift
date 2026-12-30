import CoreGraphics
import Foundation

/// Polarity-agnostic 2D linear gradient plane glyph eraser (Mode B).
/// Replaces only text strokes & antialiased fringes with the fitted background plane,
/// leaving gradients, bright map gridlines, and vivid chart/map lines untouched.
public enum V3SeamlessEraser {
    public static func makeGradientErasePatch(
        in image: CGImage,
        canvasRect: CGRect,
        canvasSize: CGSize,
        plane: Plane2D,
        inkHint: V3RGB? = nil,
        obstacleMask: V3RegionMask? = nil
    ) -> CGImage? {
        guard let result = makeGradientErasePatchWithStats(
            in: image,
            canvasRect: canvasRect,
            canvasSize: canvasSize,
            plane: plane,
            inkHint: inkHint,
            obstacleMask: obstacleMask
        ) else {
            return nil
        }
        return result.image
    }

    public static func makeGradientErasePatchWithStats(
        in image: CGImage,
        canvasRect: CGRect,
        canvasSize: CGSize,
        plane: Plane2D,
        inkHint: V3RGB? = nil,
        obstacleMask: V3RegionMask? = nil
    ) -> (image: CGImage, residualEdgeScore: Double)? {
        guard canvasSize.width > 1, canvasSize.height > 1 else { return nil }
        let sx = Double(image.width) / Double(canvasSize.width)
        let sy = Double(image.height) / Double(canvasSize.height)
        let imgBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)

        let pxRect = CGRect(
            x: max(0, floor(Double(canvasRect.minX) * sx)),
            y: max(0, floor(Double(canvasRect.minY) * sy)),
            width: min(Double(image.width), ceil(Double(canvasRect.width) * sx)),
            height: min(Double(image.height), ceil(Double(canvasRect.height) * sy))
        ).intersection(imgBounds).integral
        let w = Int(pxRect.width), h = Int(pxRect.height)
        guard w >= 2, h >= 2, let cropped = image.cropping(to: pxRect) else { return nil }

        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: info
            ) else { return false }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        // Estimate true ink color from top-contrast pixels inside pxRect
        var samples: [(d: Double, r: Double, g: Double, b: Double)] = []
        samples.reserveCapacity(w * h / 4)
        for y in 0..<h {
            let ptY = (Double(pxRect.minY) + Double(y) + 0.5) / sy
            for x in 0..<w {
                let ptX = (Double(pxRect.minX) + Double(x) + 0.5) / sx
                let bg = plane.sample(x: ptX, y: ptY)
                let p = (y * w + x) * 4
                let r = Double(buf[p]), g = Double(buf[p + 1]), b = Double(buf[p + 2])
                let d = hypot(r - Double(bg.r), hypot(g - Double(bg.g), b - Double(bg.b)))
                if d >= 24.0 {
                    samples.append((d, r, g, b))
                }
            }
        }
        let inkC: (r: Double, g: Double, b: Double)
        if samples.count >= 6 {
            samples.sort { $0.d > $1.d }
            let top = Array(samples.prefix(max(6, samples.count / 10)))
            let rs = top.map(\.r).sorted(), gs = top.map(\.g).sorted(), bs = top.map(\.b).sorted()
            let m = top.count / 2
            inkC = (rs[m], gs[m], bs[m])
        } else if let inkHint {
            inkC = (Double(inkHint.r), Double(inkHint.g), Double(inkHint.b))
        } else {
            return nil
        }

        var isInk = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let ptY = (Double(pxRect.minY) + Double(y) + 0.5) / sy
            for x in 0..<w {
                let ptX = (Double(pxRect.minX) + Double(x) + 0.5) / sx
                let bg = plane.sample(x: ptX, y: ptY)
                let pr = Double(bg.r), pg = Double(bg.g), pb = Double(bg.b)
                let p = (y * w + x) * 4
                let r = Double(buf[p]), g = Double(buf[p + 1]), b = Double(buf[p + 2])
                let dr = inkC.r - pr, dg = inkC.g - pg, db = inkC.b - pb
                let denom = dr * dr + dg * dg + db * db
                guard denom > 25.0 else { continue }
                let alpha = ((r - pr) * dr + (g - pg) * dg + (b - pb) * db) / denom
                if alpha >= 0.14 {
                    isInk[y * w + x] = true
                }
            }
        }

        // Dilate 2 px to swallow antialiased fringes cleanly, while strictly skipping obstacleMask pixels
        var mask = isInk
        for _ in 0..<2 {
            let prev = mask
            for y in 0..<h {
                for x in 0..<w where !prev[y * w + x] {
                    if (x > 0 && prev[y * w + x - 1])
                        || (x + 1 < w && prev[y * w + x + 1])
                        || (y > 0 && prev[(y - 1) * w + x])
                        || (y + 1 < h && prev[(y + 1) * w + x]) {
                        mask[y * w + x] = true
                    }
                }
            }
        }
        if let obs = obstacleMask {
            for y in 0..<h {
                let ptY = (Double(pxRect.minY) + Double(y) + 0.5) / sy
                let my = min(obs.height - 1, max(0, Int(ptY * obs.scaleY)))
                let row = my * obs.width
                for x in 0..<w where mask[y * w + x] {
                    let ptX = (Double(pxRect.minX) + Double(x) + 0.5) / sx
                    let mx = min(obs.width - 1, max(0, Int(ptX * obs.scaleX)))
                    if obs.data[row + mx] != 0 {
                        mask[y * w + x] = false
                    }
                }
            }
        }

        // Compose simulated result buffer to measure post-erasure residual edge strength (Spec S7 self-check)
        var sim = buf
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let ptY = (Double(pxRect.minY) + Double(y) + 0.5) / sy
            for x in 0..<w where mask[y * w + x] {
                let ptX = (Double(pxRect.minX) + Double(x) + 0.5) / sx
                let bg = plane.sample(x: ptX, y: ptY)
                let p = (y * w + x) * 4
                out[p] = bg.r; out[p + 1] = bg.g; out[p + 2] = bg.b; out[p + 3] = 255
                sim[p] = bg.r; sim[p + 1] = bg.g; sim[p + 2] = bg.b
            }
        }

        var edgeSum = 0.0
        var edgeCount = 0
        var perpSum = 0.0
        var perpCount = 0
        if w >= 4 && h >= 4 {
            for y in 1..<(h - 1) {
                let ptY = (Double(pxRect.minY) + Double(y) + 0.5) / sy
                for x in 1..<(w - 1) {
                    let ptX = (Double(pxRect.minX) + Double(x) + 0.5) / sx
                    let bg = plane.sample(x: ptX, y: ptY)
                    let p = (y * w + x) * 4
                    let origR = Double(buf[p]), origG = Double(buf[p + 1]), origB = Double(buf[p + 2])
                    let dr = inkC.r - Double(bg.r), dg = inkC.g - Double(bg.g), db = inkC.b - Double(bg.b)
                    let denom = dr * dr + dg * dg + db * db
                    if denom > 25.0 {
                        let vx = origR - Double(bg.r), vy = origG - Double(bg.g), vz = origB - Double(bg.b)
                        let t = max(0.0, min(1.0, (vx * dr + vy * dg + vz * db) / denom))
                        let px = vx - t * dr, py = vy - t * dg, pz = vz - t * db
                        let perp = sqrt(px * px + py * py + pz * pz) / 1.732
                        perpSum += perp
                        perpCount += 1
                    }
                    if mask[y * w + x] {
                        let l = (y * w + x - 1) * 4
                        let r = (y * w + x + 1) * 4
                        let u = ((y - 1) * w + x) * 4
                        let d = ((y + 1) * w + x) * 4
                        let gx = abs(Double(sim[r]) - Double(sim[l])) + abs(Double(sim[r + 1]) - Double(sim[l + 1])) + abs(Double(sim[r + 2]) - Double(sim[l + 2]))
                        let gy = abs(Double(sim[d]) - Double(sim[u])) + abs(Double(sim[d + 1]) - Double(sim[u + 1])) + abs(Double(sim[d + 2]) - Double(sim[u + 2]))
                        edgeSum += (gx + gy) / 6.0
                        edgeCount += 1
                    }
                }
            }
        }
        let edgeScore = edgeCount > 0 ? (edgeSum / Double(edgeCount)) : 0.0
        let perpScore = perpCount > 0 ? (perpSum / Double(perpCount)) : 0.0
        let residualScore = max(edgeScore, perpScore)

        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            return nil
        }
        return (cg, residualScore)
    }
}
