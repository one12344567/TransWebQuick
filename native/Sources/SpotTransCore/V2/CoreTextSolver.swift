import CoreGraphics
import CoreText
import Foundation

// MARK: - CoreText Line Layout & Atom CTRunDelegate

private final class AtomRunMetricsBox {
    let ascent: CGFloat
    let descent: CGFloat
    let width: CGFloat

    init(ascent: CGFloat, descent: CGFloat, width: CGFloat) {
        self.ascent = ascent
        self.descent = descent
        self.width = width
    }
}

private let kSpotTransAtomIDKey = NSAttributedString.Key("SpotTransAtomID")
private let kSpotTransAtomBaselineKey = NSAttributedString.Key("SpotTransAtomBaselineOffset")
private let kSpotTransAtomWidthKey = NSAttributedString.Key("SpotTransAtomWidth")
private let kSpotTransAtomHeightKey = NSAttributedString.Key("SpotTransAtomHeight")

private func makeAtomRunDelegate(ascent: CGFloat, descent: CGFloat, width: CGFloat) -> CTRunDelegate? {
    let box = AtomRunMetricsBox(ascent: ascent, descent: descent, width: width)
    let refCon = Unmanaged.passRetained(box).toOpaque()
    var callbacks = CTRunDelegateCallbacks(
        version: kCTRunDelegateVersion1,
        dealloc: { ptr in
            Unmanaged<AtomRunMetricsBox>.fromOpaque(ptr).release()
        },
        getAscent: { ptr in
            Unmanaged<AtomRunMetricsBox>.fromOpaque(ptr).takeUnretainedValue().ascent
        },
        getDescent: { ptr in
            Unmanaged<AtomRunMetricsBox>.fromOpaque(ptr).takeUnretainedValue().descent
        },
        getWidth: { ptr in
            Unmanaged<AtomRunMetricsBox>.fromOpaque(ptr).takeUnretainedValue().width
        }
    )
    return CTRunDelegateCreate(&callbacks, refCon)
}

public struct CoreTextLineMeasureResult: @unchecked Sendable {
    public let fits: Bool
    public let solvedLayout: SolvedUnitLayout
    public let ctLines: [(line: CTLine, originPt: CGPoint, atomPlacements: [SolvedAtomPlacement])]
    public let requiredHeightPt: Double
    public let truncated: Bool
    public let missingAtomIDs: [String]
}

/// Single `CTTypesetter` engine used identically for BOTH measurement and rendering.
public enum CoreTextLineLayout {

    public static func measure(
        unit: LayoutUnit,
        unitIndex: Int,
        text: String,
        fontPt: Double,
        weight: LayoutTextBlock.FontWeight,
        lineSpacingPt: Double,
        territoryMap: TerritoryLabelMap?,
        useTerritory: Bool,
        canvasSize: CGSize
    ) -> CoreTextLineMeasureResult {
        let quadW = max(8.0, unit.quad.widthPt(in: canvasSize))
        let quadH = max(8.0, unit.quad.heightPt(in: canvasSize))
        let origRect = unit.quad.boundingRectPt(in: canvasSize)

        let baseFontPt = max(1.0, unit.resolvedFontPt > 0 ? unit.resolvedFontPt : fontPt)
        let atomScale = min(1.0, fontPt / baseFontPt)

        let attrStr = buildAttributedString(
            text: text,
            atoms: unit.atoms,
            fontPt: fontPt,
            weight: weight,
            fgHex: unit.fgHex,
            atomScale: atomScale
        )

        let totalLength = attrStr.length
        let plainNS = attrStr.string as NSString
        guard totalLength > 0 else {
            let emptyLayout = SolvedUnitLayout(
                localBoundsPt: CGRect(x: 0, y: 0, width: quadW, height: quadH),
                canvasFramePt: origRect,
                fontPt: fontPt,
                lineSpacingPt: lineSpacingPt,
                lines: []
            )
            return CoreTextLineMeasureResult(
                fits: false,
                solvedLayout: emptyLayout,
                ctLines: [],
                requiredHeightPt: 0,
                truncated: true,
                missingAtomIDs: unit.atoms.map(\.id)
            )
        }

        // Determine maximum vertical height available in local coordinates
        let angleDeg = unit.quad.angleDeg(in: canvasSize)
        let isTilted = abs(angleDeg) >= 2.0
        let maxHeightPt: Double = {
            if !useTerritory || territoryMap == nil {
                return quadH + 1.5
            }
            if !isTilted,
               let tBounds = territoryMap?.territoryBoundsPt(forUnitIndex: Int32(unitIndex)) {
                return max(quadH, Double(tBounds.maxY - origRect.minY))
            }
            return quadH + 1.5
        }()

        let typesetter = CTTypesetterCreateWithAttributedString(attrStr)
        let approxLineH = max(fontPt * 1.22, 8.0)
        let singleLineSlack = max(3.5, fontPt * 0.35)
        let isMultiLineAllowed = unit.isProse || (maxHeightPt >= approxLineH * 1.8)

        var utf16Offset = 0
        var yLocal = 0.0
        var lines: [SolvedLineRun] = []
        var ctLines: [(line: CTLine, originPt: CGPoint, atomPlacements: [SolvedAtomPlacement])] = []
        var allFits = true
        var outOfTerritory = false
        var placedAtomIDs = Set<String>()
        var minLocalX = 0.0
        var maxLocalX = quadW
        var maxLocalY = 0.0
        var fullRequiredHeightPt = 0.0

        while utf16Offset < totalLength {
            // Query horizontal span available at `yLocal`
            let span: (minX: Double, maxX: Double)
            if !outOfTerritory, useTerritory, let territoryMap {
                let queryLineH = isTilted ? min(approxLineH, max(4.0, quadH * 0.9)) : approxLineH
                let spans = territoryMap.availableLocalSpans(
                    forUnitIndex: Int32(unitIndex),
                    quad: unit.quad,
                    atLocalY: yLocal,
                    lineHeightPt: queryLineH
                )
                if let picked = selectSpan(from: spans, quadWidthPt: quadW, align: unit.align) {
                    if isTilted {
                        // Allow tilted labels to expand horizontally up to +25% of quadW when TerritoryMap owns those cells
                        let clampedMin = max(-0.25 * quadW, picked.minX)
                        let clampedMax = min(1.25 * quadW, picked.maxX)
                        if yLocal < quadH * 0.5 {
                            span = (min(0.0, clampedMin), max(quadW, clampedMax))
                        } else {
                            span = (clampedMin, max(clampedMin + 4.0, clampedMax))
                        }
                    } else {
                        span = picked
                    }
                } else if yLocal < quadH * 0.5 {
                    span = (0.0, quadW)
                } else {
                    // Territory ran out; continue measuring unconstrained solely to compute accurate requiredHeightPt
                    allFits = false
                    outOfTerritory = true
                    span = (0.0, quadW)
                }
            } else {
                span = (0.0, quadW)
            }

            let availWidth = max(4.0, span.maxX - span.minX)
            let count = CTTypesetterSuggestLineBreakWithOffset(typesetter, utf16Offset, availWidth, 0.0)
            if count <= 0 {
                allFits = false
                outOfTerritory = true
                break
            }

            // Flag undesirable mid-word ASCII chopping on single-line / tight-height units,
            // while allowing long ASCII words in multi-line units to wrap if they fit multi-line.
            let nextOffset = utf16Offset + count
            if nextOffset < totalLength && !isMultiLineAllowed {
                let prevChar = plainNS.character(at: nextOffset - 1)
                let nextChar = plainNS.character(at: nextOffset)
                if isASCIILetterOrDigit(prevChar) && isASCIILetterOrDigit(nextChar) {
                    allFits = false
                }
            }

            let ctLine = CTTypesetterCreateLine(typesetter, CFRangeMake(utf16Offset, count))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = Double(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
            if lineWidth > availWidth + 1.0 {
                allFits = false
            }

            let originX: Double
            switch unit.align {
            case .leading:
                originX = span.minX
            case .center:
                originX = span.minX + max(0.0, (availWidth - lineWidth) * 0.5)
            case .trailing:
                originX = span.maxX - lineWidth
            }

            let baselineY = yLocal + Double(ascent)
            let lineTopY = yLocal
            let lineBotY = yLocal + Double(ascent + descent)
            fullRequiredHeightPt = max(fullRequiredHeightPt, lineBotY)

            let isSingleLineRender = lines.isEmpty && (nextOffset >= totalLength)
            let effectiveMaxH: Double = {
                if (lines.isEmpty && (!useTerritory || isTilted)) || isSingleLineRender {
                    return max(maxHeightPt, quadH + singleLineSlack)
                }
                return maxHeightPt
            }()

            if lineBotY > effectiveMaxH + 1.0 {
                allFits = false
                outOfTerritory = true
            }

            if !outOfTerritory {
                // Extract atom run placements from the exact CTLine
                var atomPlacements: [SolvedAtomPlacement] = []
                if let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] {
                    for run in runs {
                        guard let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any],
                              let atomID = attrs[kSpotTransAtomIDKey] as? String else {
                            continue
                        }
                        let runRange = CTRunGetStringRange(run)
                        let xOffset = Double(CTLineGetOffsetForStringIndex(ctLine, runRange.location, nil))
                        let atomW = (attrs[kSpotTransAtomWidthKey] as? Double) ?? 12.0
                        let atomH = (attrs[kSpotTransAtomHeightKey] as? Double) ?? fontPt
                        let baseOff = (attrs[kSpotTransAtomBaselineKey] as? Double) ?? 0.0
                        let atomFrame = CGRect(
                            x: originX + xOffset,
                            y: baselineY - baseOff - atomH,
                            width: atomW,
                            height: atomH
                        )
                        atomPlacements.append(SolvedAtomPlacement(
                            atomID: atomID,
                            frameInLocalPt: atomFrame,
                            baselineOffsetPt: baseOff
                        ))
                        placedAtomIDs.insert(atomID)
                    }
                }

                let lineText = plainNS.substring(with: NSRange(location: utf16Offset, length: count))
                let boundsPt = CGRect(x: originX, y: lineTopY, width: lineWidth, height: Double(ascent + descent))
                let originPt = CGPoint(x: originX, y: baselineY)

                lines.append(SolvedLineRun(
                    utf16Start: utf16Offset,
                    utf16Length: count,
                    text: lineText,
                    originPt: originPt,
                    boundsPt: boundsPt,
                    ascentPt: Double(ascent),
                    descentPt: Double(descent),
                    atomPlacements: atomPlacements
                ))
                ctLines.append((ctLine, originPt, atomPlacements))

                minLocalX = min(minLocalX, boundsPt.minX)
                maxLocalX = max(maxLocalX, boundsPt.maxX)
                maxLocalY = max(maxLocalY, boundsPt.maxY)
            }

            utf16Offset += count
            if utf16Offset < totalLength {
                yLocal = lineBotY + lineSpacingPt
            } else {
                yLocal = lineBotY
            }
        }

        let truncated = outOfTerritory || (utf16Offset < totalLength)
        let missingAtoms = unit.atoms.map(\.id).filter { !placedAtomIDs.contains($0) }
        let fits = allFits && !truncated && missingAtoms.isEmpty

        let localBounds = CGRect(
            x: minLocalX,
            y: 0,
            width: max(quadW, maxLocalX - minLocalX),
            height: max(quadH, maxLocalY)
        )
        let canvasFrame = computeCanvasAABB(forLocalRect: localBounds, quad: unit.quad, canvasSize: canvasSize)

        let solved = SolvedUnitLayout(
            localBoundsPt: localBounds,
            canvasFramePt: canvasFrame,
            fontPt: fontPt,
            lineSpacingPt: lineSpacingPt,
            lines: lines
        )
        return CoreTextLineMeasureResult(
            fits: fits,
            solvedLayout: solved,
            ctLines: ctLines,
            requiredHeightPt: max(maxLocalY, fullRequiredHeightPt),
            truncated: truncated,
            missingAtomIDs: missingAtoms
        )
    }

    // MARK: - Attributed String Builder with CTRunDelegate

    private static func buildAttributedString(
        text: String,
        atoms: [Atom],
        fontPt: Double,
        weight: LayoutTextBlock.FontWeight,
        fgHex: String,
        atomScale: Double
    ) -> NSAttributedString {
        let useLatinFont = !stringContainsCJK(text)
        let regularFont = makeCTFont(fontPt: fontPt, weight: weight, useLatinFont: useLatinFont)
        let boldFont = makeCTFont(fontPt: fontPt, weight: .bold, useLatinFont: useLatinFont)
        let fgColor = makeCGColor(hex: fgHex)
        let fontAscent = CTFontGetAscent(regularFont)
        let fontDescent = CTFontGetDescent(regularFont)
        let atomMap = Dictionary(uniqueKeysWithValues: atoms.map { ($0.id, $0) })

        let segments = parseBoldAndAtomTokens(text)
        let result = NSMutableAttributedString()

        for seg in segments {
            switch seg {
            case .text(let str, let isBold):
                guard !str.isEmpty else { continue }
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): isBold ? boldFont : regularFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor
                ]
                result.append(NSAttributedString(string: str, attributes: attrs))

            case .atom(let atomID):
                guard let atom = atomMap[atomID] else {
                    let attrs: [NSAttributedString.Key: Any] = [
                        NSAttributedString.Key(kCTFontAttributeName as String): regularFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor
                    ]
                    result.append(NSAttributedString(string: "⟦\(atomID)⟧", attributes: attrs))
                    continue
                }
                let w = CGFloat(max(4.0, atom.advanceWidthPt * atomScale))
                let h = CGFloat(max(4.0, atom.heightPt * atomScale))
                let baseOff = CGFloat(atom.baselineOffsetPt * atomScale)
                let runAscent = max(fontAscent * 0.65, h + max(0.0, baseOff))
                let runDescent = max(fontDescent * 0.35, max(0.0, -baseOff))

                var attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): regularFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
                    kSpotTransAtomIDKey: atom.id,
                    kSpotTransAtomBaselineKey: Double(baseOff),
                    kSpotTransAtomWidthKey: Double(w),
                    kSpotTransAtomHeightKey: Double(h)
                ]
                if let delegate = makeAtomRunDelegate(ascent: runAscent, descent: runDescent, width: w) {
                    attrs[NSAttributedString.Key(kCTRunDelegateAttributeName as String)] = delegate
                }
                result.append(NSAttributedString(string: "\u{FFFC}", attributes: attrs))
            }
        }
        return result
    }

    private enum InlineSegment {
        case text(String, isBold: Bool)
        case atom(String)
    }

    private static func parseBoldAndAtomTokens(_ input: String) -> [InlineSegment] {
        // First split **bold** markers, then split ⟦A0⟧ placeholders inside each chunk
        var boldChunks: [(String, Bool)] = []
        var idx = input.startIndex
        var isBold = false
        while idx < input.endIndex {
            if let marker = input[idx...].range(of: "**") {
                let prefix = String(input[idx..<marker.lowerBound])
                if !prefix.isEmpty { boldChunks.append((prefix, isBold)) }
                isBold.toggle()
                idx = marker.upperBound
            } else {
                let rem = String(input[idx...])
                if !rem.isEmpty { boldChunks.append((rem, isBold)) }
                break
            }
        }

        var output: [InlineSegment] = []
        let pattern = #"⟦(A\d+)⟧"#
        let regex = try? NSRegularExpression(pattern: pattern, options: [])

        for (chunk, bold) in boldChunks {
            guard let regex else {
                output.append(.text(chunk, isBold: bold))
                continue
            }
            let ns = chunk as NSString
            let matches = regex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
            var loc = 0
            for m in matches {
                if m.range.location > loc {
                    let sub = ns.substring(with: NSRange(location: loc, length: m.range.location - loc))
                    output.append(.text(sub, isBold: bold))
                }
                let atomID = ns.substring(with: m.range(at: 1))
                output.append(.atom(atomID))
                loc = m.range.location + m.range.length
            }
            if loc < ns.length {
                output.append(.text(ns.substring(from: loc), isBold: bold))
            }
        }
        return output
    }

    private static func selectSpan(
        from spans: [(minX: Double, maxX: Double)],
        quadWidthPt: Double,
        align: LayoutTextBlock.TextAlign
    ) -> (minX: Double, maxX: Double)? {
        guard !spans.isEmpty else { return nil }
        let anchorX: Double
        switch align {
        case .leading: anchorX = min(quadWidthPt * 0.25, 4.0)
        case .center: anchorX = quadWidthPt * 0.5
        case .trailing: anchorX = max(0.0, quadWidthPt - 4.0)
        }
        if let containing = spans.first(where: { $0.minX <= anchorX + 2.0 && $0.maxX >= anchorX - 2.0 }) {
            return containing
        }
        return spans.filter { $0.maxX > -4.0 && $0.minX < quadWidthPt + 4.0 }
            .max(by: { ($0.maxX - $0.minX) < ($1.maxX - $1.minX) })
    }

    private static func computeCanvasAABB(
        forLocalRect localRect: CGRect,
        quad: Quad,
        canvasSize: CGSize
    ) -> CGRect {
        let hToLocal = quad.homographyMatrix(forCanvasSize: canvasSize)
        guard let hToCanvas = hToLocal.inverted() else {
            return quad.boundingRectPt(in: canvasSize)
        }
        let corners = [
            hToCanvas.apply(to: CGPoint(x: localRect.minX, y: localRect.minY)),
            hToCanvas.apply(to: CGPoint(x: localRect.maxX, y: localRect.minY)),
            hToCanvas.apply(to: CGPoint(x: localRect.maxX, y: localRect.maxY)),
            hToCanvas.apply(to: CGPoint(x: localRect.minX, y: localRect.maxY))
        ]
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    private static func makeCTFont(
        fontPt: Double,
        weight: LayoutTextBlock.FontWeight,
        useLatinFont: Bool = false
    ) -> CTFont {
        let fontName: String
        if useLatinFont {
            switch weight {
            case .bold: fontName = "HelveticaNeue-Bold"
            case .semibold, .medium: fontName = "HelveticaNeue-Medium"
            case .regular: fontName = "HelveticaNeue"
            }
        } else {
            switch weight {
            case .bold: fontName = "PingFangSC-Semibold"
            case .semibold: fontName = "PingFangSC-Medium"
            case .medium: fontName = "PingFangSC-Medium"
            case .regular: fontName = "PingFangSC-Regular"
            }
        }
        return CTFontCreateWithName(fontName as CFString, CGFloat(fontPt), nil)
    }

    private static func stringContainsCJK(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (v >= 0x4E00 && v <= 0x9FFF)
                || (v >= 0x3400 && v <= 0x4DBF)
                || (v >= 0x3040 && v <= 0x30FF)
                || (v >= 0xAC00 && v <= 0xD7AF)
                || (v >= 0xF900 && v <= 0xFAFF) {
                return true
            }
        }
        return false
    }

    private static func makeCGColor(hex: String) -> CGColor {
        if let rgb = RegionBlockMerger.parseHexRGB(hex) {
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let comps: [CGFloat] = [CGFloat(rgb.r) / 255.0, CGFloat(rgb.g) / 255.0, CGFloat(rgb.b) / 255.0, 1.0]
            return CGColor(colorSpace: space, components: comps) ?? CGColor(gray: 0.1, alpha: 1.0)
        }
        return CGColor(gray: 0.1, alpha: 1.0)
    }

    private static func isASCIILetterOrDigit(_ codeUnit: unichar) -> Bool {
        (codeUnit >= 0x30 && codeUnit <= 0x39)
            || (codeUnit >= 0x41 && codeUnit <= 0x5A)
            || (codeUnit >= 0x61 && codeUnit <= 0x7A)
    }
}

// MARK: - Unit Verifier

public struct UnitVerificationResult: Equatable, Sendable {
    public let passed: Bool
    public let truncated: Bool
    public let missingAtomIDs: [String]
    public let underMinScale: Bool
    public let residualFailed: Bool
    public let rawLatexLeakage: Bool

    public init(
        passed: Bool,
        truncated: Bool,
        missingAtomIDs: [String],
        underMinScale: Bool,
        residualFailed: Bool,
        rawLatexLeakage: Bool
    ) {
        self.passed = passed
        self.truncated = truncated
        self.missingAtomIDs = missingAtomIDs
        self.underMinScale = underMinScale
        self.residualFailed = residualFailed
        self.rawLatexLeakage = rawLatexLeakage
    }
}

public enum UnitVerifier {
    public static func verify(
        unit: LayoutUnit,
        measureResult: CoreTextLineMeasureResult?,
        atomCutouts: [String: CGImage]
    ) -> UnitVerificationResult {
        guard unit.degradation == .inPlace || unit.degradation == .elasticCanvas else {
            return UnitVerificationResult(
                passed: false,
                truncated: false,
                missingAtomIDs: [],
                underMinScale: false,
                residualFailed: false,
                rawLatexLeakage: false
            )
        }

        let translation = unit.translation ?? ""
        let placeholderCheck = AtomDetector.validatePlaceholders(in: translation, expectedAtoms: unit.atoms)
        let rawLatex = placeholderCheck.hasRawLatexLeakage || AtomDetector.containsRawLatexLeakage(translation)
        let residualFailed = (unit.bgModel == .textured) || (unit.erasureResidual > InkLayering.residualRollbackThreshold)
        let underMinScale = (unit.resolvedScale < 0.80 - 1e-6) || (unit.resolvedFontPt < 9.0 - 1e-6)

        let truncated: Bool
        var missingAtoms = placeholderCheck.missingAtomIDs
        if let measureResult {
            truncated = measureResult.truncated || !measureResult.fits
            for id in measureResult.missingAtomIDs where !missingAtoms.contains(id) {
                missingAtoms.append(id)
            }
            for line in measureResult.solvedLayout.lines {
                for placement in line.atomPlacements {
                    if placement.frameInLocalPt.width <= 0.5 || placement.frameInLocalPt.height <= 0.5 {
                        if !missingAtoms.contains(placement.atomID) { missingAtoms.append(placement.atomID) }
                    }
                    if atomCutouts[placement.atomID] == nil && !unit.atoms.isEmpty {
                        // Cutout optional when tests run without source buffer, but verify placement exists
                    }
                }
            }
        } else {
            truncated = true
        }

        let passed = !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !truncated
            && missingAtoms.isEmpty
            && placeholderCheck.unexpectedPlaceholders.isEmpty
            && placeholderCheck.duplicateAtomIDs.isEmpty
            && !underMinScale
            && !residualFailed
            && !rawLatex

        return UnitVerificationResult(
            passed: passed,
            truncated: truncated,
            missingAtomIDs: missingAtoms,
            underMinScale: underMinScale,
            residualFailed: residualFailed,
            rawLatexLeakage: rawLatex
        )
    }
}

// MARK: - Unified CoreTextSolver (6-Step Backoff + StyleGroup + Render + Diagnostics)

public struct CoreTextSolveResult: Sendable {
    public var units: [LayoutUnit]
    public var styleGroups: [StyleGroup]
    public var renderedOverlayImage: CGImage
    public var renderedBuffer: RGBA8Buffer
    public var elasticBaseImage: CGImage?
    public var elasticRenderedImage: CGImage?
    public var elasticCanvasSize: CGSize?
    public var elasticSeams: [ElasticCutSeam]
    public var territoryMap: TerritoryLabelMap
    public var diagnostics: SceneDiagnostics

    public init(
        units: [LayoutUnit],
        styleGroups: [StyleGroup],
        renderedOverlayImage: CGImage,
        renderedBuffer: RGBA8Buffer,
        elasticBaseImage: CGImage? = nil,
        elasticRenderedImage: CGImage? = nil,
        elasticCanvasSize: CGSize? = nil,
        elasticSeams: [ElasticCutSeam] = [],
        territoryMap: TerritoryLabelMap,
        diagnostics: SceneDiagnostics
    ) {
        self.units = units
        self.styleGroups = styleGroups
        self.renderedOverlayImage = renderedOverlayImage
        self.renderedBuffer = renderedBuffer
        self.elasticBaseImage = elasticBaseImage
        self.elasticRenderedImage = elasticRenderedImage
        self.elasticCanvasSize = elasticCanvasSize
        self.elasticSeams = elasticSeams
        self.territoryMap = territoryMap
        self.diagnostics = diagnostics
    }
}

public enum CoreTextSolver {

    /// Solves all `units` grouped by `styleGroups` using a single `CTTypesetter` for both measure and draw,
    /// executes the exact 6-step backoff order (with optional `V2ConciseRewriteBackend` & `ElasticCanvasPlanner`),
    /// runs `UnitVerifier` per unit, and renders verified units onto `renderedOverlayImage`.
    public static func solveAll(
        units: [LayoutUnit],
        styleGroups: [StyleGroup],
        sourceImage: CGImage,
        erasedImage: CGImage,
        territoryMap: TerritoryLabelMap,
        atomCutouts: [String: CGImage],
        canvasSize: CGSize,
        protectedPixelMask: [UInt8]? = nil,
        obstacleMutationCount: Int = 0,
        residualRollbackCount: Int = 0,
        tableHeaderCols: Int = 0,
        tableDataCols: Int = 0,
        effectiveTarget: String = "Chinese (Simplified)",
        conciseRewriter: V2ConciseRewriteBackend? = nil,
        enableElasticCanvas: Bool = true
    ) async -> CoreTextSolveResult {
        let srgbSource = LocalCoordinateSystem.normalizeSRGB(sourceImage)
        let srgbErased = LocalCoordinateSystem.normalizeSRGB(erasedImage)
        let sourceBuffer = RGBA8Buffer(cgImage: srgbSource) ?? RGBA8Buffer(width: max(1, srgbSource.width), height: max(1, srgbSource.height))
        var erasedBuffer = RGBA8Buffer(cgImage: srgbErased) ?? sourceBuffer

        var workingUnits = units
        var workingGroups = styleGroups
        var measureByUnitID: [String: CoreTextLineMeasureResult] = [:]
        var elasticCandidates = Set<String>()

        // If streaming `solveGroup` temporarily downgraded an overflowing prose/table unit to `.lens`
        // (because streaming runs with `enableElasticCanvas = false`), re-open it here when
        // `enableElasticCanvas` is enabled so ElasticCanvasPlanner can rescue it.
        if enableElasticCanvas {
            for idx in workingUnits.indices {
                let u = workingUnits[idx]
                if u.degradation == .lens
                    && !u.verified
                    && u.solvedLayout == nil
                    && (u.isProse || u.isTableCell)
                    && !u.isStandaloneFormulaOrCode
                    && !u.isCurvedOrWordArt
                    && u.bgModel != .textured
                    && u.erasureResidual <= InkLayering.residualRollbackThreshold
                    && !(u.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    workingUnits[idx].degradation = .inPlace
                }
            }
        }

        // Solve each StyleGroup using the 6-step backoff
        for gIdx in workingGroups.indices {
            await solveStyleGroup(
                groupIndex: gIdx,
                workingGroups: &workingGroups,
                workingUnits: &workingUnits,
                settledUnitIDs: [],
                territoryMap: territoryMap,
                canvasSize: canvasSize,
                effectiveTarget: effectiveTarget,
                conciseRewriter: conciseRewriter,
                enableElasticCanvas: enableElasticCanvas,
                measureByUnitID: &measureByUnitID,
                elasticCandidates: &elasticCandidates
            )
        }

        // Step 6 ElasticCanvas resolution if any prose/table units overflowed and requested elastic seams
        var elasticBaseImg: CGImage? = nil
        var elasticRenderedImg: CGImage? = nil
        var elasticCanvasSize: CGSize? = nil
        var elasticSeams: [ElasticCutSeam] = []
        var activeTerritory = territoryMap
        var activeSourceBuffer = sourceBuffer
        var activeProtectedMask: [UInt8]? = protectedPixelMask

        if enableElasticCanvas && !elasticCandidates.isEmpty {
            var candidateSeams: [ElasticCutSeam] = []
            var seamSeq = 1
            for uIdx in workingUnits.indices where elasticCandidates.contains(workingUnits[uIdx].id) {
                let u = workingUnits[uIdx]
                let neededH = measureByUnitID[u.id]?.requiredHeightPt ?? (u.quad.heightPt(in: canvasSize) * 1.45)
                let availH = u.quad.heightPt(in: canvasSize)
                let extra = max(18.0, ceil(neededH - availH + 8.0))
                if let seam = ElasticCanvasPlanner.detectLegalHorizontalSeam(
                    below: u,
                    allUnits: workingUnits,
                    buffer: erasedBuffer,
                    canvasSize: canvasSize,
                    requiredDeltaPt: extra,
                    seamID: "seam\(seamSeq)"
                ) {
                    candidateSeams.append(seam)
                    seamSeq += 1
                } else {
                    workingUnits[uIdx].degradation = .lens
                    workingUnits[uIdx].verified = false
                }
            }

            if !candidateSeams.isEmpty {
                let splicedErased = ElasticCanvasPlanner.applySeams(
                    candidateSeams,
                    to: erasedBuffer,
                    units: workingUnits,
                    canvasSize: canvasSize
                )
                let splicedSource = ElasticCanvasPlanner.applySeams(
                    candidateSeams,
                    to: sourceBuffer,
                    units: workingUnits,
                    canvasSize: canvasSize
                )
                elasticSeams = splicedErased.appliedSeams
                elasticCanvasSize = splicedErased.elasticCanvasSize
                elasticBaseImg = splicedErased.elasticBaseImage
                erasedBuffer = splicedErased.elasticBuffer
                activeSourceBuffer = splicedSource.elasticBuffer
                workingUnits = splicedErased.units

                // Expand territory headroom for elastic-candidate units and rebuild TerritoryLabelMap
                for uIdx in workingUnits.indices where elasticCandidates.contains(workingUnits[uIdx].id) {
                    let u = workingUnits[uIdx]
                    let midXPt = Double(u.quad.boundingRectPt(in: splicedErased.elasticCanvasSize).midX)
                    let matchingSeam = elasticSeams.first { s in
                        s.axis == .horizontal && (s.spanRangePt?.contains(midXPt) ?? true)
                            && Double(u.quad.boundingRectPt(in: splicedErased.elasticCanvasSize).maxY) <= s.positionPt + s.deltaPt + 2.0
                    }
                    if let matchingSeam {
                        workingUnits[uIdx].degradation = .elasticCanvas
                        // Extend quad bottom slightly into newly created elastic strip so seed reaches it
                        let newH = Double(splicedErased.elasticCanvasSize.height)
                        let addNorm = CGFloat(max(0.0, matchingSeam.deltaPt - 2.0) / max(1.0, newH))
                        workingUnits[uIdx].quad.bl.y = min(0.999, workingUnits[uIdx].quad.bl.y + addNorm)
                        workingUnits[uIdx].quad.br.y = min(0.999, workingUnits[uIdx].quad.br.y + addNorm)
                    } else {
                        workingUnits[uIdx].degradation = .lens
                    }
                }

                let rebuiltTerritory = TerritoryMapBuilder.build(
                    units: workingUnits,
                    canvasSize: splicedErased.elasticCanvasSize,
                    sourceBuffer: activeSourceBuffer,
                    protectedPixelMask: nil
                )
                activeTerritory = rebuiltTerritory.territoryMap
                if let mask = protectedPixelMask,
                   mask.count == sourceBuffer.width * sourceBuffer.height {
                    activeProtectedMask = ElasticCanvasPlanner.applySeamsToMask(
                        elasticSeams,
                        mask: mask,
                        width: sourceBuffer.width,
                        height: sourceBuffer.height,
                        canvasSize: canvasSize
                    )
                }

                // Re-measure all in-place and elastic units in the elastic canvas
                measureByUnitID.removeAll()
                let activeCanvas = splicedErased.elasticCanvasSize
                let sgMap = Dictionary(uniqueKeysWithValues: workingGroups.map { ($0.id, $0) })
                for uIdx in workingUnits.indices {
                    let u = workingUnits[uIdx]
                    guard u.degradation == .inPlace || u.degradation == .elasticCanvas,
                          let text = u.translation, !text.isEmpty else { continue }
                    let sg = sgMap[u.styleGroupID]
                    let weight = sg?.weight ?? .regular

                    if elasticCandidates.contains(u.id) && u.degradation == .elasticCanvas {
                        let basePt = max(9.0, sg?.baseFontPt ?? (u.resolvedFontPt / max(0.80, u.resolvedScale)))
                        let minFloor = min(1.0, max(0.80, 9.0 / basePt))

                        // Try initialScale (1.0) -> Step 3 (tight spacing 0.12*fontPt) -> Step 4 (scale down to minFloor)
                        var resolvedMeasure: CoreTextLineMeasureResult? = nil
                        var resolvedFont = max(9.0, basePt)
                        var resolvedScale = 1.0

                        let step1_2 = CoreTextLineLayout.measure(
                            unit: u, unitIndex: uIdx, text: text,
                            fontPt: resolvedFont, weight: weight,
                            lineSpacingPt: max(2.0, resolvedFont * 0.22),
                            territoryMap: activeTerritory, useTerritory: true,
                            canvasSize: activeCanvas
                        )
                        if step1_2.fits {
                            resolvedMeasure = step1_2
                        } else {
                            let step3 = CoreTextLineLayout.measure(
                                unit: u, unitIndex: uIdx, text: text,
                                fontPt: resolvedFont, weight: weight,
                                lineSpacingPt: max(1.0, resolvedFont * 0.12),
                                territoryMap: activeTerritory, useTerritory: true,
                                canvasSize: activeCanvas
                            )
                            if step3.fits {
                                resolvedMeasure = step3
                            } else {
                                let step4Scales: [Double] = [0.96, 0.92, 0.88, 0.84, minFloor]
                                    .filter { $0 < 1.0 - 1e-4 && $0 >= minFloor - 1e-6 }
                                for s in step4Scales {
                                    let sClamped = max(minFloor, s)
                                    let fPt = max(9.0, basePt * sClamped)
                                    let res = CoreTextLineLayout.measure(
                                        unit: u, unitIndex: uIdx, text: text,
                                        fontPt: fPt, weight: weight,
                                        lineSpacingPt: max(1.0, fPt * 0.12),
                                        territoryMap: activeTerritory, useTerritory: true,
                                        canvasSize: activeCanvas
                                    )
                                    if res.fits {
                                        resolvedMeasure = res
                                        resolvedFont = fPt
                                        resolvedScale = sClamped
                                        break
                                    }
                                }
                            }
                        }

                        if let resolvedMeasure {
                            workingUnits[uIdx].resolvedFontPt = resolvedFont
                            workingUnits[uIdx].resolvedScale = resolvedScale
                            workingUnits[uIdx].solvedLayout = resolvedMeasure.solvedLayout
                            measureByUnitID[u.id] = resolvedMeasure
                        } else {
                            workingUnits[uIdx].degradation = .lens
                            workingUnits[uIdx].solvedLayout = nil
                        }
                    } else {
                        let fontPt = max(9.0, u.resolvedFontPt)
                        let res = CoreTextLineLayout.measure(
                            unit: u,
                            unitIndex: uIdx,
                            text: text,
                            fontPt: fontPt,
                            weight: weight,
                            lineSpacingPt: max(1.0, fontPt * 0.12),
                            territoryMap: activeTerritory,
                            useTerritory: true,
                            canvasSize: activeCanvas
                        )
                        measureByUnitID[u.id] = res
                        workingUnits[uIdx].solvedLayout = res.solvedLayout
                        if !res.fits {
                            workingUnits[uIdx].degradation = .lens
                            workingUnits[uIdx].solvedLayout = nil
                        }
                    }
                }
            }
        }

        let activeCanvas = elasticCanvasSize ?? canvasSize
        // Start from the untouched original image (`activeSourceBuffer`) so ONLY verified,
        // non-colliding units ever modify the canvas (atomic erase-then-draw per unit).
        var renderedBuffer = activeSourceBuffer

        // Pass 1: Per-unit verification before rendering so non-erasable / rolled-back rects
        // are never painted over by neighboring units.
        var rollbackCount = residualRollbackCount
        var verifiedMeasures: [(index: Int, measure: CoreTextLineMeasureResult)] = []
        var nonVerifiedIndices: [Int] = []

        for uIdx in workingUnits.indices {
            var u = workingUnits[uIdx]
            let measure = measureByUnitID[u.id]
            let ver = UnitVerifier.verify(unit: u, measureResult: measure, atomCutouts: atomCutouts)
            if ver.passed, let measure {
                u.verified = true
                u.solvedLayout = measure.solvedLayout
                verifiedMeasures.append((uIdx, measure))
            } else {
                u.verified = false
                u.solvedLayout = nil
                if u.degradation == .inPlace || u.degradation == .elasticCanvas {
                    u.degradation = u.isStandaloneFormulaOrCode ? .preserveOriginal : .lens
                }
                if ver.residualFailed {
                    rollbackCount += 1
                }
                nonVerifiedIndices.append(uIdx)
            }
            workingUnits[uIdx] = u
        }

        // Hard Non-Collision Guard against un-erased (.lens / .preserveOriginal / unverified) units:
        // Never allow a verified unit's translated text to paint over an un-erased original unit!
        var nonVerifiedChanged = true
        while nonVerifiedChanged {
            nonVerifiedChanged = false
            let nonVerRects = nonVerifiedIndices.map { workingUnits[$0].quad.boundingRectPt(in: activeCanvas) }
            var pos = 0
            while pos < verifiedMeasures.count {
                let uIdx = verifiedMeasures[pos].index
                guard let frame = workingUnits[uIdx].solvedLayout?.canvasFramePt else {
                    pos += 1
                    continue
                }
                let hitsUnErased = nonVerRects.contains { nr in
                    let inter = frame.intersection(nr)
                    return !inter.isNull && inter.width > 1.5 && inter.height > 1.5
                }
                if hitsUnErased {
                    // First try constraining strictly to own quad without territory expansion
                    let u = workingUnits[uIdx]
                    let sg = workingGroups.first(where: { $0.id == u.styleGroupID })
                    let tight = CoreTextLineLayout.measure(
                        unit: u,
                        unitIndex: uIdx,
                        text: u.translation ?? u.source,
                        fontPt: u.resolvedFontPt,
                        weight: sg?.weight ?? .regular,
                        lineSpacingPt: max(1.0, u.resolvedFontPt * 0.12),
                        territoryMap: activeTerritory,
                        useTerritory: false,
                        canvasSize: activeCanvas
                    )
                    let tightFrame = tight.solvedLayout.canvasFramePt
                    let tightHits = nonVerRects.contains { nr in
                        let inter = tightFrame.intersection(nr)
                        return !inter.isNull && inter.width > 1.5 && inter.height > 1.5
                    }
                    if tight.fits && !tightHits {
                        workingUnits[uIdx].solvedLayout = tight.solvedLayout
                        verifiedMeasures[pos] = (uIdx, tight)
                        pos += 1
                    } else {
                        workingUnits[uIdx].degradation = workingUnits[uIdx].isStandaloneFormulaOrCode ? .preserveOriginal : .lens
                        workingUnits[uIdx].verified = false
                        workingUnits[uIdx].solvedLayout = nil
                        nonVerifiedIndices.append(uIdx)
                        verifiedMeasures.remove(at: pos)
                        nonVerifiedChanged = true
                    }
                } else {
                    pos += 1
                }
            }
        }

        // Final Pairwise Overlap Guard: guarantee overlapCount == 0 before rendering.
        // If two verified active units still intersect by > 1.0 x 1.0 pt, degrade the smaller-area unit cleanly to .lens.
        var activePos = 0
        while activePos < verifiedMeasures.count {
            let idxA = verifiedMeasures[activePos].index
            guard let fA = workingUnits[idxA].solvedLayout?.canvasFramePt else {
                activePos += 1
                continue
            }
            var degradedA = false
            var otherPos = activePos + 1
            while otherPos < verifiedMeasures.count {
                let idxB = verifiedMeasures[otherPos].index
                guard let fB = workingUnits[idxB].solvedLayout?.canvasFramePt else {
                    otherPos += 1
                    continue
                }
                let inter = fA.intersection(fB)
                if !inter.isNull && inter.width > 1.0 && inter.height > 1.0 {
                    let areaA = Double(fA.width * fA.height)
                    let areaB = Double(fB.width * fB.height)
                    let preferKeepA: Bool
                    if workingUnits[idxA].degradation == .elasticCanvas && workingUnits[idxB].degradation != .elasticCanvas {
                        preferKeepA = true
                    } else if workingUnits[idxB].degradation == .elasticCanvas && workingUnits[idxA].degradation != .elasticCanvas {
                        preferKeepA = false
                    } else {
                        preferKeepA = areaA >= areaB
                    }
                    if preferKeepA {
                        workingUnits[idxB].degradation = workingUnits[idxB].isStandaloneFormulaOrCode ? .preserveOriginal : .lens
                        workingUnits[idxB].verified = false
                        workingUnits[idxB].solvedLayout = nil
                        nonVerifiedIndices.append(idxB)
                        verifiedMeasures.remove(at: otherPos)
                    } else {
                        workingUnits[idxA].degradation = workingUnits[idxA].isStandaloneFormulaOrCode ? .preserveOriginal : .lens
                        workingUnits[idxA].verified = false
                        workingUnits[idxA].solvedLayout = nil
                        nonVerifiedIndices.append(idxA)
                        verifiedMeasures.remove(at: activePos)
                        degradedA = true
                        break
                    }
                } else {
                    otherPos += 1
                }
            }
            if !degradedA {
                activePos += 1
            }
        }

        // Build non-erasable pixel boxes for all .lens / .preserveOriginal units
        let nonErasableRectsPx = buildNonErasableRectsPx(
            units: workingUnits,
            bufferWidth: renderedBuffer.width,
            bufferHeight: renderedBuffer.height,
            canvasSize: activeCanvas
        )

        // Pass 2: Atomic per-unit erase + draw ONLY for verified units (non-verified stay untouched original pixels)
        for uIdx in nonVerifiedIndices {
            let quad = workingUnits[uIdx].quad
            restoreOriginalPixels(
                for: quad,
                from: activeSourceBuffer,
                to: &erasedBuffer,
                canvasSize: activeCanvas
            )
        }
        // Pass 2A: Apply erasure for ALL verified units first so no unit's erasure halo clips a sibling's glyphs.
        for item in verifiedMeasures {
            applyUnitErasure(
                unit: workingUnits[item.index],
                measureResult: item.measure,
                from: erasedBuffer,
                to: &renderedBuffer,
                canvasSize: activeCanvas,
                protectedPixelMask: activeProtectedMask,
                nonErasableRectsPx: nonErasableRectsPx
            )
        }
        // Pass 2B: Render ALL verified units on top of the cleanly erased surface.
        for item in verifiedMeasures {
            renderUnit(
                unit: workingUnits[item.index],
                measureResult: item.measure,
                atomCutouts: atomCutouts,
                canvasSize: activeCanvas,
                protectedPixelMask: activeProtectedMask,
                nonErasableRectsPx: nonErasableRectsPx,
                into: &renderedBuffer
            )
        }

        let renderedImage = renderedBuffer.makeCGImage() ?? srgbErased
        if !elasticSeams.isEmpty {
            elasticRenderedImg = renderedImage
        }

        var totalObstacleMutations = obstacleMutationCount
        if let activeProtectedMask,
           activeProtectedMask.count == renderedBuffer.width * renderedBuffer.height,
           activeSourceBuffer.width == renderedBuffer.width,
           activeSourceBuffer.height == renderedBuffer.height {
            var renderMutations = 0
            for i in 0..<(renderedBuffer.width * renderedBuffer.height) where activeProtectedMask[i] == 1 {
                let p = i * 4
                if renderedBuffer.pixels[p] != activeSourceBuffer.pixels[p]
                    || renderedBuffer.pixels[p + 1] != activeSourceBuffer.pixels[p + 1]
                    || renderedBuffer.pixels[p + 2] != activeSourceBuffer.pixels[p + 2] {
                    renderMutations += 1
                }
            }
            totalObstacleMutations = max(totalObstacleMutations, renderMutations)
        }

        let diagnostics = computeDiagnostics(
            units: workingUnits,
            styleGroups: workingGroups,
            sourceBuffer: activeSourceBuffer,
            renderedBuffer: renderedBuffer,
            atomCutouts: atomCutouts,
            canvasSize: activeCanvas,
            obstacleMutationCount: totalObstacleMutations,
            residualRollbackCount: rollbackCount,
            tableHeaderCols: tableHeaderCols,
            tableDataCols: tableDataCols
        )

        return CoreTextSolveResult(
            units: workingUnits,
            styleGroups: workingGroups,
            renderedOverlayImage: renderedImage,
            renderedBuffer: renderedBuffer,
            elasticBaseImage: elasticBaseImg,
            elasticRenderedImage: elasticRenderedImg,
            elasticCanvasSize: elasticCanvasSize,
            elasticSeams: elasticSeams,
            territoryMap: activeTerritory,
            diagnostics: diagnostics
        )
    }

    /// Incremental streaming group solve honoring the deterministic late-arrival stability rule:
    /// `settledUnitIDs` keep their committed `StyleGroup` scale and are never shrunk on late arrivals.
    public static func solveGroup(
        groupID: String,
        units: inout [LayoutUnit],
        styleGroups: inout [StyleGroup],
        settledUnitIDs: inout Set<String>,
        sourceBuffer: RGBA8Buffer,
        erasedBuffer: inout RGBA8Buffer,
        renderedBuffer: inout RGBA8Buffer,
        territoryMap: TerritoryLabelMap,
        atomCutouts: [String: CGImage],
        canvasSize: CGSize,
        protectedPixelMask: [UInt8]? = nil,
        effectiveTarget: String = "Chinese (Simplified)",
        conciseRewriter: V2ConciseRewriteBackend? = nil
    ) async {
        let targetStyleIDs = Set(units.filter { $0.groupID == groupID }.map(\.styleGroupID))
        var measureByUnitID: [String: CoreTextLineMeasureResult] = [:]
        var elasticCandidates = Set<String>()

        for gIdx in styleGroups.indices where targetStyleIDs.contains(styleGroups[gIdx].id) {
            await solveStyleGroup(
                groupIndex: gIdx,
                workingGroups: &styleGroups,
                workingUnits: &units,
                settledUnitIDs: settledUnitIDs,
                onlyGroupID: groupID,
                territoryMap: territoryMap,
                canvasSize: canvasSize,
                effectiveTarget: effectiveTarget,
                conciseRewriter: conciseRewriter,
                enableElasticCanvas: false,
                measureByUnitID: &measureByUnitID,
                elasticCandidates: &elasticCandidates
            )
        }

        // Pass 1: Verify group units before rendering
        var groupVerified: [(index: Int, measure: CoreTextLineMeasureResult)] = []
        var groupFailed: [Int] = []
        for uIdx in units.indices where units[uIdx].groupID == groupID {
            var u = units[uIdx]
            let measure = measureByUnitID[u.id]
            let ver = UnitVerifier.verify(unit: u, measureResult: measure, atomCutouts: atomCutouts)
            if ver.passed, let measure {
                u.verified = true
                u.solvedLayout = measure.solvedLayout
                settledUnitIDs.insert(u.id)
                groupVerified.append((uIdx, measure))
            } else {
                u.verified = false
                u.solvedLayout = nil
                if u.degradation == .inPlace || u.degradation == .elasticCanvas {
                    u.degradation = u.isStandaloneFormulaOrCode ? .preserveOriginal : .lens
                }
                groupFailed.append(uIdx)
            }
            units[uIdx] = u
        }

        // During streaming, protect ALL not-yet-settled and non-erasable units so an early group
        // never paints over an untranslated neighbor's original pixels.
        let groupVerifiedIDs = Set(groupVerified.map { units[$0.index].id })
        let nonErasableRectsPx = buildStreamingProtectedRectsPx(
            units: units,
            activeBatchIDs: groupVerifiedIDs,
            bufferWidth: renderedBuffer.width,
            bufferHeight: renderedBuffer.height,
            canvasSize: canvasSize
        )

        for uIdx in groupFailed {
            let quad = units[uIdx].quad
            restoreOriginalPixels(for: quad, from: sourceBuffer, to: &renderedBuffer, canvasSize: canvasSize)
            restoreOriginalPixels(for: quad, from: sourceBuffer, to: &erasedBuffer, canvasSize: canvasSize)
        }
        // Pass A: Erase only the newly verified batch units
        for item in groupVerified {
            applyUnitErasure(
                unit: units[item.index],
                measureResult: item.measure,
                from: erasedBuffer,
                to: &renderedBuffer,
                canvasSize: canvasSize,
                protectedPixelMask: protectedPixelMask,
                nonErasableRectsPx: nonErasableRectsPx
            )
        }
        // Pass B: Render the newly verified batch units
        for item in groupVerified {
            renderUnit(
                unit: units[item.index],
                measureResult: item.measure,
                atomCutouts: atomCutouts,
                canvasSize: canvasSize,
                protectedPixelMask: protectedPixelMask,
                nonErasableRectsPx: nonErasableRectsPx,
                into: &renderedBuffer
            )
        }
    }

    // MARK: - 6-Step Backoff for a StyleGroup

    private static func solveStyleGroup(
        groupIndex gIdx: Int,
        workingGroups: inout [StyleGroup],
        workingUnits: inout [LayoutUnit],
        settledUnitIDs: Set<String>,
        onlyGroupID: String? = nil,
        territoryMap: TerritoryLabelMap,
        canvasSize: CGSize,
        effectiveTarget: String,
        conciseRewriter: V2ConciseRewriteBackend?,
        enableElasticCanvas: Bool,
        measureByUnitID: inout [String: CoreTextLineMeasureResult],
        elasticCandidates: inout Set<String>
    ) async {
        let sg = workingGroups[gIdx]
        let memberIndices = workingUnits.indices.filter { idx in
            let u = workingUnits[idx]
            let groupMatch = onlyGroupID == nil || u.groupID == onlyGroupID || settledUnitIDs.contains(u.id)
            return groupMatch
                && u.styleGroupID == sg.id
                && (u.degradation == .inPlace || u.degradation == .elasticCanvas)
                && !u.isStandaloneFormulaOrCode
                && !u.isCurvedOrWordArt
                && !(u.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !memberIndices.isEmpty else { return }

        let hasSettledSibling = memberIndices.contains { settledUnitIDs.contains(workingUnits[$0].id) }
        let mutableIndices = memberIndices.filter { !settledUnitIDs.contains(workingUnits[$0].id) }
        guard !mutableIndices.isEmpty else { return }

        // Enforce 9.0 pt & 0.80 scale floor
        let basePt = max(9.0, sg.baseFontPt)
        let minFloor = min(1.0, max(0.80, 9.0 / basePt))
        let committedScale = max(minFloor, min(1.0, sg.resolvedScale))

        // Steps 1-3 at initial scale (`committedScale` if settled siblings exist, else 1.0)
        let initialScale = hasSettledSibling ? committedScale : 1.0
        var stillFailing: [Int] = []

        for uIdx in mutableIndices {
            let u = workingUnits[uIdx]
            let text = u.translation ?? u.source
            let fontPt = max(9.0, basePt * initialScale)

            // Step 1: Original quad at initialScale (respect TerritoryLabelMap whenever quad or result touches foreign/obstacle cells)
            let quadClean = isFrameCleanInTerritory(
                territoryMap: territoryMap,
                unitIndex: uIdx,
                framePt: u.quad.boundingRectPt(in: canvasSize)
            )
            let step1 = CoreTextLineLayout.measure(
                unit: u, unitIndex: uIdx, text: text,
                fontPt: fontPt, weight: sg.weight,
                lineSpacingPt: max(2.0, fontPt * 0.22),
                territoryMap: territoryMap, useTerritory: !quadClean,
                canvasSize: canvasSize
            )
            if step1.fits && isFrameCleanInTerritory(
                territoryMap: territoryMap,
                unitIndex: uIdx,
                framePt: step1.solvedLayout.canvasFramePt
            ) {
                workingUnits[uIdx].resolvedFontPt = fontPt
                workingUnits[uIdx].resolvedScale = initialScale
                workingUnits[uIdx].solvedLayout = step1.solvedLayout
                measureByUnitID[u.id] = step1
                continue
            }

            // Step 2: Expand into TerritoryLabelMap available spans
            let step2 = CoreTextLineLayout.measure(
                unit: u, unitIndex: uIdx, text: text,
                fontPt: fontPt, weight: sg.weight,
                lineSpacingPt: max(2.0, fontPt * 0.22),
                territoryMap: territoryMap, useTerritory: true,
                canvasSize: canvasSize
            )
            if step2.fits {
                workingUnits[uIdx].resolvedFontPt = fontPt
                workingUnits[uIdx].resolvedScale = initialScale
                workingUnits[uIdx].solvedLayout = step2.solvedLayout
                measureByUnitID[u.id] = step2
                continue
            }

            // Step 3: Tighten line spacing down to 0.12 * fontPt
            let step3 = CoreTextLineLayout.measure(
                unit: u, unitIndex: uIdx, text: text,
                fontPt: fontPt, weight: sg.weight,
                lineSpacingPt: max(1.0, fontPt * 0.12),
                territoryMap: territoryMap, useTerritory: true,
                canvasSize: canvasSize
            )
            if step3.fits {
                workingUnits[uIdx].resolvedFontPt = fontPt
                workingUnits[uIdx].resolvedScale = initialScale
                workingUnits[uIdx].solvedLayout = step3.solvedLayout
                measureByUnitID[u.id] = step3
                continue
            }

            workingUnits[uIdx].resolvedFontPt = fontPt
            workingUnits[uIdx].resolvedScale = initialScale
            measureByUnitID[u.id] = step3
            stillFailing.append(uIdx)
        }

        // Step 4: Uniformly reduce StyleGroup shared scale down to `minFloor` (ONLY if no sibling is already settled!)
        var groupScale = initialScale
        if !stillFailing.isEmpty && !hasSettledSibling {
            let candidateScales: [Double] = [0.96, 0.92, 0.88, 0.84, minFloor]
                .filter { $0 < initialScale - 1e-4 && $0 >= minFloor - 1e-6 }
            var resolvedUniform = false

            for s in candidateScales {
                let sClamped = max(minFloor, s)
                let fontPt = max(9.0, basePt * sClamped)
                let spacing = max(1.0, fontPt * 0.12)
                var allMutablePass = true
                var tempMeasures: [Int: CoreTextLineMeasureResult] = [:]

                for uIdx in mutableIndices {
                    let u = workingUnits[uIdx]
                    let text = u.translation ?? u.source
                    let res = CoreTextLineLayout.measure(
                        unit: u, unitIndex: uIdx, text: text,
                        fontPt: fontPt, weight: sg.weight,
                        lineSpacingPt: spacing,
                        territoryMap: territoryMap, useTerritory: true,
                        canvasSize: canvasSize
                    )
                    tempMeasures[uIdx] = res
                    if !res.fits { allMutablePass = false }
                }

                // Apply uniform scale sClamped to all mutable units in StyleGroup
                groupScale = sClamped
                workingGroups[gIdx].resolvedScale = sClamped
                for (uIdx, res) in tempMeasures {
                    workingUnits[uIdx].resolvedFontPt = fontPt
                    workingUnits[uIdx].resolvedScale = sClamped
                    workingUnits[uIdx].solvedLayout = res.solvedLayout
                    measureByUnitID[workingUnits[uIdx].id] = res
                }
                if allMutablePass {
                    stillFailing.removeAll()
                    resolvedUniform = true
                    break
                }
            }

            if !resolvedUniform {
                stillFailing = mutableIndices.filter { idx in
                    !(measureByUnitID[workingUnits[idx].id]?.fits ?? false)
                }
            }
        }

        // Step 5 & Step 6: Per-unit concise rewrite, then ElasticCanvas or Lens fallback
        for uIdx in stillFailing {
            var u = workingUnits[uIdx]
            let fontPt = max(9.0, basePt * groupScale)
            var resolvedAfterRewrite = false

            if let conciseRewriter, let curTrans = u.translation {
                if let rewritten = try? await conciseRewriter.rewriteConcise(
                    unit: u,
                    currentTranslation: curTrans,
                    maxEmWidthRatio: 0.72,
                    effectiveTarget: effectiveTarget
                ) {
                    let trimmed = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ph = AtomDetector.validatePlaceholders(in: trimmed, expectedAtoms: u.atoms)
                    if !trimmed.isEmpty && ph.isValid {
                        u.translation = trimmed
                        workingUnits[uIdx].translation = trimmed

                        // Re-solve Steps 1-3 at groupScale (and down to minFloor if no settled sibling)
                        let scalesToTry = hasSettledSibling ? [groupScale] : [groupScale, minFloor]
                        for s in scalesToTry {
                            let fPt = max(9.0, basePt * s)
                            let res = CoreTextLineLayout.measure(
                                unit: u, unitIndex: uIdx, text: trimmed,
                                fontPt: fPt, weight: sg.weight,
                                lineSpacingPt: max(1.0, fPt * 0.12),
                                territoryMap: territoryMap, useTerritory: true,
                                canvasSize: canvasSize
                            )
                            if res.fits {
                                workingUnits[uIdx].resolvedFontPt = fPt
                                workingUnits[uIdx].resolvedScale = s
                                workingUnits[uIdx].solvedLayout = res.solvedLayout
                                measureByUnitID[u.id] = res
                                resolvedAfterRewrite = true
                                break
                            }
                        }
                    }
                }
            }

            if !resolvedAfterRewrite {
                // Step 6: Abandon in-place
                if enableElasticCanvas && (u.isProse || u.isTableCell) {
                    workingUnits[uIdx].degradation = .elasticCanvas
                    elasticCandidates.insert(u.id)
                } else {
                    workingUnits[uIdx].degradation = .lens
                    workingUnits[uIdx].solvedLayout = nil
                }
            }
            _ = fontPt
        }
    }

    private static func isFrameCleanInTerritory(
        territoryMap: TerritoryLabelMap,
        unitIndex: Int,
        framePt: CGRect
    ) -> Bool {
        let cw = Double(territoryMap.canvasSize.width)
        let ch = Double(territoryMap.canvasSize.height)
        guard cw > 0, ch > 0, territoryMap.gridWidth > 0, territoryMap.gridHeight > 0 else { return true }
        let gx0 = max(0, min(territoryMap.gridWidth - 1, Int(floor(Double(framePt.minX) / cw * Double(territoryMap.gridWidth)))))
        let gx1 = max(gx0, min(territoryMap.gridWidth - 1, Int(ceil(Double(framePt.maxX) / cw * Double(territoryMap.gridWidth))) - 1))
        let gy0 = max(0, min(territoryMap.gridHeight - 1, Int(floor(Double(framePt.minY) / ch * Double(territoryMap.gridHeight)))))
        let gy1 = max(gy0, min(territoryMap.gridHeight - 1, Int(ceil(Double(framePt.maxY) / ch * Double(territoryMap.gridHeight))) - 1))
        let uid = Int32(unitIndex)
        for gy in gy0...gy1 {
            let row = gy * territoryMap.gridWidth
            for gx in gx0...gx1 {
                let lbl = territoryMap.labels[row + gx]
                if lbl == TerritoryLabelMap.obstacleLabel || (lbl >= 0 && lbl != uid) {
                    return false
                }
            }
        }
        return true
    }

    // MARK: - Single-Engine Rendering + Inverse Homography Warp

    private struct NonErasablePixelBox {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int

        @inline(__always)
        func contains(x: Int, y: Int) -> Bool {
            x >= x0 && x <= x1 && y >= y0 && y <= y1
        }
    }

    private static func buildNonErasableRectsPx(
        units: [LayoutUnit],
        bufferWidth: Int,
        bufferHeight: Int,
        canvasSize: CGSize
    ) -> [NonErasablePixelBox] {
        let scaleX = Double(bufferWidth) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(bufferHeight) / max(1.0, Double(canvasSize.height))
        var boxes: [NonErasablePixelBox] = []
        for u in units {
            let isNonErasable = u.degradation == .lens
                || u.degradation == .preserveOriginal
                || u.isStandaloneFormulaOrCode
                || u.isCurvedOrWordArt
            guard isNonErasable else { continue }
            let r = u.quad.boundingRectPt(in: canvasSize)
            let x0 = max(0, Int(floor(Double(r.minX) * scaleX)))
            let y0 = max(0, Int(floor(Double(r.minY) * scaleY)))
            let x1 = min(bufferWidth - 1, Int(ceil(Double(r.maxX) * scaleX)))
            let y1 = min(bufferHeight - 1, Int(ceil(Double(r.maxY) * scaleY)))
            if x1 >= x0 && y1 >= y0 {
                boxes.append(NonErasablePixelBox(x0: x0, y0: y0, x1: x1, y1: y1))
            }
        }
        return boxes
    }

    private static func buildStreamingProtectedRectsPx(
        units: [LayoutUnit],
        activeBatchIDs: Set<String>,
        bufferWidth: Int,
        bufferHeight: Int,
        canvasSize: CGSize
    ) -> [NonErasablePixelBox] {
        let scaleX = Double(bufferWidth) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(bufferHeight) / max(1.0, Double(canvasSize.height))
        var boxes: [NonErasablePixelBox] = []
        for u in units {
            let isProtected = !activeBatchIDs.contains(u.id)
                || u.degradation == .lens
                || u.degradation == .preserveOriginal
                || u.isStandaloneFormulaOrCode
                || u.isCurvedOrWordArt
            guard isProtected else { continue }
            let r = u.quad.boundingRectPt(in: canvasSize)
            let x0 = max(0, Int(floor(Double(r.minX) * scaleX)))
            let y0 = max(0, Int(floor(Double(r.minY) * scaleY)))
            let x1 = min(bufferWidth - 1, Int(ceil(Double(r.maxX) * scaleX)))
            let y1 = min(bufferHeight - 1, Int(ceil(Double(r.maxY) * scaleY)))
            if x1 >= x0 && y1 >= y0 {
                boxes.append(NonErasablePixelBox(x0: x0, y0: y0, x1: x1, y1: y1))
            }
        }
        return boxes
    }

    /// Copies the pre-erased pixels for `unit` from `erasedBuffer` onto `destination` right before drawing `unit`,
    /// and for clean axis-aligned `.solid` units without crossing protected structures also wipes the exact
    /// solved `canvasFramePt` cleanly so zero ghosting or un-erased residue ever remains under translated glyphs.
    private static func applyUnitErasure(
        unit: LayoutUnit,
        measureResult: CoreTextLineMeasureResult,
        from erasedBuffer: RGBA8Buffer,
        to destination: inout RGBA8Buffer,
        canvasSize: CGSize,
        protectedPixelMask: [UInt8]?,
        nonErasableRectsPx: [NonErasablePixelBox]
    ) {
        guard erasedBuffer.width == destination.width, erasedBuffer.height == destination.height else { return }
        let scaleX = Double(destination.width) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(destination.height) / max(1.0, Double(canvasSize.height))
        let hasMask = protectedPixelMask?.count == destination.width * destination.height

        // 1. Copy erased pixels covering unit's original quad (plus 3 pt halo for clean solid cover)
        let qRect = unit.quad.boundingRectPt(in: canvasSize)
        let haloPt: Double = (abs(unit.quad.angleDeg(in: canvasSize)) < 2.0) ? 3.0 : 1.5
        let qx0 = max(0, Int(floor((Double(qRect.minX) - haloPt) * scaleX)))
        let qy0 = max(0, Int(floor((Double(qRect.minY) - haloPt) * scaleY)))
        let qx1 = min(destination.width - 1, Int(ceil((Double(qRect.maxX) + haloPt) * scaleX)))
        let qy1 = min(destination.height - 1, Int(ceil((Double(qRect.maxY) + haloPt) * scaleY)))
        if qx1 >= qx0 && qy1 >= qy0 {
            for py in qy0...qy1 {
                let rowOff = py * destination.width
                for px in qx0...qx1 {
                    if hasMask, let mask = protectedPixelMask, mask[rowOff + px] != 0 { continue }
                    if !nonErasableRectsPx.isEmpty, nonErasableRectsPx.contains(where: { $0.contains(x: px, y: py) }) { continue }
                    let p = (rowOff + px) * 4
                    destination.pixels[p] = erasedBuffer.pixels[p]
                    destination.pixels[p + 1] = erasedBuffer.pixels[p + 1]
                    destination.pixels[p + 2] = erasedBuffer.pixels[p + 2]
                    destination.pixels[p + 3] = erasedBuffer.pixels[p + 3]
                }
            }
        }

        // 2. For clean axis-aligned `.solid` units with zero protected lines inside `canvasFramePt`,
        // ensure the exact rendered layout footprint is spotless solid background before drawing text.
        if case .solid(let sr, let sg, let sb) = unit.bgModel,
           abs(unit.quad.angleDeg(in: canvasSize)) < 2.0 {
            let fRect = measureResult.solvedLayout.canvasFramePt
            let fx0 = max(0, Int(floor((Double(fRect.minX) - 1.0) * scaleX)))
            let fy0 = max(0, Int(floor((Double(fRect.minY) - 1.0) * scaleY)))
            let fx1 = min(destination.width - 1, Int(ceil((Double(fRect.maxX) + 1.0) * scaleX)))
            let fy1 = min(destination.height - 1, Int(ceil((Double(fRect.maxY) + 1.0) * scaleY)))
            if fx1 >= fx0 && fy1 >= fy0 {
                var hitsProtected = false
                if hasMask, let mask = protectedPixelMask {
                    outerCheck: for py in fy0...fy1 {
                        let rowOff = py * destination.width
                        for px in fx0...fx1 where mask[rowOff + px] == 1 {
                            hitsProtected = true
                            break outerCheck
                        }
                    }
                }
                if !hitsProtected {
                    for py in fy0...fy1 {
                        let rowOff = py * destination.width
                        for px in fx0...fx1 {
                            if hasMask, let mask = protectedPixelMask, mask[rowOff + px] != 0 { continue }
                            if !nonErasableRectsPx.isEmpty, nonErasableRectsPx.contains(where: { $0.contains(x: px, y: py) }) { continue }
                            let p = (rowOff + px) * 4
                            destination.pixels[p] = sr
                            destination.pixels[p + 1] = sg
                            destination.pixels[p + 2] = sb
                            destination.pixels[p + 3] = 255
                        }
                    }
                }
            }
        }
    }

    private static func renderUnit(
        unit: LayoutUnit,
        measureResult: CoreTextLineMeasureResult,
        atomCutouts: [String: CGImage],
        canvasSize: CGSize,
        protectedPixelMask: [UInt8]? = nil,
        nonErasableRectsPx: [NonErasablePixelBox] = [],
        into destination: inout RGBA8Buffer
    ) {
        let localBounds = measureResult.solvedLayout.localBoundsPt
        var drawRect = CGRect(x: 0, y: 0, width: unit.quad.widthPt(in: canvasSize), height: unit.quad.heightPt(in: canvasSize))
            .union(localBounds)
        for line in measureResult.solvedLayout.lines {
            drawRect = drawRect.union(line.boundsPt)
            for atom in line.atomPlacements {
                drawRect = drawRect.union(atom.frameInLocalPt)
            }
        }
        drawRect = drawRect.insetBy(dx: -2.0, dy: -2.0)

        let scaleX = Double(destination.width) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(destination.height) / max(1.0, Double(canvasSize.height))
        let pxPerPt = max(1.0, max(scaleX, scaleY))

        let patchW = max(2, min(4096, Int(ceil(Double(drawRect.width) * pxPerPt))))
        let patchH = max(2, min(4096, Int(ceil(Double(drawRect.height) * pxPerPt))))

        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var patchPixels = [UInt8](repeating: 0, count: patchW * patchH * 4)

        let drawn = patchPixels.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: patchW,
                height: patchH,
                bitsPerComponent: 8,
                bytesPerRow: patchW * 4,
                space: space,
                bitmapInfo: info
            ) else { return false }

            // Top-left coordinate system in local space
            ctx.translateBy(x: 0, y: CGFloat(patchH))
            ctx.scaleBy(x: CGFloat(pxPerPt), y: -CGFloat(pxPerPt))
            ctx.translateBy(x: -drawRect.minX, y: -drawRect.minY)

            // Draw exact CTLine objects and Atom cutouts
            for item in measureResult.ctLines {
                ctx.saveGState()
                ctx.translateBy(x: item.originPt.x, y: item.originPt.y)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(item.line, ctx)
                ctx.restoreGState()

                for placement in item.atomPlacements {
                    guard let cutout = atomCutouts[placement.atomID] else { continue }
                    let r = placement.frameInLocalPt
                    ctx.saveGState()
                    ctx.translateBy(x: r.minX, y: r.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(cutout, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
                    ctx.restoreGState()
                }
            }
            return true
        }
        guard drawn else { return }

        let patchBuffer = RGBA8Buffer(width: patchW, height: patchH, pixels: patchPixels)
        let hCanvasToLocal = unit.quad.homographyMatrix(forCanvasSize: canvasSize)
        guard let hLocalToCanvas = hCanvasToLocal.inverted() else { return }

        let localToPatchPx = Homography3x3(
            m00: pxPerPt, m01: 0, m02: -Double(drawRect.minX) * pxPerPt,
            m10: 0, m11: pxPerPt, m12: -Double(drawRect.minY) * pxPerPt,
            m20: 0, m21: 0, m22: 1
        )
        let canvasToPatchPx = localToPatchPx.concatenating(hCanvasToLocal)
        let dstPxToCanvas = Homography3x3(
            m00: 1.0 / scaleX, m01: 0, m02: 0,
            m10: 0, m11: 1.0 / scaleY, m12: 0,
            m20: 0, m21: 0, m22: 1
        )
        let dstPxToPatchPx = canvasToPatchPx.concatenating(dstPxToCanvas)

        // Compute canvas bounding box of drawRect
        let corners = [
            hLocalToCanvas.apply(to: CGPoint(x: drawRect.minX, y: drawRect.minY)),
            hLocalToCanvas.apply(to: CGPoint(x: drawRect.maxX, y: drawRect.minY)),
            hLocalToCanvas.apply(to: CGPoint(x: drawRect.maxX, y: drawRect.maxY)),
            hLocalToCanvas.apply(to: CGPoint(x: drawRect.minX, y: drawRect.maxY))
        ]
        let minCX = corners.map(\.x).min() ?? 0
        let maxCX = corners.map(\.x).max() ?? 0
        let minCY = corners.map(\.y).min() ?? 0
        let maxCY = corners.map(\.y).max() ?? 0

        let x0 = max(0, Int(floor(Double(minCX) * scaleX)))
        let y0 = max(0, Int(floor(Double(minCY) * scaleY)))
        let x1 = min(destination.width - 1, Int(ceil(Double(maxCX) * scaleX)))
        let y1 = min(destination.height - 1, Int(ceil(Double(maxCY) * scaleY)))
        guard x1 >= x0, y1 >= y0 else { return }

        let hasExactMask = (protectedPixelMask?.count == destination.width * destination.height)

        for dy in y0...y1 {
            let fy = Double(dy) + 0.5
            let rowOff = dy * destination.width
            for dx in x0...x1 {
                if hasExactMask, let mask = protectedPixelMask, mask[rowOff + dx] != 0 {
                    continue
                }
                if !nonErasableRectsPx.isEmpty,
                   nonErasableRectsPx.contains(where: { $0.contains(x: dx, y: dy) }) {
                    continue
                }
                let fx = Double(dx) + 0.5
                let p = dstPxToPatchPx.apply(to: CGPoint(x: fx, y: fy))
                let px = Double(p.x)
                let py = Double(p.y)
                guard px >= 0, px <= Double(patchW), py >= 0, py <= Double(patchH) else { continue }
                let sample = patchBuffer.sampleBilinear(x: px - 0.5, y: py - 0.5)
                let srcA = max(0.0, min(1.0, sample.a / 255.0))
                guard srcA > 0.004 else { continue }
                let invA = 1.0 - srcA
                let i = (rowOff + dx) * 4
                let nr = sample.r + Double(destination.pixels[i]) * invA
                let ng = sample.g + Double(destination.pixels[i + 1]) * invA
                let nb = sample.b + Double(destination.pixels[i + 2]) * invA
                let na = sample.a + Double(destination.pixels[i + 3]) * invA
                destination.pixels[i] = UInt8(max(0, min(255, Int(nr.rounded()))))
                destination.pixels[i + 1] = UInt8(max(0, min(255, Int(ng.rounded()))))
                destination.pixels[i + 2] = UInt8(max(0, min(255, Int(nb.rounded()))))
                destination.pixels[i + 3] = UInt8(max(0, min(255, Int(na.rounded()))))
            }
        }
    }

    private static func restoreOriginalPixels(
        for quad: Quad,
        from source: RGBA8Buffer,
        to destination: inout RGBA8Buffer,
        canvasSize: CGSize
    ) {
        let r = quad.boundingRectPt(in: canvasSize)
        let scaleX = Double(destination.width) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(destination.height) / max(1.0, Double(canvasSize.height))
        let x0 = max(0, Int(floor(Double(r.minX) * scaleX)) - 1)
        let y0 = max(0, Int(floor(Double(r.minY) * scaleY)) - 1)
        let x1 = min(min(source.width, destination.width) - 1, Int(ceil(Double(r.maxX) * scaleX)) + 1)
        let y1 = min(min(source.height, destination.height) - 1, Int(ceil(Double(r.maxY) * scaleY)) + 1)
        guard x1 >= x0, y1 >= y0 else { return }

        for py in y0...y1 {
            for px in x0...x1 {
                let si = (py * source.width + px) * 4
                let di = (py * destination.width + px) * 4
                destination.pixels[di] = source.pixels[si]
                destination.pixels[di + 1] = source.pixels[si + 1]
                destination.pixels[di + 2] = source.pixels[si + 2]
                destination.pixels[di + 3] = source.pixels[si + 3]
            }
        }
    }

    // MARK: - Diagnostics Computation

    public static func computeDiagnostics(
        units: [LayoutUnit],
        styleGroups: [StyleGroup],
        sourceBuffer: RGBA8Buffer,
        renderedBuffer: RGBA8Buffer,
        atomCutouts: [String: CGImage],
        canvasSize: CGSize,
        obstacleMutationCount: Int,
        residualRollbackCount: Int,
        tableHeaderCols: Int = 0,
        tableDataCols: Int = 0
    ) -> SceneDiagnostics {
        var rawLatex = 0
        var truncationCount = 0
        var lostAtomCount = 0
        var underMinScaleCount = 0
        var halfErasedParagraphs = 0
        var overlapCount = 0
        var crossContainerOverlaps = 0
        var translatedChars = 0
        var totalTranslatableChars = 0

        let activeUnits = units.filter { $0.degradation == .inPlace || $0.degradation == .elasticCanvas }
        for i in activeUnits.indices {
            let u = activeUnits[i]
            if let t = u.translation, AtomDetector.containsRawLatexLeakage(t) {
                rawLatex += 1
            }
            if u.resolvedScale < 0.80 - 1e-6 || u.resolvedFontPt < 9.0 - 1e-6 {
                underMinScaleCount += 1
            }
            if let solved = u.solvedLayout {
                let placedIDs = Set(solved.lines.flatMap { $0.atomPlacements.map(\.atomID) })
                for atom in u.atoms where !placedIDs.contains(atom.id) {
                    lostAtomCount += 1
                }
            } else {
                truncationCount += 1
                lostAtomCount += u.atoms.count
            }

            for j in (i + 1)..<activeUnits.count {
                let v = activeUnits[j]
                if let fA = u.solvedLayout?.canvasFramePt, let fB = v.solvedLayout?.canvasFramePt {
                    let inter = fA.intersection(fB)
                    if !inter.isNull && inter.width > 1.0 && inter.height > 1.0 {
                        overlapCount += 1
                        if u.containerID != v.containerID {
                            crossContainerOverlaps += 1
                        }
                    }
                }
            }
        }

        // Check unverified / rolled-back units to ensure zero half-erased pixels remain
        let scaleX = Double(renderedBuffer.width) / max(1.0, Double(canvasSize.width))
        let scaleY = Double(renderedBuffer.height) / max(1.0, Double(canvasSize.height))
        for u in units where u.degradation == .lens || u.degradation == .preserveOriginal {
            let r = u.quad.boundingRectPt(in: canvasSize)
            let x0 = max(0, Int(floor(Double(r.minX) * scaleX)))
            let y0 = max(0, Int(floor(Double(r.minY) * scaleY)))
            let x1 = min(min(sourceBuffer.width, renderedBuffer.width) - 1, Int(ceil(Double(r.maxX) * scaleX)))
            let y1 = min(min(sourceBuffer.height, renderedBuffer.height) - 1, Int(ceil(Double(r.maxY) * scaleY)))
            var diffPx = 0
            if x1 >= x0 && y1 >= y0 {
                for py in y0...y1 {
                    for px in x0...x1 {
                        let si = (py * sourceBuffer.width + px) * 4
                        let di = (py * renderedBuffer.width + px) * 4
                        if abs(Int(sourceBuffer.pixels[si]) - Int(renderedBuffer.pixels[di])) > 2
                            || abs(Int(sourceBuffer.pixels[si + 1]) - Int(renderedBuffer.pixels[di + 1])) > 2
                            || abs(Int(sourceBuffer.pixels[si + 2]) - Int(renderedBuffer.pixels[di + 2])) > 2 {
                            diffPx += 1
                        }
                    }
                }
            }
            if diffPx > 0 {
                halfErasedParagraphs += 1
            }
        }

        for u in units where !u.isStandaloneFormulaOrCode {
            let srcCount = u.source.trimmingCharacters(in: .whitespacesAndNewlines).count
            totalTranslatableChars += srcCount
            if let t = u.translation, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, t != u.source {
                translatedChars += srcCount
            }
        }

        let coverage = totalTranslatableChars > 0 ? Double(translatedChars) / Double(totalTranslatableChars) : 1.0
        _ = styleGroups; _ = atomCutouts

        return SceneDiagnostics(
            proseCallouts: 0,
            tableCallouts: 0,
            crossContainerOverlaps: crossContainerOverlaps,
            rawLatexLeakage: rawLatex,
            halfErasedParagraphs: halfErasedParagraphs,
            tableHeaderCols: tableHeaderCols,
            tableDataCols: tableDataCols,
            overlapCount: overlapCount,
            truncationCount: truncationCount,
            lostAtomCount: lostAtomCount,
            underMinScaleCount: underMinScaleCount,
            residualRollbackCount: residualRollbackCount,
            obstacleMutationCount: obstacleMutationCount,
            translatedCharCount: translatedChars,
            totalTranslatableCharCount: totalTranslatableChars,
            coverageRatio: coverage
        )
    }
}
