import Foundation
import SpotTransCore

func checkBatch1() async throws {
    // 1. PrivacySendingPolicy gates
    let localPolicy = PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: true)
    precondition(!localPolicy.canSendText && !localPolicy.canSendContext && !localPolicy.canSendSceneLabels)
    precondition(!localPolicy.allows(.fullRegionImage, explicitUserRetry: true))
    precondition(!localPolicy.allows(.mathMicroCrop, explicitUserRetry: false))

    let textPolicy = PrivacySendingPolicy(mode: .allowText, sendSurroundingContext: true)
    precondition(textPolicy.canSendText && textPolicy.canSendContext && textPolicy.canSendSceneLabels)
    precondition(!textPolicy.allows(.mathMicroCrop, explicitUserRetry: false))
    precondition(!textPolicy.allows(.somAnnotatedImage, explicitUserRetry: false))
    precondition(!textPolicy.allows(.fullRegionImage, explicitUserRetry: false))
    precondition(textPolicy.allows(.somAnnotatedImage, explicitUserRetry: true))
    precondition(textPolicy.allows(.fullRegionImage, explicitUserRetry: true))

    let textNoContext = PrivacySendingPolicy(mode: .allowText, sendSurroundingContext: false)
    precondition(textNoContext.canSendText && !textNoContext.canSendContext && !textNoContext.canSendSceneLabels)

    let imagePolicy = PrivacySendingPolicy(mode: .allowImages, sendSurroundingContext: true)
    precondition(imagePolicy.allows(.mathMicroCrop, explicitUserRetry: false))
    precondition(imagePolicy.allows(.fullRegionImage, explicitUserRetry: false))

    // 2. Conservative migration
    let suiteName = "SpotTrans.Batch1MigrationCheck.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    // Legacy default: ocr_text + visionFallback=true -> .allowText + visionFallback=false
    defaults.set("ocr_text", forKey: PrivacySendingMigration.legacyRegionRouteKey)
    defaults.set(true, forKey: PrivacySendingMigration.legacyVisionFallbackKey)
    let migratedDefault = PrivacySendingMigration.migrateIfNeeded(defaults: defaults)
    precondition(migratedDefault == .allowText)
    precondition(defaults.bool(forKey: PrivacySendingMigration.legacyVisionFallbackKey) == false)

    // Legacy explicit vision route -> .allowImages
    let suiteVision = "SpotTrans.Batch1MigrationVision.\(UUID().uuidString)"
    let defaultsVision = UserDefaults(suiteName: suiteVision)!
    defer { defaultsVision.removePersistentDomain(forName: suiteVision) }
    defaultsVision.set("vision", forKey: PrivacySendingMigration.legacyRegionRouteKey)
    let migratedVision = PrivacySendingMigration.migrateIfNeeded(defaults: defaultsVision)
    precondition(migratedVision == .allowImages)

    // 3. Duplicate-word safety & relative UTF-16 offset
    let dupText = "The bank approved the loan near the river bank."
    let secondBankOffset = (dupText as NSString).range(of: "bank", options: .backwards)
    let exactSecond = ContextBuilder.makeSnapshot(
        selection: "bank",
        surrounding: dupText,
        selectionUTF16Range: secondBankOffset,
        sourceApp: "Test"
    )!
    precondition(!exactSecond.limited && exactSecond.beforeContext.contains("river"))

    let ambiguous = ContextBuilder.makeSnapshot(
        selection: "bank",
        surrounding: dupText,
        selectionUTF16Range: nil,
        sourceApp: "Test"
    )!
    precondition(ambiguous.limited && ambiguous.context == "bank" && ambiguous.beforeContext.isEmpty)

    // 4. Oversized selection snapshot (no silent truncation)
    let para1 = String(repeating: "a", count: 600)
    let para2 = String(repeating: "b", count: 600)
    let oversized = para1 + "\n\n" + para2
    let snap = ContextBuilder.makeSnapshot(selection: oversized, surrounding: nil, sourceApp: "Test")!
    precondition(snap.isOversized && snap.totalScalars == 1202 && snap.rangeDisclosure != nil)
    precondition(snap.paragraphBatches.count == 2 && snap.paragraphBatches[0].id == "p1" && snap.paragraphBatches[1].id == "p2")

    // 5. SceneClassifier filtering
    let droppedDoc = SceneClassifier.filterObservations([("document", 0.55), ("motorcycle", 0.85)])
    precondition(droppedDoc.isEmpty)
    let validScene = SceneClassifier.filterObservations([("motorcycle", 0.85), ("vehicle", 0.75), ("person", 0.90), ("tree", 0.65)])
    precondition(validScene == ["motorcycle", "vehicle"])

    // 6. Context-aware CacheKey
    let h1 = RegionTranslationCache.hashContext(surrounding: "river bank", sceneLabels: [], sendContext: true)
    let h2 = RegionTranslationCache.hashContext(surrounding: "loan bank", sceneLabels: [], sendContext: true)
    precondition(h1 != h2)
    let k1 = RegionTranslationCache.CacheKey(source: "bank", effectiveTargetLanguage: "Chinese", concise: true, model: "m1", contextHash: h1)
    let k2 = RegionTranslationCache.CacheKey(source: "bank", effectiveTargetLanguage: "Chinese", concise: true, model: "m1", contextHash: h2)
    precondition(k1 != k2)

    // 7. Diagnostics privacy
    let sid = UUID()
    let entry = StageLatencyEntry(sessionID: sid, kind: "region", stage: "ocr", elapsedMs: 42, width: 800, height: 600, status: "ok")
    await StageDiagnostics.shared.record(entry)
    let logged = await StageDiagnostics.shared.entries(for: sid)
    precondition(logged.count == 1 && logged[0].logLine.contains("42ms") && !logged[0].logLine.contains("bank"))

    print("Batch 1 checks passed: privacy policy, conservative migration, duplicate-word safety, oversized snapshot, scene filter, context-aware cache, diagnostics")
}
