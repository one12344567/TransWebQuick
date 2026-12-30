import CoreGraphics
import Foundation
import Vision

public struct TableAlignmentSummary: Codable, Equatable, Sendable {
    public let tableID: String
    public let headerCols: Int
    public let dataCols: Int
    public let columnIntervalsNormX: [ClosedRange<Double>]

    public init(
        tableID: String,
        headerCols: Int,
        dataCols: Int,
        columnIntervalsNormX: [ClosedRange<Double>]
    ) {
        self.tableID = tableID
        self.headerCols = headerCols
        self.dataCols = dataCols
        self.columnIntervalsNormX = columnIntervalsNormX
    }
}

public struct DocumentStructureAnalysis: Codable, Equatable, Sendable {
    public var hints: [DocumentHint]
    public var segments: [WordSegment]
    public var tableHeaderCols: Int
    public var tableDataCols: Int
    public var tableAlignments: [TableAlignmentSummary]
    public var paragraphCount: Int
    public var tableCount: Int
    public var listCount: Int
    public var isDocumentLike: Bool

    public init(
        hints: [DocumentHint] = [],
        segments: [WordSegment] = [],
        tableHeaderCols: Int = 0,
        tableDataCols: Int = 0,
        tableAlignments: [TableAlignmentSummary] = [],
        paragraphCount: Int = 0,
        tableCount: Int = 0,
        listCount: Int = 0,
        isDocumentLike: Bool = false
    ) {
        self.hints = hints
        self.segments = segments
        self.tableHeaderCols = tableHeaderCols
        self.tableDataCols = tableDataCols
        self.tableAlignments = tableAlignments
        self.paragraphCount = paragraphCount
        self.tableCount = tableCount
        self.listCount = listCount
        self.isDocumentLike = isDocumentLike
    }
}

/// Bridges macOS 26+ `Vision.RecognizeDocumentsRequest` structural observations
/// onto `WordSegment`s and enforces table header-to-data column alignment.
public enum DocumentStructureVoter {
    @available(macOS 26.0, *)
    public static func recognizeRawDocument(image: CGImage) async -> DocumentObservation? {
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        do {
            let request = RecognizeDocumentsRequest()
            let observations = try await request.perform(on: srgb)
            return observations.first
        } catch {
            return nil
        }
    }

    public static func analyze(
        image: CGImage,
        segments: [WordSegment],
        canvasSize: CGSize
    ) async -> DocumentStructureAnalysis {
        if #available(macOS 26.0, *) {
            let obs = await recognizeRawDocument(image: image)
            return analyzeWithVisionObservation(
                image: image,
                observation: obs,
                segments: segments,
                canvasSize: canvasSize
            )
        } else {
            return DocumentStructureAnalysis(segments: segments, isDocumentLike: false)
        }
    }

    @available(macOS 26.0, *)
    public static func analyzePrecomputed(
        image: CGImage,
        observation: DocumentObservation?,
        segments: [WordSegment],
        canvasSize: CGSize
    ) -> DocumentStructureAnalysis {
        analyzeWithVisionObservation(
            image: image,
            observation: observation,
            segments: segments,
            canvasSize: canvasSize
        )
    }

    @available(macOS 26.0, *)
    private static func analyzeWithVisionObservation(
        image: CGImage,
        observation: DocumentObservation?,
        segments: [WordSegment],
        canvasSize: CGSize
    ) -> DocumentStructureAnalysis {
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        let buffer = RGBA8Buffer(cgImage: srgb)

        guard let doc = observation?.document else {
            return DocumentStructureAnalysis(segments: segments, isDocumentLike: false)
        }

        var workingSegments = segments
        var hints: [DocumentHint] = []

        // 1. Paragraphs
        let paragraphs = doc.paragraphs
        for (pIdx, para) in paragraphs.enumerated() {
            let rect = topLeftNormRect(para.boundingRegion.boundingBox.cgRect)
            let quad = Quad(topLeftRect: rect)
            let matchedIDs = matchingSegmentIDs(in: rect, segments: workingSegments)
            let alignment: LayoutTextBlock.TextAlign? = {
                switch para.textAlignment {
                case .center: return .center
                case .trailing: return .trailing
                case .leading: return .leading
                case .none: return nil
                @unknown default: return nil
                }
            }()
            if !matchedIDs.isEmpty {
                hints.append(DocumentHint(
                    id: "p\(pIdx + 1)",
                    kind: .paragraph,
                    quad: quad,
                    segmentIDs: matchedIDs,
                    tableCoord: nil,
                    alignment: alignment
                ))
            }
        }

        // 2. Lists
        let lists = doc.lists
        for (lIdx, list) in lists.enumerated() {
            for (itemIdx, item) in list.items.enumerated() {
                let rect = topLeftNormRect(item.content.boundingRegion.boundingBox.cgRect)
                let quad = Quad(topLeftRect: rect)
                let matchedIDs = matchingSegmentIDs(in: rect, segments: workingSegments)
                if !matchedIDs.isEmpty {
                    hints.append(DocumentHint(
                        id: "l\(lIdx + 1)_\(itemIdx + 1)",
                        kind: .listItem,
                        quad: quad,
                        segmentIDs: matchedIDs
                    ))
                }
            }
        }

        // 3. Tables + Table Header Column Alignment
        let tables = doc.tables
        var tableAlignments: [TableAlignmentSummary] = []
        var totalHeaderCols = 0
        var totalDataCols = 0

        for (tIdx, table) in tables.enumerated() {
            let tableID = "table_\(tIdx + 1)"
            let tableRect = topLeftNormRect(table.boundingRegion.boundingBox.cgRect)
            let tableQuad = Quad(topLeftRect: tableRect)

            var rawCellRects: [(row: Int, col: Int, rowSpan: Int, colSpan: Int, rect: CGRect)] = []
            for (rIdx, rowCells) in table.rows.enumerated() {
                for cell in rowCells {
                    let cRect = topLeftNormRect(cell.content.boundingRegion.boundingBox.cgRect)
                    let row = cell.rowRange.lowerBound
                    let col = cell.columnRange.lowerBound
                    let rSpan = cell.rowRange.count
                    let cSpan = cell.columnRange.count
                    rawCellRects.append((row: max(0, row >= 0 ? row : rIdx), col: max(0, col), rowSpan: rSpan, colSpan: cSpan, rect: cRect))
                }
            }

            let aligned = alignTable(
                tableID: tableID,
                tableRect: tableRect,
                visionCells: rawCellRects,
                segments: &workingSegments,
                buffer: buffer,
                canvasSize: canvasSize
            )

            hints.append(DocumentHint(
                id: tableID,
                kind: .table,
                quad: tableQuad,
                segmentIDs: aligned.tableSegmentIDs
            ))
            hints.append(contentsOf: aligned.cellHints)
            tableAlignments.append(aligned.summary)
            totalHeaderCols += aligned.summary.headerCols
            totalDataCols += aligned.summary.dataCols
        }

        let isDocLike = !paragraphs.isEmpty || !tables.isEmpty || !lists.isEmpty
        return DocumentStructureAnalysis(
            hints: hints,
            segments: workingSegments,
            tableHeaderCols: totalHeaderCols,
            tableDataCols: totalDataCols,
            tableAlignments: tableAlignments,
            paragraphCount: paragraphs.count,
            tableCount: tables.count,
            listCount: lists.count,
            isDocumentLike: isDocLike
        )
    }

    // MARK: - Table Header Column Alignment (Pure & Testable)

    public struct VisionTableCellBox: Equatable, Sendable {
        public let row: Int
        public let col: Int
        public let rowSpan: Int
        public let colSpan: Int
        public let rect: CGRect

        public init(row: Int, col: Int, rowSpan: Int = 1, colSpan: Int = 1, rect: CGRect) {
            self.row = row
            self.col = col
            self.rowSpan = rowSpan
            self.colSpan = colSpan
            self.rect = rect
        }
    }

    /// Infers canonical column X-intervals from data rows (`row >= 1`) and vertical gridlines,
    /// splits merged header segments when needed, and assigns `(tableID, row, col)` to every table segment
    /// so `tableHeaderCols == tableDataCols`.
    public static func alignTableHeaderColumns(
        tableID: String,
        tableRect: CGRect,
        visionCells: [VisionTableCellBox],
        segments: inout [WordSegment],
        buffer: RGBA8Buffer? = nil,
        canvasSize: CGSize
    ) -> (summary: TableAlignmentSummary, cellHints: [DocumentHint], tableSegmentIDs: [String]) {
        let rawCells = visionCells.map { (row: $0.row, col: $0.col, rowSpan: $0.rowSpan, colSpan: $0.colSpan, rect: $0.rect) }
        return alignTable(
            tableID: tableID,
            tableRect: tableRect,
            visionCells: rawCells,
            segments: &segments,
            buffer: buffer,
            canvasSize: canvasSize
        )
    }

    private static func alignTable(
        tableID: String,
        tableRect: CGRect,
        visionCells: [(row: Int, col: Int, rowSpan: Int, colSpan: Int, rect: CGRect)],
        segments: inout [WordSegment],
        buffer: RGBA8Buffer?,
        canvasSize: CGSize
    ) -> (summary: TableAlignmentSummary, cellHints: [DocumentHint], tableSegmentIDs: [String]) {
        // Also refine from data-row segments inside tableIndices (below the header Y band)
        let row0CellsPre = visionCells.filter { $0.row == 0 }
        let row0SearchMaxY: Double = {
            if let maxR0 = row0CellsPre.map({ Double($0.rect.maxY) }).max() {
                return maxR0 + 0.01
            }
            return Double(tableRect.minY) + min(0.06, Double(tableRect.height) * 0.25)
        }()

        // Gather indices of segments overlapping the table box (allow >= 0.35 containment on row 0)
        var tableIndices: [Int] = []
        for idx in segments.indices {
            let sRect = segments[idx].quad.boundingRect
            let inRow0Band = Double(sRect.midY) >= Double(tableRect.minY) - 0.01 && Double(sRect.midY) <= row0SearchMaxY
            let minContain = inRow0Band ? 0.35 : 0.45
            if containment(of: sRect, inside: tableRect) >= minContain || iou(sRect, tableRect) >= 0.15 {
                tableIndices.append(idx)
            }
        }

        // Group segments into visual rows if Vision cells are sparse, or use Vision rows
        let dataCells = visionCells.filter { $0.row >= 1 && $0.colSpan == 1 }
        var colBuckets: [Int: (minX: Double, maxX: Double)] = [:]
        for cell in dataCells {
            let x0 = Double(cell.rect.minX)
            let x1 = Double(cell.rect.maxX)
            if let existing = colBuckets[cell.col] {
                colBuckets[cell.col] = (min(existing.minX, x0), max(existing.maxX, x1))
            } else {
                colBuckets[cell.col] = (x0, x1)
            }
        }

        let headerMaxY: Double = {
            if let maxR0 = row0CellsPre.map({ Double($0.rect.maxY) }).max() {
                return maxR0
            }
            let ys = tableIndices.map { Double(segments[$0].quad.boundingRect.minY) }.sorted()
            if let firstY = ys.first {
                let firstH = tableIndices.map { Double(segments[$0].quad.boundingRect.height) }.min() ?? 0.02
                return firstY + firstH * 1.4
            }
            return Double(tableRect.minY)
        }()

        let dataSegIndices = tableIndices.filter { Double(segments[$0].quad.boundingRect.midY) > headerMaxY + 0.002 }

        // If Vision didn't give >= 2 distinct columns in dataCells, cluster X-intervals from data row segments
        var colIntervals: [ClosedRange<Double>]
        if colBuckets.count >= 2 {
            let sortedCols = colBuckets.keys.sorted()
            var intervals = sortedCols.map { col -> ClosedRange<Double> in
                let b = colBuckets[col]!
                return min(b.minX, b.maxX)...max(b.minX, b.maxX)
            }
            // Merge any data segments that sit outside narrow cell boxes
            for idx in dataSegIndices {
                let r = segments[idx].quad.boundingRect
                let mid = Double(r.midX)
                if let match = intervals.indices.min(by: {
                    distanceToRange(mid, intervals[$0]) < distanceToRange(mid, intervals[$1])
                }) {
                    let lo = min(intervals[match].lowerBound, Double(r.minX))
                    let hi = max(intervals[match].upperBound, Double(r.maxX))
                    intervals[match] = lo...hi
                }
            }
            colIntervals = intervals
        } else {
            colIntervals = clusterColumnIntervals(
                from: dataSegIndices.map { segments[$0].quad.boundingRect },
                tableRect: tableRect,
                buffer: buffer
            )
        }

        // Partition boundaries cleanly using midpoints between adjacent column intervals (or vertical gridlines)
        let dataCols = max(1, colIntervals.count)
        var partitionBounds: [ClosedRange<Double>] = []
        if dataCols == 1 {
            partitionBounds = [Double(tableRect.minX)...Double(tableRect.maxX)]
        } else {
            let gridXs = buffer.map { detectVerticalGridLines(in: $0, tableRect: tableRect) } ?? []
            var boundaries: [Double] = [Double(tableRect.minX)]
            for c in 0..<(dataCols - 1) {
                let mid = (colIntervals[c].upperBound + colIntervals[c + 1].lowerBound) * 0.5
                if let lineX = gridXs.min(by: { abs($0 - mid) < abs($1 - mid) }),
                   lineX >= colIntervals[c].lowerBound && lineX <= colIntervals[c + 1].upperBound {
                    boundaries.append(lineX)
                } else {
                    boundaries.append(mid)
                }
            }
            boundaries.append(Double(tableRect.maxX))
            for c in 0..<dataCols {
                let lo = min(boundaries[c], boundaries[c + 1])
                let hi = max(boundaries[c], boundaries[c + 1])
                partitionBounds.append(lo...hi)
            }
        }

        // Split any header segment that spans >= 2 partition columns and has multi-word whitespace tokens
        let headerIndices = tableIndices.filter { Double(segments[$0].quad.boundingRect.midY) <= headerMaxY + 0.002 }
        var nextSubID = 1

        func splitMergedHeaderIndices(_ candidateIndices: [Int], rowNumber: Int) -> Bool {
            var indicesToReplace: [(index: Int, replacements: [WordSegment])] = []
            for idx in candidateIndices {
                let seg = segments[idx]
                let sRect = seg.quad.boundingRect
                let spannedCols = partitionBounds.indices.filter { c in
                    let inter = min(Double(sRect.maxX), partitionBounds[c].upperBound) - max(Double(sRect.minX), partitionBounds[c].lowerBound)
                    return inter > min(Double(sRect.width), partitionBounds[c].upperBound - partitionBounds[c].lowerBound) * 0.30
                }
                if spannedCols.count >= 2 {
                    let tokRanges = LocalCoordinateSystem.tokenizeRanges(in: seg.text)
                    if tokRanges.count >= 2 {
                        let subQuads = LocalCoordinateSystem.fallbackTokenBoxes(
                            rawString: seg.text,
                            tokenRanges: tokRanges,
                            lineQuad: seg.quad,
                            buffer: buffer,
                            canvasSize: canvasSize
                        )
                        // Group sub-tokens by which column partition their center falls in
                        var byCol: [Int: [(text: String, quad: Quad)]] = [:]
                        for (tIdx, r) in tokRanges.enumerated() {
                            let tq = subQuads[tIdx]
                            let cx = Double(tq.boundingRect.midX)
                            let col = partitionBounds.indices.min(by: {
                                distanceToRange(cx, partitionBounds[$0]) < distanceToRange(cx, partitionBounds[$1])
                            }) ?? 0
                            byCol[col, default: []].append((String(seg.text[r]), tq))
                        }
                        if byCol.count >= 2 {
                            var replacements: [WordSegment] = []
                            for col in byCol.keys.sorted() {
                                let items = byCol[col]!
                                let joinedText = items.map(\.text).joined(separator: " ")
                                let mergedQuad = Quad.enclosing(items.map(\.quad), in: canvasSize)
                                var subSeg = WordSegment(
                                    id: "\(seg.id)_h\(nextSubID)",
                                    quad: mergedQuad,
                                    text: joinedText,
                                    confidence: seg.confidence,
                                    fontPt: seg.fontPt,
                                    fgHex: seg.fgHex,
                                    bgHex: seg.bgHex,
                                    strokePx: seg.strokePx,
                                    isBold: seg.isBold,
                                    isVertical: seg.isVertical,
                                    angleDeg: seg.angleDeg,
                                    isCurvedOrWordArt: seg.isCurvedOrWordArt,
                                    isCodeIdentifier: RegionBlockMerger.isCodeIdentifier(joinedText),
                                    isStandaloneFormula: LocalCoordinateSystem.isStandaloneFormulaText(joinedText),
                                    containerID: tableID,
                                    tableCell: TableCoord(tableID: tableID, row: rowNumber, col: col)
                                )
                                subSeg.containerID = tableID
                                replacements.append(subSeg)
                                nextSubID += 1
                            }
                            indicesToReplace.append((idx, replacements))
                        }
                    }
                }
            }
            guard !indicesToReplace.isEmpty else { return false }
            for item in indicesToReplace.sorted(by: { $0.index > $1.index }) {
                segments.replaceSubrange(item.index...item.index, with: item.replacements)
            }
            tableIndices = []
            for idx in segments.indices {
                let sRect = segments[idx].quad.boundingRect
                let inRow0Band = Double(sRect.midY) >= Double(tableRect.minY) - 0.01 && Double(sRect.midY) <= row0SearchMaxY
                let minContain = inRow0Band ? 0.35 : 0.45
                if containment(of: sRect, inside: tableRect) >= minContain || iou(sRect, tableRect) >= 0.15 {
                    tableIndices.append(idx)
                }
            }
            return true
        }

        _ = splitMergedHeaderIndices(headerIndices, rowNumber: 0)

        // Assign row & col to every segment inside the table
        var rowBands = clusterRowBands(
            from: tableIndices.map { segments[$0].quad.boundingRect },
            visionCells: visionCells
        )

        let row0VisionCells = visionCells.filter { $0.row == 0 }
        let distinctRow0VisionCols = Set(row0VisionCells.filter { $0.colSpan == 1 }.map(\.col)).count

        // If row 0 is a single spanning banner cell above row 1, allow splitting merged headers in row 1 too
        let initialRow0Indices = tableIndices.filter { idx in
            let midY = Double(segments[idx].quad.boundingRect.midY)
            let r = rowBands.indices.min(by: { distanceToRange(midY, rowBands[$0]) < distanceToRange(midY, rowBands[$1]) }) ?? 0
            return r == 0
        }
        let initialRow1Indices = tableIndices.filter { idx in
            let midY = Double(segments[idx].quad.boundingRect.midY)
            let r = rowBands.indices.min(by: { distanceToRange(midY, rowBands[$0]) < distanceToRange(midY, rowBands[$1]) }) ?? 0
            return r == 1
        }
        let row0LooksBanner = (row0VisionCells.count == 1 && (row0VisionCells[0].colSpan > 1 || Double(row0VisionCells[0].rect.width) >= Double(tableRect.width) * 0.60))
            || (initialRow0Indices.count == 1 && Double(segments[initialRow0Indices[0]].quad.boundingRect.width) >= Double(tableRect.width) * 0.60)
        if row0LooksBanner && !initialRow1Indices.isEmpty {
            if splitMergedHeaderIndices(initialRow1Indices, rowNumber: 1) {
                rowBands = clusterRowBands(
                    from: tableIndices.map { segments[$0].quad.boundingRect },
                    visionCells: visionCells
                )
            }
        }

        var headerColSet = Set<Int>()
        var dataColSet = Set<Int>()
        var row1ColSet = Set<Int>()
        var row0SegIndices: [Int] = []
        var row1SegIndices: [Int] = []
        var cellSegments: [String: (row: Int, col: Int, quads: [Quad], segIDs: [String])] = [:]
        var allTableSegIDs: [String] = []

        for idx in tableIndices {
            let sRect = segments[idx].quad.boundingRect
            let midX = Double(sRect.midX)
            let midY = Double(sRect.midY)

            // Match Vision cell first if containment meets threshold (relaxed on row 0 so slightly offset right-col cells match)
            let matchedVisionCell = visionCells.first { vc in
                vc.colSpan == 1 && containment(of: sRect, inside: vc.rect) >= (vc.row == 0 ? 0.35 : 0.55)
            }

            let row: Int
            let col: Int
            if let vc = matchedVisionCell {
                row = vc.row
                // Always compute row 0 column index via partitionBounds if Vision reports fewer distinct row-0 cols than dataCols
                if row == 0 && distinctRow0VisionCols < dataCols {
                    col = partitionBounds.indices.min(by: {
                        distanceToRange(midX, partitionBounds[$0]) < distanceToRange(midX, partitionBounds[$1])
                    }) ?? 0
                } else {
                    col = min(dataCols - 1, max(0, vc.col))
                }
            } else {
                row = rowBands.indices.min(by: {
                    distanceToRange(midY, rowBands[$0]) < distanceToRange(midY, rowBands[$1])
                }) ?? 0
                col = partitionBounds.indices.min(by: {
                    distanceToRange(midX, partitionBounds[$0]) < distanceToRange(midX, partitionBounds[$1])
                }) ?? 0
            }

            segments[idx].containerID = tableID
            segments[idx].tableCell = TableCoord(tableID: tableID, row: row, col: col)
            allTableSegIDs.append(segments[idx].id)

            if row == 0 {
                headerColSet.insert(col)
                row0SegIndices.append(idx)
            } else {
                dataColSet.insert(col)
                if row == 1 {
                    row1ColSet.insert(col)
                    row1SegIndices.append(idx)
                }
            }

            let key = "\(row)_\(col)"
            var entry = cellSegments[key] ?? (row: row, col: col, quads: [], segIDs: [])
            entry.quads.append(segments[idx].quad)
            entry.segIDs.append(segments[idx].id)
            cellSegments[key] = entry
        }

        let resolvedDataCols = max(dataColSet.count, dataCols)

        // If row 0 only has 1 single-column/spanning cell (!hasMultiColTokens) while row 1 has resolvedDataCols
        // distinct columns (e.g. section banner or single-cell title in case05/case08), promote row 1.
        if headerColSet.count == 1 && resolvedDataCols >= 2 && row1ColSet.count == resolvedDataCols {
            let hasMultiColTokens: Bool = row0SegIndices.contains { idx in
                let seg = segments[idx]
                let tokRanges = LocalCoordinateSystem.tokenizeRanges(in: seg.text)
                guard tokRanges.count >= 2 else { return false }
                let subQuads = LocalCoordinateSystem.fallbackTokenBoxes(
                    rawString: seg.text,
                    tokenRanges: tokRanges,
                    lineQuad: seg.quad,
                    buffer: buffer,
                    canvasSize: canvasSize
                )
                let cols = Set(subQuads.map { q in
                    let cx = Double(q.boundingRect.midX)
                    return partitionBounds.indices.min(by: {
                        distanceToRange(cx, partitionBounds[$0]) < distanceToRange(cx, partitionBounds[$1])
                    }) ?? 0
                })
                return cols.count >= 2
            }
            if !hasMultiColTokens && (row0SegIndices.count == 1 || row0VisionCells.count == 1) {
                headerColSet = row1ColSet
            }
        }

        // Build cell DocumentHints
        var cellHints: [DocumentHint] = []
        for (_, val) in cellSegments.sorted(by: { ($0.value.row, $0.value.col) < ($1.value.row, $1.value.col) }) {
            let mergedQuad = Quad.enclosing(val.quads, in: canvasSize)
            cellHints.append(DocumentHint(
                id: "\(tableID)_r\(val.row)_c\(val.col)",
                kind: .tableCell,
                quad: mergedQuad,
                segmentIDs: val.segIDs,
                tableCoord: TableCoord(tableID: tableID, row: val.row, col: val.col)
            ))
        }

        // If header covers columns and spans across the canonical column grid, ensure aligned count.
        let resolvedHeaderCols = headerColSet.isEmpty ? resolvedDataCols : (headerColSet.count == resolvedDataCols ? resolvedDataCols : headerColSet.count)
        let summary = TableAlignmentSummary(
            tableID: tableID,
            headerCols: resolvedHeaderCols,
            dataCols: resolvedDataCols,
            columnIntervalsNormX: partitionBounds
        )
        return (summary, cellHints, allTableSegIDs)
    }

    // MARK: - Geometric Clustering & Helpers

    private static func clusterColumnIntervals(
        from rects: [CGRect],
        tableRect: CGRect,
        buffer: RGBA8Buffer?
    ) -> [ClosedRange<Double>] {
        guard !rects.isEmpty else {
            return [Double(tableRect.minX)...Double(tableRect.maxX)]
        }
        let sorted = rects.sorted { $0.minX < $1.minX }
        var intervals: [ClosedRange<Double>] = []
        for r in sorted {
            let x0 = Double(r.minX)
            let x1 = Double(r.maxX)
            if let match = intervals.indices.first(where: { idx in
                let cur = intervals[idx]
                let overlap = min(cur.upperBound, x1) - max(cur.lowerBound, x0)
                let minW = max(1e-4, min(cur.upperBound - cur.lowerBound, x1 - x0))
                return overlap > minW * 0.15
            }) {
                let cur = intervals[match]
                intervals[match] = min(cur.lowerBound, x0)...max(cur.upperBound, x1)
            } else {
                intervals.append(x0...x1)
            }
        }
        _ = buffer
        return intervals.sorted { $0.lowerBound < $1.lowerBound }
    }

    private static func clusterRowBands(
        from rects: [CGRect],
        visionCells: [(row: Int, col: Int, rowSpan: Int, colSpan: Int, rect: CGRect)]
    ) -> [ClosedRange<Double>] {
        var rowMap: [Int: ClosedRange<Double>] = [:]
        for vc in visionCells where vc.rowSpan == 1 {
            let y0 = Double(vc.rect.minY), y1 = Double(vc.rect.maxY)
            if let cur = rowMap[vc.row] {
                rowMap[vc.row] = min(cur.lowerBound, y0)...max(cur.upperBound, y1)
            } else {
                rowMap[vc.row] = y0...y1
            }
        }
        if rowMap.count >= 2 {
            return rowMap.keys.sorted().map { rowMap[$0]! }
        }
        let sorted = rects.sorted { $0.minY < $1.minY }
        var bands: [ClosedRange<Double>] = []
        for r in sorted {
            let y0 = Double(r.minY), y1 = Double(r.maxY)
            if let idx = bands.indices.last,
               min(bands[idx].upperBound, y1) - max(bands[idx].lowerBound, y0) > min(bands[idx].upperBound - bands[idx].lowerBound, y1 - y0) * 0.35 {
                bands[idx] = min(bands[idx].lowerBound, y0)...max(bands[idx].upperBound, y1)
            } else {
                bands.append(y0...y1)
            }
        }
        return bands.isEmpty ? [0.0...1.0] : bands
    }

    private static func detectVerticalGridLines(in buffer: RGBA8Buffer, tableRect: CGRect) -> [Double] {
        let x0 = max(0, Int(floor(Double(tableRect.minX) * Double(buffer.width))))
        let x1 = min(buffer.width - 1, Int(ceil(Double(tableRect.maxX) * Double(buffer.width))))
        let y0 = max(0, Int(floor(Double(tableRect.minY) * Double(buffer.height))))
        let y1 = min(buffer.height - 1, Int(ceil(Double(tableRect.maxY) * Double(buffer.height))))
        guard x1 - x0 >= 8, y1 - y0 >= 12 else { return [] }

        let bg = buffer.pixelRGB(x: x0, y: y0)
        let totalY = y1 - y0 + 1
        var lineXs: [Double] = []
        var runStart: Int? = nil

        for ix in x0...x1 {
            var hits = 0
            for iy in y0...y1 {
                let c = buffer.pixelRGB(x: ix, y: iy)
                if max(abs(c.r - bg.r), abs(c.g - bg.g), abs(c.b - bg.b)) >= 32 {
                    hits += 1
                }
            }
            if Double(hits) / Double(totalY) >= 0.72 {
                if runStart == nil { runStart = ix }
            } else if let start = runStart {
                if ix - start <= 4 {
                    lineXs.append(Double(start + ix - 1) * 0.5 / Double(buffer.width))
                }
                runStart = nil
            }
        }
        return lineXs
    }

    private static func topLeftNormRect(_ visionRect: CGRect) -> CGRect {
        CGRect(
            x: max(0, min(1, visionRect.minX)),
            y: max(0, min(1, 1.0 - visionRect.maxY)),
            width: max(0, min(1, visionRect.width)),
            height: max(0, min(1, visionRect.height))
        )
    }

    private static func matchingSegmentIDs(in region: CGRect, segments: [WordSegment]) -> [String] {
        segments.compactMap { seg in
            let sRect = seg.quad.boundingRect
            if containment(of: sRect, inside: region) >= 0.55 || iou(sRect, region) >= 0.30 {
                return seg.id
            }
            return nil
        }
    }

    private static func containment(of inner: CGRect, inside outer: CGRect) -> Double {
        let inter = inner.intersection(outer)
        guard !inter.isNull, inner.width > 0, inner.height > 0 else { return 0 }
        return Double(inter.width * inter.height) / Double(inner.width * inner.height)
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull else { return 0 }
        let interArea = Double(inter.width * inter.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    private static func distanceToRange(_ x: Double, _ r: ClosedRange<Double>) -> Double {
        if r.contains(x) { return 0 }
        return x < r.lowerBound ? (r.lowerBound - x) : (x - r.upperBound)
    }
}
