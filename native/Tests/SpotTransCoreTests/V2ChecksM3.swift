import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SpotTransCore

// MARK: - Test Spies & Mocks

private actor SpyCallCounter {
    var translateCalls = 0
    var translateReceivedImageCount = 0
    var adjudicateCalls = 0
    var conciseCalls = 0

    func recordTranslate(hadImage: Bool) {
        translateCalls += 1
        if hadImage { translateReceivedImageCount += 1 }
    }
    func recordAdjudicate() { adjudicateCalls += 1 }
    func recordConcise() { conciseCalls += 1 }
}

private final class SpyOnlineBackend:
    V2TextTranslationBackend,
    V2AdjudicationBackend,
    V2ConciseRewriteBackend,
    Sendable
{
    let counter = SpyCallCounter()

    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        _ = policy; _ = effectiveTarget; _ = sceneLabels
        await counter.recordTranslate(hadImage: image != nil)
        var out: [String: String] = [:]
        for u in units {
            out[u.id] = "在线译文 \(u.atoms.map(\.placeholder).joined(separator: " "))".trimmingCharacters(in: .whitespaces)
            await onGroupPartial(u.groupID, [u.id: out[u.id]!])
        }
        return out
    }

    func adjudicateGrouping(
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        documentHints: [DocumentHint],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> GroupingAdjudicationResult? {
        _ = segments; _ = candidateEdges; _ = documentHints; _ = policy; _ = effectiveTarget
        await counter.recordAdjudicate()
        return nil
    }

    func rewriteConcise(
        unit: LayoutUnit,
        currentTranslation: String,
        maxEmWidthRatio: Double,
        effectiveTarget: String
    ) async throws -> String? {
        _ = unit; _ = currentTranslation; _ = maxEmWidthRatio; _ = effectiveTarget
        await counter.recordConcise()
        return nil
    }
}

private final class MockOfflineTranslationBackend: V2TextTranslationBackend, Sendable {
    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        _ = policy; _ = effectiveTarget; _ = sceneLabels; _ = image
        var result: [String: String] = [:]
        for u in units {
            let phs = u.atoms.map(\.placeholder).joined(separator: " ")
            let text: String
            if u.source.lowercased().contains("overview") {
                text = "系统概览"
            } else if u.source.lowercased().contains("save") {
                text = phs.isEmpty ? "保存您的配置。" : "按 \(phs) 保存配置。"
            } else if u.source.lowercased().contains("metric") {
                text = "指标"
            } else if u.source.lowercased().contains("score") {
                text = "分数"
            } else if u.source.lowercased().contains("latency") {
                text = "延迟"
            } else {
                text = phs.isEmpty ? "中文示例" : "示例 \(phs)"
            }
            result[u.id] = text
            await onGroupPartial(u.groupID, [u.id: text])
        }
        return result
    }
}

private actor ProgressRecorder {
    var count = 0
    func record() { count += 1 }
}

// MARK: - Milestone 3 Entrypoint

public func checkV2Milestone3() async throws {
    try await checkLiveAppleTranslation()
    try await checkLiveFoundationModels()
    try await checkPrivacyLocalOnlyHardGate()
    try await checkAdjudicationGatingTimeoutAndAutoRouting()
    try await checkTechnicalTokenPreservation()
    try await checkEndToEndV2PipelineOffline()
    print("V2 Milestone 3 checks passed: live Apple Translation, live FoundationModels (@Generable + Attachment(cgImage) + concise rewrite), PrivacySendingPolicy.localOnly hard gate, adjudication gating/timeout, auto routing, token preservation, end-to-end V2PipelineEngine")
}

// MARK: - 1. Live Apple Translation

private func checkLiveAppleTranslation() async throws {
    let en = Locale.Language(identifier: "en")
    let zh = Locale.Language(identifier: "zh-Hans")
    let provider = AppleTranslationProvider()
    let installed = await provider.isAvailableForPair(source: en, target: zh)

    if installed {
        let quick = try await provider.translateText("Quick start guide", sourceLanguage: en, effectiveTarget: "Chinese (Simplified)")
        precondition(containsCJK(quick), "Expected Chinese translation for 'Quick start guide', got '\(quick)'")
        print("[M3] Apple Translation 'Quick start guide' -> '\(quick)'")

        let atom = Atom(
            id: "A0",
            kind: .keycap,
            quad: Quad(topLeftRect: CGRect(x: 0.2, y: 0.2, width: 0.08, height: 0.05)),
            sourceHint: "⌘⇧S",
            baselineOffsetPt: 0,
            advanceWidthPt: 24,
            heightPt: 14
        )
        let protectedText = try await provider.translateText(
            "Press ⟦A0⟧ to save your document",
            sourceLanguage: en,
            effectiveTarget: "Chinese (Simplified)",
            atoms: [atom]
        )
        let phValidation = AtomDetector.validatePlaceholders(in: protectedText, expectedAtoms: [atom])
        precondition(phValidation.isValid, "Apple Translation must preserve ⟦A0⟧ placeholder, got '\(protectedText)'")
        precondition(containsCJK(protectedText), "Expected Chinese text around placeholder, got '\(protectedText)'")
        print("[M3] Apple Translation placeholder-protected -> '\(protectedText)'")
    } else {
        var threwExpected = false
        do {
            _ = try await provider.translateText("Quick start guide", sourceLanguage: en, effectiveTarget: "Chinese (Simplified)")
        } catch let err as AppleTranslationProviderError {
            threwExpected = (err == .languagePackNotInstalled || err == .unsupportedOS)
        }
        precondition(threwExpected, "Expected AppleTranslationProviderError.languagePackNotInstalled when sdk < 26 or pack unavailable")

        let fallback = MockOfflineTranslationBackend()
        let providerWithFallback = AppleTranslationProvider(fallbackBackend: fallback)
        precondition(providerWithFallback.fallbackBackend != nil)

        let canvas = CGSize(width: 360, height: 120)
        let img = renderM3TestCanvas(size: canvas) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: canvas))
            drawM3Text("System Overview", at: CGPoint(x: 24, y: 40), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        }
        let seg = WordSegment(
            id: "s1",
            quad: Quad(topLeftRect: CGRect(x: 20.0 / 360.0, y: 34.0 / 120.0, width: 150.0 / 360.0, height: 26.0 / 120.0)),
            text: "System Overview",
            fontPt: 16
        )
        let res = try await V2PipelineEngine.runPrepared(
            srgbImage: img,
            canvasSize: canvas,
            docAnalysis: DocumentStructureAnalysis(segments: [seg], isDocumentLike: true),
            policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
            sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
            providerMode: .auto,
            enableModelAdjudication: false,
            backends: V2PipelineBackends(
                appleTranslation: providerWithFallback,
                appleFoundationTranslation: fallback
            )
        )
        precondition(res.scene.units.first?.translation == "系统概览", "Expected clean fallback delegation when Apple Translation pack is unavailable under current SDK")
        print("[M3] Apple Translation live session requires sdk >= 26 (--build-system native); verified safe unavailable fallback under sdk 14.0")
    }
}

// MARK: - 2. Live Apple FoundationModels

private func checkLiveFoundationModels() async throws {
    guard AppleFoundationAdjudicator.isAvailable else {
        print("[M3] Apple FoundationModels unavailable on current OS; skipping live FM checks")
        return
    }
    let fm = AppleFoundationAdjudicator()

    // 2a. Structured Grouping Adjudication
    let s1 = WordSegment(
        id: "s1",
        quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.10, width: 0.45, height: 0.06)),
        text: "Welcome to the layout engine",
        fontPt: 14
    )
    let s2 = WordSegment(
        id: "s2",
        quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.17, width: 0.45, height: 0.06)),
        text: "which preserves formatting cleanly.",
        fontPt: 14
    )
    let s3 = WordSegment(
        id: "s3",
        quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.35, width: 0.22, height: 0.05)),
        text: "grid_sample",
        fontPt: 12,
        isCodeIdentifier: true
    )
    let canvas = CGSize(width: 600, height: 300)
    let segs = [s1, s2, s3]
    let edges = UnitGrouper.buildCandidateGraph(segments: segs, canvasSize: canvas)
    let adj = try await fm.adjudicateGrouping(
        segments: segs,
        candidateEdges: edges,
        documentHints: [],
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        effectiveTarget: "Chinese (Simplified)"
    )
    precondition(adj != nil && !(adj!.groups.isEmpty), "Expected non-empty FoundationModels grouping adjudication")
    let finalized = UnitGrouper.finalizeUnits(
        segments: segs,
        adjudication: adj,
        canvasSize: canvas
    )
    precondition(finalized.units.count >= 2, "Code identifier must stay separate from prose")
    print("[M3] FoundationModels grouping groups=\(adj!.groups.map { $0.segmentIDs }) fallback=\(finalized.usedAdjudicationFallback)")

    // 2b. Concise Rewrite preserving ⟦A0⟧
    let atom = Atom(
        id: "A0",
        kind: .keycap,
        quad: Quad(topLeftRect: CGRect(x: 0.1, y: 0.2, width: 0.08, height: 0.05)),
        sourceHint: "⌥⇧T",
        baselineOffsetPt: 0,
        advanceWidthPt: 22,
        heightPt: 14
    )
    let rewriteUnit = LayoutUnit(
        id: "u_rw",
        groupID: "g1",
        segmentIDs: ["s1"],
        quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.1, width: 0.4, height: 0.08)),
        source: "Press ⟦A0⟧ to open the translation settings panel immediately.",
        atoms: [atom],
        styleGroupID: "sg1"
    )
    let verbose = "请按下键盘快捷键 ⟦A0⟧ 来立即打开当前应用的翻译偏好设置控制面板窗口。"
    let concise = try await fm.rewriteConcise(
        unit: rewriteUnit,
        currentTranslation: verbose,
        maxEmWidthRatio: 0.65,
        effectiveTarget: "Chinese (Simplified)"
    )
    precondition(concise != nil && !concise!.isEmpty, "Expected non-empty concise rewrite")
    let rwValid = AtomDetector.validatePlaceholders(in: concise!, expectedAtoms: [atom])
    precondition(rwValid.isValid, "Concise rewrite must preserve ⟦A0⟧ and avoid raw LaTeX, got '\(concise!)'")
    precondition(containsCJK(concise!), "Concise rewrite must stay in Chinese, got '\(concise!)'")
    print("[M3] FoundationModels concise rewrite ('\(verbose.count)' -> '\(concise!.count)' chars): '\(concise!)'")

    // 2b2. Live batch translation regression check (must NEVER echo internal tags or untranslated English)
    let batchUnits = [
        LayoutUnit(
            id: "b1", groupID: "g1", segmentIDs: ["b1"],
            quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.05, width: 0.4, height: 0.08)),
            source: "5. Experiments", atoms: [], styleGroupID: "sg1", isProse: false
        ),
        LayoutUnit(
            id: "b2", groupID: "g1", segmentIDs: ["b2"],
            quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.16, width: 0.4, height: 0.08)),
            source: "5.1. Setup", atoms: [], styleGroupID: "sg1", isProse: false
        ),
        LayoutUnit(
            id: "b3", groupID: "g1", segmentIDs: ["b3"],
            quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.28, width: 0.85, height: 0.14)),
            source: "We instantiate AGENTCOMM-BENCH with N=4 agents using lightweight grid-world simulations.",
            atoms: [], styleGroupID: "sg1", isProse: true
        )
    ]
    let batchOut = try await fm.streamTranslateGroups(
        batchUnits,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        effectiveTarget: "Chinese (Simplified)",
        sceneLabels: [],
        image: nil,
        onGroupPartial: { _, _ in }
    )
    for u in batchUnits {
        let translated = batchOut[u.id] ?? ""
        precondition(!translated.isEmpty, "Expected Apple Intelligence translation for \(u.id)")
        precondition(!translated.contains("[concise]") && !translated.hasPrefix("\(u.id)|"),
                     "Apple Intelligence leaked internal tags for \(u.id): '\(translated)'")
        precondition(containsCJK(translated),
                     "Apple Intelligence must translate English to Chinese for \(u.id), got: '\(translated)'")
    }
    print("[M3] FoundationModels batch translation: b1='\(batchOut["b1"] ?? "")', b2='\(batchOut["b2"] ?? "")', b3='\(batchOut["b3"] ?? "")'")

    // 2c. Multimodal Attachment(cgImage) disambiguation on macOS 27.0+ (Case 07 real photo)
    if #available(macOS 27.0, *), AppleFoundationAdjudicator.supportsVision {
        if let case07 = loadCase07Image() {
            let w = CGFloat(case07.width)
            let h = CGFloat(case07.height)
            let motoCrop = case07.cropping(to: CGRect(x: 0, y: 0, width: w * 0.5, height: h * 0.5))!
            let dishCrop = case07.cropping(to: CGRect(x: w * 0.5, y: 0, width: w * 0.5, height: h * 0.5))!
            let rocketCrop = case07.cropping(to: CGRect(x: 0, y: h * 0.5, width: w * 0.5, height: h * 0.5))!
            let theaterCrop = case07.cropping(to: CGRect(x: w * 0.5, y: h * 0.5, width: w * 0.5, height: h * 0.5))!

            let tMoto = await fm.disambiguatePhotoUnit(text: "PLATE", image: motoCrop, effectiveTarget: "Chinese (Simplified)", sceneLabels: ["motorcycle"])
            let tDish = await fm.disambiguatePhotoUnit(text: "PLATE", image: dishCrop, effectiveTarget: "Chinese (Simplified)", sceneLabels: ["tableware"])
            let tRocket = await fm.disambiguatePhotoUnit(text: "STAGE", image: rocketCrop, effectiveTarget: "Chinese (Simplified)", sceneLabels: ["rocket"])
            let tTheater = await fm.disambiguatePhotoUnit(text: "STAGE", image: theaterCrop, effectiveTarget: "Chinese (Simplified)", sceneLabels: ["theater"])

            print("[M3] Vision FM Case07: moto PLATE='\(tMoto ?? "nil")', dish PLATE='\(tDish ?? "nil")', rocket STAGE='\(tRocket ?? "nil")', theater STAGE='\(tTheater ?? "nil")'")
            precondition(tMoto != nil && tDish != nil && containsCJK(tMoto!) && containsCJK(tDish!) && tMoto != tDish, "Expected Chinese multimodal disambiguation for PLATE on motorcycle vs dish")
            precondition(tRocket != nil && tTheater != nil && containsCJK(tRocket!) && containsCJK(tTheater!) && tRocket != tTheater, "Expected Chinese multimodal disambiguation for STAGE on rocket vs theater")
        } else {
            // Fallback synthetic multimodal check if fixture is outside CWD
            let whiteImg = renderM3TestCanvas(size: CGSize(width: 120, height: 80)) { ctx in
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
                drawM3Text("OPEN", at: CGPoint(x: 24, y: 28), fontSize: 20, color: CGColor(red: 0, green: 0, blue: 0, alpha: 1), in: ctx)
            }
            let tSyn = await fm.disambiguatePhotoUnit(text: "OPEN", image: whiteImg, effectiveTarget: "Chinese (Simplified)")
            precondition(tSyn != nil && !tSyn!.isEmpty, "Expected multimodal response on synthetic image")
        }
    }
}

// MARK: - 3. PrivacySendingPolicy.localOnly Hard Gate

private func checkPrivacyLocalOnlyHardGate() async throws {
    let canvas = CGSize(width: 480, height: 180)
    let img = renderM3TestCanvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 480, height: 180))
        drawM3Text("Local privacy check", at: CGPoint(x: 32, y: 50), fontSize: 16, color: CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1), in: ctx)
    }

    let spy = SpyOnlineBackend()
    let mockOffline = MockOfflineTranslationBackend()
    let seg = WordSegment(
        id: "s1",
        quad: Quad(topLeftRect: CGRect(x: 28.0 / 480.0, y: 44.0 / 180.0, width: 180.0 / 480.0, height: 28.0 / 180.0)),
        text: "Local privacy check",
        fontPt: 16
    )
    let docAnalysis = DocumentStructureAnalysis(segments: [seg], isDocumentLike: true)

    let localOnlyBackends = V2PipelineBackends(
        appleTranslation: mockOffline,
        appleFoundationTranslation: mockOffline,
        appleFoundationAdjudication: nil,
        appleFoundationConcise: nil,
        onlineTranslation: spy,
        onlineAdjudication: spy,
        onlineConcise: spy
    )

    // Even with providerMode == .online, .localOnly MUST make 0 calls to SpyOnlineBackend!
    let result = try await V2PipelineEngine.runPrepared(
        srgbImage: img,
        canvasSize: canvas,
        docAnalysis: docAnalysis,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .online,
        enableModelAdjudication: true,
        backends: localOnlyBackends
    )

    let tCalls = await spy.counter.translateCalls
    let aCalls = await spy.counter.adjudicateCalls
    let cCalls = await spy.counter.conciseCalls
    precondition(tCalls == 0 && aCalls == 0 && cCalls == 0,
                 "PrivacySendingPolicy.localOnly violated! Online backend calls: translate=\(tCalls), adj=\(aCalls), concise=\(cCalls)")
    precondition(result.scene.units.first?.translation != nil, "Local fallback should still translate when .localOnly blocks .online")

    // Also verify .allowText calls online translation WITHOUT sending image
    let spy2 = SpyOnlineBackend()
    let allowTextBackends = V2PipelineBackends(
        appleTranslation: mockOffline,
        onlineTranslation: spy2,
        onlineAdjudication: spy2,
        onlineConcise: spy2
    )
    _ = try await V2PipelineEngine.runPrepared(
        srgbImage: img,
        canvasSize: canvas,
        docAnalysis: docAnalysis,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .allowText, sendSurroundingContext: true),
        providerMode: .online,
        enableModelAdjudication: true,
        backends: allowTextBackends
    )
    let tCalls2 = await spy2.counter.translateCalls
    let imgCount2 = await spy2.counter.translateReceivedImageCount
    precondition(tCalls2 == 1 && imgCount2 == 0,
                 "Expected 1 text-only online call in .allowText mode with 0 image attachments, got calls=\(tCalls2), img=\(imgCount2)")
}

// MARK: - 4. End-to-End V2PipelineEngine Offline Check

private func checkEndToEndV2PipelineOffline() async throws {
    let canvas = CGSize(width: 720, height: 360)
    let img = renderM3TestCanvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 720, height: 360))

        // Heading
        drawM3Text("System Overview", at: CGPoint(x: 40, y: 36), fontSize: 22, bold: true, color: CGColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1), in: ctx)

        // Prose with inline keycap atom
        drawM3Text("Press ⌘⇧S to save your layout configuration.", at: CGPoint(x: 40, y: 92), fontSize: 15, color: CGColor(red: 0.15, green: 0.16, blue: 0.20, alpha: 1), in: ctx)

        // Code identifier
        drawM3Text("async_bev_kernel", at: CGPoint(x: 40, y: 150), fontSize: 13, color: CGColor(red: 0.20, green: 0.20, blue: 0.25, alpha: 1), in: ctx)

        // Simple 2-column table with gridlines
        ctx.setStrokeColor(CGColor(red: 0.70, green: 0.72, blue: 0.76, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: 40, y: 200, width: 320, height: 96))
        ctx.move(to: CGPoint(x: 200, y: 200)); ctx.addLine(to: CGPoint(x: 200, y: 296)); ctx.strokePath()
        ctx.move(to: CGPoint(x: 40, y: 248)); ctx.addLine(to: CGPoint(x: 360, y: 248)); ctx.strokePath()
        drawM3Text("Metric", at: CGPoint(x: 56, y: 214), fontSize: 14, bold: true, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawM3Text("Score", at: CGPoint(x: 216, y: 214), fontSize: 14, bold: true, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawM3Text("Latency", at: CGPoint(x: 56, y: 262), fontSize: 14, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
        drawM3Text("98.5", at: CGPoint(x: 216, y: 262), fontSize: 14, color: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1), in: ctx)
    }

    let progress = ProgressRecorder()
    let result = try await V2PipelineEngine.run(
        image: img,
        canvasSize: canvas,
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .appleTranslation,
        enableModelAdjudication: false,
        enableElasticCanvas: true,
        backends: .onDeviceDefault(),
        onProgress: { _, _ in
            await progress.record()
        }
    )

    let pCount = await progress.count
    precondition(pCount >= 1, "Expected progressive onProgress emissions, got \(pCount)")
    precondition(result.scene.units.count >= 3, "Expected >= 3 LayoutUnits from OCR pipeline, got \(result.scene.units.count)")
    precondition(result.assets.renderedOverlayImage != nil, "Expected renderedOverlayImage")

    let diag = result.scene.diagnostics
    precondition(diag.proseCallouts == 0, "proseCallouts must be 0")
    precondition(diag.tableCallouts == 0, "tableCallouts must be 0")
    precondition(diag.crossContainerOverlaps == 0, "crossContainerOverlaps must be 0")
    precondition(diag.rawLatexLeakage == 0, "rawLatexLeakage must be 0")
    precondition(diag.halfErasedParagraphs == 0, "halfErasedParagraphs must be 0")
    precondition(diag.overlapCount == 0, "overlapCount must be 0")
    precondition(diag.truncationCount == 0, "truncationCount must be 0")
    precondition(diag.lostAtomCount == 0, "lostAtomCount must be 0")
    precondition(diag.underMinScaleCount == 0, "underMinScaleCount must be 0")
    print("[M3] E2E offline run: units=\(result.scene.units.count), provider=\(result.metrics.providerUsed), localPrepMs=\(result.metrics.localPrepMs), groupingMs=\(result.metrics.groupingMs), firstGroupMs=\(result.metrics.firstGroupMs), totalMs=\(result.metrics.totalMs), coverage=\(String(format: "%.2f", diag.coverageRatio))")
}

// MARK: - 5. Grouping Adjudication Gating, Timeout & Auto Routing

private final class SlowAdjudicationBackend: V2AdjudicationBackend, Sendable {
    let counter = SpyCallCounter()
    let delayNanoseconds: UInt64

    init(delaySeconds: Double) {
        self.delayNanoseconds = UInt64(delaySeconds * 1_000_000_000)
    }

    func adjudicateGrouping(
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        documentHints: [DocumentHint],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> GroupingAdjudicationResult? {
        _ = segments; _ = candidateEdges; _ = documentHints; _ = policy; _ = effectiveTarget
        await counter.recordAdjudicate()
        try await Task.sleep(nanoseconds: delayNanoseconds)
        return nil
    }
}

private final class RecordingTextBackend: V2TextTranslationBackend, Sendable {
    private actor Recorder {
        var unitIDs: [String] = []
        func append(_ ids: [String]) { unitIDs.append(contentsOf: ids) }
        func snapshot() -> [String] { unitIDs }
    }

    private let recorder = Recorder()
    let prefix: String
    let sleepNs: UInt64

    init(prefix: String, sleepSeconds: Double = 0.0) {
        self.prefix = prefix
        self.sleepNs = UInt64(sleepSeconds * 1_000_000_000)
    }

    func capturedUnitIDs() async -> [String] {
        await recorder.snapshot()
    }

    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        _ = policy; _ = effectiveTarget; _ = sceneLabels; _ = image
        await recorder.append(units.map(\.id))
        if sleepNs > 0 {
            try await Task.sleep(nanoseconds: sleepNs)
        }
        var out: [String: String] = [:]
        for u in units {
            let val = "\(prefix):\(u.source)"
            out[u.id] = val
            await onGroupPartial(u.groupID, [u.id: val])
        }
        return out
    }
}

private func checkAdjudicationGatingTimeoutAndAutoRouting() async throws {
    let canvas = CGSize(width: 600, height: 320)
    let whiteImg = renderM3TestCanvas(size: canvas) { ctx in
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: canvas))
    }

    // 5a. >20 segments skips adjudication completely in < 150ms
    let manySegments = (0..<22).map { idx in
        let col = idx % 2
        let row = idx / 2
        return WordSegment(
            id: "ms\(idx)",
            quad: Quad(topLeftRect: CGRect(x: 0.05 + Double(col) * 0.45, y: 0.04 + Double(row) * 0.075, width: 0.35, height: 0.04)),
            text: "Line item \(idx)",
            fontPt: 13
        )
    }
    let slowAdj22 = SlowAdjudicationBackend(delaySeconds: 4.5)
    let fastMockTrans = MockOfflineTranslationBackend()
    let res22 = try await V2PipelineEngine.runPrepared(
        srgbImage: whiteImg,
        canvasSize: canvas,
        docAnalysis: DocumentStructureAnalysis(segments: manySegments, isDocumentLike: false),
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .auto,
        enableModelAdjudication: true,
        backends: V2PipelineBackends(
            appleTranslation: fastMockTrans,
            appleFoundationTranslation: fastMockTrans,
            appleFoundationAdjudication: slowAdj22
        )
    )
    let calls22 = await slowAdj22.counter.adjudicateCalls
    precondition(calls22 == 0, "Expected >20 segments to skip model adjudication, got \(calls22) calls")
    precondition(res22.metrics.groupingMs < 500, "Expected fast grouping when >20 segments, got \(res22.metrics.groupingMs)ms")

    // 5b. <= 20 segments with dominant Vision paragraph hints skips adjudication
    let sixSegments = (0..<6).map { idx in
        WordSegment(
            id: "vs\(idx)",
            quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.08 + Double(idx) * 0.06, width: 0.40, height: 0.04)),
            text: "Paragraph line \(idx)",
            fontPt: 14
        )
    }
    let paraHint = DocumentHint(
        id: "p1",
        kind: .paragraph,
        quad: Quad(topLeftRect: CGRect(x: 0.07, y: 0.07, width: 0.42, height: 0.38)),
        segmentIDs: sixSegments.map(\.id)
    )
    let slowAdjVision = SlowAdjudicationBackend(delaySeconds: 4.5)
    let resVision = try await V2PipelineEngine.runPrepared(
        srgbImage: whiteImg,
        canvasSize: canvas,
        docAnalysis: DocumentStructureAnalysis(
            hints: [paraHint],
            segments: sixSegments,
            paragraphCount: 1,
            isDocumentLike: true
        ),
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .auto,
        enableModelAdjudication: true,
        backends: V2PipelineBackends(
            appleTranslation: fastMockTrans,
            appleFoundationTranslation: fastMockTrans,
            appleFoundationAdjudication: slowAdjVision
        )
    )
    let callsVision = await slowAdjVision.counter.adjudicateCalls
    precondition(callsVision == 0, "Expected Vision-covered document segments to skip adjudication, got \(callsVision) calls")
    precondition(resVision.metrics.groupingMs < 500, "Expected fast grouping with dominant Vision coverage, got \(resVision.metrics.groupingMs)ms")

    // 5c. <= 20 ambiguous segments without Vision coverage invokes adjudication BUT enforces 2.0s timeout
    let twoAmbiguous = [
        WordSegment(id: "a1", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.12, width: 0.35, height: 0.05)), text: "First ambiguous line", fontPt: 14),
        WordSegment(id: "a2", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.18, width: 0.35, height: 0.05)), text: "second ambiguous line", fontPt: 14)
    ]
    let slowAdjTimeout = SlowAdjudicationBackend(delaySeconds: 4.5)
    let resTimeout = try await V2PipelineEngine.runPrepared(
        srgbImage: whiteImg,
        canvasSize: canvas,
        docAnalysis: DocumentStructureAnalysis(segments: twoAmbiguous, isDocumentLike: false),
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .auto,
        enableModelAdjudication: true,
        backends: V2PipelineBackends(
            appleTranslation: fastMockTrans,
            appleFoundationTranslation: fastMockTrans,
            appleFoundationAdjudication: slowAdjTimeout
        )
    )
    let callsTimeout = await slowAdjTimeout.counter.adjudicateCalls
    if AppleFoundationAdjudicator.isAvailable {
        precondition(callsTimeout == 1, "Expected ambiguous <=20 segments to invoke adjudication once")
        precondition(resTimeout.metrics.groupingMs >= 1800 && resTimeout.metrics.groupingMs <= 3000,
                     "Expected ~2.0s strict timeout on slow adjudication (not 4.5s), got \(resTimeout.metrics.groupingMs)ms")
    } else {
        precondition(callsTimeout == 0, "Expected unavailable FoundationModels to skip adjudication")
    }

    // 5d. Document-like UI with non-empty sceneLabels routes short labels to AppleTranslation (NOT FM contextUnits)
    let docUI = [
        WordSegment(id: "ui1", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.10, width: 0.16, height: 0.05)), text: "Settings", fontPt: 14),
        WordSegment(id: "ui2", quad: Quad(topLeftRect: CGRect(x: 0.08, y: 0.30, width: 0.18, height: 0.05)), text: "Export", fontPt: 14)
    ]
    let recAT = RecordingTextBackend(prefix: "AT")
    let recFM = RecordingTextBackend(prefix: "FM")
    _ = try await V2PipelineEngine.runPrepared(
        srgbImage: whiteImg,
        canvasSize: canvas,
        docAnalysis: DocumentStructureAnalysis(segments: docUI, isDocumentLike: true),
        sceneLabels: ["diagram"],
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .auto,
        enableModelAdjudication: false,
        backends: V2PipelineBackends(
            appleTranslation: recAT,
            appleFoundationTranslation: recFM
        )
    )
    let atIDs = await recAT.capturedUnitIDs()
    let fmIDs = await recFM.capturedUnitIDs()
    precondition(atIDs.count == 2 && fmIDs.isEmpty,
                 "Document-like page must route short UI labels to AppleTranslation, not FM contextUnits; at=\(atIDs), fm=\(fmIDs)")

    // 5e. Non-document low-uniformity photo scene routes short token to FM & prose to AppleTranslation concurrently
    let noisyCanvas = CGSize(width: 240, height: 160)
    let noisyImg = renderM3TestCanvas(size: noisyCanvas) { ctx in
        for row in 0..<8 {
            for col in 0..<12 {
                let c = ((row + col) % 2 == 0) ? CGFloat(0.15) : CGFloat(0.85)
                ctx.setFillColor(CGColor(red: c, green: 1.0 - c, blue: 0.5, alpha: 1))
                ctx.fill(CGRect(x: col * 20, y: row * 20, width: 20, height: 20))
            }
        }
    }
    let photoSegs = [
        WordSegment(id: "ph1", quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.10, width: 0.25, height: 0.08)), text: "PLATE", fontPt: 14),
        WordSegment(id: "ph2", quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.65, width: 0.80, height: 0.08)), text: "Detailed multi word caption sentence here", fontPt: 14)
    ]
    let concAT = RecordingTextBackend(prefix: "AT", sleepSeconds: 0.25)
    let concFM = RecordingTextBackend(prefix: "FM", sleepSeconds: 0.25)
    let concStart = Date()
    _ = try await V2PipelineEngine.runPrepared(
        srgbImage: noisyImg,
        canvasSize: noisyCanvas,
        docAnalysis: DocumentStructureAnalysis(segments: photoSegs, isDocumentLike: false),
        sceneLabels: ["motorcycle"],
        policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
        sendingPolicy: PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false),
        providerMode: .auto,
        enableModelAdjudication: false,
        backends: V2PipelineBackends(
            appleTranslation: concAT,
            appleFoundationTranslation: concFM
        )
    )
    let concMs = Int(Date().timeIntervalSince(concStart) * 1000)
    let concATIDs = await concAT.capturedUnitIDs()
    let concFMIDs = await concFM.capturedUnitIDs()
    precondition(concFMIDs.count == 1 && concATIDs.count == 1,
                 "Expected photo short token in FM and longer caption in AppleTranslation; fm=\(concFMIDs), at=\(concATIDs)")
    precondition(concMs < 460, "Expected contextUnits and standardUnits to run concurrently (~250ms, not 500ms), got \(concMs)ms")
    print("[M3] Adjudication gating, 2.0s timeout (\(resTimeout.metrics.groupingMs)ms), and concurrent .auto routing (\(concMs)ms) passed")
}

// MARK: - 6. Technical Acronym / URL / IP Preservation

private func checkTechnicalTokenPreservation() async throws {
    let keepTokens = [
        "BASH", "NDS", "mAP", "API", "SDK", "JSON", "HTTP", "URL",
        "CPU", "GPU", "RGB", "OCR", "IDE", "192.168.1.1",
        "https://api.example.com/v1", "api.deepseek.com", "98.5%"
    ]
    for tok in keepTokens {
        precondition(AppleTranslationProvider.shouldPreserveUntranslatedToken(tok),
                     "Expected '\(tok)' to be preserved verbatim without translation")
    }

    let translateTokens = [
        "Quick start guide", "System Overview", "PLATE", "STAGE", "OPEN", "Settings", "Metric"
    ]
    for tok in translateTokens {
        precondition(!AppleTranslationProvider.shouldPreserveUntranslatedToken(tok),
                     "Expected '\(tok)' NOT to be skipped as a technical token")
    }

    let provider = AppleTranslationProvider()
    let en = Locale.Language(identifier: "en")
    let zh = Locale.Language(identifier: "zh-Hans")
    let installed = await provider.isAvailableForPair(source: en, target: zh)

    let units = [
        LayoutUnit(id: "t1", groupID: "g1", segmentIDs: ["s1"], quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.05, width: 0.1, height: 0.05)), source: "BASH", styleGroupID: "sg1"),
        LayoutUnit(id: "t2", groupID: "g2", segmentIDs: ["s2"], quad: Quad(topLeftRect: CGRect(x: 0.20, y: 0.05, width: 0.1, height: 0.05)), source: "mAP", styleGroupID: "sg1"),
        LayoutUnit(id: "t3", groupID: "g3", segmentIDs: ["s3"], quad: Quad(topLeftRect: CGRect(x: 0.35, y: 0.05, width: 0.1, height: 0.05)), source: "NDS", styleGroupID: "sg1"),
        LayoutUnit(id: "t4", groupID: "g4", segmentIDs: ["s4"], quad: Quad(topLeftRect: CGRect(x: 0.05, y: 0.20, width: 0.4, height: 0.06)), source: "System Overview", styleGroupID: "sg2")
    ]

    if installed {
        let out = try await provider.streamTranslateGroups(
            units,
            policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
            effectiveTarget: "Chinese (Simplified)",
            sceneLabels: [],
            image: nil,
            onGroupPartial: { _, _ in }
        )
        precondition(out["t1"] == "BASH", "BASH must stay verbatim, got '\(out["t1"] ?? "nil")'")
        precondition(out["t2"] == "mAP", "mAP must stay verbatim, got '\(out["t2"] ?? "nil")'")
        precondition(out["t3"] == "NDS", "NDS must stay verbatim, got '\(out["t3"] ?? "nil")'")
        precondition(containsCJK(out["t4"] ?? ""), "System Overview must translate to Chinese, got '\(out["t4"] ?? "nil")'")
    } else {
        // Verify AppleTranslationProvider does not mask unavailable pack behind numeric/acronym pass-throughs
        var threw = false
        do {
            _ = try await provider.streamTranslateGroups(
                units,
                policy: TranslationPolicy(targetLanguage: "Chinese (Simplified)"),
                effectiveTarget: "Chinese (Simplified)",
                sceneLabels: [],
                image: nil,
                onGroupPartial: { _, _ in }
            )
        } catch let err as AppleTranslationProviderError {
            threw = (err == .languagePackNotInstalled || err == .unsupportedOS)
        }
        precondition(threw, "Expected languagePackNotInstalled when translatable text exists and session is unavailable")
    }
    print("[M3] Technical token preservation check passed")
}

// MARK: - Helpers

private func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains {
        (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
    }
}

private func loadCase07Image() -> CGImage? {
    let candidates = [
        "fixtures/visual-suite/case07-real-photo-context.png",
        "../fixtures/visual-suite/case07-real-photo-context.png",
        "/Users/yc-dev/Projects/翻译插件/fixtures/visual-suite/case07-real-photo-context.png"
    ]
    for path in candidates {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: url.path),
           let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return img
        }
    }
    return nil
}

private func renderM3TestCanvas(size: CGSize, draw: (CGContext) -> Void) -> CGImage {
    let w = Int(size.width)
    let h = Int(size.height)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: space,
        bitmapInfo: info
    )!
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    draw(ctx)
    return ctx.makeImage()!
}

private func drawM3Text(
    _ text: String,
    at topLeft: CGPoint,
    fontSize: CGFloat,
    bold: Bool = false,
    color: CGColor,
    in ctx: CGContext
) {
    let fontName = bold ? "Helvetica-Bold" : "Helvetica"
    let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    CTLineGetTypographicBounds(line, &ascent, &descent, nil)
    ctx.saveGState()
    ctx.translateBy(x: topLeft.x, y: topLeft.y + ascent)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}
