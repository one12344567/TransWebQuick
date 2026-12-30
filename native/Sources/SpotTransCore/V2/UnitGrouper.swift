import CoreGraphics
import Foundation

public struct GroupingResult: Sendable {
    public let units: [LayoutUnit]
    public let styleGroups: [StyleGroup]
    public let candidateEdges: [CandidateEdge]
    public let atomCutouts: [String: CGImage]
    public let usedAdjudicationFallback: Bool
    public let rejectionReason: String?

    public init(
        units: [LayoutUnit],
        styleGroups: [StyleGroup],
        candidateEdges: [CandidateEdge],
        atomCutouts: [String: CGImage],
        usedAdjudicationFallback: Bool,
        rejectionReason: String? = nil
    ) {
        self.units = units
        self.styleGroups = styleGroups
        self.candidateEdges = candidateEdges
        self.atomCutouts = atomCutouts
        self.usedAdjudicationFallback = usedAdjudicationFallback
        self.rejectionReason = rejectionReason
    }
}

public struct AdjudicationValidationResult: Equatable, Sendable {
    public let structureValid: Bool
    public let invalidTranslationGroupIDs: [String]
    public let failureReason: String?

    public init(
        structureValid: Bool,
        invalidTranslationGroupIDs: [String] = [],
        failureReason: String? = nil
    ) {
        self.structureValid = structureValid
        self.invalidTranslationGroupIDs = invalidTranslationGroupIDs
        self.failureReason = failureReason
    }
}

/// Builds the geometric + Vision candidate graph, validates model grouping adjudications
/// against the 3 strict structural/placeholder checks, and produces `LayoutUnit`s & `StyleGroup`s.
public enum UnitGrouper {

    // MARK: - Candidate Graph Construction

    public static func buildCandidateGraph(
        segments: [WordSegment],
        documentHints: [DocumentHint] = [],
        buffer: RGBA8Buffer? = nil,
        canvasSize: CGSize
    ) -> [CandidateEdge] {
        guard segments.count >= 2 else { return [] }
        let cw = max(1.0, Double(canvasSize.width))
        let ch = max(1.0, Double(canvasSize.height))

        // Index Vision paragraph / list / table hints onto segment IDs
        var paraGroupBySeg: [String: String] = [:]
        var cellGroupBySeg: [String: TableCoord] = [:]
        var tableGroupBySeg: [String: String] = [:]

        for hint in documentHints {
            switch hint.kind {
            case .paragraph:
                for sid in hint.segmentIDs { paraGroupBySeg[sid] = hint.id }
            case .tableCell:
                if let tc = hint.tableCoord {
                    for sid in hint.segmentIDs {
                        cellGroupBySeg[sid] = tc
                        tableGroupBySeg[sid] = tc.tableID
                    }
                }
            case .table:
                for sid in hint.segmentIDs where tableGroupBySeg[sid] == nil {
                    tableGroupBySeg[sid] = hint.id
                }
            case .listItem:
                break
            }
        }

        // Precompute container boxes from buffer / table hints
        let segmentCenters = segments.map { $0.quad.boundingRect }
        var edges: [CandidateEdge] = []

        for i in 0..<segments.count {
            let a = segments[i]
            if a.isCodeIdentifier || a.isStandaloneFormula || a.isCurvedOrWordArt { continue }

            for j in (i + 1)..<segments.count {
                let b = segments[j]
                if b.isCodeIdentifier || b.isStandaloneFormula || b.isCurvedOrWordArt { continue }

                // 1. Vertical orientation & angle check (<= 2.5 deg)
                if a.isVertical != b.isVertical { continue }
                if abs(a.angleDeg - b.angleDeg) > 2.5 { continue }

                // 2. Container & table cell hard vetoes
                if a.containerID != b.containerID { continue }
                let tcA = a.tableCell ?? cellGroupBySeg[a.id]
                let tcB = b.tableCell ?? cellGroupBySeg[b.id]
                if tcA != tcB { continue }
                if tableGroupBySeg[a.id] != tableGroupBySeg[b.id] { continue }

                // 3. Row overlap & inline atom detection (for split inline math/superscripts/subscripts)
                let rectA = segmentCenters[i]
                let rectB = segmentCenters[j]
                let minHPt = max(1.0, min(Double(rectA.height), Double(rectB.height)) * ch)
                let maxHPt = max(Double(rectA.height), Double(rectB.height)) * ch
                let vOverlap = (min(Double(rectA.maxY), Double(rectB.maxY)) - max(Double(rectA.minY), Double(rectB.minY))) * ch
                let leftRect = rectA.minX <= rectB.minX ? rectA : rectB
                let rightRect = rectA.minX <= rectB.minX ? rectB : rectA
                let hGapPt = (Double(rightRect.minX) - Double(leftRect.maxX)) * cw
                let isAtomCandidate = AtomDetector.containsInlineMathCluster(a.text)
                    || AtomDetector.containsInlineMathCluster(b.text)
                    || AtomDetector.isKeycapToken(a.text)
                    || AtomDetector.isKeycapToken(b.text)
                    || min(a.confidence, b.confidence) < 0.65
                let isInlineSuperscriptBand = vOverlap >= -maxHPt * 0.25 && hGapPt >= -minHPt * 0.5 && hGapPt <= max(12.0, maxHPt * 0.9) && isAtomCandidate
                let sameRow = (vOverlap / minHPt) >= 0.35 || isInlineSuperscriptBand

                // 4. Font size / height ratio <= 1.45 (relaxed to 2.4 only for inline superscript/subscript atoms on the same line)
                let minPt = max(1.0, min(a.fontPt, b.fontPt))
                let maxPt = max(a.fontPt, b.fontPt)
                let maxSizeRatio = (sameRow && isAtomCandidate) ? 2.4 : 1.45
                if maxPt / minPt > maxSizeRatio { continue }

                let bgDeltaLimit: Int = {
                    if sameRow && tcA == nil {
                        // Allow subtle neutral inline-code-pill tint (#EEF1F6 vs #FFFFFF) on same prose row
                        if isNeutralLowChromaPair(a.bgHex, b.bgHex, maxLumDelta: 48.0) {
                            return 48
                        }
                        return 28
                    }
                    return (sameRow || tcA != nil) ? 24 : 45
                }()
                if !RegionBlockMerger.colorsSimilar(a.bgHex, b.bgHex, maxChannelDelta: bgDeltaLimit) {
                    continue
                }

                // 5. Bullet / list-start / bold-lead-in / foreground-color / disclosure-metadata boundary check
                let upper = rectA.minY <= rectB.minY ? a : b
                let lower = rectA.minY <= rectB.minY ? b : a
                let uRect = upper.id == a.id ? rectA : rectB
                let lRect = lower.id == b.id ? rectB : rectA

                if !sameRow {
                    if RegionBlockMerger.startsListItem(lower.text) { continue }
                    if upper.isBold != lower.isBold { continue }
                    if upper.text.hasSuffix("...") || upper.text.hasSuffix("…") { continue }
                    // Never merge UI disclosure/metadata headers (e.g. "Worked for 14s >") with body paragraphs
                    if isMetadataDisclosureLine(upper.text) || isMetadataDisclosureLine(lower.text) { continue }
                    // Never merge lines with distinctly different ink colors (e.g. muted gray header vs dark body text)
                    if !foregroundColorsCompatible(upper.fgHex, lower.fgHex) { continue }
                    // Hanging indent return jump
                    if (Double(uRect.minX) - Double(lRect.minX)) * cw >= 8.0 { continue }
                }

                // 6. Spatial continuity: either inline same-row continuity OR same-column stacked line
                let hOverlapPt = (min(Double(uRect.maxX), Double(lRect.maxX)) - max(Double(uRect.minX), Double(lRect.minX))) * cw
                var reason = ""
                var weight = 0.0

                if sameRow {
                    // Inline horizontal continuity (for split inline atoms / multi-word runs on same line)
                    let leftRect = rectA.minX <= rectB.minX ? rectA : rectB
                    let rightRect = rectA.minX <= rectB.minX ? rectB : rectA
                    let hGapPt = (Double(rightRect.minX) - Double(leftRect.maxX)) * cw
                    let leftSeg = rectA.minX <= rectB.minX ? a : b
                    let rightSeg = rectA.minX <= rectB.minX ? b : a
                    let sameVisionPara = (paraGroupBySeg[a.id] != nil && paraGroupBySeg[a.id] == paraGroupBySeg[b.id])
                    let isShortHeaderPair: Bool = {
                        guard let lf = leftSeg.text.first, let rf = rightSeg.text.first else { return false }
                        return lf.isUppercase && rf.isUppercase && leftSeg.text.count <= 16 && rightSeg.text.count <= 16
                    }()
                    let sameRowCore = (vOverlap / minHPt) >= 0.35
                    let isInlineProseEligible = sameRowCore && tcA == nil && (sameVisionPara || !isShortHeaderPair)
                    let maxInlineGap = isInlineProseEligible ? max(28.0, maxHPt * 2.5) : max(14.0, maxHPt * 1.15)
                    guard hGapPt >= -minHPt * 0.5 && hGapPt <= maxInlineGap else { continue }

                    // Do not stitch distinct short uppercase headers separated by wide gap
                    if hGapPt >= max(6.0, maxHPt * 0.55),
                       isShortHeaderPair,
                       tcA == nil,
                       !sameVisionPara {
                        continue
                    }

                    // Do not bridge wide inline gap across an intervening isolated formula/code/other-container segment
                    if hGapPt > max(14.0, maxHPt * 1.15) {
                        let horizLeapfrog = segments.indices.contains { k in
                            guard k != i && k != j else { return false }
                            let sk = segments[k]
                            guard sk.isCodeIdentifier || sk.isStandaloneFormula || sk.isCurvedOrWordArt || sk.containerID != a.containerID else { return false }
                            let rk = segmentCenters[k]
                            let kvOver = (min(Double(rk.maxY), Double(max(rectA.maxY, rectB.maxY))) - max(Double(rk.minY), Double(min(rectA.minY, rectB.minY)))) * ch
                            return kvOver / minHPt >= 0.30 && rk.midX > leftRect.maxX && rk.midX < rightRect.minX
                        }
                        if horizLeapfrog { continue }
                    }

                    // Foreground contrast continuity unless inline math/superscript
                    let fgDeltaLimit = isInlineProseEligible ? 90 : 75
                    let fgSimilar = RegionBlockMerger.colorsSimilar(a.fgHex, b.fgHex, maxChannelDelta: fgDeltaLimit)
                    let eitherAtomLike = AtomDetector.containsInlineMathCluster(a.text)
                        || AtomDetector.containsInlineMathCluster(b.text)
                        || AtomDetector.isKeycapToken(a.text)
                        || AtomDetector.isKeycapToken(b.text)
                        || min(a.confidence, b.confidence) < 0.65
                    if !fgSimilar && !eitherAtomLike { continue }

                    // Vertical divider / gridline check
                    if let buffer, LocalCoordinateSystem.hasVerticalLineBetween(
                        prev: leftSeg.quad, cur: rightSeg.quad, in: buffer, canvasSize: canvasSize
                    ) {
                        continue
                    }

                    weight = 0.85
                    reason = "inline_continuity"
                } else {
                    // Vertically stacked lines in the same column
                    guard hOverlapPt > 0 else { continue }
                    let gapPt = (Double(lRect.minY) - Double(uRect.maxY)) * ch
                    let sameVisionPara = (paraGroupBySeg[a.id] != nil && paraGroupBySeg[a.id] == paraGroupBySeg[b.id])
                    let minGap = -max(4.0, minHPt * 0.25)
                    let maxGap = sameVisionPara ? max(10.0, maxHPt * 1.15) : max(8.0, maxHPt * 0.90)
                    guard gapPt >= minGap && gapPt <= maxGap else { continue }

                    // Alignment check (left-aligned, center-aligned, or bullet hanging indent)
                    let alignTolPt = max(18.0, minHPt * 1.8)
                    let leftAligned = abs(Double(uRect.minX) - Double(lRect.minX)) * cw <= alignTolPt
                    let centerAligned = abs(Double(uRect.midX) - Double(lRect.midX)) * cw <= alignTolPt
                    let hangingIndent = RegionBlockMerger.startsListItem(upper.text)
                        && Double(lRect.minX) * cw >= Double(uRect.minX) * cw
                        && Double(lRect.minX - uRect.minX) * cw <= 32.0
                    guard leftAligned || centerAligned || hangingIndent else { continue }

                    // Never leapfrog over an intermediate segment in the same column
                    let midTop = uRect.maxY
                    let midBot = lRect.minY
                    if midBot > midTop {
                        let leapfrogs = segments.indices.contains { k in
                            guard k != i && k != j else { return false }
                            let ok = segmentCenters[k]
                            let horiz = min(ok.maxX, lRect.maxX) - max(ok.minX, lRect.minX)
                            return horiz > min(ok.width, lRect.width) * 0.30 && ok.midY > midTop && ok.midY < midBot
                        }
                        if leapfrogs { continue }
                    }

                    // Horizontal divider line / container border check in pixel buffer
                    if let buffer, hasHorizontalBarrierBetween(
                        upper: uRect, lower: lRect, in: buffer, canvasSize: canvasSize
                    ) {
                        continue
                    }

                    weight = 0.72
                    reason = "vertical_column"
                }

                // 7. Vision Document Structure positive voting
                if let pA = paraGroupBySeg[a.id], pA == paraGroupBySeg[b.id] {
                    weight += 0.35
                    reason += "+vision_paragraph"
                }
                if let cA = tcA, let cB = tcB, cA == cB {
                    weight += 0.45
                    reason += "+vision_table_cell"
                }

                edges.append(CandidateEdge(a: a.id, b: b.id, weight: weight, reason: reason))
            }
        }

        return edges
    }

    // MARK: - 3 Strict Validation Checks & Finalization

    /// Validates an `GroupingAdjudicationResult` against the 3 mandatory checks:
    /// (1) every segment ID appears exactly once,
    /// (2) every group is a connected subgraph over `candidateEdges`,
    /// (3) any returned group translation preserves all atom placeholders without raw LaTeX leakage.
    public static func validateAdjudication(
        _ result: GroupingAdjudicationResult,
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        buffer: RGBA8Buffer? = nil,
        canvasSize: CGSize
    ) -> AdjudicationValidationResult {
        let expectedIDs = Set(segments.map(\.id))
        var seenCounts: [String: Int] = [:]

        // Check 1: Every segment ID appears exactly once (no omissions, duplicates, or unknown IDs)
        for group in result.groups {
            if group.segmentIDs.isEmpty {
                return AdjudicationValidationResult(
                    structureValid: false,
                    failureReason: "Empty group \(group.id) in adjudication result"
                )
            }
            for sid in group.segmentIDs {
                if !expectedIDs.contains(sid) {
                    return AdjudicationValidationResult(
                        structureValid: false,
                        failureReason: "Unknown segment ID '\(sid)' in group \(group.id)"
                    )
                }
                seenCounts[sid, default: 0] += 1
                if seenCounts[sid]! > 1 {
                    return AdjudicationValidationResult(
                        structureValid: false,
                        failureReason: "Duplicate segment ID '\(sid)' across adjudication groups"
                    )
                }
            }
        }

        if seenCounts.count != expectedIDs.count {
            let missing = expectedIDs.subtracting(seenCounts.keys).sorted().joined(separator: ",")
            return AdjudicationValidationResult(
                structureValid: false,
                failureReason: "Missing segment IDs in adjudication result: \(missing)"
            )
        }

        // Check 2: Every output group is a connected subgraph over `candidateEdges`
        var adjacency: [String: Set<String>] = [:]
        for edge in candidateEdges {
            adjacency[edge.a, default: []].insert(edge.b)
            adjacency[edge.b, default: []].insert(edge.a)
        }

        for group in result.groups where group.segmentIDs.count >= 2 {
            let groupSet = Set(group.segmentIDs)
            var visited: Set<String> = [group.segmentIDs[0]]
            var queue: [String] = [group.segmentIDs[0]]
            var head = 0
            while head < queue.count {
                let cur = queue[head]; head += 1
                for nb in adjacency[cur, default: []] where groupSet.contains(nb) && !visited.contains(nb) {
                    visited.insert(nb)
                    queue.append(nb)
                }
            }
            if visited.count != groupSet.count {
                return AdjudicationValidationResult(
                    structureValid: false,
                    failureReason: "Group \(group.id) is disconnected over candidateEdges"
                )
            }
        }

        // Check 3: Validate placeholder integrity on any translations provided in adjudication
        let segMap = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        var badTranslationIDs: [String] = []
        for group in result.groups {
            guard let translation = group.translation, !translation.isEmpty else { continue }
            let groupSegs = group.segmentIDs.compactMap { segMap[$0] }
            let atomOutcome = AtomDetector.detectAndCutout(
                segments: groupSegs,
                buffer: buffer,
                canvasSize: canvasSize
            )
            let pCheck = AtomDetector.validatePlaceholders(
                in: translation,
                expectedAtoms: atomOutcome.atoms
            )
            if !pCheck.isValid {
                badTranslationIDs.append(group.id)
            }
        }

        return AdjudicationValidationResult(
            structureValid: true,
            invalidTranslationGroupIDs: badTranslationIDs,
            failureReason: nil
        )
    }

    /// Finalizes `LayoutUnit`s and `StyleGroup`s using optional model adjudication (with strict 3-check validation
    /// and clean fallback to pure geometric + Vision connected components).
    public static func finalizeUnits(
        segments: [WordSegment],
        documentHints: [DocumentHint] = [],
        adjudication: GroupingAdjudicationResult? = nil,
        buffer: RGBA8Buffer? = nil,
        canvasSize: CGSize,
        effectiveTarget: String = "Chinese (Simplified)"
    ) -> GroupingResult {
        let edges = buildCandidateGraph(
            segments: segments,
            documentHints: documentHints,
            buffer: buffer,
            canvasSize: canvasSize
        )

        var usedFallback = false
        var rejectionReason: String? = nil
        var invalidTranslationGroupIDs = Set<String>()

        let finalizedGroups: [AdjudicatedGroup]
        if let adjudication, !adjudication.groups.isEmpty {
            let validation = validateAdjudication(
                adjudication,
                segments: segments,
                candidateEdges: edges,
                buffer: buffer,
                canvasSize: canvasSize
            )
            if validation.structureValid {
                finalizedGroups = adjudication.groups
                invalidTranslationGroupIDs = Set(validation.invalidTranslationGroupIDs)
            } else {
                usedFallback = true
                rejectionReason = validation.failureReason
                finalizedGroups = geometricConnectedComponents(segments: segments, edges: edges)
            }
        } else {
            finalizedGroups = geometricConnectedComponents(segments: segments, edges: edges)
        }

        // Order groups in reading order and merge any swallowed compatible sub-groups
        let segMap = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        let initialOrdered = readingOrderGroups(finalizedGroups, segMap: segMap)
        let orderedGroups = mergeSwallowedOverlappingGroups(
            initialOrdered,
            segMap: segMap,
            documentHints: documentHints,
            buffer: buffer,
            canvasSize: canvasSize
        )

        var units: [LayoutUnit] = []
        var allCutouts: [String: CGImage] = [:]
        var nextAtomIndex = 0

        let hintAlignmentBySeg: [String: LayoutTextBlock.TextAlign] = {
            var map: [String: LayoutTextBlock.TextAlign] = [:]
            for h in documentHints where h.kind == .paragraph {
                if let align = h.alignment {
                    for sid in h.segmentIDs { map[sid] = align }
                }
            }
            return map
        }()

        for (uIdx, grp) in orderedGroups.enumerated() {
            let groupSegs = grp.segmentIDs.compactMap { segMap[$0] }
            guard !groupSegs.isEmpty else { continue }

            let atomOutcome = AtomDetector.detectAndCutout(
                segments: groupSegs,
                buffer: buffer,
                canvasSize: canvasSize,
                startingAtomIndex: nextAtomIndex
            )
            nextAtomIndex += atomOutcome.atoms.count
            for (k, img) in atomOutcome.cutouts {
                allCutouts[k] = img
            }

            let unitQuad = Quad.enclosing(groupSegs.map(\.quad), in: canvasSize)
            let isFormulaOrCode = groupSegs.count == 1 && (groupSegs[0].isCodeIdentifier || groupSegs[0].isStandaloneFormula)
            let isCurved = groupSegs.contains(where: \.isCurvedOrWordArt)
            let isTableCell = groupSegs.contains(where: { $0.tableCell != nil })
            let containerID = groupSegs.compactMap(\.containerID).first

            let avgFontPt = groupSegs.map(\.fontPt).sorted()[groupSegs.count / 2]
            let fgHex = groupSegs.first?.fgHex ?? "#18181B"
            let bgModel = initialBgModel(fromHex: groupSegs.first?.bgHex ?? "#FFFFFF")

            let sourceText = atomOutcome.sourceWithPlaceholders
            let wordCount = sourceText.split(whereSeparator: \.isWhitespace).count
            let distinctRows = Set(groupSegs.map { Int(($0.quad.boundingRect.midY * 100).rounded()) }).count
            let isProse = grp.isProse ?? (!isTableCell && !isFormulaOrCode && wordCount >= 4 && (distinctRows >= 2 || groupSegs.count >= 2))

            let role: LayoutTextBlock.BlockRole = grp.role ?? inferRole(
                groupSegs: groupSegs,
                sourceText: sourceText,
                fontPt: avgFontPt,
                allSegments: segments,
                isTableCell: isTableCell
            )
            let (align, alignConf) = inferAlignment(
                groupSegs: groupSegs,
                unitQuad: unitQuad,
                hintAlignment: groupSegs.compactMap({ hintAlignmentBySeg[$0.id] }).first,
                explicitAlign: grp.align,
                role: role
            )

            let degradation: DegradationMode
            if isFormulaOrCode || atomOutcome.shouldPreserveOriginal {
                degradation = .preserveOriginal
            } else if isCurved {
                degradation = .lens
            } else {
                degradation = .inPlace
            }

            let validTranslation: String?
            if invalidTranslationGroupIDs.contains(grp.id) {
                validTranslation = nil
            } else {
                validTranslation = grp.translation
            }

            let unitID = "u\(uIdx + 1)"
            units.append(LayoutUnit(
                id: unitID,
                groupID: grp.id,
                segmentIDs: grp.segmentIDs,
                quad: unitQuad,
                source: sourceText,
                styledSource: atomOutcome.styledSourceWithPlaceholders,
                translation: validTranslation,
                atoms: atomOutcome.atoms,
                styleGroupID: "sg_pending",
                align: align,
                alignConfidence: alignConf,
                role: role,
                fgHex: fgHex,
                bgModel: bgModel,
                isStandaloneFormulaOrCode: isFormulaOrCode,
                isCurvedOrWordArt: isCurved,
                isProse: isProse,
                isTableCell: isTableCell,
                containerID: containerID,
                degradation: degradation,
                resolvedFontPt: avgFontPt,
                resolvedScale: 1.0,
                erasureResidual: 0.0,
                solvedLayout: nil,
                verified: false
            ))
        }

        // Build StyleGroups & pre-estimate resolvedScale
        let (updatedUnits, styleGroups) = buildStyleGroups(
            units: units,
            segmentsByID: segMap,
            effectiveTarget: effectiveTarget
        )

        return GroupingResult(
            units: updatedUnits,
            styleGroups: styleGroups,
            candidateEdges: edges,
            atomCutouts: allCutouts,
            usedAdjudicationFallback: usedFallback,
            rejectionReason: rejectionReason
        )
    }

    // MARK: - Pure Geometric Connected Components

    public static func geometricConnectedComponents(
        segments: [WordSegment],
        edges: [CandidateEdge]
    ) -> [AdjudicatedGroup] {
        var adjacency: [String: [String]] = [:]
        for edge in edges {
            adjacency[edge.a, default: []].append(edge.b)
            adjacency[edge.b, default: []].append(edge.a)
        }

        var visited = Set<String>()
        var groups: [AdjudicatedGroup] = []
        var gCounter = 1

        for seg in segments {
            guard !visited.contains(seg.id) else { continue }
            var comp: [String] = []
            var queue = [seg.id]
            visited.insert(seg.id)
            var head = 0
            while head < queue.count {
                let cur = queue[head]; head += 1
                comp.append(cur)
                for nb in adjacency[cur, default: []] where !visited.contains(nb) {
                    visited.insert(nb)
                    queue.append(nb)
                }
            }
            groups.append(AdjudicatedGroup(id: "g\(gCounter)", segmentIDs: comp))
            gCounter += 1
        }
        return groups
    }

    // MARK: - Style Groups & Initial Scale Pre-Estimation

    private static func buildStyleGroups(
        units: [LayoutUnit],
        segmentsByID: [String: WordSegment],
        effectiveTarget: String
    ) -> ([LayoutUnit], [StyleGroup]) {
        guard !units.isEmpty else { return ([], []) }

        func tierKey(_ role: LayoutTextBlock.BlockRole) -> Int {
            switch role {
            case .heading: return 0
            case .body: return 1
            case .caption: return 2
            case .badge, .button: return 3
            }
        }

        // Expected target/source em-width expansion factor for initial pre-estimation
        let targetIsCJK = effectiveTarget.lowercased().contains("chinese")
            || effectiveTarget.contains("中文")
            || effectiveTarget.lowercased().contains("japanese")
            || effectiveTarget.lowercased().contains("korean")
        let expansionRatio = targetIsCJK ? 0.80 : 1.38

        var workingUnits = units
        var styleGroups: [StyleGroup] = []
        var assigned = [Bool](repeating: false, count: workingUnits.count)
        var sgCounter = 1

        for i in workingUnits.indices where !assigned[i] {
            let anchor = workingUnits[i]
            var memberIndices = [i]
            assigned[i] = true

            for j in workingUnits.indices where !assigned[j] {
                let cand = workingUnits[j]
                guard tierKey(anchor.role) == tierKey(cand.role),
                      anchor.isTableCell == cand.isTableCell,
                      anchor.containerID == cand.containerID else { continue }
                let minPt = max(1.0, min(anchor.resolvedFontPt, cand.resolvedFontPt))
                let maxPt = max(anchor.resolvedFontPt, cand.resolvedFontPt)
                guard maxPt / minPt <= 1.22 else { continue }
                guard RegionBlockMerger.colorsSimilar(anchor.fgHex, cand.fgHex, maxChannelDelta: 45) else { continue }
                memberIndices.append(j)
                assigned[j] = true
            }

            let sgID = "sg\(sgCounter)"
            sgCounter += 1

            let sortedPts = memberIndices.map { workingUnits[$0].resolvedFontPt }.sorted()
            let medianPt = sortedPts[sortedPts.count / 2]
            let snappedPt = (medianPt * 2.0).rounded() / 2.0

            let memberSegs = memberIndices.flatMap { workingUnits[$0].segmentIDs.compactMap { segmentsByID[$0] } }
            let weight: LayoutTextBlock.FontWeight = {
                if anchor.role == .heading { return .bold }
                if memberSegs.allSatisfy(\.isBold) && !memberSegs.isEmpty { return .semibold }
                if anchor.role == .button || anchor.role == .badge { return .medium }
                return .regular
            }()

            // Pre-estimate shared scale from expansionRatio
            let minFloor = min(1.0, max(0.80, 9.0 / max(1.0, snappedPt)))
            let estScale: Double = {
                if expansionRatio <= 1.0 { return 1.0 }
                return max(minFloor, min(1.0, 1.0 / sqrt(expansionRatio)))
            }()

            let unitIDs = memberIndices.map { workingUnits[$0].id }
            for idx in memberIndices {
                workingUnits[idx].styleGroupID = sgID
                workingUnits[idx].resolvedFontPt = snappedPt
                workingUnits[idx].resolvedScale = estScale
            }

            styleGroups.append(StyleGroup(
                id: sgID,
                unitIDs: unitIDs,
                baseFontPt: snappedPt,
                resolvedScale: estScale,
                fgHex: anchor.fgHex,
                weight: weight
            ))
        }

        return (workingUnits, styleGroups)
    }

    // MARK: - Helpers

    private static func hasHorizontalBarrierBetween(
        upper: CGRect,
        lower: CGRect,
        in buffer: RGBA8Buffer,
        canvasSize: CGSize
    ) -> Bool {
        let y0 = max(0, Int(floor(Double(upper.maxY) * Double(buffer.height))))
        let y1 = min(buffer.height - 1, Int(ceil(Double(lower.minY) * Double(buffer.height))))
        guard y1 > y0 else { return false }

        let x0 = max(0, Int(floor(Double(min(upper.minX, lower.minX)) * Double(buffer.width))))
        let x1 = min(buffer.width - 1, Int(ceil(Double(max(upper.maxX, lower.maxX)) * Double(buffer.width))))
        guard x1 - x0 >= 8 else { return false }

        // A true horizontal rule/border at row `iy` must have consistent color along x0...x1
        // AND contrast sharply against BOTH `iy - 2` (above) and `iy + 2` (below) across >= 70% of the span.
        let total = x1 - x0 + 1
        for iy in y0...y1 {
            let uy = max(0, iy - 2)
            let dy = min(buffer.height - 1, iy + 2)
            guard uy < iy && dy > iy else { continue }
            let midC = buffer.pixelRGB(x: (x0 + x1) / 2, y: iy)
            var coherentHits = 0
            var contrastHits = 0
            for ix in x0...x1 {
                let c = buffer.pixelRGB(x: ix, y: iy)
                if max(abs(c.r - midC.r), abs(c.g - midC.g), abs(c.b - midC.b)) <= 32 {
                    coherentHits += 1
                }
                let cU = buffer.pixelRGB(x: ix, y: uy)
                let cD = buffer.pixelRGB(x: ix, y: dy)
                let dU = max(abs(c.r - cU.r), abs(c.g - cU.g), abs(c.b - cU.b))
                let dD = max(abs(c.r - cD.r), abs(c.g - cD.g), abs(c.b - cD.b))
                if dU >= 36 && dD >= 36 {
                    contrastHits += 1
                }
            }
            if Double(coherentHits) / Double(total) >= 0.78 && Double(contrastHits) / Double(total) >= 0.70 {
                return true
            }
        }
        _ = canvasSize
        return false
    }

    private static func mergeSwallowedOverlappingGroups(
        _ initialGroups: [AdjudicatedGroup],
        segMap: [String: WordSegment],
        documentHints: [DocumentHint],
        buffer: RGBA8Buffer?,
        canvasSize: CGSize
    ) -> [AdjudicatedGroup] {
        guard initialGroups.count >= 2 else { return initialGroups }

        var cellGroupBySeg: [String: TableCoord] = [:]
        var tableGroupBySeg: [String: String] = [:]
        for hint in documentHints {
            switch hint.kind {
            case .tableCell:
                if let tc = hint.tableCoord {
                    for sid in hint.segmentIDs {
                        cellGroupBySeg[sid] = tc
                        tableGroupBySeg[sid] = tc.tableID
                    }
                }
            case .table:
                for sid in hint.segmentIDs where tableGroupBySeg[sid] == nil {
                    tableGroupBySeg[sid] = hint.id
                }
            case .paragraph, .listItem:
                break
            }
        }

        func isIsolatedGroup(_ segs: [WordSegment]) -> Bool {
            if segs.count == 1 && (segs[0].isCodeIdentifier || segs[0].isStandaloneFormula) {
                return true
            }
            return segs.contains(where: \.isCurvedOrWordArt)
        }

        func sortSegmentIDsByRowBand(_ ids: [String]) -> [String] {
            var unique: [String] = []
            var seen = Set<String>()
            for sid in ids where seen.insert(sid).inserted {
                unique.append(sid)
            }
            let segs = unique.compactMap { segMap[$0] }
            guard segs.count >= 2 else { return unique }
            let byY = segs.sorted { $0.quad.boundingRect.midY < $1.quad.boundingRect.midY }
            var bands: [[WordSegment]] = []
            for seg in byY {
                let r = seg.quad.boundingRect
                if let lastBand = bands.last, let rep = lastBand.first {
                    let repR = rep.quad.boundingRect
                    let minH = max(1e-5, min(Double(r.height), Double(repR.height)))
                    let vOver = min(Double(r.maxY), Double(repR.maxY)) - max(Double(r.minY), Double(repR.minY))
                    if vOver / minH >= 0.35 {
                        bands[bands.count - 1].append(seg)
                        continue
                    }
                }
                bands.append([seg])
            }
            return bands.flatMap { band in
                band.sorted { $0.quad.boundingRect.minX < $1.quad.boundingRect.minX }.map(\.id)
            }
        }

        var groups = initialGroups
        var changed = true
        while changed {
            changed = false
            outer: for i in 0..<groups.count {
                let segsG = groups[i].segmentIDs.compactMap { segMap[$0] }
                guard !segsG.isEmpty, !isIsolatedGroup(segsG) else { continue }
                let rectG = Quad.enclosing(segsG.map(\.quad), in: canvasSize).boundingRect
                let areaG = Double(rectG.width * rectG.height)
                guard areaG > 0 else { continue }

                for j in (i + 1)..<groups.count {
                    let segsH = groups[j].segmentIDs.compactMap { segMap[$0] }
                    guard !segsH.isEmpty, !isIsolatedGroup(segsH) else { continue }
                    let rectH = Quad.enclosing(segsH.map(\.quad), in: canvasSize).boundingRect
                    let areaH = Double(rectH.width * rectH.height)
                    guard areaH > 0 else { continue }

                    let inter = rectG.intersection(rectH)
                    guard !inter.isNull else { continue }
                    let interArea = Double(inter.width * inter.height)
                    let minArea = min(areaG, areaH)
                    guard interArea > 0.25 * minArea else { continue }

                    // Compatibility checks
                    let gVert = segsG[0].isVertical
                    let hVert = segsH[0].isVertical
                    guard gVert == hVert else { continue }
                    guard segsG[0].containerID == segsH[0].containerID else { continue }
                    let tcG = segsG[0].tableCell ?? cellGroupBySeg[segsG[0].id]
                    let tcH = segsH[0].tableCell ?? cellGroupBySeg[segsH[0].id]
                    guard tcG == tcH else { continue }
                    guard tableGroupBySeg[segsG[0].id] == tableGroupBySeg[segsH[0].id] else { continue }

                    let angleG = segsG.map(\.angleDeg).reduce(0, +) / Double(segsG.count)
                    let angleH = segsH.map(\.angleDeg).reduce(0, +) / Double(segsH.count)
                    guard abs(angleG - angleH) <= 2.5 else { continue }

                    let fontG = segsG.map(\.fontPt).sorted()[segsG.count / 2]
                    let fontH = segsH.map(\.fontPt).sorted()[segsH.count / 2]
                    guard max(fontG, fontH) / max(1.0, min(fontG, fontH)) <= 1.45 else { continue }

                    guard RegionBlockMerger.colorsSimilar(
                        segsG[0].bgHex,
                        segsH[0].bgHex,
                        maxChannelDelta: 30
                    ) else { continue }

                    guard foregroundColorsCompatible(segsG[0].fgHex, segsH[0].fgHex) else { continue }
                    if segsG.contains(where: { isMetadataDisclosureLine($0.text) })
                        || segsH.contains(where: { isMetadataDisclosureLine($0.text) }) {
                        continue
                    }

                    if let buffer {
                        // Check against nearest segment in G to H for any horizontal/vertical barrier line
                        let hCenter = CGPoint(x: rectH.midX, y: rectH.midY)
                        if let nearestG = segsG.min(by: {
                            let ra = $0.quad.boundingRect
                            let rb = $1.quad.boundingRect
                            let da = hypot(ra.midX - hCenter.x, ra.midY - hCenter.y)
                            let db = hypot(rb.midX - hCenter.x, rb.midY - hCenter.y)
                            return da < db
                        }) {
                            let rg = nearestG.quad.boundingRect
                            let vOverlap = min(rg.maxY, rectH.maxY) - max(rg.minY, rectH.minY)
                            let minH = max(1e-5, min(rg.height, rectH.height))
                            if vOverlap / minH >= 0.30 {
                                let leftQ = rg.minX <= rectH.minX ? nearestG.quad : Quad(topLeftRect: rectH)
                                let rightQ = rg.minX <= rectH.minX ? Quad(topLeftRect: rectH) : nearestG.quad
                                if LocalCoordinateSystem.hasVerticalLineBetween(prev: leftQ, cur: rightQ, in: buffer, canvasSize: canvasSize) {
                                    continue
                                }
                            } else {
                                let upperR = rg.minY <= rectH.minY ? rg : rectH
                                let lowerR = rg.minY <= rectH.minY ? rectH : rg
                                if hasHorizontalBarrierBetween(upper: upperR, lower: lowerR, in: buffer, canvasSize: canvasSize) {
                                    continue
                                }
                            }
                        }
                    }

                    // Merge H into G (keep larger enclosing or earlier group as host, clear stale translation)
                    let mergedIDs = sortSegmentIDsByRowBand(groups[i].segmentIDs + groups[j].segmentIDs)
                    let host = groups[i]
                    groups[i] = AdjudicatedGroup(
                        id: host.id,
                        segmentIDs: mergedIDs,
                        translation: nil,
                        isProse: host.isProse,
                        role: host.role,
                        align: host.align
                    )
                    groups.remove(at: j)
                    changed = true
                    break outer
                }
            }
        }
        return readingOrderGroups(groups, segMap: segMap)
    }

    private static func readingOrderGroups(
        _ groups: [AdjudicatedGroup],
        segMap: [String: WordSegment]
    ) -> [AdjudicatedGroup] {
        groups.sorted { a, b in
            let rectA = enclosingRect(a.segmentIDs, segMap: segMap)
            let rectB = enclosingRect(b.segmentIDs, segMap: segMap)
            let minH = max(1e-4, min(Double(rectA.height), Double(rectB.height)))
            let vOver = min(Double(rectA.maxY), Double(rectB.maxY)) - max(Double(rectA.minY), Double(rectB.minY))
            if vOver / minH >= 0.40 {
                return rectA.minX < rectB.minX
            }
            return rectA.minY < rectB.minY
        }
    }

    private static func enclosingRect(_ segIDs: [String], segMap: [String: WordSegment]) -> CGRect {
        let rects = segIDs.compactMap { segMap[$0]?.quad.boundingRect }
        guard var r = rects.first else { return .zero }
        for next in rects.dropFirst() { r = r.union(next) }
        return r
    }

    private static func inferRole(
        groupSegs: [WordSegment],
        sourceText: String,
        fontPt: Double,
        allSegments: [WordSegment],
        isTableCell: Bool
    ) -> LayoutTextBlock.BlockRole {
        if isTableCell { return .body }
        let pts = allSegments.map(\.fontPt).sorted()
        let medianPt = pts.isEmpty ? 12.0 : pts[pts.count / 2]
        let allBold = groupSegs.allSatisfy(\.isBold)
        let endsPunct = sourceText.last.map { [".", "。", "!", "！", "?", "？"].contains($0) } ?? false

        if groupSegs.count <= 2 && sourceText.count <= 90 && !endsPunct && !sourceText.contains("=") {
            if fontPt >= max(14.5, medianPt * 1.24) || (allBold && fontPt >= medianPt * 0.96) {
                return .heading
            }
        }
        if fontPt <= medianPt * 0.84 {
            return .caption
        }
        return .body
    }

    private static func inferAlignment(
        groupSegs: [WordSegment],
        unitQuad: Quad,
        hintAlignment: LayoutTextBlock.TextAlign?,
        explicitAlign: LayoutTextBlock.TextAlign?,
        role: LayoutTextBlock.BlockRole
    ) -> (LayoutTextBlock.TextAlign, Double) {
        if let explicitAlign { return (explicitAlign, 0.9) }
        if let hintAlignment { return (hintAlignment, 0.85) }
        if role == .button || role == .badge { return (.center, 0.85) }

        let distinctRows = Set(groupSegs.map { Int(($0.quad.boundingRect.midY * 100).rounded()) })
        if distinctRows.count >= 2 {
            let minXs = groupSegs.map { Double($0.quad.boundingRect.minX) }
            let midXs = groupSegs.map { Double($0.quad.boundingRect.midX) }
            let xSpread = (minXs.max() ?? 0) - (minXs.min() ?? 0)
            let midSpread = (midXs.max() ?? 0) - (midXs.min() ?? 0)
            if midSpread < 0.015 && xSpread > 0.015 {
                return (.center, 0.82)
            }
            if xSpread <= 0.015 {
                return (.leading, 0.88)
            }
            return (.leading, 0.55)
        }

        let r = unitQuad.boundingRect
        if r.maxX >= 0.88 && r.width <= 0.22 {
            return (.trailing, 0.72)
        }
        return (.leading, 0.70)
    }

    private static func initialBgModel(fromHex hex: String) -> LocalBackgroundModel {
        if let rgb = RegionBlockMerger.parseHexRGB(hex) {
            return .solid(r: UInt8(rgb.r), g: UInt8(rgb.g), b: UInt8(rgb.b))
        }
        return .solid(r: 255, g: 255, b: 255)
    }

    private static func isNeutralLowChromaPair(_ hexA: String, _ hexB: String, maxLumDelta: Double) -> Bool {
        guard let a = RegionBlockMerger.parseHexRGB(hexA),
              let b = RegionBlockMerger.parseHexRGB(hexB) else {
            return false
        }
        let chromaA = max(a.r, a.g, a.b) - min(a.r, a.g, a.b)
        let chromaB = max(b.r, b.g, b.b) - min(b.r, b.g, b.b)
        let lumA = 0.299 * Double(a.r) + 0.587 * Double(a.g) + 0.114 * Double(a.b)
        let lumB = 0.299 * Double(b.r) + 0.587 * Double(b.g) + 0.114 * Double(b.b)
        return max(chromaA, chromaB) <= 32 && abs(lumA - lumB) <= maxLumDelta
    }

    private static func foregroundColorsCompatible(_ hexA: String, _ hexB: String) -> Bool {
        guard let a = RegionBlockMerger.parseHexRGB(hexA),
              let b = RegionBlockMerger.parseHexRGB(hexB) else {
            return true
        }
        let maxChan = max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
        let lumA = 0.299 * Double(a.r) + 0.587 * Double(a.g) + 0.114 * Double(a.b)
        let lumB = 0.299 * Double(b.r) + 0.587 * Double(b.g) + 0.114 * Double(b.b)
        return maxChan <= 48 && abs(lumA - lumB) <= 42.0
    }

    private static func isMetadataDisclosureLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 40 else { return false }
        if t.hasSuffix(">") || t.hasSuffix("›") || t.hasSuffix("▸") || t.hasSuffix("▾") {
            let wordCount = t.split(whereSeparator: \.isWhitespace).count
            if wordCount <= 6 {
                return true
            }
        }
        return false
    }
}
