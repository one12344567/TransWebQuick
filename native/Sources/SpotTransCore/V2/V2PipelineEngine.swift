import CoreGraphics
import Foundation
import Vision

public struct V2PipelineMetrics: Codable, Equatable, Sendable {
    public var localPrepMs: Int
    public var groupingMs: Int
    public var firstGroupMs: Int
    public var totalMs: Int
    public var providerUsed: String
    public var usedAdjudicationFallback: Bool

    public init(
        localPrepMs: Int = 0,
        groupingMs: Int = 0,
        firstGroupMs: Int = 0,
        totalMs: Int = 0,
        providerUsed: String = "none",
        usedAdjudicationFallback: Bool = false
    ) {
        self.localPrepMs = localPrepMs
        self.groupingMs = groupingMs
        self.firstGroupMs = firstGroupMs
        self.totalMs = totalMs
        self.providerUsed = providerUsed
        self.usedAdjudicationFallback = usedAdjudicationFallback
    }
}

public struct V2PipelineResult: Sendable {
    public var scene: SceneIR
    public var assets: SceneRenderAssets
    public var metrics: V2PipelineMetrics

    public init(scene: SceneIR, assets: SceneRenderAssets, metrics: V2PipelineMetrics) {
        self.scene = scene
        self.assets = assets
        self.metrics = metrics
    }
}

public struct V2PipelineBackends: Sendable {
    public var appleTranslation: (any V2TextTranslationBackend)?
    public var appleFoundationTranslation: (any V2TextTranslationBackend)?
    public var appleFoundationAdjudication: (any V2AdjudicationBackend)?
    public var appleFoundationConcise: (any V2ConciseRewriteBackend)?
    public var onlineTranslation: (any V2TextTranslationBackend)?
    public var onlineAdjudication: (any V2AdjudicationBackend)?
    public var onlineConcise: (any V2ConciseRewriteBackend)?
    public var offlineFallback: (@Sendable (_ unit: LayoutUnit, _ effectiveTarget: String) async -> String?)?

    public init(
        appleTranslation: (any V2TextTranslationBackend)? = nil,
        appleFoundationTranslation: (any V2TextTranslationBackend)? = nil,
        appleFoundationAdjudication: (any V2AdjudicationBackend)? = nil,
        appleFoundationConcise: (any V2ConciseRewriteBackend)? = nil,
        onlineTranslation: (any V2TextTranslationBackend)? = nil,
        onlineAdjudication: (any V2AdjudicationBackend)? = nil,
        onlineConcise: (any V2ConciseRewriteBackend)? = nil,
        offlineFallback: (@Sendable (_ unit: LayoutUnit, _ effectiveTarget: String) async -> String?)? = nil
    ) {
        self.appleTranslation = appleTranslation
        self.appleFoundationTranslation = appleFoundationTranslation
        self.appleFoundationAdjudication = appleFoundationAdjudication
        self.appleFoundationConcise = appleFoundationConcise
        self.onlineTranslation = onlineTranslation
        self.onlineAdjudication = onlineAdjudication
        self.onlineConcise = onlineConcise
        self.offlineFallback = offlineFallback
    }

    public static func onDeviceDefault(
        onlineTranslation: (any V2TextTranslationBackend)? = nil,
        onlineAdjudication: (any V2AdjudicationBackend)? = nil,
        onlineConcise: (any V2ConciseRewriteBackend)? = nil,
        offlineFallback: (@Sendable (_ unit: LayoutUnit, _ effectiveTarget: String) async -> String?)? = nil
    ) -> V2PipelineBackends {
        let fm = AppleFoundationAdjudicator()
        let appleTrans = AppleTranslationProvider(fallbackBackend: fm)
        return V2PipelineBackends(
            appleTranslation: appleTrans,
            appleFoundationTranslation: fm,
            appleFoundationAdjudication: fm,
            appleFoundationConcise: fm,
            onlineTranslation: onlineTranslation,
            onlineAdjudication: onlineAdjudication,
            onlineConcise: onlineConcise,
            offlineFallback: offlineFallback
        )
    }
}

private actor GroupStreamCollector {
    private var events: [(groupID: String, translations: [String: String])] = []
    private var finished = false

    func append(groupID: String, translations: [String: String]) {
        guard !translations.isEmpty else { return }
        events.append((groupID, translations))
    }

    func drain() -> [(groupID: String, translations: [String: String])] {
        let out = events
        events.removeAll()
        return out
    }

    func markFinished() { finished = true }
    func isFinished() -> Bool { finished }
}

private actor ProviderLabelTracker {
    private var labels: [String] = []
    func record(_ label: String) {
        if !labels.contains(label) { labels.append(label) }
    }
    func summary() -> String {
        labels.isEmpty ? "none" : labels.joined(separator: "+")
    }
}

/// Unified Layout Engine v2 orchestrator implementing Phase 1 -> 2A -> (2B || 3) -> 4
/// with strict `PrivacySendingPolicy.localOnly` hard precedence.
public enum V2PipelineEngine {

    public static func run(
        image: CGImage,
        canvasSize: CGSize,
        policy: TranslationPolicy = TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy = PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: TranslationProviderMode = .auto,
        enableModelAdjudication: Bool = true,
        enableElasticCanvas: Bool = true,
        backends: V2PipelineBackends = .onDeviceDefault(),
        onProgress: (@Sendable (SceneIR, SceneRenderAssets) async -> Void)? = nil
    ) async throws -> V2PipelineResult {
        let pipelineStart = Date()
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)

        // Phase 1: Observe (OCR + SceneClassifier concurrently, then word segments + Vision Document Structure)
        let ocrTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await performTextOCR(on: srgb)
        }
        let sceneTask = Task.detached(priority: .utility) { () -> [String] in
            guard !Task.isCancelled else { return [] }
            return SceneClassifier.classify(image: srgb)
        }

        let observations = try await withTaskCancellationHandler {
            try await ocrTask.value
        } onCancel: {
            ocrTask.cancel()
            sceneTask.cancel()
        }
        let sceneLabels = await SceneClassifier.awaitWithBudget(sceneTask, budgetMs: 35)

        let segments = await LocalCoordinateSystem.extractWordSegments(
            from: srgb,
            canvasSize: canvasSize,
            observations: observations
        )
        let docAnalysis = await DocumentStructureVoter.analyze(
            image: srgb,
            segments: segments,
            canvasSize: canvasSize
        )

        return try await runPrepared(
            srgbImage: srgb,
            canvasSize: canvasSize,
            docAnalysis: docAnalysis,
            sceneLabels: sceneLabels,
            policy: policy,
            sendingPolicy: sendingPolicy,
            providerMode: providerMode,
            enableModelAdjudication: enableModelAdjudication,
            enableElasticCanvas: enableElasticCanvas,
            backends: backends,
            startedAt: pipelineStart,
            onProgress: onProgress
        )
    }

    /// Runs Phases 2A -> (2B || 3) -> 4 from pre-extracted `WordSegment`s and `DocumentStructureAnalysis`.
    public static func runPrepared(
        srgbImage: CGImage,
        canvasSize: CGSize,
        docAnalysis: DocumentStructureAnalysis,
        sceneLabels: [String] = [],
        policy: TranslationPolicy = TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy = PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: TranslationProviderMode = .auto,
        enableModelAdjudication: Bool = true,
        enableElasticCanvas: Bool = true,
        backends: V2PipelineBackends = .onDeviceDefault(),
        startedAt: Date = Date(),
        onProgress: (@Sendable (SceneIR, SceneRenderAssets) async -> Void)? = nil
    ) async throws -> V2PipelineResult {
        let srgb = LocalCoordinateSystem.normalizeSRGB(srgbImage)
        let sourceBuffer = RGBA8Buffer(cgImage: srgb) ?? RGBA8Buffer(width: max(1, srgb.width), height: max(1, srgb.height))
        let colorSampler = RegionColorSampler(image: srgb)
        let theme: RegionTranslationDocument.SurfaceTheme = colorSampler?.overallTheme ?? .light

        // Hard security gate: `.localOnly` strictly forbids ALL outbound network requests regardless of providerMode.
        let allowOnlineText = sendingPolicy.canSendText
        let effectiveProviderMode: TranslationProviderMode = (!allowOnlineText && providerMode == .online)
            ? .auto
            : providerMode

        let effectiveTarget = resolveEffectiveTarget(segments: docAnalysis.segments, policy: policy)

        // Phase 1B: Candidate Graph
        let candidateEdges = UnitGrouper.buildCandidateGraph(
            segments: docAnalysis.segments,
            documentHints: docAnalysis.hints,
            buffer: sourceBuffer,
            canvasSize: canvasSize
        )

        // Phase 2A: Finalize Grouping (Model Adjudication + 3 Checks + Fallback)
        let groupingStart = Date()
        var adjudicationResult: GroupingAdjudicationResult? = nil
        if enableModelAdjudication && shouldInvokeModelAdjudication(docAnalysis: docAnalysis, candidateEdges: candidateEdges) {
            let selectedAdjudicator = selectAdjudicationBackend(
                providerMode: effectiveProviderMode,
                allowOnlineText: allowOnlineText,
                backends: backends
            )
            if let selectedAdjudicator {
                adjudicationResult = await adjudicateWithTimeout(
                    backend: selectedAdjudicator,
                    segments: docAnalysis.segments,
                    candidateEdges: candidateEdges,
                    documentHints: docAnalysis.hints,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    timeoutSeconds: 2.0
                )
            }
        }

        let grouping = UnitGrouper.finalizeUnits(
            segments: docAnalysis.segments,
            documentHints: docAnalysis.hints,
            adjudication: adjudicationResult,
            buffer: sourceBuffer,
            canvasSize: canvasSize,
            effectiveTarget: effectiveTarget
        )
        let groupingMs = Int(Date().timeIntervalSince(groupingStart) * 1000)

        if grouping.units.isEmpty {
            let emptyScene = SceneIR(
                canvasSize: canvasSize,
                theme: theme,
                canvasBgHex: colorSampler?.dominantBgHex,
                bgUniformity: colorSampler?.backgroundUniformity,
                segments: docAnalysis.segments,
                candidateEdges: candidateEdges,
                units: [],
                styleGroups: []
            )
            let emptyAssets = SceneRenderAssets(erasedBaseImage: srgb, renderedOverlayImage: srgb)
            let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            return V2PipelineResult(
                scene: emptyScene,
                assets: emptyAssets,
                metrics: V2PipelineMetrics(
                    localPrepMs: totalMs,
                    groupingMs: groupingMs,
                    firstGroupMs: totalMs,
                    totalMs: totalMs,
                    providerUsed: "none",
                    usedAdjudicationFallback: grouping.usedAdjudicationFallback
                )
            )
        }

        // Phase 2B (local ink layering + territory growth) and Phase 3 (streaming translation) run CONCURRENTLY.
        let initialUnits = grouping.units
        let styleGroups = grouping.styleGroups
        let atomCutouts = grouping.atomCutouts

        let phase2BTask = Task.detached(priority: .userInitiated) { () -> (ink: InkLayeringResult, territory: TerritoryBuildResult, elapsedMs: Int) in
            let prepStart = Date()
            let ink = InkLayering.process(
                image: srgb,
                units: initialUnits,
                canvasSize: canvasSize
            )
            let territory = TerritoryMapBuilder.build(
                units: ink.units,
                canvasSize: canvasSize,
                sourceBuffer: sourceBuffer,
                protectedPixelMask: ink.protectedMask
            )
            let prepMs = Int(Date().timeIntervalSince(prepStart) * 1000)
            return (ink, territory, prepMs)
        }

        let collector = GroupStreamCollector()
        let providerTracker = ProviderLabelTracker()
        let safeSceneLabels = sendingPolicy.canSendSceneLabels ? sceneLabels : []

        let phase3Task = Task { () -> [String: String] in
            let result = try await translateUnits(
                initialUnits,
                docAnalysis: docAnalysis,
                bgUniformity: colorSampler?.backgroundUniformity ?? 1.0,
                policy: policy,
                effectiveTarget: effectiveTarget,
                sendingPolicy: sendingPolicy,
                providerMode: effectiveProviderMode,
                sceneLabels: sceneLabels,
                safeOnlineSceneLabels: safeSceneLabels,
                image: srgb,
                backends: backends,
                providerTracker: providerTracker,
                onGroupPartial: { gid, map in
                    await collector.append(groupID: gid, translations: map)
                }
            )
            await collector.markFinished()
            return result
        }

        // Start progressive renderedBuffer from the UNTOUCHED original image (`sourceBuffer`)!
        // Principle 1: Never pre-blank untranslated regions into white voids; each unit swaps
        // atomically (erase + draw) only once its own group translation arrives and passes verification.
        let prep = await phase2BTask.value
        let localPrepMs = prep.elapsedMs
        var workingUnits = prep.ink.units
        var workingStyleGroups = styleGroups
        var erasedBuffer = prep.ink.erasedBuffer
        var renderedBuffer = sourceBuffer
        let territoryMap = prep.territory.territoryMap
        var settledUnitIDs = Set<String>()
        var firstGroupMs = 0

        // Emit initial pre-translation progress using the untouched original image (`srgb`)
        if let onProgress {
            let prepScene = SceneIR(
                canvasSize: canvasSize,
                theme: theme,
                canvasBgHex: colorSampler?.dominantBgHex,
                bgUniformity: colorSampler?.backgroundUniformity,
                segments: docAnalysis.segments,
                candidateEdges: candidateEdges,
                units: workingUnits,
                styleGroups: workingStyleGroups
            )
            let prepAssets = SceneRenderAssets(
                erasedBaseImage: srgb,
                renderedOverlayImage: srgb,
                atomCutouts: atomCutouts,
                territoryMap: territoryMap,
                obstacleMask: prep.territory.obstacleMask
            )
            await onProgress(prepScene, prepAssets)
        }

        // Phase 4 (streaming): Consume group translations as they arrive and solve progressively
        while true {
            let drained = await collector.drain()
            for item in drained {
                applyValidatedTranslations(item.translations, to: &workingUnits)
                await CoreTextSolver.solveGroup(
                    groupID: item.groupID,
                    units: &workingUnits,
                    styleGroups: &workingStyleGroups,
                    settledUnitIDs: &settledUnitIDs,
                    sourceBuffer: sourceBuffer,
                    erasedBuffer: &erasedBuffer,
                    renderedBuffer: &renderedBuffer,
                    territoryMap: territoryMap,
                    atomCutouts: atomCutouts,
                    canvasSize: canvasSize,
                    protectedPixelMask: prep.ink.protectedMask,
                    effectiveTarget: effectiveTarget,
                    conciseRewriter: selectConciseBackend(
                        providerMode: effectiveProviderMode,
                        allowOnlineText: allowOnlineText,
                        backends: backends
                    )
                )
                if firstGroupMs == 0 {
                    firstGroupMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                }
                if let onProgress {
                    let partialScene = SceneIR(
                        canvasSize: canvasSize,
                        theme: theme,
                        canvasBgHex: colorSampler?.dominantBgHex,
                        bgUniformity: colorSampler?.backgroundUniformity,
                        segments: docAnalysis.segments,
                        candidateEdges: candidateEdges,
                        units: workingUnits,
                        styleGroups: workingStyleGroups
                    )
                    let partialAssets = SceneRenderAssets(
                        erasedBaseImage: erasedBuffer.makeCGImage() ?? prep.ink.erasedBaseImage,
                        renderedOverlayImage: renderedBuffer.makeCGImage(),
                        atomCutouts: atomCutouts,
                        territoryMap: territoryMap,
                        obstacleMask: prep.territory.obstacleMask
                    )
                    await onProgress(partialScene, partialAssets)
                }
            }
            if await collector.isFinished() {
                let tail = await collector.drain()
                if tail.isEmpty { break }
                for item in tail {
                    applyValidatedTranslations(item.translations, to: &workingUnits)
                }
            } else {
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            try Task.checkCancellation()
        }

        let finalTranslationMap = try await phase3Task.value
        applyValidatedTranslations(finalTranslationMap, to: &workingUnits)

        // If any unit had bgModel == .textured detected by Phase 2B on a document-like page and was translated
        // without visual context, keep it safe as .lens (never hard-erased on textured background).
        for idx in workingUnits.indices where workingUnits[idx].bgModel == .textured {
            workingUnits[idx].degradation = .lens
        }

        // Phase 4 (final convergence): Full CoreTextSolver pass with ElasticCanvas & final SceneDiagnostics
        let conciseBackend = selectConciseBackend(
            providerMode: effectiveProviderMode,
            allowOnlineText: allowOnlineText,
            backends: backends
        )
        let solveResult = await CoreTextSolver.solveAll(
            units: workingUnits,
            styleGroups: workingStyleGroups,
            sourceImage: srgb,
            erasedImage: prep.ink.erasedBaseImage,
            territoryMap: territoryMap,
            atomCutouts: atomCutouts,
            canvasSize: canvasSize,
            protectedPixelMask: prep.ink.protectedMask,
            obstacleMutationCount: prep.ink.obstacleMutationCount,
            residualRollbackCount: prep.ink.residualRollbackCount,
            tableHeaderCols: docAnalysis.tableHeaderCols,
            tableDataCols: docAnalysis.tableDataCols,
            effectiveTarget: effectiveTarget,
            conciseRewriter: conciseBackend,
            enableElasticCanvas: enableElasticCanvas
        )

        let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        if firstGroupMs == 0 { firstGroupMs = totalMs }

        let finalScene = SceneIR(
            canvasSize: canvasSize,
            theme: theme,
            canvasBgHex: colorSampler?.dominantBgHex,
            bgUniformity: colorSampler?.backgroundUniformity,
            segments: docAnalysis.segments,
            candidateEdges: candidateEdges,
            units: solveResult.units,
            styleGroups: solveResult.styleGroups,
            elasticSeams: solveResult.elasticSeams,
            diagnostics: solveResult.diagnostics
        )
        let finalAssets = SceneRenderAssets(
            erasedBaseImage: prep.ink.erasedBaseImage,
            renderedOverlayImage: solveResult.renderedOverlayImage,
            elasticBaseImage: solveResult.elasticBaseImage,
            elasticRenderedImage: solveResult.elasticRenderedImage,
            elasticCanvasSize: solveResult.elasticCanvasSize,
            atomCutouts: atomCutouts,
            territoryMap: solveResult.territoryMap,
            obstacleMask: prep.territory.obstacleMask
        )
        let providerUsed = await providerTracker.summary()
        let metrics = V2PipelineMetrics(
            localPrepMs: localPrepMs,
            groupingMs: groupingMs,
            firstGroupMs: firstGroupMs,
            totalMs: totalMs,
            providerUsed: providerUsed,
            usedAdjudicationFallback: grouping.usedAdjudicationFallback
        )
        return V2PipelineResult(scene: finalScene, assets: finalAssets, metrics: metrics)
    }

    // MARK: - Provider Routing & Strict Privacy Precedence

    private static func selectAdjudicationBackend(
        providerMode: TranslationProviderMode,
        allowOnlineText: Bool,
        backends: V2PipelineBackends
    ) -> (any V2AdjudicationBackend)? {
        switch providerMode {
        case .appleTranslation:
            return nil
        case .appleFoundation:
            return AppleFoundationAdjudicator.isAvailable ? backends.appleFoundationAdjudication : nil
        case .online:
            if allowOnlineText, let online = backends.onlineAdjudication {
                return online
            }
            return AppleFoundationAdjudicator.isAvailable ? backends.appleFoundationAdjudication : nil
        case .auto:
            if AppleFoundationAdjudicator.isAvailable, let fm = backends.appleFoundationAdjudication {
                return fm
            }
            if allowOnlineText, let online = backends.onlineAdjudication {
                return online
            }
            return nil
        }
    }

    private static func selectConciseBackend(
        providerMode: TranslationProviderMode,
        allowOnlineText: Bool,
        backends: V2PipelineBackends
    ) -> (any V2ConciseRewriteBackend)? {
        switch providerMode {
        case .appleTranslation, .appleFoundation:
            return AppleFoundationAdjudicator.isAvailable ? backends.appleFoundationConcise : nil
        case .online:
            if allowOnlineText, let online = backends.onlineConcise {
                return online
            }
            return AppleFoundationAdjudicator.isAvailable ? backends.appleFoundationConcise : nil
        case .auto:
            if AppleFoundationAdjudicator.isAvailable, let fm = backends.appleFoundationConcise {
                return fm
            }
            if allowOnlineText, let online = backends.onlineConcise {
                return online
            }
            return nil
        }
    }

    private static func translateUnits(
        _ units: [LayoutUnit],
        docAnalysis: DocumentStructureAnalysis,
        bgUniformity: Double,
        policy: TranslationPolicy,
        effectiveTarget: String,
        sendingPolicy: PrivacySendingPolicy,
        providerMode: TranslationProviderMode,
        sceneLabels: [String],
        safeOnlineSceneLabels: [String],
        image: CGImage,
        backends: V2PipelineBackends,
        providerTracker: ProviderLabelTracker,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        let allowOnlineText = sendingPolicy.canSendText
        let translatable = units.filter {
            !$0.isStandaloneFormulaOrCode
                && $0.degradation != .preserveOriginal
                && !$0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !translatable.isEmpty else { return [:] }

        // Already-translated units from grouping adjudication (if valid) don't need re-translation
        var results: [String: String] = [:]
        var remaining: [LayoutUnit] = []
        for u in translatable {
            if let existing = u.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !existing.isEmpty,
               existing != u.source,
               AtomDetector.validatePlaceholders(in: existing, expectedAtoms: u.atoms).isValid {
                results[u.id] = existing
            } else {
                remaining.append(u)
            }
        }
        if !results.isEmpty {
            await onGroupPartial("adjudicated", results)
        }
        guard !remaining.isEmpty else { return results }

        switch providerMode {
        case .online:
            if allowOnlineText, let online = backends.onlineTranslation {
                let onlineImage = sendingPolicy.allows(.fullRegionImage, explicitUserRetry: false) ? image : nil
                let out = await runTranslationBackend(
                    online,
                    label: "online",
                    subset: remaining,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    labelsForBackend: safeOnlineSceneLabels,
                    imageForBackend: onlineImage,
                    providerTracker: providerTracker,
                    onGroupPartial: onGroupPartial
                )
                mergeValid(out, into: &results)
            }
            // Fallback for any remaining untranslated units (or when .localOnly forced downgrade)
            let missed = remaining.filter { results[$0.id] == nil }
            if !missed.isEmpty {
                let localApple = await runTranslationBackend(
                    backends.appleTranslation,
                    label: "apple_trans",
                    subset: missed,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    labelsForBackend: sceneLabels,
                    imageForBackend: nil,
                    providerTracker: providerTracker,
                    onGroupPartial: onGroupPartial
                )
                mergeValid(localApple, into: &results)
            }
            let missed2 = remaining.filter { results[$0.id] == nil }
            if !missed2.isEmpty {
                let localFM = await runTranslationBackend(
                    backends.appleFoundationTranslation,
                    label: "apple_fm",
                    subset: missed2,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    labelsForBackend: sceneLabels,
                    imageForBackend: image,
                    providerTracker: providerTracker,
                    onGroupPartial: onGroupPartial
                )
                mergeValid(localFM, into: &results)
            }

        case .appleTranslation:
            let out = await runTranslationBackend(
                backends.appleTranslation,
                label: "apple_trans",
                subset: remaining,
                policy: policy,
                effectiveTarget: effectiveTarget,
                labelsForBackend: sceneLabels,
                imageForBackend: nil,
                providerTracker: providerTracker,
                onGroupPartial: onGroupPartial
            )
            mergeValid(out, into: &results)

        case .appleFoundation:
            let out = await runTranslationBackend(
                backends.appleFoundationTranslation,
                label: "apple_fm",
                subset: remaining,
                policy: policy,
                effectiveTarget: effectiveTarget,
                labelsForBackend: sceneLabels,
                imageForBackend: image,
                providerTracker: providerTracker,
                onGroupPartial: onGroupPartial
            )
            mergeValid(out, into: &results)

        case .auto:
            // Only route to contextUnits (multimodal FoundationModels) when background is textured
            // OR on genuinely non-document/non-uniform scenes for short non-prose, non-table tokens.
            let isNonDocumentScene = !docAnalysis.isDocumentLike && bgUniformity < 0.72
            var contextUnits: [LayoutUnit] = []
            var standardUnits: [LayoutUnit] = []
            for u in remaining {
                let wordCount = u.source.split(whereSeparator: \.isWhitespace).count
                let isShortPhotoToken = !u.isProse && !u.isTableCell && wordCount <= 3
                if u.bgModel == .textured || (isNonDocumentScene && isShortPhotoToken) {
                    contextUnits.append(u)
                } else {
                    standardUnits.append(u)
                }
            }

            let ctxSubset = contextUnits
            let stdSubset = standardUnits
            let ctxOnlineImage: CGImage? = sendingPolicy.allows(.fullRegionImage, explicitUserRetry: false) ? image : nil

            // Run contextUnits and standardUnits concurrently so neither blocks the other.
            async let contextResult: [String: String] = {
                guard !ctxSubset.isEmpty else { return [:] }
                var ctxMap: [String: String] = [:]
                let fmOut = await runTranslationBackend(
                    backends.appleFoundationTranslation,
                    label: "apple_fm",
                    subset: ctxSubset,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    labelsForBackend: sceneLabels,
                    imageForBackend: image,
                    providerTracker: providerTracker,
                    onGroupPartial: onGroupPartial
                )
                mergeValid(fmOut, into: &ctxMap)

                let ctxMissed = ctxSubset.filter { ctxMap[$0.id] == nil }
                if !ctxMissed.isEmpty && allowOnlineText {
                    let onOut = await runTranslationBackend(
                        backends.onlineTranslation,
                        label: "online",
                        subset: ctxMissed,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        labelsForBackend: safeOnlineSceneLabels,
                        imageForBackend: ctxOnlineImage,
                        providerTracker: providerTracker,
                        onGroupPartial: onGroupPartial
                    )
                    mergeValid(onOut, into: &ctxMap)
                }

                let ctxMissed2 = ctxSubset.filter { ctxMap[$0.id] == nil }
                if !ctxMissed2.isEmpty {
                    let atOut = await runTranslationBackend(
                        backends.appleTranslation,
                        label: "apple_trans",
                        subset: ctxMissed2,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        labelsForBackend: sceneLabels,
                        imageForBackend: nil,
                        providerTracker: providerTracker,
                        onGroupPartial: onGroupPartial
                    )
                    mergeValid(atOut, into: &ctxMap)
                }
                return ctxMap
            }()

            async let standardResult: [String: String] = {
                guard !stdSubset.isEmpty else { return [:] }
                var stdMap: [String: String] = [:]
                let atOut = await runTranslationBackend(
                    backends.appleTranslation,
                    label: "apple_trans",
                    subset: stdSubset,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    labelsForBackend: sceneLabels,
                    imageForBackend: nil,
                    providerTracker: providerTracker,
                    onGroupPartial: onGroupPartial
                )
                mergeValid(atOut, into: &stdMap)

                let stdMissed = stdSubset.filter { stdMap[$0.id] == nil }
                if !stdMissed.isEmpty {
                    let fmOut = await runTranslationBackend(
                        backends.appleFoundationTranslation,
                        label: "apple_fm",
                        subset: stdMissed,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        labelsForBackend: sceneLabels,
                        imageForBackend: image,
                        providerTracker: providerTracker,
                        onGroupPartial: onGroupPartial
                    )
                    mergeValid(fmOut, into: &stdMap)
                }

                let stdMissed2 = stdSubset.filter { stdMap[$0.id] == nil }
                if !stdMissed2.isEmpty && allowOnlineText {
                    let onOut = await runTranslationBackend(
                        backends.onlineTranslation,
                        label: "online",
                        subset: stdMissed2,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        labelsForBackend: safeOnlineSceneLabels,
                        imageForBackend: ctxOnlineImage,
                        providerTracker: providerTracker,
                        onGroupPartial: onGroupPartial
                    )
                    mergeValid(onOut, into: &stdMap)
                }
                return stdMap
            }()

            let (ctxOut, stdOut) = await (contextResult, standardResult)
            mergeValid(ctxOut, into: &results)
            mergeValid(stdOut, into: &results)
        }

        // Offline dictionary fallback for any units still untranslated
        let finalMissed = remaining.filter { results[$0.id] == nil }
        if !finalMissed.isEmpty, let offline = backends.offlineFallback {
            var offlineMap: [String: String] = [:]
            for u in finalMissed {
                if let fb = await offline(u, effectiveTarget),
                   !fb.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   AtomDetector.validatePlaceholders(in: fb, expectedAtoms: u.atoms).isValid {
                    offlineMap[u.id] = fb
                    results[u.id] = fb
                }
            }
            if !offlineMap.isEmpty {
                await providerTracker.record("offline_dict")
                await onGroupPartial("offline_dict", offlineMap)
            }
        }

        return results
    }

    // MARK: - Helpers

    private static func performTextOCR(on srgb: CGImage) async throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = min(request.minimumTextHeight, 8.0 / Float(max(1, srgb.height)))
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try autoreleasepool {
                try VNImageRequestHandler(cgImage: srgb, options: [:]).perform([request])
                try Task.checkCancellation()
                return request.results ?? []
            }
        } onCancel: {
            request.cancel()
        }
    }

    private static func shouldInvokeModelAdjudication(
        docAnalysis: DocumentStructureAnalysis,
        candidateEdges: [CandidateEdge]
    ) -> Bool {
        guard docAnalysis.segments.count >= 2, docAnalysis.segments.count <= 20 else {
            return false
        }
        guard !candidateEdges.isEmpty else {
            return false
        }
        let visionCoveredIDs = Set(
            docAnalysis.hints
                .filter { $0.kind == .paragraph || $0.kind == .tableCell }
                .flatMap(\.segmentIDs)
        )
        let visionCoverage = Double(visionCoveredIDs.count) / Double(docAnalysis.segments.count)
        if docAnalysis.isDocumentLike && visionCoverage >= 0.70 {
            return false
        }

        let weights = candidateEdges.map(\.weight)
        let hasMixedWeights = (weights.max() ?? 0) - (weights.min() ?? 0) >= 0.10
        let hasUnvotedEdges = candidateEdges.contains { !$0.reason.contains("vision_") }
        return hasMixedWeights || (hasUnvotedEdges && visionCoverage < 0.70)
    }

    private static func adjudicateWithTimeout(
        backend: any V2AdjudicationBackend,
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        documentHints: [DocumentHint],
        policy: TranslationPolicy,
        effectiveTarget: String,
        timeoutSeconds: Double = 2.0
    ) async -> GroupingAdjudicationResult? {
        let timeoutNs = UInt64(max(0.1, timeoutSeconds) * 1_000_000_000)
        return await withTaskGroup(of: GroupingAdjudicationResult?.self) { group in
            group.addTask {
                try? await backend.adjudicateGrouping(
                    segments: segments,
                    candidateEdges: candidateEdges,
                    documentHints: documentHints,
                    policy: policy,
                    effectiveTarget: effectiveTarget
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func runTranslationBackend(
        _ backend: (any V2TextTranslationBackend)?,
        label: String,
        subset: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        labelsForBackend: [String],
        imageForBackend: CGImage?,
        providerTracker: ProviderLabelTracker,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async -> [String: String] {
        guard let backend, !subset.isEmpty else { return [:] }
        let unitByID = Dictionary(uniqueKeysWithValues: subset.map { ($0.id, $0) })
        do {
            let raw = try await backend.streamTranslateGroups(
                subset,
                policy: policy,
                effectiveTarget: effectiveTarget,
                sceneLabels: labelsForBackend,
                image: imageForBackend,
                onGroupPartial: { gid, map in
                    let valid = validateBatch(map, unitByID: unitByID)
                    if !valid.isEmpty {
                        await providerTracker.record(label)
                        await onGroupPartial(gid, valid)
                    }
                }
            )
            let valid = validateBatch(raw, unitByID: unitByID)
            if !valid.isEmpty {
                await providerTracker.record(label)
            }
            return valid
        } catch {
            return [:]
        }
    }

    private static func resolveEffectiveTarget(
        segments: [WordSegment],
        policy: TranslationPolicy
    ) -> String {
        guard policy.sameLanguageTranslate, !segments.isEmpty else {
            return policy.targetLanguage
        }
        let blocks = segments.map {
            LayoutTextBlock(
                id: $0.id,
                box: $0.quad.toNormalizedBox(),
                source: $0.text,
                translation: $0.text
            )
        }
        return RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: blocks, policy: policy)
    }

    private static func validateBatch(
        _ raw: [String: String],
        unitByID: [String: LayoutUnit]
    ) -> [String: String] {
        var valid: [String: String] = [:]
        for (id, value) in raw {
            guard let unit = unitByID[id] else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if AtomDetector.validatePlaceholders(in: trimmed, expectedAtoms: unit.atoms).isValid {
                valid[id] = trimmed
            }
        }
        return valid
    }

    private static func mergeValid(_ src: [String: String], into dst: inout [String: String]) {
        for (k, v) in src where dst[k] == nil {
            dst[k] = v
        }
    }

    private static func applyValidatedTranslations(
        _ map: [String: String],
        to units: inout [LayoutUnit]
    ) {
        for idx in units.indices {
            let u = units[idx]
            if let t = map[u.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty,
               AtomDetector.validatePlaceholders(in: t, expectedAtoms: u.atoms).isValid {
                units[idx].translation = t
            }
        }
    }
}
