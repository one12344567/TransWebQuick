import CoreGraphics
import Foundation

/// S2a Container Detection: builds a deterministic container hierarchy
/// (page -> split panels/banners -> tables & cells -> columns/cards)
/// and assigns each observed line to its smallest enclosing container.
public enum V3ContainerDetector {
    public static func detectContainers(
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        lines: [V3ObservedLine],
        documentAnalysis: DocumentStructureAnalysis
    ) -> (containers: [V3Container], lineToContainer: [String: String]) {
        let pageRect = CGRect(origin: .zero, size: canvasSize)
        let pageBg = estimateRegionBg(buffer: buffer, rectPt: pageRect, canvasSize: canvasSize)
        var containers: [V3Container] = [
            V3Container(id: "page", parentID: nil, kind: .page, boundsPt: pageRect, estimatedBg: pageBg)
        ]

        // 1. Detect major horizontal or vertical background-color split panels (e.g. light docs + dark terminal)
        let panels = detectSplitPanels(buffer: buffer, canvasSize: canvasSize, parentID: "page", parentBg: pageBg)
        containers.append(contentsOf: panels)

        // 2. Add table & tableCell containers from DocumentStructureVoter
        let tableHints = documentAnalysis.hints.filter { $0.kind == .table }
        let cellHints = documentAnalysis.hints.filter { $0.kind == .tableCell }
        let alignmentMap = Dictionary(uniqueKeysWithValues: documentAnalysis.tableAlignments.map { ($0.tableID, $0) })

        for (idx, th) in tableHints.enumerated() {
            let tRect = th.quad.boundingRectPt(in: canvasSize)
            let parentID = smallestContaining(rect: tRect, in: containers, excludingKinds: [.table, .tableCell]) ?? "page"
            let tBg = estimateRegionBg(buffer: buffer, rectPt: tRect, canvasSize: canvasSize)
            let tid = "tbl_\(idx + 1)"
            containers.append(V3Container(id: tid, parentID: parentID, kind: .table, boundsPt: tRect, estimatedBg: tBg))
        }

        // Compute row Y bands per table so each tableCell spans its full column & row interior
        var tableRowYBounds: [String: [Int: (minY: Double, maxY: Double)]] = [:]
        for ch in cellHints {
            guard let tc = ch.tableCoord else { continue }
            let r = ch.quad.boundingRectPt(in: canvasSize)
            var rowMap = tableRowYBounds[tc.tableID] ?? [:]
            if let cur = rowMap[tc.row] {
                rowMap[tc.row] = (min(cur.minY, Double(r.minY)), max(cur.maxY, Double(r.maxY)))
            } else {
                rowMap[tc.row] = (Double(r.minY), Double(r.maxY))
            }
            tableRowYBounds[tc.tableID] = rowMap
        }

        for (idx, ch) in cellHints.enumerated() {
            var cRect = ch.quad.boundingRectPt(in: canvasSize)
            let parentTableObj = containers.first { $0.kind == .table && $0.boundsPt.intersects(cRect) }
            let parentTable = parentTableObj?.id ?? "page"
            if let tc = ch.tableCoord,
               let align = alignmentMap[tc.tableID],
               tc.col < align.columnIntervalsNormX.count {
                let colInterval = align.columnIntervalsNormX[tc.col]
                let cx0 = colInterval.lowerBound * Double(canvasSize.width) + 2.0
                let cx1 = colInterval.upperBound * Double(canvasSize.width) - 2.0
                if cx1 > cx0 + 4.0 {
                    cRect = CGRect(x: cx0, y: Double(cRect.minY), width: cx1 - cx0, height: Double(cRect.height))
                }
                if let rowMap = tableRowYBounds[tc.tableID] {
                    let sortedRows = rowMap.keys.sorted()
                    if let rPos = sortedRows.firstIndex(of: tc.row) {
                        let cur = rowMap[tc.row]!
                        let topY: Double = rPos > 0
                            ? (rowMap[sortedRows[rPos - 1]]!.maxY + cur.minY) * 0.5 + 1.5
                            : max(Double(parentTableObj?.boundsPt.minY ?? 0), cur.minY - 4.0)
                        let botY: Double = rPos + 1 < sortedRows.count
                            ? (cur.maxY + rowMap[sortedRows[rPos + 1]]!.minY) * 0.5 - 1.5
                            : min(Double(parentTableObj?.boundsPt.maxY ?? canvasSize.height), cur.maxY + 4.0)
                        if botY > topY + 6.0 {
                            cRect = CGRect(x: Double(cRect.minX), y: topY, width: Double(cRect.width), height: botY - topY)
                        }
                    }
                }
            }
            let cBg = estimateRegionBg(buffer: buffer, rectPt: cRect, canvasSize: canvasSize)
            containers.append(V3Container(id: "cell_\(idx + 1)", parentID: parentTable, kind: .tableCell, boundsPt: cRect, estimatedBg: cBg))
        }

        // 3. Detect distinct colored UI pills/buttons (.bubble) and closed-border boxes (.card)
        let subContainers = detectSubCardsAndPills(
            buffer: buffer,
            canvasSize: canvasSize,
            lines: lines,
            existingContainers: containers
        )
        containers.append(contentsOf: subContainers)

        // 4. Assign each line to its smallest enclosing container
        var lineToContainer: [String: String] = [:]
        for line in lines {
            let r = line.quad.boundingRectPt(in: canvasSize)
            let cid = smallestContaining(rect: r, in: containers, excludingKinds: []) ?? "page"
            lineToContainer[line.id] = cid
        }

        return (containers, lineToContainer)
    }

    private static func smallestContaining(
        rect: CGRect,
        in containers: [V3Container],
        excludingKinds: Set<V3Container.Kind>
    ) -> String? {
        let mid = CGPoint(x: rect.midX, y: rect.midY)
        let candidates = containers.filter { c in
            !excludingKinds.contains(c.kind) && c.boundsPt.insetBy(dx: -2, dy: -2).contains(mid)
        }
        return candidates.min(by: { ($0.boundsPt.width * $0.boundsPt.height) < ($1.boundsPt.width * $1.boundsPt.height) })?.id
    }

    private static func detectSplitPanels(
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        parentID: String,
        parentBg: V3RGB
    ) -> [V3Container] {
        let cw = Double(canvasSize.width)
        let ch = Double(canvasSize.height)
        guard cw >= 120, ch >= 80 else { return [] }

        var results: [V3Container] = []
        var mainRect = CGRect(x: 0, y: 0, width: cw, height: ch)

        // 1. Check horizontal top bar / banner split first (e.g. case11 topbar, case05 banner)
        let rows = 16
        var rowLabs: [V3Lab] = []
        for r in 0..<rows {
            let y0 = Double(r) / Double(rows) * ch
            let y1 = Double(r + 1) / Double(rows) * ch
            let rgb = estimateRegionBg(buffer: buffer, rectPt: CGRect(x: 0, y: y0, width: cw, height: y1 - y0), canvasSize: canvasSize)
            rowLabs.append(rgb.toLab())
        }
        var splitRows: [Int] = []
        for r in 1..<rows {
            if rowLabs[r].deltaE(to: rowLabs[r - 1]) >= 15.0 {
                splitRows.append(r)
            }
        }
        if let firstSplit = splitRows.first, splitRows.count <= 2 && firstSplit <= 4 {
            let splitY = Double(firstSplit) / Double(rows) * ch
            let topRect = CGRect(x: 0, y: 0, width: cw, height: splitY)
            let botRect = CGRect(x: 0, y: splitY, width: cw, height: ch - splitY)
            let topBg = estimateRegionBg(buffer: buffer, rectPt: topRect, canvasSize: canvasSize)
            let botBg = estimateRegionBg(buffer: buffer, rectPt: botRect, canvasSize: canvasSize)
            if topBg.toLab().deltaE(to: botBg.toLab()) >= 12.0 {
                results.append(V3Container(id: "panel_T", parentID: parentID, kind: .panel, boundsPt: topRect, estimatedBg: topBg))
                mainRect = botRect
            }
        }

        // 2. Inside remaining mainRect, check vertical left/right split panels (e.g. left doc + right terminal)
        let cols = 16
        var colLabs: [V3Lab] = []
        for c in 0..<cols {
            let x0 = Double(c) / Double(cols) * cw
            let x1 = Double(c + 1) / Double(cols) * cw
            let rgb = estimateRegionBg(buffer: buffer, rectPt: CGRect(x: x0, y: Double(mainRect.minY), width: x1 - x0, height: Double(mainRect.height)), canvasSize: canvasSize)
            colLabs.append(rgb.toLab())
        }
        var splitCols: [Int] = []
        for c in 1..<cols {
            if colLabs[c].deltaE(to: colLabs[c - 1]) >= 18.0 {
                splitCols.append(c)
            }
        }
        if splitCols.count == 1 {
            let splitX = Double(splitCols[0]) / Double(cols) * cw
            let leftRect = CGRect(x: 0, y: Double(mainRect.minY), width: splitX, height: Double(mainRect.height))
            let rightRect = CGRect(x: splitX, y: Double(mainRect.minY), width: cw - splitX, height: Double(mainRect.height))
            let leftBg = estimateRegionBg(buffer: buffer, rectPt: leftRect, canvasSize: canvasSize)
            let rightBg = estimateRegionBg(buffer: buffer, rectPt: rightRect, canvasSize: canvasSize)
            if leftBg.toLab().deltaE(to: rightBg.toLab()) >= 15.0 {
                results.append(V3Container(id: "panel_L", parentID: parentID, kind: .panel, boundsPt: leftRect, estimatedBg: leftBg))
                results.append(V3Container(id: "panel_R", parentID: parentID, kind: .panel, boundsPt: rightRect, estimatedBg: rightBg))
                return results
            }
        }

        if results.count == 1 {
            let botBg = estimateRegionBg(buffer: buffer, rectPt: mainRect, canvasSize: canvasSize)
            results.append(V3Container(id: "panel_B", parentID: parentID, kind: .panel, boundsPt: mainRect, estimatedBg: botBg))
        }
        _ = parentBg
        return results
    }

    public static func estimateRegionBg(
        buffer: RGBA8Buffer,
        rectPt: CGRect,
        canvasSize: CGSize
    ) -> V3RGB {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(rectPt.minX) * sx)))
        let y0 = max(0, Int(floor(Double(rectPt.minY) * sy)))
        let x1 = min(buffer.width - 1, Int(ceil(Double(rectPt.maxX) * sx)) - 1)
        let y1 = min(buffer.height - 1, Int(ceil(Double(rectPt.maxY) * sy)) - 1)
        guard x1 >= x0, y1 >= y0 else { return V3RGB(r: 255, g: 255, b: 255) }

        let stepX = max(1, (x1 - x0) / 32)
        let stepY = max(1, (y1 - y0) / 32)
        var hist: [Int: (r: Int, g: Int, b: Int, count: Int)] = [:]
        var y = y0
        while y <= y1 {
            var x = x0
            while x <= x1 {
                let c = buffer.pixelRGB(x: x, y: y)
                let key = ((c.r >> 4) << 8) | ((c.g >> 4) << 4) | (c.b >> 4)
                let cur = hist[key] ?? (0, 0, 0, 0)
                hist[key] = (cur.r + c.r, cur.g + c.g, cur.b + c.b, cur.count + 1)
                x += stepX
            }
            y += stepY
        }
        guard let top = hist.max(by: {
            if $0.value.count != $1.value.count { return $0.value.count < $1.value.count }
            return $0.key > $1.key
        })?.value, top.count > 0 else {
            return V3RGB(r: 255, g: 255, b: 255)
        }
        return V3RGB(
            r: UInt8(top.r / top.count),
            g: UInt8(top.g / top.count),
            b: UInt8(top.b / top.count)
        )
    }

    // MARK: - Colored Pills (.bubble) & Closed-Border Node Boxes (.card)

    private static func detectSubCardsAndPills(
        buffer: RGBA8Buffer,
        canvasSize: CGSize,
        lines: [V3ObservedLine],
        existingContainers: [V3Container]
    ) -> [V3Container] {
        let cw = Double(canvasSize.width)
        let ch = Double(canvasSize.height)
        let sx = Double(buffer.width) / max(1.0, cw)
        let sy = Double(buffer.height) / max(1.0, ch)
        var out: [V3Container] = []
        var pillCounter = 1
        var boxCounter = 1

        func alreadyInSmallContainer(_ r: CGRect) -> Bool {
            let mid = CGPoint(x: r.midX, y: r.midY)
            return existingContainers.contains {
                ($0.kind == .tableCell || $0.kind == .bubble || $0.kind == .card)
                    && $0.boundsPt.contains(mid)
            } || out.contains { $0.boundsPt.contains(mid) }
        }

        for line in lines {
            guard !line.isVertical, abs(line.quad.angleDeg(in: canvasSize)) < 2.0 else { continue }
            let lr = line.quad.boundingRectPt(in: canvasSize)
            guard Double(lr.width) <= cw * 0.42, Double(lr.height) <= 44.0 else { continue }
            if alreadyInSmallContainer(lr) { continue }

            let parentID = smallestContaining(rect: lr, in: existingContainers, excludingKinds: [.tableCell]) ?? "page"
            let parent = existingContainers.first { $0.id == parentID }
            let parentBg = parent?.estimatedBg ?? V3RGB(r: 255, g: 255, b: 255)
            let parentLab = parentBg.toLab()

            // Sample tight background immediately around the text box
            let tightRing = lr.insetBy(dx: -2.0, dy: -2.0).intersection(CGRect(origin: .zero, size: canvasSize))
            let wordBg = estimateRegionBg(buffer: buffer, rectPt: tightRing, canvasSize: canvasSize)
            let wordLab = wordBg.toLab()

            // 1. Distinct colored pill / button / badge (.bubble)
            if line.words.count <= 5 && wordLab.deltaE(to: parentLab) >= 10.0 {
                let midYpx = min(buffer.height - 1, max(0, Int(Double(lr.midY) * sy)))
                let startXpx = min(buffer.width - 1, max(0, Int(Double(lr.minX) * sx)))
                let endXpx = min(buffer.width - 1, max(0, Int(Double(lr.maxX) * sx)))
                let maxExpandX = Int(36.0 * sx)
                let maxExpandY = Int(20.0 * sy)

                var lx = startXpx
                while lx > max(0, startXpx - maxExpandX) {
                    let c = buffer.pixelRGB(x: lx - 1, y: midYpx)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: wordLab) > 8.0 { break }
                    lx -= 1
                }
                var rx = endXpx
                while rx < min(buffer.width - 1, endXpx + maxExpandX) {
                    let c = buffer.pixelRGB(x: rx + 1, y: midYpx)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: wordLab) > 8.0 { break }
                    rx += 1
                }

                let checkX = min(buffer.width - 1, max(0, lx + 2))
                var ty = min(buffer.height - 1, max(0, Int(Double(lr.minY) * sy)))
                while ty > max(0, Int(Double(lr.minY) * sy) - maxExpandY) {
                    let c = buffer.pixelRGB(x: checkX, y: ty - 1)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: wordLab) > 8.0 { break }
                    ty -= 1
                }
                var by = min(buffer.height - 1, max(0, Int(Double(lr.maxY) * sy)))
                while by < min(buffer.height - 1, Int(Double(lr.maxY) * sy) + maxExpandY) {
                    let c = buffer.pixelRGB(x: checkX, y: by + 1)
                    let lab = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab()
                    if lab.deltaE(to: wordLab) > 8.0 { break }
                    by += 1
                }

                let pillRect = CGRect(
                    x: Double(lx) / sx,
                    y: Double(ty) / sy,
                    width: Double(rx - lx + 1) / sx,
                    height: Double(by - ty + 1) / sy
                )
                if Double(pillRect.width) <= cw * 0.45
                    && Double(pillRect.height) <= Double(lr.height) * 2.8
                    && Double(pillRect.width) >= Double(lr.width) {
                    out.append(V3Container(
                        id: "pill_\(pillCounter)",
                        parentID: parentID,
                        kind: .bubble,
                        boundsPt: pillRect,
                        estimatedBg: wordBg
                    ))
                    pillCounter += 1
                    continue
                }
            }

            // 2. Closed-border box / flowchart node (.card)
            if let boxRect = findClosedBorderBox(
                buffer: buffer,
                lineRectPt: lr,
                interiorBg: wordBg,
                canvasSize: canvasSize
            ), Double(boxRect.width) <= cw * 0.48, Double(boxRect.height) <= ch * 0.35 {
                out.append(V3Container(
                    id: "box_\(boxCounter)",
                    parentID: parentID,
                    kind: .card,
                    boundsPt: boxRect,
                    estimatedBg: wordBg
                ))
                boxCounter += 1
            }
        }
        return out
    }

    private static func findClosedBorderBox(
        buffer: RGBA8Buffer,
        lineRectPt: CGRect,
        interiorBg: V3RGB,
        canvasSize: CGSize
    ) -> CGRect? {
        let sx = Double(buffer.width) / max(1.0, Double(canvasSize.width))
        let sy = Double(buffer.height) / max(1.0, Double(canvasSize.height))
        let intLab = interiorBg.toLab()

        let xMin0 = max(0, Int(Double(lineRectPt.minX) * sx))
        let xMax0 = min(buffer.width - 1, Int(Double(lineRectPt.maxX) * sx))
        let yMin0 = max(0, Int(Double(lineRectPt.minY) * sy))
        let yMax0 = min(buffer.height - 1, Int(Double(lineRectPt.maxY) * sy))
        guard xMax0 > xMin0 + 4, yMax0 > yMin0 + 4 else { return nil }

        let maxDX = Int(48.0 * sx)
        let maxDY = Int(36.0 * sy)

        // Scan upward & downward along center slice for continuous border edge
        let spanX0 = xMin0 + (xMax0 - xMin0) / 4
        let spanX1 = xMax0 - (xMax0 - xMin0) / 4
        let spanW = max(1, spanX1 - spanX0 + 1)

        func findHorizontalEdge(startY: Int, step: Int, limit: Int) -> Int? {
            var y = startY
            var steps = 0
            while steps < limit && y >= 1 && y < buffer.height - 1 {
                var hits = 0
                for x in spanX0...spanX1 {
                    let c = buffer.pixelRGB(x: x, y: y)
                    let d = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab().deltaE(to: intLab)
                    if d >= 14.0 { hits += 1 }
                }
                if Double(hits) / Double(spanW) >= 0.70 { return y }
                y += step
                steps += 1
            }
            return nil
        }

        guard let topEdge = findHorizontalEdge(startY: yMin0 - 2, step: -1, limit: maxDY),
              let botEdge = findHorizontalEdge(startY: yMax0 + 2, step: 1, limit: maxDY),
              botEdge - topEdge >= yMax0 - yMin0 + 4 else {
            return nil
        }

        let spanY0 = topEdge + max(2, (botEdge - topEdge) / 4)
        let spanY1 = botEdge - max(2, (botEdge - topEdge) / 4)
        let spanH = max(1, spanY1 - spanY0 + 1)

        func findVerticalEdge(startX: Int, step: Int, limit: Int) -> Int? {
            var x = startX
            var steps = 0
            while steps < limit && x >= 1 && x < buffer.width - 1 {
                var hits = 0
                for y in spanY0...spanY1 {
                    let c = buffer.pixelRGB(x: x, y: y)
                    let d = V3RGB(r: UInt8(c.r), g: UInt8(c.g), b: UInt8(c.b)).toLab().deltaE(to: intLab)
                    if d >= 14.0 { hits += 1 }
                }
                if Double(hits) / Double(spanH) >= 0.70 { return x }
                x += step
                steps += 1
            }
            return nil
        }

        guard let leftEdge = findVerticalEdge(startX: xMin0 - 2, step: -1, limit: maxDX),
              let rightEdge = findVerticalEdge(startX: xMax0 + 2, step: 1, limit: maxDX),
              rightEdge - leftEdge >= xMax0 - xMin0 + 4 else {
            return nil
        }

        // Inset by 2 pt inside the border so text never touches the box stroke
        let boxRect = CGRect(
            x: Double(leftEdge) / sx + 2.0,
            y: Double(topEdge) / sy + 2.0,
            width: max(4.0, Double(rightEdge - leftEdge) / sx - 4.0),
            height: max(4.0, Double(botEdge - topEdge) / sy - 4.0)
        )
        return boxRect
    }
}
