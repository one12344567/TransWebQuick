import CoreGraphics
import Foundation
import Vision

public protocol V3TranslationBackend: Sendable {
    func translate(
        units: [V3Unit],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String]

    func rewriteConcise(
        units: [(unit: V3Unit, maxChars: Int)],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String]
}

extension V3TranslationBackend {
    public func rewriteConcise(
        units: [(unit: V3Unit, maxChars: Int)],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        [:]
    }
}

public struct V3PipelineResult: @unchecked Sendable {
    public var scene: V3Scene
    public var assets: V3RenderAssets

    public init(scene: V3Scene, assets: V3RenderAssets) {
        self.scene = scene
        self.assets = assets
    }
}

/// Layout Restoration Engine v3 Pipeline (S1 -> S7).
public enum V3Pipeline {
    public static func run(
        image: CGImage,
        canvasSize: CGSize,
        scale: CGFloat = 2.0,
        cjkFontScale: Double = V3StyleGrouper.defaultCJKFontScale,
        policy: TranslationPolicy = TranslationPolicy(),
        backend: (any V3TranslationBackend)? = nil,
        renderDebugOverlay: Bool = false,
        fallbackPolicy: V3FallbackPolicy = .overflowAndPillFill
    ) async throws -> V3PipelineResult {
        let t0 = DispatchTime.now().uptimeNanoseconds

        // S1 Observation (OCR + high-res replaceableTextMask + DocumentStructureVoter)
        let obs = try await V3Observer.observe(image: image, canvasSize: canvasSize)
        let srgb = obs.srgbImage

        // S2 Container detection & per-line background seeds -> region partitioning
        let (containers, lineToContainer) = V3ContainerDetector.detectContainers(
            buffer: obs.buffer,
            canvasSize: canvasSize,
            lines: obs.lines,
            documentAnalysis: obs.documentAnalysis
        )
        let containerMap = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0) })
        let bgSeeds: [V3TextBgSeed] = obs.lines.map { ol in
            let rectPt = ol.quad.boundingRectPt(in: canvasSize)
            let bg = V3RegionPartitioner.classifyBackground(
                buffer: obs.buffer,
                rectPt: rectPt,
                canvasSize: canvasSize,
                glyphInkMask: obs.glyphInkMask
            )
            let cid = lineToContainer[ol.id] ?? "page"
            let cBounds = containerMap[cid]?.boundsPt ?? CGRect(origin: .zero, size: canvasSize)
            return V3TextBgSeed(rectPt: rectPt, background: bg, containerBoundsPt: cBounds)
        }
        var partition = V3RegionPartitioner.partition(
            buffer: obs.buffer,
            canvasSize: canvasSize,
            containers: containers,
            glyphInkMask: obs.glyphInkMask,
            textBgSeeds: bgSeeds,
            lines: obs.lines
        )

        // S3 Ink-based Style Extraction
        let lineStyles = V3StyleExtractor.extractLineStyles(
            observation: obs,
            containers: containers,
            lineToContainer: lineToContainer
        )

        // S4 Backbone-style Paragraph Grouping, Strict Alignment & Territory Expansion
        let planned = V3LayoutPlanner.plan(
            lineStyles: lineStyles,
            containers: containers,
            lineToContainer: lineToContainer,
            partition: partition,
            buffer: obs.buffer,
            canvasSize: canvasSize,
            glyphInkMask: obs.glyphInkMask
        )

        var units: [V3Unit] = []
        var clusterInputs: [V3StyleGrouper.ClusterInput] = []
        var unitTagSpecs: [String: [V3TagSpec]] = [:]
        var atomCutouts: [String: CGImage] = [:]
        var nextAtomIdx = 0

        for p in planned {
            let pSearchRect = p.quad.boundingRectPt(in: canvasSize).insetBy(dx: -4.5, dy: -5.0)
            let matchedDecRects = partition.inlineDecorationRectsPt.filter { !$0.intersection(pSearchRect).isNull }

            var pClean = p
            let bbInk = p.backboneStyle.ink
            let bbSat = Int(max(bbInk.r, max(bbInk.g, bbInk.b))) - Int(min(bbInk.r, min(bbInk.g, bbInk.b)))
            if !matchedDecRects.isEmpty && bbSat < 35 {
                for li in pClean.lineStyles.indices {
                    for wi in pClean.lineStyles[li].wordStyles.indices {
                        let wRect = pClean.lineStyles[li].wordStyles[wi].word.quad.boundingRectPt(in: canvasSize)
                        let wInk = pClean.lineStyles[li].wordStyles[wi].ink
                        let wSat = Int(max(wInk.r, max(wInk.g, wInk.b))) - Int(min(wInk.r, min(wInk.g, wInk.b)))
                        let nearDec = matchedDecRects.contains { !$0.insetBy(dx: -4.0, dy: -3.0).intersection(wRect).isNull }
                        if nearDec || wSat > 70 {
                            pClean.lineStyles[li].wordStyles[wi].ink = bbInk
                        }
                    }
                    let lineRect = pClean.lineStyles[li].line.quad.boundingRectPt(in: canvasSize)
                    let lineNearDec = matchedDecRects.contains { !$0.insetBy(dx: -4.0, dy: -3.0).intersection(lineRect).isNull }
                    if lineNearDec {
                        for ri in pClean.lineStyles[li].runs.indices {
                            let rInk = pClean.lineStyles[li].runs[ri].style.ink
                            let rSat = Int(max(rInk.r, max(rInk.g, rInk.b))) - Int(min(rInk.r, min(rInk.g, rInk.b)))
                            if rSat > 70 {
                                pClean.lineStyles[li].runs[ri].style.ink = bbInk
                            }
                        }
                    }
                }
            }

            let encoded = V3TranslationProtocol.extractAtomsAndEncode(
                planned: pClean,
                buffer: obs.buffer,
                canvasSize: canvasSize,
                startingAtomIndex: nextAtomIdx
            )
            nextAtomIdx += encoded.atoms.count
            for (aid, cg) in encoded.atomCutouts {
                atomCutouts[aid] = cg
            }
            if !encoded.tags.isEmpty {
                unitTagSpecs[p.id] = encoded.tags
            }

            let angle = p.quad.angleDeg(in: canvasSize)
            let orientBucket: Int = if angle <= -75.0 {
                3
            } else if p.lineStyles.first?.line.isVertical == true || angle >= 75.0 {
                2
            } else if angle >= 2.0 {
                1
            } else if angle <= -2.0 {
                -1
            } else {
                0
            }
            clusterInputs.append(V3StyleGrouper.ClusterInput(
                unitID: p.id,
                style: p.backboneStyle,
                isFlow: p.mode.isFlow,
                orientationBucket: orientBucket,
                isUIControl: p.isUIControl
            ))
            var unitTerritory = p.territory
            let atomAndExtraRects = encoded.atoms.map { $0.quad.boundingRectPt(in: canvasSize) } + encoded.extraCoverRectsPt + matchedDecRects
            if !atomAndExtraRects.isEmpty {
                let tBounds = p.territory.boundingRectPt
                for r in atomAndExtraRects {
                    let clearObs = r.insetBy(dx: -2.0, dy: -2.0).intersection(CGRect(origin: .zero, size: canvasSize))
                    if !clearObs.isNull && clearObs.width > 0 && clearObs.height > 0 {
                        partition.obstacleMask.fill(rectPt: clearObs, value: 0)
                    }
                    let healTerr = clearObs.intersection(tBounds)
                    if !healTerr.isNull && healTerr.width > 0 && healTerr.height > 0 {
                        unitTerritory.fill(rectPt: healTerr, value: 1)
                    }
                }
            }

            units.append(V3Unit(
                id: p.id,
                containerID: p.containerID,
                quad: p.quad,
                mode: p.mode,
                background: p.background,
                styleGroupID: "sg1",
                source: encoded.taggedSource,
                sourceRuns: pClean.lineStyles.flatMap(\.runs),
                atoms: encoded.atoms,
                territory: unitTerritory,
                degradation: (p.background == .textured && fallbackPolicy == .hoverCard) ? .hoverCard : .none,
                isTranslatable: p.isTranslatable,
                lineHeightPt: p.lineHeightPt,
                modeReason: p.modeReason,
                maxCharBudget: p.maxCharBudget,
                sourceCoverRectsPt: p.sourceCoverRectsPt + encoded.extraCoverRectsPt + matchedDecRects,
                extraReplaceableRectsPt: encoded.extraCoverRectsPt + matchedDecRects,
                isUIControl: p.isUIControl
            ))
        }

        if units.count > 1 {
            for i in units.indices {
                for j in units.indices where j > i {
                    if units[i].territory.intersects(units[j].territory) {
                        let ri = units[i].quad.boundingRectPt(in: canvasSize)
                        let rj = units[j].quad.boundingRectPt(in: canvasSize)
                        if ri.height * ri.width <= rj.height * rj.width {
                            units[j].territory = units[j].territory.subtracting(units[i].territory)
                        } else {
                            units[i].territory = units[i].territory.subtracting(units[j].territory)
                        }
                    }
                }
            }
        }

        // S3 Role-free StyleGroup clustering
        var (styleGroups, unitToGroup) = V3StyleGrouper.cluster(
            inputs: clusterInputs,
            cjkFontScale: cjkFontScale
        )
        for i in units.indices {
            units[i].styleGroupID = unitToGroup[units[i].id] ?? "sg1"
        }

        let localPrepMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)

        // S5 Translation
        let translatableUnits = units.filter { $0.isTranslatable && $0.degradation == .none }
        if !translatableUnits.isEmpty, let backend {
            let translations = try await backend.translate(
                units: translatableUnits,
                policy: policy,
                effectiveTarget: policy.targetLanguage
            )
            let groupMap = Dictionary(uniqueKeysWithValues: styleGroups.map { ($0.id, $0) })
            var invalidUnits: [V3Unit] = []

            for idx in units.indices {
                let uid = units[idx].id
                if let t = translations[uid]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    let baseStyle = groupMap[units[idx].styleGroupID]?.style ?? V3TextStyle(fontPt: 13.0)
                    let decoded = V3TranslationProtocol.validateAndDecode(
                        translation: t,
                        tags: unitTagSpecs[uid] ?? [],
                        atoms: units[idx].atoms,
                        baseStyle: baseStyle
                    )
                    if decoded.isValid {
                        let normalized = decoded.plainTextWithAttachments.replacingOccurrences(of: "\u{2022}", with: "\u{00B7}")
                        units[idx].translation = normalized
                        units[idx].atoms = decoded.orderedAtoms
                        units[idx].translatedRuns = decoded.runs.isEmpty
                            ? V3LayoutPlanner.attachInlineStyles(translation: normalized, sourceRuns: units[idx].sourceRuns, baseStyle: baseStyle)
                            : decoded.runs
                    } else if unitTagSpecs[uid] != nil {
                        var plainUnit = units[idx]
                        plainUnit.source = V3TranslationProtocol.stripStyleTags(from: units[idx].source)
                        invalidUnits.append(plainUnit)
                    }
                }
            }

            // Retry once with emphasis tags stripped if online translation returned malformed tags
            if !invalidUnits.isEmpty {
                let retryMap = (try? await backend.translate(
                    units: invalidUnits,
                    policy: policy,
                    effectiveTarget: policy.targetLanguage
                )) ?? [:]
                for idx in units.indices {
                    let uid = units[idx].id
                    if let rt = retryMap[uid]?.trimmingCharacters(in: .whitespacesAndNewlines), !rt.isEmpty {
                        let baseStyle = groupMap[units[idx].styleGroupID]?.style ?? V3TextStyle(fontPt: 13.0)
                        let decoded = V3TranslationProtocol.validateAndDecode(
                            translation: rt,
                            tags: [],
                            atoms: units[idx].atoms,
                            baseStyle: baseStyle
                        )
                        if decoded.isValid {
                            let normalized = decoded.plainTextWithAttachments.replacingOccurrences(of: "\u{2022}", with: "\u{00B7}")
                            units[idx].translation = normalized
                            units[idx].atoms = decoded.orderedAtoms
                            units[idx].translatedRuns = decoded.runs.isEmpty
                                ? V3LayoutPlanner.attachInlineStyles(
                                    translation: normalized,
                                    sourceRuns: units[idx].sourceRuns,
                                    baseStyle: baseStyle
                                )
                                : decoded.runs
                        }
                    }
                }
            }

            // Preserve original pixels for tokens that remained untranslated or contain no translatable letters
            for idx in units.indices where units[idx].isTranslatable {
                if let t = units[idx].translation?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    let plainSrc = V3TranslationProtocol.stripStyleTags(from: units[idx].source)
                        .replacingOccurrences(of: #"⟦A\d+⟧"#, with: "\u{FFFC}", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let nonAttach = t.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let alphaCount = nonAttach.unicodeScalars.filter { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) }.count
                    let hasCJK = nonAttach.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                    if t.caseInsensitiveCompare(plainSrc) == .orderedSame || (!hasCJK && alphaCount < 2) {
                        units[idx].isTranslatable = false
                        units[idx].translation = nil
                    }
                }
            }
        }

        // S6 Solve per StyleGroup (single-source CoreText typesetter)
        let containerKinds = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0.kind) })
        for gIdx in styleGroups.indices {
            V3CoreTextTypesetter.solveStyleGroup(
                group: &styleGroups[gIdx],
                units: &units,
                containerKinds: containerKinds,
                obstacleMask: partition.obstacleMask
            )
        }

        // S5/S6 Concise Retry for degraded Anchor units that have a maxCharBudget
        if let backend {
            let groupMap = Dictionary(uniqueKeysWithValues: styleGroups.map { ($0.id, $0) })
            let retryTargets: [(unit: V3Unit, maxChars: Int)] = units.compactMap { u in
                guard !u.mode.isFlow,
                      u.isTranslatable,
                      u.degradation == .hoverCard,
                      u.background != .textured,
                      let budget = u.maxCharBudget,
                      let curT = u.translation,
                      curT.count > budget else {
                    return nil
                }
                return (u, budget)
            }
            if !retryTargets.isEmpty {
                let conciseMap = (try? await backend.rewriteConcise(
                    units: retryTargets,
                    policy: policy,
                    effectiveTarget: policy.targetLanguage
                )) ?? [:]
                var touchedGroups = Set<String>()
                for idx in units.indices {
                    if let rawShorter = conciseMap[units[idx].id] {
                        let shorter = V3TranslationProtocol.stripStyleTags(from: rawShorter)
                            .replacingOccurrences(of: "\u{2022}", with: "\u{00B7}")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !shorter.isEmpty else { continue }
                        units[idx].translation = shorter
                        units[idx].degradation = .none
                        if let baseStyle = groupMap[units[idx].styleGroupID]?.style {
                            units[idx].translatedRuns = V3LayoutPlanner.attachInlineStyles(
                                translation: shorter,
                                sourceRuns: units[idx].sourceRuns,
                                baseStyle: baseStyle
                            )
                        }
                        touchedGroups.insert(units[idx].styleGroupID)
                    }
                }
                for gIdx in styleGroups.indices where touchedGroups.contains(styleGroups[gIdx].id) {
                    V3CoreTextTypesetter.solveStyleGroup(
                        group: &styleGroups[gIdx],
                        units: &units,
                        containerKinds: containerKinds,
                        obstacleMask: partition.obstacleMask
                    )
                }
            }
        }

        var scene = V3Scene(
            canvasSize: canvasSize,
            containers: containers,
            units: units,
            styleGroups: styleGroups,
            obstacleMask: partition.obstacleMask,
            coverableMask: partition.coverableMask,
            localPrepMs: localPrepMs
        )

        // S7 Post-erasure residual self-check & territory cleanup
        V3Compositor.validateAndPrepare(scene: &scene, originalImage: srgb)

        if fallbackPolicy == .overflowAndPillFill {
            V3Compositor.applyOverflowAndPillFallback(scene: &scene, buffer: obs.buffer)
        }

        let rawRendered = V3CanvasRenderer.render(scene: scene, originalImage: srgb, scale: scale, atomCutouts: atomCutouts) ?? srgb
        let rendered = V3Compositor.preserveExactObstaclePixels(
            rendered: rawRendered,
            originalBuffer: obs.buffer,
            scene: scene,
            lineStyles: lineStyles
        )
        let debugImg = renderDebugOverlay ? V3DebugOverlayRenderer.render(scene: scene, originalImage: srgb, scale: scale) : nil
        return V3PipelineResult(scene: scene, assets: V3RenderAssets(renderedOverlayImage: rendered, debugOverlayImage: debugImg, atomCutouts: atomCutouts))
    }
}
