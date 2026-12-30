import AppKit
import Combine
import SpotTransCore

enum RegionSessionPhase: Equatable {
    case capturing
    case recognizing
    case translating(completed: Int, total: Int, viaVision: Bool)
    case ready
    case permissionRequired
    case error(String)

    static let complete: RegionSessionPhase = .ready

    var isBusy: Bool {
        switch self {
        case .capturing, .recognizing, .translating:
            return true
        case .ready, .permissionRequired, .error:
            return false
        }
    }
}

enum RegionActiveRoute: Equatable {
    case appleIntelligence
    case appleTranslation
    case ocrTextLLM
    case visionLLM
    case offlineDictionary
    case mockTemplate
}

enum RegionSurfaceMode: String {
    case inPlace
    case canvas
}

enum RegionBlockStatus: Equatable {
    case normal
    case keepOriginal
    case pendingRetry
    case dictionaryOnly
}

/// Headless ViewModel owning region capture, OCR/VLM routing, streaming updates, and user actions.
@MainActor final class RegionSessionStore: ObservableObject {
    @Published private(set) var screenRect: CGRect
    @Published private(set) var capturedImage: CGImage?
    @Published private(set) var document: RegionTranslationDocument
    private(set) var studyItem: StudyItem?
    @Published private(set) var phase: RegionSessionPhase = .capturing {
        didSet {
            if phase == .ready, let item = StudyItem(regionBlocks: document.blocks) {
                if !missingBlockIDs.isEmpty {
                    let note = "（含 \(missingBlockIDs.count) 处未完成块）"
                    let notedAnswer = item.answer.isEmpty ? note : (item.answer + "\n\n" + note)
                    studyItem = StudyItem(CapturedContext(selection: item.original, context: item.original, sourceApp: "", limited: true), answer: notedAnswer)
                } else {
                    studyItem = item
                }
            } else {
                studyItem = nil
            }
            if v3Scene == nil && v2Scene == nil && capturedImage != nil {
                if phase == .ready {
                    RegionDevCaptureRecorder.completeLegacyOrV2Session(
                        sessionID: generation,
                        engineMode: "legacy",
                        route: "\(activeRoute)",
                        elapsedMs: elapsedMs,
                        unitCount: document.blocks.count,
                        translatedCount: translatedBlockIDs.count
                    )
                } else if case .error(let msg) = phase {
                    RegionDevCaptureRecorder.failSession(sessionID: generation, error: msg, elapsedMs: elapsedMs)
                }
            }
        }
    }
    @Published private(set) var activeRoute: RegionActiveRoute = .ocrTextLLM
    @Published private(set) var usageRecord: UsageRecord?
    @Published private(set) var elapsedMs: Int = 0
    @Published private(set) var statusNotice: String?
    @Published private(set) var slowNotice: String?
    @Published private(set) var translatedBlockIDs: Set<String> = []
    @Published private(set) var blockStatuses: [String: RegionBlockStatus] = [:]
    @Published private(set) var missingBlockIDs: Set<String> = []
    @Published private(set) var v2Scene: SceneIR?
    @Published private(set) var v2Assets: SceneRenderAssets?
    @Published private(set) var v3Scene: V3Scene?
    @Published private(set) var v3Assets: V3RenderAssets?
    @Published private(set) var activeCanvasSize: CGSize
    @Published private(set) var v2StreamingProgress: (completedGroups: Int, totalGroups: Int)?
    @Published private(set) var v2Metrics: V2PipelineMetrics?

    @Published var showOriginal = false {
        didSet {
            updateActiveCanvasSize()
        }
    }
    @Published var surfaceMode: RegionSurfaceMode = .canvas
    /// When false (default in live app), unmasked areas in anchored `.inPlace` mode are completely
    /// transparent (`Color.clear`) so live content, animations, and icons underneath stay dynamic.
    /// Offscreen test probes set this to true to rasterize against the captured screenshot.
    var opaqueInPlaceBackdrop = false
    @Published var isPinned = false
    @Published var isDetached = false
    @Published var showProtocolJSON = false
    @Published var hoveredBlockID: String?
    @Published var inspectedUnitID: String?
    @Published var activeLensUnitID: String?
    @Published var copiedBlockID: String?
    @Published var copiedAll = false
    @Published var isDisliked = false

    private var activeTask: Task<Void, Never>?
    private var slowTimerTask: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var generation = UUID()
    private var lastOCRBlocks: [LayoutTextBlock] = []
    private var lastOCRDocument: RegionTranslationDocument?
    private var hasCachedOCR = false
    private var lastSceneLabels: [String] = []

    init(screenRect: CGRect) {
        self.screenRect = screenRect
        self.activeCanvasSize = screenRect.size
        self.document = RegionTranslationDocument(
            mode: .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
            theme: .light,
            blocks: []
        )
    }

    var solvedBlocks: [RegionLayoutSolver.SolvedBlock] {
        RegionLayoutSolver.solve(document: document, canvasSize: screenRect.size)
    }

    var onlineConfigured: Bool {
        TranslationPreferences.onlineEnabled && Credentials.load() != nil
    }

    func showPermissionRequired(appKitRect: CGRect) {
        cancel()
        generation = UUID()
        screenRect = appKitRect
        capturedImage = nil
        lastOCRBlocks = []
        lastOCRDocument = nil
        usageRecord = nil
        statusNotice = nil
        translatedBlockIDs = []
        v2Scene = nil
        v2Assets = nil
        v3Scene = nil
        v3Assets = nil
        v2StreamingProgress = nil
        v2Metrics = nil
        inspectedUnitID = nil
        activeLensUnitID = nil
        showOriginal = false
        isDisliked = false
        activeCanvasSize = appKitRect.size
        elapsedMs = 0
        activeRoute = .mockTemplate
        surfaceMode = .canvas
        document = RegionTranslationDocument(
            mode: .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(appKitRect.size),
            theme: .light,
            blocks: []
        )
        phase = .permissionRequired
    }

    func beginWithCapturedImage(_ image: CGImage?, appKitRect: CGRect, began: Date) {
        cancel()
        generation = UUID()
        let current = generation

        screenRect = appKitRect
        capturedImage = image
        lastOCRBlocks = []
        lastOCRDocument = nil
        hasCachedOCR = false
        lastSceneLabels = []
        usageRecord = nil
        statusNotice = nil
        slowNotice = nil
        translatedBlockIDs = []
        blockStatuses = [:]
        missingBlockIDs = []
        v2Scene = nil
        v2Assets = nil
        v3Scene = nil
        v3Assets = nil
        v2StreamingProgress = nil
        v2Metrics = nil
        inspectedUnitID = nil
        activeLensUnitID = nil
        showOriginal = false
        isDisliked = false
        activeCanvasSize = appKitRect.size
        elapsedMs = 0
        document = RegionTranslationDocument(
            mode: .localOCRPreview,
            canvas: RegionTranslationDocument.CanvasSize(appKitRect.size),
            theme: RegionCaptureService.inferTheme(from: image),
            blocks: []
        )

        guard let image else {
            surfaceMode = .canvas
            phase = .error(L("未能截取选区画面，请重试或检查屏幕录制权限。"))
            return
        }

        RegionDevCaptureRecorder.beginSession(
            sessionID: current,
            capturedImage: image,
            screenRect: appKitRect,
            engineMode: ServicePreferences.engineMode,
            providerMode: ServicePreferences.translationProviderMode,
            model: ServicePreferences.model
        )

        surfaceMode = .inPlace
        phase = .recognizing
        startSlowTimer(generation: current)
        let sendingPolicy = ServicePreferences.sendingPolicy
        let onlineReady = onlineConfigured && sendingPolicy.canSendText
        if ServicePreferences.engineMode == .v3 {
            let providerMode = ServicePreferences.translationProviderMode
            activeTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.generation == current else { return }
                await self.runV3Pipeline(
                    image: image,
                    sendingPolicy: sendingPolicy,
                    providerMode: providerMode,
                    began: began,
                    generation: current
                )
            }
        } else if ServicePreferences.engineMode == .v2 {
            let providerMode = ServicePreferences.translationProviderMode
            activeTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.generation == current else { return }
                await self.runV2Pipeline(
                    image: image,
                    sendingPolicy: sendingPolicy,
                    providerMode: providerMode,
                    began: began,
                    generation: current
                )
            }
        } else {
            let providerMode = ServicePreferences.translationProviderMode
            let effectiveProvider: TranslationProviderMode = (!sendingPolicy.canSendText && providerMode == .online)
                ? .auto
                : providerMode
            let allowAutoVisionOnline = (effectiveProvider == .online)
                && onlineReady
                && ServicePreferences.regionRoute == .visionFirst
                && sendingPolicy.canAutoUploadImage
            activeTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.generation == current else { return }
                if allowAutoVisionOnline {
                    await self.runVisionPipeline(image: image, began: began, generation: current, explicitUserRetry: false)
                } else {
                    await self.runOCRFirstPipeline(image: image, onlineReady: onlineReady, began: began, generation: current)
                }
            }
        }
    }

    func startCapture(appKitRect: CGRect) {
        guard CGPreflightScreenCaptureAccess() else {
            showPermissionRequired(appKitRect: appKitRect)
            return
        }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        screenRect = appKitRect
        phase = .capturing
        activeTask = Task { [weak self] in
            let image = await RegionCaptureService.captureImage(appKitRect: appKitRect)
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.beginWithCapturedImage(image, appKitRect: appKitRect, began: began)
        }
    }

    func loadMockDemo(centeredOn rect: CGRect) {
        cancel()
        generation = UUID()
        screenRect = rect
        capturedImage = nil
        lastOCRBlocks = []
        lastOCRDocument = nil
        usageRecord = nil
        statusNotice = nil
        v2Scene = nil
        v2Assets = nil
        v3Scene = nil
        v3Assets = nil
        v2StreamingProgress = nil
        v2Metrics = nil
        inspectedUnitID = nil
        activeLensUnitID = nil
        showOriginal = false
        activeCanvasSize = rect.size
        surfaceMode = .canvas
        activeRoute = .mockTemplate
        document = RegionMockTemplates.build(for: rect.size, theme: .light)
        translatedBlockIDs = Set(document.blocks.map(\.id))
        phase = .ready
    }

    func injectV3(_ image: CGImage, scene: V3Scene, assets: V3RenderAssets) {
        cancel()
        generation = UUID()
        capturedImage = image
        surfaceMode = .inPlace
        v2Scene = nil
        v2Assets = nil
        v3Scene = scene
        v3Assets = assets
        activeCanvasSize = scene.canvasSize
        phase = .ready
    }

    func injectV2(_ image: CGImage, scene: SceneIR, assets: SceneRenderAssets) {
        cancel()
        generation = UUID()
        capturedImage = image
        surfaceMode = .inPlace
        v2Scene = scene
        v2Assets = assets
        v2StreamingProgress = nil
        inspectedUnitID = nil
        activeLensUnitID = nil
        document = scene.toLegacyDocument()
        translatedBlockIDs = Set(scene.units.compactMap { unit in
            guard let t = unit.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !t.isEmpty,
                  t != unit.source else { return nil }
            return unit.id
        })
        updateActiveCanvasSize()
        phase = .ready
    }

    func retryWithTextLLM() {
        guard let image = capturedImage else { return }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        statusNotice = nil
        slowNotice = nil
        startSlowTimer(generation: current)
        if ServicePreferences.engineMode == .v3 {
            let sendingPolicy = ServicePreferences.sendingPolicy
            let providerMode = ServicePreferences.translationProviderMode
            activeTask = Task { [weak self] in
                guard let self else { return }
                await self.runV3Pipeline(
                    image: image,
                    sendingPolicy: sendingPolicy,
                    providerMode: providerMode,
                    began: began,
                    generation: current
                )
            }
            return
        }
        if ServicePreferences.engineMode == .v2 {
            let sendingPolicy = ServicePreferences.sendingPolicy
            let providerMode = ServicePreferences.translationProviderMode
            activeTask = Task { [weak self] in
                guard let self else { return }
                await self.runV2Pipeline(
                    image: image,
                    sendingPolicy: sendingPolicy,
                    providerMode: providerMode,
                    began: began,
                    generation: current
                )
            }
            return
        }
        activeTask = Task { [weak self] in
            guard let self else { return }
            if !self.hasCachedOCR {
                await self.runOCRFirstPipeline(image: image, onlineReady: self.onlineConfigured && ServicePreferences.sendingPolicy.canSendText, began: began, generation: current)
            } else if self.lastOCRBlocks.isEmpty {
                self.phase = .error(L("未在选区内识别到清晰文字。可点击「用图片重试」或扩大选区。"))
            } else {
                let sendingPolicy = ServicePreferences.sendingPolicy
                let providerMode = ServicePreferences.translationProviderMode
                let effectiveProvider: TranslationProviderMode = (!sendingPolicy.canSendText && providerMode == .online)
                    ? .auto
                    : providerMode
                if effectiveProvider == .online && self.onlineConfigured && sendingPolicy.canSendText {
                    await self.translateExtractedBlocks(self.lastOCRBlocks, theme: self.document.theme, began: began, generation: current)
                } else {
                    await self.translateBlocksWithApple(
                        self.lastOCRBlocks,
                        image: image,
                        theme: self.document.theme,
                        providerMode: effectiveProvider,
                        allowOnlineFallback: (effectiveProvider == .auto) && self.onlineConfigured && sendingPolicy.canSendText,
                        began: began,
                        generation: current
                    )
                }
            }
        }
    }

    func retryMissingBlocks() {
        guard !missingBlockIDs.isEmpty else {
            retryWithTextLLM()
            return
        }
        let missing = document.blocks.filter { missingBlockIDs.contains($0.id) }
        guard !missing.isEmpty else { return }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        statusNotice = nil
        slowNotice = nil
        startSlowTimer(generation: current)
        activeTask = Task { [weak self] in
            guard let self else { return }
            let sendingPolicy = ServicePreferences.sendingPolicy
            let providerMode = ServicePreferences.translationProviderMode
            let effectiveProvider: TranslationProviderMode = (!sendingPolicy.canSendText && providerMode == .online)
                ? .auto
                : providerMode
            if effectiveProvider == .online && self.onlineConfigured && sendingPolicy.canSendText {
                await self.translateExtractedBlocks(missing, theme: self.document.theme, began: began, generation: current)
            } else if let image = self.capturedImage {
                await self.translateBlocksWithApple(
                    missing,
                    image: image,
                    theme: self.document.theme,
                    providerMode: effectiveProvider,
                    allowOnlineFallback: (effectiveProvider == .auto) && self.onlineConfigured && sendingPolicy.canSendText,
                    began: began,
                    generation: current
                )
            }
        }
    }

    func retryWithVisionLLM() {
        guard let image = capturedImage else { return }
        let sendingPolicy = ServicePreferences.sendingPolicy
        guard sendingPolicy.allows(.somAnnotatedImage, explicitUserRetry: true) else {
            statusNotice = RegionTranslationError.visionNotPermitted.localizedDescription
            return
        }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        statusNotice = nil
        slowNotice = nil
        startSlowTimer(generation: current)
        if ServicePreferences.engineMode == .v3 {
            let sendingPolicy = ServicePreferences.sendingPolicy
            let providerMode = ServicePreferences.translationProviderMode
            activeTask = Task { [weak self] in
                guard let self else { return }
                await self.runV3Pipeline(
                    image: image,
                    sendingPolicy: sendingPolicy,
                    providerMode: providerMode,
                    began: began,
                    generation: current
                )
            }
            return
        }
        if ServicePreferences.engineMode == .v2 {
            let visionPolicy = PrivacySendingPolicy(mode: .allowImages, sendSurroundingContext: sendingPolicy.sendSurroundingContext)
            activeTask = Task { [weak self] in
                guard let self else { return }
                await self.runV2Pipeline(
                    image: image,
                    sendingPolicy: visionPolicy,
                    providerMode: .online,
                    began: began,
                    generation: current
                )
            }
            return
        }
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runVisionPipeline(image: image, began: began, generation: current, explicitUserRetry: true)
        }
    }

    func toggleDislikeFeedback() {
        guard ServicePreferences.anomalyFeedbackEnabled else { return }
        let next = !isDisliked
        isDisliked = next
        let sid = generation
        Task {
            _ = await RegionDevCaptureRecorder.setFlagged(next, for: sid)
        }
    }

    private func runV3Pipeline(
        image: CGImage,
        sendingPolicy: PrivacySendingPolicy,
        providerMode: TranslationProviderMode,
        began: Date,
        generation current: UUID
    ) async {
        phase = .recognizing
        let policy = TranslationPreferences.policy
        let usageSink: @Sendable (UsageRecord) async -> Void = { [weak self] record in
            await MainActor.run { [weak self] in
                guard let self, self.generation == current else { return }
                self.usageRecord = record
            }
        }
        let backend = AppV3TranslationBackend(
            sessionID: current,
            sendingPolicy: sendingPolicy,
            providerMode: providerMode,
            onRecord: usageSink
        )
        do {
            let result = try await V3Pipeline.run(
                image: image,
                canvasSize: screenRect.size,
                scale: 2.0,
                policy: policy,
                backend: backend,
                renderDebugOverlay: false
            )
            guard !Task.isCancelled, generation == current else { return }
            slowTimerTask?.cancel()
            v3Scene = result.scene
            v3Assets = result.assets
            activeCanvasSize = result.scene.canvasSize
            let usedOnline = sendingPolicy.canSendText
                && providerMode != .appleTranslation
                && providerMode != .appleFoundation
                && onlineConfigured
            activeRoute = usedOnline
                ? .ocrTextLLM
                : (providerMode == .appleFoundation ? .appleIntelligence : .appleTranslation)
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            RegionDevCaptureRecorder.completeV3Session(
                sessionID: current,
                scene: result.scene,
                assets: result.assets,
                route: usedOnline ? "online_v3" : "apple_v3",
                elapsedMs: elapsedMs,
                usage: usageRecord
            )
            phase = .ready
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            slowTimerTask?.cancel()
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            RegionDevCaptureRecorder.failSession(
                sessionID: current,
                error: error.localizedDescription,
                elapsedMs: elapsedMs
            )
            phase = .error(error.localizedDescription)
        }
    }

    private func runV2Pipeline(
        image: CGImage,
        sendingPolicy: PrivacySendingPolicy,
        providerMode: TranslationProviderMode,
        began: Date,
        generation current: UUID
    ) async {
        phase = .recognizing
        let canUseOnline = sendingPolicy.canSendText && Credentials.load() != nil
        let usageSink: @Sendable (UsageRecord) async -> Void = { [weak self] record in
            await MainActor.run { [weak self] in
                guard let self, self.generation == current else { return }
                if var existing = self.usageRecord,
                   let oldU = existing.usage,
                   let newU = record.usage {
                    existing.usage = TokenUsage(
                        input: oldU.input + newU.input,
                        output: oldU.output + newU.output,
                        total: oldU.total + newU.total
                    )
                    existing.status = record.status
                    self.usageRecord = existing
                } else {
                    self.usageRecord = record
                }
            }
        }
        let onlineTranslation: (any V2TextTranslationBackend)? = canUseOnline
            ? OnlineV2TranslationBackend(sendingPolicy: sendingPolicy, onRecord: usageSink)
            : nil
        let onlineAdjudication: (any V2AdjudicationBackend)? = canUseOnline
            ? OnlineV2AdjudicationBackend(sendingPolicy: sendingPolicy, onRecord: usageSink)
            : nil
        let onlineConcise: (any V2ConciseRewriteBackend)? = canUseOnline
            ? OnlineV2ConciseRewriteBackend(sendingPolicy: sendingPolicy, onRecord: usageSink)
            : nil

        let offlineFallback: @Sendable (LayoutUnit, String) async -> String? = { unit, effectiveTarget in
            guard effectiveTarget == "Chinese (Simplified)" else { return nil }
            guard let dict = DictionaryStore.shared else { return nil }
            let trimmed = unit.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let words = trimmed.split(whereSeparator: \.isWhitespace)
            if words.count <= 4 {
                let lookup = await dict.lookup(trimmed)
                if (lookup.kind == .exact || lookup.kind == .inflected || lookup.kind == .phrase),
                   let first = lookup.entries.first {
                    let firstLine = first.translation.components(separatedBy: .newlines).first ?? first.translation
                    let stripped = firstLine.replacingOccurrences(of: #"^[a-zA-Z]+\.\s*"#, with: "", options: .regularExpression)
                    let clause = stripped.components(separatedBy: CharacterSet(charactersIn: ";；,，")).first?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !clause.isEmpty { return clause }
                }
            }
            return nil
        }

        let backends = V2PipelineBackends.onDeviceDefault(
            onlineTranslation: onlineTranslation,
            onlineAdjudication: onlineAdjudication,
            onlineConcise: onlineConcise,
            offlineFallback: offlineFallback
        )

        do {
            let result = try await V2PipelineEngine.run(
                image: image,
                canvasSize: screenRect.size,
                policy: TranslationPreferences.policy,
                sendingPolicy: sendingPolicy,
                providerMode: providerMode,
                enableModelAdjudication: true,
                enableElasticCanvas: true,
                backends: backends,
                onProgress: { [weak self] scene, assets in
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, self.generation == current else { return }
                        self.applyV2Update(scene: scene, assets: assets, metrics: nil, isFinal: false)
                    }
                }
            )
            guard !Task.isCancelled, self.generation == current else { return }
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            stopSlowTimer()

            if result.scene.units.isEmpty {
                v2Scene = nil
                v2Assets = nil
                v2Metrics = result.metrics
                v2StreamingProgress = nil
                document = result.scene.toLegacyDocument()
                updateActiveCanvasSize()
                phase = .error(L("未在选区内识别到清晰文字。可点击「用图片重试」调用多模态模型，或扩大选区。"))
                return
            }

            applyV2Update(scene: result.scene, assets: result.assets, metrics: result.metrics, isFinal: true)
            if result.metrics.providerUsed == "offline_dict" {
                activeRoute = .offlineDictionary
            } else {
                activeRoute = .ocrTextLLM
            }
            if !sendingPolicy.canSendText {
                statusNotice = L("当前为「仅本机」模式，使用本机端侧翻译。")
            }
            RegionDevCaptureRecorder.completeLegacyOrV2Session(
                sessionID: current,
                engineMode: "v2",
                route: result.metrics.providerUsed,
                elapsedMs: elapsedMs,
                unitCount: result.scene.units.count,
                translatedCount: result.scene.units.filter { $0.translation != nil }.count
            )
            phase = .ready
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), self.generation == current else { return }
            stopSlowTimer()
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            RegionDevCaptureRecorder.failSession(sessionID: current, error: error.localizedDescription, elapsedMs: elapsedMs)
            phase = .error(error.localizedDescription)
        }
    }

    private func applyV2Update(
        scene: SceneIR,
        assets: SceneRenderAssets,
        metrics: V2PipelineMetrics?,
        isFinal: Bool
    ) {
        v2Scene = scene
        v2Assets = assets
        if let metrics {
            v2Metrics = metrics
        }
        document = scene.toLegacyDocument()

        let translatable = scene.units.filter { !$0.isStandaloneFormulaOrCode && $0.degradation != .preserveOriginal }
        let translatedIDs = Set(scene.units.compactMap { unit -> String? in
            if unit.verified { return unit.id }
            if let t = unit.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty,
               t != unit.source {
                return unit.id
            }
            return nil
        })
        translatedBlockIDs = translatedIDs

        let allGroupIDs = Set(translatable.map(\.groupID))
        let doneGroupIDs = Set(translatable.filter { translatedIDs.contains($0.id) }.map(\.groupID))
        if isFinal {
            v2StreamingProgress = nil
        } else {
            v2StreamingProgress = (completedGroups: doneGroupIDs.count, totalGroups: max(1, allGroupIDs.count))
            phase = .translating(
                completed: translatedIDs.count,
                total: max(1, translatable.count),
                viaVision: false
            )
        }

        updateActiveCanvasSize()
    }

    private func updateActiveCanvasSize() {
        if showOriginal {
            if activeCanvasSize != screenRect.size {
                activeCanvasSize = screenRect.size
            }
            return
        }
        let target = v2Assets?.elasticCanvasSize ?? v2Scene?.canvasSize ?? screenRect.size
        if activeCanvasSize != target {
            activeCanvasSize = target
        }
    }

    private func startSlowTimer(generation current: UUID) {
        slowTimerTask?.cancel()
        slowTimerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == current, self.phase.isBusy else { return }
                self.slowNotice = L("正在处理，可按 Esc 取消…")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == current, self.phase.isBusy else { return }
                self.slowNotice = L("耗时较长，可缩小选区或按 Esc 取消重试。")
            }
        }
    }

    private func stopSlowTimer() {
        slowTimerTask?.cancel()
        slowTimerTask = nil
        slowNotice = nil
    }

    private func runOCRFirstPipeline(
        image: CGImage,
        onlineReady: Bool,
        began: Date,
        generation current: UUID
    ) async {
        phase = .recognizing
        let sendingPolicy = ServicePreferences.sendingPolicy
        do {
            let recognized: RegionTranslationDocument
            let sceneLabels: [String]
            if hasCachedOCR, let cachedDoc = lastOCRDocument {
                recognized = cachedDoc
                sceneLabels = lastSceneLabels
            } else {
                let ocrStart = Date()
                let result = try await RegionCaptureService.recognizeLocalWithSceneCues(
                    image: image,
                    canvasSize: screenRect.size,
                    allowSceneLabels: sendingPolicy.canSendSceneLabels
                )
                recognized = result.document
                sceneLabels = result.sceneLabels
                await StageDiagnostics.shared.record(StageLatencyEntry(
                    sessionID: current,
                    kind: "region",
                    stage: "ocr",
                    elapsedMs: Int(Date().timeIntervalSince(ocrStart) * 1000),
                    width: image.width,
                    height: image.height,
                    status: recognized.blocks.isEmpty ? "empty" : "ok"
                ))
                guard !Task.isCancelled, self.generation == current else { return }
                lastOCRBlocks = recognized.blocks
                lastOCRDocument = recognized
                lastSceneLabels = sceneLabels
                hasCachedOCR = true
            }

            let providerMode = ServicePreferences.translationProviderMode
            let effectiveProvider: TranslationProviderMode = (!sendingPolicy.canSendText && providerMode == .online)
                ? .auto
                : providerMode

            if recognized.blocks.isEmpty {
                stopSlowTimer()
                if (effectiveProvider == .online || effectiveProvider == .auto)
                    && onlineReady
                    && ServicePreferences.regionVisionFallback
                    && sendingPolicy.canAutoUploadImage {
                    await runVisionPipeline(image: image, began: began, generation: current, explicitUserRetry: false)
                } else {
                    document = recognized
                    elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                    phase = .error(L("未在选区内识别到清晰文字。可点击「用图片重试」调用多模态模型，或扩大选区。"))
                }
                return
            }

            document = recognized

            if effectiveProvider == .online && onlineReady {
                await translateExtractedBlocks(recognized.blocks, theme: recognized.theme, began: began, generation: current)
            } else {
                await translateBlocksWithApple(
                    recognized.blocks,
                    image: image,
                    theme: recognized.theme,
                    providerMode: effectiveProvider,
                    allowOnlineFallback: (effectiveProvider == .auto) && onlineReady,
                    began: began,
                    generation: current
                )
            }
        } catch {
            guard !Task.isCancelled, self.generation == current else { return }
            stopSlowTimer()
            let providerMode = ServicePreferences.translationProviderMode
            if (providerMode == .online || providerMode == .auto)
                && onlineReady
                && ServicePreferences.regionVisionFallback
                && sendingPolicy.canAutoUploadImage {
                await runVisionPipeline(image: image, began: began, generation: current, explicitUserRetry: false)
            } else {
                phase = .error(error.localizedDescription)
            }
        }
    }

    private func translateBlocksWithApple(
        _ blocks: [LayoutTextBlock],
        image: CGImage,
        theme: RegionTranslationDocument.SurfaceTheme,
        providerMode: TranslationProviderMode,
        allowOnlineFallback: Bool,
        began: Date,
        generation current: UUID
    ) async {
        let translatable = blocks.filter { !$0.isCodeIdentifier && !RegionBlockMerger.isPureMathOrNumeric($0.source) }
        let preCompleted = Set(blocks.filter { $0.isCodeIdentifier || RegionBlockMerger.isPureMathOrNumeric($0.source) }.map(\.id))

        activeRoute = .ocrTextLLM
        translatedBlockIDs = preCompleted
        for id in preCompleted { blockStatuses[id] = .keepOriginal }
        if translatable.isEmpty {
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            stopSlowTimer()
            phase = .ready
            return
        }

        phase = .translating(completed: preCompleted.count, total: blocks.count, viaVision: false)
        let policy = TranslationPreferences.policy
        let sendingPolicy = ServicePreferences.sendingPolicy
        let effectiveTarget = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: translatable, policy: policy)

        // Convert V1 LayoutTextBlocks into lightweight LayoutUnits grouped in small 3-block streaming chunks
        // so Apple Intelligence / Apple Translation streams crisp native vector blocks smoothly onto screen.
        let units: [LayoutUnit] = translatable.enumerated().map { idx, block in
            let rect = CGRect(
                x: CGFloat(block.box.x) / 1000.0,
                y: CGFloat(block.box.y) / 1000.0,
                width: max(0.001, CGFloat(block.box.w) / 1000.0),
                height: max(0.001, CGFloat(block.box.h) / 1000.0)
            )
            let isPhotoLike = (document.bgUniformity ?? 1.0) < 0.65 && block.lines == 1 && block.source.split(whereSeparator: \.isWhitespace).count <= 3
            return LayoutUnit(
                id: block.id,
                groupID: "g\((idx / 3) + 1)",
                segmentIDs: [block.id],
                quad: Quad(topLeftRect: rect),
                source: block.source,
                styledSource: block.styledSource,
                translation: nil,
                atoms: [],
                styleGroupID: "sg1",
                align: block.align,
                role: block.role,
                fgHex: block.fgHex ?? "#18181B",
                bgModel: isPhotoLike ? .textured : .solid(r: 255, g: 255, b: 255),
                isStandaloneFormulaOrCode: false,
                isCurvedOrWordArt: false,
                isProse: block.lines >= 2 || block.role == .body,
                isTableCell: false,
                resolvedFontPt: block.fontPt ?? 13.0
            )
        }

        let fm = AppleFoundationAdjudicator()
        let appleTrans = AppleTranslationProvider(fallbackBackend: fm)

        let onPartialSink: @Sendable (_ groupID: String, _ map: [String: String]) async -> Void = { [weak self] _, partialMap in
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.generation == current else { return }
                self.applyTranslations(partialMap, markReady: false)
                self.phase = .translating(
                    completed: self.translatedBlockIDs.count,
                    total: blocks.count,
                    viaVision: false
                )
            }
        }

        var collected: [String: String] = [:]
        var usedAppleFM = false
        var usedAppleTrans = false
        var usedOnlineFallback = false

        // Primary on-device backend selection:
        // - `.appleFoundation` or `.auto` (when Apple Intelligence is available): prefer Apple Intelligence (natural + multimodal!)
        // - `.appleTranslation`: prefer Apple Offline Translation
        let primaryOrder: [String]
        switch providerMode {
        case .appleTranslation:
            primaryOrder = ["apple_trans", "apple_fm"]
        case .appleFoundation:
            primaryOrder = ["apple_fm", "apple_trans"]
        case .auto, .online:
            primaryOrder = AppleFoundationAdjudicator.isAvailable
                ? ["apple_fm", "apple_trans"]
                : ["apple_trans", "apple_fm"]
        }

        for backendName in primaryOrder {
            guard !Task.isCancelled, self.generation == current else { return }
            let remainingUnits = units.filter { collected[$0.id] == nil }
            if remainingUnits.isEmpty { break }

            if backendName == "apple_fm", AppleFoundationAdjudicator.isAvailable {
                if let out = try? await fm.streamTranslateGroups(
                    remainingUnits,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    sceneLabels: lastSceneLabels,
                    image: image,
                    onGroupPartial: onPartialSink
                ) {
                    for (k, v) in out where !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        collected[k] = v
                        usedAppleFM = true
                    }
                }
            } else if backendName == "apple_trans" {
                if let out = try? await appleTrans.streamTranslateGroups(
                    remainingUnits,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    sceneLabels: lastSceneLabels,
                    image: nil,
                    onGroupPartial: onPartialSink
                ) {
                    for (k, v) in out where !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        collected[k] = v
                        usedAppleTrans = true
                    }
                }
            }
        }

        guard !Task.isCancelled, self.generation == current else { return }

        // Optional online fallback for any remaining missed blocks (strictly gated by PrivacySendingPolicy)
        let stillMissed = translatable.filter { collected[$0.id] == nil }
        if !stillMissed.isEmpty && allowOnlineFallback && sendingPolicy.canSendText {
            if let onlineRes = try? await RegionTranslator.translateBlocks(
                stillMissed,
                policy: policy,
                sendingPolicy: sendingPolicy,
                sceneLabels: sendingPolicy.canSendSceneLabels ? lastSceneLabels : [],
                onPartial: { [weak self] partialMap in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        self.applyTranslations(partialMap, markReady: false)
                        self.phase = .translating(
                            completed: self.translatedBlockIDs.count,
                            total: blocks.count,
                            viaVision: false
                        )
                    }
                },
                onRecord: { [weak self] record in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        self.usageRecord = record
                    }
                }
            ) {
                for (k, v) in onlineRes.translations where !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    collected[k] = v
                    usedOnlineFallback = true
                }
            }
        }

        guard !Task.isCancelled, self.generation == current else { return }

        if !collected.isEmpty {
            if usedOnlineFallback {
                activeRoute = .ocrTextLLM
            } else if usedAppleFM {
                activeRoute = .appleIntelligence
            } else if usedAppleTrans {
                activeRoute = .appleTranslation
            }
            applyTranslations(collected, markReady: true)
            for id in collected.keys { blockStatuses[id] = .normal }
        }

        let finalMissed = translatable.filter { collected[$0.id] == nil }
        if !finalMissed.isEmpty {
            let offlineFallback = await RegionCaptureService.offlineTranslateBlocks(finalMissed)
            guard !Task.isCancelled, self.generation == current else { return }
            var fbMap: [String: String] = [:]
            for b in offlineFallback {
                fbMap[b.id] = b.translation
                blockStatuses[b.id] = .dictionaryOnly
            }
            applyTranslations(fbMap, markReady: true)
            if collected.isEmpty {
                activeRoute = .offlineDictionary
                statusNotice = sendingPolicy.canSendText
                    ? L("端侧翻译暂不可用，已回退离线词典。")
                    : L("当前为「仅本机」模式，使用离线词典。")
            }
        } else if !sendingPolicy.canSendText {
            statusNotice = nil
        }

        missingBlockIDs = []
        elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
        stopSlowTimer()
        phase = .ready
    }

    private func translateExtractedBlocks(
        _ blocks: [LayoutTextBlock],
        theme: RegionTranslationDocument.SurfaceTheme,
        began: Date,
        generation current: UUID
    ) async {
        let translatable = blocks.filter { !$0.isCodeIdentifier && !RegionBlockMerger.isPureMathOrNumeric($0.source) }
        let preCompleted = Set(blocks.filter { $0.isCodeIdentifier || RegionBlockMerger.isPureMathOrNumeric($0.source) }.map(\.id))

        activeRoute = .ocrTextLLM
        translatedBlockIDs = preCompleted
        for id in preCompleted { blockStatuses[id] = .keepOriginal }
        if translatable.isEmpty {
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            stopSlowTimer()
            phase = .ready
            return
        }
        phase = .translating(completed: preCompleted.count, total: blocks.count, viaVision: false)
        let policy = TranslationPreferences.policy
        let sendingPolicy = ServicePreferences.sendingPolicy

        do {
            let result = try await RegionTranslator.translateBlocks(
                translatable,
                policy: policy,
                sendingPolicy: sendingPolicy,
                sceneLabels: lastSceneLabels,
                onPartial: { [weak self] partialMap in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        self.applyTranslations(partialMap, markReady: false)
                        self.phase = .translating(
                            completed: self.translatedBlockIDs.count,
                            total: blocks.count,
                            viaVision: false
                        )
                    }
                },
                onRecord: { [weak self] record in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        self.usageRecord = record
                    }
                }
            )
            guard !Task.isCancelled, self.generation == current else { return }
            applyTranslations(result.translations, markReady: true)
            missingBlockIDs = result.missingIDs
            for id in result.translations.keys {
                blockStatuses[id] = .normal
            }
            for id in result.missingIDs {
                blockStatuses[id] = .pendingRetry
            }
            if !result.missingIDs.isEmpty {
                statusNotice = L("有 \(result.missingIDs.count) 处内容未返回译文，已保留原文。")
            }

            let mathTargets = translatable.filter(\.needsMathVLM)
            if !mathTargets.isEmpty, let img = capturedImage, sendingPolicy.allows(.mathMicroCrop, explicitUserRetry: false) {
                let effectiveTarget = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: translatable, policy: policy)
                await RegionTranslator.refineMathBlocks(
                    image: img,
                    blocks: mathTargets,
                    effectiveTarget: effectiveTarget,
                    sendingPolicy: sendingPolicy,
                    onUpdate: { [weak self] mathMap in
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.applyTranslations(mathMap, markReady: true)
                        }
                    },
                    onRecord: { [weak self] mathRecord in
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == current, let mathUsage = mathRecord.usage else { return }
                            if var currentRec = self.usageRecord, let existing = currentRec.usage {
                                currentRec.usage = TokenUsage(
                                    input: existing.input + mathUsage.input,
                                    output: existing.output + mathUsage.output,
                                    total: existing.total + mathUsage.total
                                )
                                self.usageRecord = currentRec
                            } else if self.usageRecord == nil {
                                self.usageRecord = mathRecord
                            }
                        }
                    }
                )
            }

            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            stopSlowTimer()
            phase = .ready
        } catch {
            guard !Task.isCancelled, self.generation == current else { return }
            stopSlowTimer()
            let alreadyDone = translatedBlockIDs.subtracting(preCompleted)
            if !alreadyDone.isEmpty {
                // Preserve completed blocks; mark remaining ones as dictionaryOnly/pendingRetry without wiping!
                let remaining = blocks.filter { !translatedBlockIDs.contains($0.id) }
                let offlineFallback = await RegionCaptureService.offlineTranslateBlocks(remaining)
                guard !Task.isCancelled, self.generation == current else { return }
                var fallbackMap: [String: String] = [:]
                for b in offlineFallback {
                    fallbackMap[b.id] = b.translation
                    blockStatuses[b.id] = .dictionaryOnly
                }
                applyTranslations(fallbackMap, markReady: true)
                missingBlockIDs = Set(remaining.map(\.id))
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                statusNotice = error.localizedDescription
                phase = .ready
                return
            }

            // Full failure before any block arrived: fall back to offline dictionary glosses.
            let offlineBlocks = await RegionCaptureService.offlineTranslateBlocks(blocks)
            guard !Task.isCancelled, self.generation == current else { return }
            document = RegionTranslationDocument(
                mode: .localOCRPreview,
                canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
                theme: theme,
                blocks: offlineBlocks
            )
            for b in offlineBlocks { blockStatuses[b.id] = .dictionaryOnly }
            translatedBlockIDs = Set(offlineBlocks.map(\.id))
            activeRoute = .offlineDictionary
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            statusNotice = error.localizedDescription
            phase = .ready
        }
    }

    private func runVisionPipeline(image: CGImage, began: Date, generation current: UUID, explicitUserRetry: Bool) async {
        let sendingPolicy = ServicePreferences.sendingPolicy
        guard sendingPolicy.allows(.somAnnotatedImage, explicitUserRetry: explicitUserRetry) else {
            stopSlowTimer()
            phase = .error(RegionTranslationError.visionNotPermitted.localizedDescription)
            return
        }
        guard onlineConfigured else {
            stopSlowTimer()
            phase = .error(RegionTranslationError.missingKey.localizedDescription)
            return
        }
        activeRoute = .visionLLM
        translatedBlockIDs = []
        phase = .translating(completed: 0, total: 0, viaVision: true)
        let policy = TranslationPreferences.policy

        if !hasCachedOCR {
            if let localDoc = try? await RegionCaptureService.recognizeLocal(image: image, canvasSize: screenRect.size) {
                guard !Task.isCancelled, generation == current else { return }
                lastOCRBlocks = localDoc.blocks
                lastOCRDocument = localDoc
                hasCachedOCR = true
            }
        }
        let anchorBlocks = lastOCRBlocks

        if !anchorBlocks.isEmpty {
            let translatable = anchorBlocks.filter { !RegionBlockMerger.isPureMathOrNumeric($0.source) }
            let preCompleted = Set(anchorBlocks.filter { RegionBlockMerger.isPureMathOrNumeric($0.source) }.map(\.id))
            document = RegionTranslationDocument(
                mode: .visionLLM,
                canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
                theme: lastOCRDocument?.theme ?? document.theme,
                canvasBgHex: lastOCRDocument?.canvasBgHex ?? document.canvasBgHex,
                bgUniformity: lastOCRDocument?.bgUniformity ?? document.bgUniformity,
                blocks: anchorBlocks
            )
            translatedBlockIDs = preCompleted
            if translatable.isEmpty {
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                stopSlowTimer()
                phase = .ready
                return
            }
            phase = .translating(completed: preCompleted.count, total: anchorBlocks.count, viaVision: true)
            do {
                let finalMap = try await RegionTranslator.translateSoMImage(
                    image,
                    blocks: translatable,
                    policy: policy,
                    sendingPolicy: sendingPolicy,
                    explicitUserRetry: explicitUserRetry,
                    onPartial: { [weak self] partialMap in
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.applySoMUpdates(partialMap, markReady: false)
                            self.phase = .translating(
                                completed: self.translatedBlockIDs.count,
                                total: anchorBlocks.count,
                                viaVision: true
                            )
                        }
                    },
                    onRecord: { [weak self] record in
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.usageRecord = record
                        }
                    }
                )
                guard !Task.isCancelled, self.generation == current else { return }
                applySoMUpdates(finalMap, markReady: true)
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                phase = .ready
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                phase = .error(error.localizedDescription)
            }
            return
        }

        do {
            let rawBlocks = try await RegionTranslator.translateImage(
                image,
                policy: policy,
                sendingPolicy: sendingPolicy,
                explicitUserRetry: explicitUserRetry,
                onPartial: { [weak self] partialBlocks in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        let snapped = RegionLayoutSnapper.snap(vlmBlocks: partialBlocks, to: anchorBlocks)
                        let styled = RegionCaptureService.applySampledColors(to: snapped, from: image)
                        self.document = RegionTranslationDocument(
                            mode: .visionLLM,
                            canvas: RegionTranslationDocument.CanvasSize(self.screenRect.size),
                            theme: styled.theme,
                            blocks: styled.blocks
                        )
                        self.translatedBlockIDs = Set(styled.blocks.map(\.id))
                        self.phase = .translating(completed: styled.blocks.count, total: styled.blocks.count, viaVision: true)
                    }
                },
                onRecord: { [weak self] record in
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == current else { return }
                        self.usageRecord = record
                    }
                }
            )
            guard !Task.isCancelled, self.generation == current else { return }
            let snapped = RegionLayoutSnapper.snap(vlmBlocks: rawBlocks, to: anchorBlocks)
            let styled = RegionCaptureService.applySampledColors(to: snapped, from: image)
            document = RegionTranslationDocument(
                mode: .visionLLM,
                canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
                theme: styled.theme,
                blocks: styled.blocks
            )
            translatedBlockIDs = Set(styled.blocks.map(\.id))
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            phase = .ready
        } catch {
            guard !Task.isCancelled, self.generation == current else { return }
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            phase = .error(error.localizedDescription)
        }
    }

    private func applyTranslations(_ map: [String: String], markReady: Bool) {
        var updated = document.blocks
        var newlyTranslated = translatedBlockIDs
        for idx in updated.indices {
            let id = updated[idx].id
            if let text = map[id], !text.isEmpty {
                updated[idx].translation = text
                newlyTranslated.insert(id)
            }
        }
        translatedBlockIDs = newlyTranslated
        document = RegionTranslationDocument(
            mode: markReady ? .textLLM : document.mode,
            canvas: document.canvas,
            theme: document.theme,
            canvasBgHex: document.canvasBgHex,
            bgUniformity: document.bgUniformity,
            blocks: updated
        )
    }

    private func applySoMUpdates(_ map: [String: RegionTranslationCodec.BlockUpdate], markReady: Bool) {
        var updated = document.blocks
        var newlyTranslated = translatedBlockIDs
        for idx in updated.indices {
            let id = updated[idx].id
            if let update = map[id], !update.translation.isEmpty {
                updated[idx].translation = update.translation
                if let w = update.weight {
                    updated[idx].weight = w
                }
                newlyTranslated.insert(id)
            }
        }
        translatedBlockIDs = newlyTranslated
        document = RegionTranslationDocument(
            mode: markReady ? .visionLLM : document.mode,
            canvas: document.canvas,
            theme: document.theme,
            canvasBgHex: document.canvasBgHex,
            bgUniformity: document.bgUniformity,
            blocks: updated
        )
    }

    func toggleOriginal() {
        showOriginal.toggle()
    }

    func toggleSurfaceMode() {
        surfaceMode = surfaceMode == .inPlace ? .canvas : .inPlace
    }

    func copyUnitTranslation(_ unit: LayoutUnit) {
        let text = readableUnitText(unit.translation ?? unit.source, atoms: unit.atoms)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedBlockID = unit.id
        copiedAll = false
        scheduleCopyReset()
    }

    func copyUnitOriginal(_ unit: LayoutUnit) {
        let text = readableUnitText(unit.source, atoms: unit.atoms)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedBlockID = unit.id
        copiedAll = false
        scheduleCopyReset()
    }

    func toggleOrCycleLens(backward: Bool = false, toggleIfSingle: Bool = false) {
        guard let scene = v2Scene else { return }
        let lensUnits = scene.units.filter { $0.degradation == .lens }
        guard !lensUnits.isEmpty else {
            activeLensUnitID = nil
            return
        }
        if toggleIfSingle {
            if activeLensUnitID != nil {
                activeLensUnitID = nil
                return
            }
            if let hovered = hoveredBlockID, lensUnits.contains(where: { $0.id == hovered }) {
                activeLensUnitID = hovered
            } else {
                activeLensUnitID = lensUnits.first?.id
            }
            return
        }
        guard let current = activeLensUnitID,
              let idx = lensUnits.firstIndex(where: { $0.id == current }) else {
            activeLensUnitID = backward ? lensUnits.last?.id : lensUnits.first?.id
            return
        }
        let nextIdx = backward
            ? (idx - 1 + lensUnits.count) % lensUnits.count
            : (idx + 1) % lensUnits.count
        activeLensUnitID = lensUnits[nextIdx].id
    }

    func readableUnitText(_ raw: String, atoms: [Atom]) -> String {
        var resolved = raw
        for atom in atoms {
            if !atom.sourceHint.isEmpty {
                resolved = resolved.replacingOccurrences(of: atom.placeholder, with: atom.sourceHint)
            }
        }
        return LayoutTextBlock.plainCopyText(resolved)
    }

    func copyBlock(_ block: LayoutTextBlock) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LayoutTextBlock.plainCopyText(block.translation), forType: .string)
        copiedBlockID = block.id
        copiedAll = false
        scheduleCopyReset()
    }

    func copyAll() {
        var joined: String
        if let scene = v3Scene, !scene.units.isEmpty {
            joined = scene.units
                .map { V3TranslationProtocol.cleanDisplayText($0.translation ?? $0.source, atoms: $0.atoms) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
        } else if let scene = v2Scene, !scene.units.isEmpty {
            joined = scene.units
                .map { readableUnitText($0.translation ?? $0.source, atoms: $0.atoms) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
        } else {
            joined = document.blocks
                .map { LayoutTextBlock.plainCopyText($0.translation) }
                .joined(separator: "\n\n")
        }
        guard !joined.isEmpty else { return }
        if !missingBlockIDs.isEmpty {
            joined += "\n\n" + L("（注：有 \(missingBlockIDs.count) 处内容未完成翻译，已保留原文）")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
        copiedAll = true
        copiedBlockID = nil
        scheduleCopyReset()
    }

    func copyProtocolJSON() {
        let json: String
        if let scene = v3Scene {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(scene), let str = String(data: data, encoding: .utf8) {
                json = str
            } else {
                json = document.prettyJSON()
            }
        } else if let scene = v2Scene {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(scene), let str = String(data: data, encoding: .utf8) {
                json = str
            } else {
                json = document.prettyJSON()
            }
        } else {
            json = document.prettyJSON()
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
        copiedAll = true
        scheduleCopyReset()
    }

    func cancel() {
        generation = UUID()
        activeTask?.cancel()
        activeTask = nil
        stopSlowTimer()
    }

    private func scheduleCopyReset() {
        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.copiedBlockID = nil
            self?.copiedAll = false
        }
    }
}

private struct AppV3TranslationBackend: V3TranslationBackend {
    let sessionID: UUID
    let sendingPolicy: PrivacySendingPolicy
    let providerMode: TranslationProviderMode
    let onRecord: (@Sendable (UsageRecord) async -> Void)?

    func translate(
        units: [V3Unit],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        guard sendingPolicy.canSendText, providerMode != .appleTranslation, providerMode != .appleFoundation else {
            let v2Units = units.map { u in
                LayoutUnit(
                    id: u.id,
                    groupID: u.styleGroupID,
                    segmentIDs: [],
                    quad: u.quad,
                    source: u.source,
                    styleGroupID: u.styleGroupID
                )
            }
            var collected: [String: String] = [:]
            if providerMode == .appleFoundation, AppleFoundationAdjudicator.isAvailable {
                let adjudicator = AppleFoundationAdjudicator()
                let fmResults = (try? await adjudicator.streamTranslateGroups(
                    v2Units,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    sceneLabels: [],
                    image: nil,
                    onGroupPartial: { _, _ in }
                )) ?? [:]
                for (id, value) in fmResults {
                    collected[id] = value
                }
            }
            let remaining = v2Units.filter { collected[$0.id] == nil }
            if !remaining.isEmpty {
                let provider = AppleTranslationProvider(fallbackBackend: AppleFoundationAdjudicator())
                let fallback = (try? await provider.streamTranslateGroups(
                    remaining,
                    policy: policy,
                    effectiveTarget: effectiveTarget,
                    sceneLabels: [],
                    image: nil,
                    onGroupPartial: { _, _ in }
                )) ?? [:]
                for (id, value) in fallback {
                    collected[id] = value
                }
            }
            return collected
        }

        return try await RegionTranslator.translateV3Units(
            units,
            policy: policy,
            effectiveTarget: effectiveTarget,
            sendingPolicy: sendingPolicy,
            sessionID: sessionID,
            onRecord: onRecord
        )
    }

    func rewriteConcise(
        units: [(unit: V3Unit, maxChars: Int)],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        guard sendingPolicy.canSendText, providerMode != .appleTranslation, providerMode != .appleFoundation else {
            return [:]
        }
        return try await RegionTranslator.rewriteV3Concise(
            units,
            policy: policy,
            effectiveTarget: effectiveTarget,
            sendingPolicy: sendingPolicy,
            sessionID: sessionID,
            onRecord: onRecord
        )
    }
}
