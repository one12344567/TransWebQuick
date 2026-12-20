import AppKit
import Combine
import PressTransCore

enum RegionSessionPhase: Equatable {
    case capturing
    case recognizing
    case translating(completed: Int, total: Int, viaVision: Bool)
    case ready
    case permissionRequired
    case error(String)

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
    case ocrTextLLM
    case visionLLM
    case offlineDictionary
    case mockTemplate
}

enum RegionSurfaceMode: String {
    case inPlace
    case canvas
}

/// Headless ViewModel owning region capture, OCR/VLM routing, streaming updates, and user actions.
@MainActor final class RegionSessionStore: ObservableObject {
    @Published private(set) var screenRect: CGRect
    @Published private(set) var capturedImage: CGImage?
    @Published private(set) var document: RegionTranslationDocument
    private(set) var studyItem: StudyItem?
    @Published private(set) var phase: RegionSessionPhase = .capturing {
        didSet {
            studyItem = phase == .ready ? StudyItem(regionBlocks: document.blocks) : nil
        }
    }
    @Published private(set) var activeRoute: RegionActiveRoute = .ocrTextLLM
    @Published private(set) var usageRecord: UsageRecord?
    @Published private(set) var elapsedMs: Int = 0
    @Published private(set) var statusNotice: String?
    @Published private(set) var translatedBlockIDs: Set<String> = []

    @Published var showOriginal = false
    @Published var surfaceMode: RegionSurfaceMode = .canvas
    @Published var isPinned = false
    @Published var isDetached = false
    @Published var showProtocolJSON = false
    @Published var hoveredBlockID: String?
    @Published var copiedBlockID: String?
    @Published var copiedAll = false

    private var activeTask: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var generation = UUID()
    private var lastOCRBlocks: [LayoutTextBlock] = []
    private var lastOCRDocument: RegionTranslationDocument?

    init(screenRect: CGRect) {
        self.screenRect = screenRect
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
        showOriginal = false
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
        usageRecord = nil
        statusNotice = nil
        translatedBlockIDs = []
        showOriginal = false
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

        surfaceMode = .inPlace
        phase = .recognizing
        let onlineReady = onlineConfigured
        activeTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == current else { return }
            if onlineReady && ServicePreferences.regionRoute == .visionFirst {
                await self.runVisionPipeline(image: image, began: began, generation: current)
            } else {
                await self.runOCRFirstPipeline(image: image, onlineReady: onlineReady, began: began, generation: current)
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
        showOriginal = false
        surfaceMode = .canvas
        activeRoute = .mockTemplate
        document = RegionMockTemplates.build(for: rect.size, theme: .light)
        translatedBlockIDs = Set(document.blocks.map(\.id))
        phase = .ready
    }

    func retryWithTextLLM() {
        guard let image = capturedImage else { return }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        statusNotice = nil
        activeTask = Task { [weak self] in
            guard let self else { return }
            if self.lastOCRBlocks.isEmpty {
                await self.runOCRFirstPipeline(image: image, onlineReady: self.onlineConfigured, began: began, generation: current)
            } else {
                await self.translateExtractedBlocks(self.lastOCRBlocks, theme: self.document.theme, began: began, generation: current)
            }
        }
    }

    func retryWithVisionLLM() {
        guard let image = capturedImage else { return }
        cancel()
        generation = UUID()
        let current = generation
        let began = Date()
        statusNotice = nil
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runVisionPipeline(image: image, began: began, generation: current)
        }
    }

    private func runOCRFirstPipeline(
        image: CGImage,
        onlineReady: Bool,
        began: Date,
        generation current: UUID
    ) async {
        phase = .recognizing
        do {
            let recognized = try await RegionCaptureService.recognizeLocal(image: image, canvasSize: screenRect.size)
            guard !Task.isCancelled, self.generation == current else { return }

            if recognized.blocks.isEmpty {
                if onlineReady && ServicePreferences.regionVisionFallback {
                    await runVisionPipeline(image: image, began: began, generation: current)
                } else {
                    document = recognized
                    elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                    phase = .error(L("未在选区内识别到清晰文字。可点击「识图」调用多模态模型，或扩大选区。"))
                }
                return
            }

            lastOCRBlocks = recognized.blocks
            lastOCRDocument = recognized
            document = recognized

            if onlineReady {
                await translateExtractedBlocks(recognized.blocks, theme: recognized.theme, began: began, generation: current)
            } else {
                let offlineBlocks = await RegionCaptureService.offlineTranslateBlocks(recognized.blocks)
                guard !Task.isCancelled, self.generation == current else { return }
                document = RegionTranslationDocument(
                    mode: .localOCRPreview,
                    canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
                    theme: recognized.theme,
                    blocks: offlineBlocks
                )
                translatedBlockIDs = Set(offlineBlocks.map(\.id))
                activeRoute = .offlineDictionary
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                statusNotice = L("当前使用离线词典；开启在线服务可获得完整语境排版译文。")
                phase = .ready
            }
        } catch {
            guard !Task.isCancelled, self.generation == current else { return }
            if onlineReady && ServicePreferences.regionVisionFallback {
                await runVisionPipeline(image: image, began: began, generation: current)
            } else {
                phase = .error(error.localizedDescription)
            }
        }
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
        if translatable.isEmpty {
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            phase = .ready
            return
        }
        phase = .translating(completed: preCompleted.count, total: blocks.count, viaVision: false)
        let policy = TranslationPreferences.policy

        do {
            let finalMap = try await RegionTranslator.translateBlocks(
                translatable,
                policy: policy,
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
            applyTranslations(finalMap, markReady: true)

            let mathTargets = translatable.filter(\.needsMathVLM)
            if !mathTargets.isEmpty, let img = capturedImage {
                let effectiveTarget = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: translatable, policy: policy)
                await RegionTranslator.refineMathBlocks(
                    image: img,
                    blocks: mathTargets,
                    effectiveTarget: effectiveTarget,
                    onUpdate: { [weak self] mathMap in
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.applyTranslations(mathMap, markReady: true)
                        }
                    },
                    onRecord: { _ in }
                )
            }

            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            phase = .ready
        } catch {
            guard !Task.isCancelled, self.generation == current else { return }
            // Gracefully fall back to offline dictionary glosses when Text-LLM fails.
            let offlineBlocks = await RegionCaptureService.offlineTranslateBlocks(blocks)
            guard !Task.isCancelled, self.generation == current else { return }
            document = RegionTranslationDocument(
                mode: .localOCRPreview,
                canvas: RegionTranslationDocument.CanvasSize(screenRect.size),
                theme: theme,
                blocks: offlineBlocks
            )
            translatedBlockIDs = Set(offlineBlocks.map(\.id))
            activeRoute = .offlineDictionary
            elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
            statusNotice = error.localizedDescription
            phase = .ready
        }
    }

    private func runVisionPipeline(image: CGImage, began: Date, generation current: UUID) async {
        guard onlineConfigured else {
            phase = .error(RegionTranslationError.missingKey.localizedDescription)
            return
        }
        activeRoute = .visionLLM
        translatedBlockIDs = []
        phase = .translating(completed: 0, total: 0, viaVision: true)
        let policy = TranslationPreferences.policy

        if lastOCRBlocks.isEmpty {
            if let localDoc = try? await RegionCaptureService.recognizeLocal(image: image, canvasSize: screenRect.size) {
                guard !Task.isCancelled, generation == current else { return }
                lastOCRBlocks = localDoc.blocks
                lastOCRDocument = localDoc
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
                phase = .ready
                return
            }
            phase = .translating(completed: preCompleted.count, total: anchorBlocks.count, viaVision: true)
            do {
                let finalMap = try await RegionTranslator.translateSoMImage(
                    image,
                    blocks: translatable,
                    policy: policy,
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

    func copyBlock(_ block: LayoutTextBlock) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LayoutTextBlock.plainCopyText(block.translation), forType: .string)
        copiedBlockID = block.id
        copiedAll = false
        scheduleCopyReset()
    }

    func copyAll() {
        let joined = document.blocks
            .map { LayoutTextBlock.plainCopyText($0.translation) }
            .joined(separator: "\n\n")
        guard !joined.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
        copiedAll = true
        copiedBlockID = nil
        scheduleCopyReset()
    }

    func copyProtocolJSON() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(document.prettyJSON(), forType: .string)
        copiedAll = true
        scheduleCopyReset()
    }

    func cancel() {
        generation = UUID()
        activeTask?.cancel()
        activeTask = nil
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
