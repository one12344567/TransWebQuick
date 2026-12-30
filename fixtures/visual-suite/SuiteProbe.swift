import AppKit
import Foundation
import SpotTransCore
import Vision

// MARK: - DeepSeek Adapters for Probe (Online Comparison / Fallback)

private struct ProbeDeepSeekTranslationBackend: V2TextTranslationBackend, Sendable {
    let apiKey: String

    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        guard !units.isEmpty else { return [:] }
        let sceneClause = sceneLabels.isEmpty
            ? ""
            : "\nVisual scene cues (for disambiguation only): \(sceneLabels.joined(separator: ", "))."
        let sameLangClause = policy.sameLanguageTranslate
            ? "If all items are already purely in \(policy.targetLanguage), translate into \(policy.alternateLanguage)."
            : "Keep items already purely in \(effectiveTarget) natural in \(effectiveTarget)."

        let sys = """
        Translate every input line `ID|text` into \(effectiveTarget). \(sameLangClause)
        Rules:
        - `[C]` prefix (diagrams, charts, tables, short UI labels): output concise pure \(effectiveTarget) WITHOUT parenthetical original English.
        - Normal prose (no `[C]`): append parenthetical original English ONLY for core specialized technical terms where helpful.
        - Preserve EVERY atom placeholder token like `⟦A0⟧`, `⟦A1⟧`, `⟦M0⟧` VERBATIM in the translation. NEVER drop, duplicate, or alter them.
        - Preserve `**bold**` markers on the exact corresponding translated phrases.
        - NEVER output raw LaTeX (`$...$`, `\\frac`, `\\alpha`, `_{}`, `^{}`).
        - Output ONLY `ID|translated text` (one line per ID, omit `[C]`, no JSON, no markdown fences, no commentary).\(sceneClause)
        """
        let usr = units.map { unit in
            let raw = (unit.styledSource ?? unit.source)
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = (!unit.isProse || unit.isTableCell) ? "[C] " : ""
            return "\(unit.id)|\(prefix)\(raw)"
        }.joined(separator: "\n")

        let raw = try await SuiteProbe.callDeepSeek(system: sys, user: usr, key: apiKey)
        let parsed = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
        var out: [String: String] = [:]
        var byGroup: [String: [String: String]] = [:]
        for unit in units {
            if let t = parsed[unit.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !t.isEmpty,
               AtomDetector.validatePlaceholders(in: t, expectedAtoms: unit.atoms).isValid {
                out[unit.id] = t
                byGroup[unit.groupID, default: [:]][unit.id] = t
            }
        }
        for (gid, map) in byGroup {
            await onGroupPartial(gid, map)
        }
        return out
    }
}

private struct ProbeDeepSeekConciseBackend: V2ConciseRewriteBackend, Sendable {
    let apiKey: String

    func rewriteConcise(
        unit: LayoutUnit,
        currentTranslation: String,
        maxEmWidthRatio: Double,
        effectiveTarget: String
    ) async throws -> String? {
        let placeholders = unit.atoms.map(\.placeholder)
        let phRule = placeholders.isEmpty
            ? "Do not add any ⟦A0⟧ placeholders."
            : "Preserve EVERY placeholder token verbatim: \(placeholders.joined(separator: ", "))."
        let targetLen = max(4, Int((Double(currentTranslation.count) * max(0.35, min(0.9, maxEmWidthRatio))).rounded()))
        let sys = """
        Shorten the given \(effectiveTarget) translation to roughly \(targetLen) characters while keeping core meaning.
        \(phRule)
        NEVER output raw LaTeX. Output ONLY the shortened translation string.
        """
        let usr = "Source: \(unit.source)\nCurrent: \(currentTranslation)"
        let raw = try await SuiteProbe.callDeepSeek(system: sys, user: usr, key: apiKey)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              AtomDetector.validatePlaceholders(in: trimmed, expectedAtoms: unit.atoms).isValid else {
            return nil
        }
        return trimmed
    }
}

// MARK: - SuiteProbe

@main struct SuiteProbe {
    struct CachedScene: Codable {
        var document: RegionTranslationDocument
    }

    struct V2CaseReport: Codable {
        var caseID: String
        var engine: String
        var providerMode: String
        var providerUsed: String
        var unitCount: Int
        var inPlaceCount: Int
        var elasticCount: Int
        var lensCount: Int
        var preserveOriginalCount: Int
        var verifiedCount: Int
        var elasticCanvasSize: [Double]?
        var elasticSeamCount: Int
        var metrics: V2PipelineMetrics
        var diagnostics: SceneDiagnostics
    }

    static func loadEnvKey() -> String? {
        if let k = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"], !k.isEmpty { return k }
        let envURL = URL(fileURLWithPath: ".env")
        guard let raw = try? String(contentsOf: envURL, encoding: .utf8) else { return nil }
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("DEEPSEEK_API_KEY=") {
                var val = String(trimmed.dropFirst("DEEPSEEK_API_KEY=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    static func callDeepSeek(system: String, user: String, key: String) async throws -> String {
        let url = URL(string: "https://api.deepseek.com/chat/completions")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "deepseek-flash",
            "stream": false,
            "temperature": 0.0,
            "max_tokens": 3072,
            "thinking": ["type": "disabled"],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "DeepSeek", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(text.prefix(200))"])
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            return ""
        }
        return content
    }

    static func loadCGImage(_ path: String) throws -> CGImage {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return im
    }

    static func parseEngineMode() -> EngineMode {
        let raw = (ProcessInfo.processInfo.environment["SPOTTRANS_ENGINE"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_ENGINE"])?.lowercased() ?? "v2"
        return EngineMode(rawValue: raw) ?? .v2
    }

    static func parseProviderMode() -> TranslationProviderMode {
        let raw = (ProcessInfo.processInfo.environment["SPOTTRANS_PROVIDER"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_PROVIDER"])?.lowercased() ?? "auto"
        return TranslationProviderMode(rawValue: raw) ?? .auto
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let suiteDir = URL(fileURLWithPath: "fixtures/visual-suite", isDirectory: true)
        let engine = parseEngineMode()
        let providerMode = parseProviderMode()
        let refreshLLM = ProcessInfo.processInfo.environment["REFRESH_LLM"] == "1"
        let apiKey = loadEnvKey()
        let policy = TranslationPolicy(
            targetLanguage: "Simplified Chinese",
            explanationLanguage: "Simplified Chinese",
            sameLanguageTranslate: true,
            alternateLanguage: "English"
        )

        let files = try FileManager.default.contentsOfDirectory(at: suiteDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "png" && $0.lastPathComponent.hasPrefix("case") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        print("SuiteProbe engine=\(engine.rawValue) provider=\(providerMode.rawValue) fmAvailable=\(AppleFoundationAdjudicator.isAvailable) fmVision=\(AppleFoundationAdjudicator.supportsVision)")

        if engine == .legacy {
            try await runLegacy(files: files, outDir: outDir, refreshLLM: refreshLLM, apiKey: apiKey, policy: policy)
        } else {
            try await runV2(files: files, outDir: outDir, providerMode: providerMode, apiKey: apiKey, policy: policy)
        }
    }

    @MainActor static func runV2(
        files: [URL],
        outDir: URL,
        providerMode: TranslationProviderMode,
        apiKey: String?,
        policy: TranslationPolicy
    ) async throws {
        let fm = AppleFoundationAdjudicator()
        let appleTrans = AppleTranslationProvider(fallbackBackend: fm)
        let onlineTrans: (any V2TextTranslationBackend)? = apiKey.map { ProbeDeepSeekTranslationBackend(apiKey: $0) }
        let onlineConcise: (any V2ConciseRewriteBackend)? = apiKey.map { ProbeDeepSeekConciseBackend(apiKey: $0) }

        let sendingPolicy: PrivacySendingPolicy = {
            switch providerMode {
            case .appleTranslation, .appleFoundation:
                return PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false)
            case .auto, .online:
                if apiKey != nil {
                    return PrivacySendingPolicy(mode: .allowText, sendSurroundingContext: false)
                }
                return PrivacySendingPolicy(mode: .localOnly, sendSurroundingContext: false)
            }
        }()

        let backends = V2PipelineBackends(
            appleTranslation: appleTrans,
            appleFoundationTranslation: fm,
            appleFoundationAdjudication: fm,
            appleFoundationConcise: fm,
            onlineTranslation: onlineTrans,
            onlineAdjudication: nil,
            onlineConcise: onlineConcise,
            offlineFallback: nil
        )

        var reports: [V2CaseReport] = []
        var hardViolations = 0

        for fileURL in files {
            let caseID = fileURL.deletingPathExtension().lastPathComponent
            let im = try loadCGImage(fileURL.path)
            let scale: CGFloat = 2.0
            let canvasSize = CGSize(width: CGFloat(im.width) / scale, height: CGFloat(im.height) / scale)

            let result = try await V2PipelineEngine.run(
                image: im,
                canvasSize: canvasSize,
                policy: policy,
                sendingPolicy: sendingPolicy,
                providerMode: providerMode,
                enableModelAdjudication: true,
                enableElasticCanvas: true,
                backends: backends
            )

            let scene = result.scene
            let assets = result.assets
            let diag = scene.diagnostics
            let units = scene.units

            let inPlaceCount = units.filter { $0.degradation == .inPlace }.count
            let elasticCount = units.filter { $0.degradation == .elasticCanvas }.count
            let lensCount = units.filter { $0.degradation == .lens }.count
            let preserveCount = units.filter { $0.degradation == .preserveOriginal }.count
            let verifiedCount = units.filter(\.verified).count

            let hardSum = diag.proseCallouts
                + diag.tableCallouts
                + diag.crossContainerOverlaps
                + diag.rawLatexLeakage
                + diag.halfErasedParagraphs
                + diag.overlapCount
                + diag.truncationCount
                + diag.lostAtomCount
                + diag.underMinScaleCount
                + diag.obstacleMutationCount
            let colMismatch = (diag.tableDataCols > 0 && diag.tableHeaderCols != diag.tableDataCols) ? 1 : 0
            hardViolations += hardSum + colMismatch

            let covPct = diag.coverageRatio * 100.0
            print(String(
                format: "%-30s units=%2d (in=%2d el=%2d ln=%2d pr=%2d ver=%2d) cov=%5.1f%% callouts=%d/%d cross=%d latex=%d half=%d ovl=%d trunc=%d atom=%d minSc=%d obs=%d rb=%d cols=%d/%d prep=%dms first=%dms tot=%dms [%@]",
                (caseID as NSString).utf8String!,
                units.count, inPlaceCount, elasticCount, lensCount, preserveCount, verifiedCount,
                covPct,
                diag.proseCallouts, diag.tableCallouts,
                diag.crossContainerOverlaps, diag.rawLatexLeakage, diag.halfErasedParagraphs,
                diag.overlapCount, diag.truncationCount, diag.lostAtomCount,
                diag.underMinScaleCount, diag.obstacleMutationCount, diag.residualRollbackCount,
                diag.tableHeaderCols, diag.tableDataCols,
                result.metrics.localPrepMs, result.metrics.firstGroupMs, result.metrics.totalMs,
                result.metrics.providerUsed
            ))

            let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: canvasSize))
            store.injectV2(im, scene: scene, assets: assets)
            store.showOriginal = false

            guard let cg = raster(store, scale: scale),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: outDir.appendingPathComponent("\(caseID)-overlay.png"))

            if let elasticImg = assets.elasticRenderedImage,
               let elasticPng = NSBitmapImageRep(cgImage: elasticImg).representation(using: .png, properties: [:]) {
                try elasticPng.write(to: outDir.appendingPathComponent("\(caseID)-elastic.png"))
            }

            let legacyDoc = scene.toLegacyDocument()
            try legacyDoc.prettyJSON().write(to: outDir.appendingPathComponent("\(caseID)-doc.json"), atomically: true, encoding: .utf8)

            let caseReport = V2CaseReport(
                caseID: caseID,
                engine: "v2",
                providerMode: providerMode.rawValue,
                providerUsed: result.metrics.providerUsed,
                unitCount: units.count,
                inPlaceCount: inPlaceCount,
                elasticCount: elasticCount,
                lensCount: lensCount,
                preserveOriginalCount: preserveCount,
                verifiedCount: verifiedCount,
                elasticCanvasSize: assets.elasticCanvasSize.map { [Double($0.width), Double($0.height)] },
                elasticSeamCount: scene.elasticSeams.count,
                metrics: result.metrics,
                diagnostics: diag
            )
            reports.append(caseReport)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let reportData = try encoder.encode(caseReport)
            try reportData.write(to: outDir.appendingPathComponent("\(caseID)-v2.json"))

            // Case 07: Live Apple Intelligence multimodal photo disambiguation across all 4 quadrants
            if caseID.hasPrefix("case07") {
                let qw = im.width / 2, qh = im.height / 2
                let quads: [(String, CGRect)] = [
                    ("q1-moto-plate", CGRect(x: 0, y: 0, width: qw, height: qh)),
                    ("q2-table-plate", CGRect(x: qw, y: 0, width: qw, height: qh)),
                    ("q3-rocket-stage", CGRect(x: 0, y: qh, width: qw, height: qh)),
                    ("q4-theater-stage", CGRect(x: qw, y: qh, width: qw, height: qh))
                ]
                for (qname, qrect) in quads {
                    guard let crop = im.cropping(to: qrect) else { continue }
                    let labels = SceneClassifier.classify(image: crop)
                    let qSize = CGSize(width: CGFloat(qw) / 2.0, height: CGFloat(qh) / 2.0)
                    let qObs = try await recognizeText(on: crop)
                    let qSegs = await LocalCoordinateSystem.extractWordSegments(from: crop, canvasSize: qSize, observations: qObs)
                    let word = qSegs.map(\.text).joined(separator: " ")
                    let fmAns = await fm.disambiguatePhotoUnit(
                        text: word.isEmpty ? "(none)" : word,
                        image: crop,
                        effectiveTarget: "Chinese (Simplified)",
                        sceneLabels: labels
                    ) ?? "(unavailable)"
                    var line = "  [Case07 \(qname)] word=\(word) sceneLabels=\(labels) -> AppleFM=\(fmAns)"
                    if providerMode == .online, let apiKey, !word.isEmpty {
                        let sys = "Translate selectedText into Simplified Chinese. Output ONLY the Chinese term, no commentary. sceneLabels: \(labels)."
                        let usr = "{\"selectedText\":\"\(word)\",\"sceneLabels\":\(labels)}"
                        let dsAns = (try? await callDeepSeek(system: sys, user: usr, key: apiKey))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "(err)"
                        line += " | DeepSeek=\(dsAns)"
                    }
                    print(line)
                }
            }
        }

        let summaryEnc = JSONEncoder()
        summaryEnc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try summaryEnc.encode(reports).write(to: outDir.appendingPathComponent("v2-summary.json"))

        let totalUnits = reports.reduce(0) { $0 + $1.unitCount }
        let totalVerified = reports.reduce(0) { $0 + $1.verifiedCount }
        let totalTransChars = reports.reduce(0) { $0 + $1.diagnostics.translatedCharCount }
        let totalSourceChars = reports.reduce(0) { $0 + $1.diagnostics.totalTranslatableCharCount }
        let totalCov = totalSourceChars > 0 ? (Double(totalTransChars) / Double(totalSourceChars) * 100.0) : 100.0
        print(String(format: "TOTAL v2: cases=%d units=%d verified=%d coverage=%.1f%% hardViolations=%d",
                     reports.count, totalUnits, totalVerified, totalCov, hardViolations))
    }

    private static func recognizeText(on image: CGImage) async throws -> [VNRecognizedTextObservation] {
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        req.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]
        try VNImageRequestHandler(cgImage: srgb, options: [:]).perform([req])
        return req.results ?? []
    }

    @MainActor static func runLegacy(
        files: [URL],
        outDir: URL,
        refreshLLM: Bool,
        apiKey: String?,
        policy: TranslationPolicy
    ) async throws {
        for fileURL in files {
            let caseID = fileURL.deletingPathExtension().lastPathComponent
            let im = try loadCGImage(fileURL.path)
            let scale: CGFloat = 2.0
            let canvasSize = CGSize(width: CGFloat(im.width) / scale, height: CGFloat(im.height) / scale)

            let cacheURL = outDir.appendingPathComponent("\(caseID)-cache.json")
            var doc: RegionTranslationDocument
            if !refreshLLM, let data = try? Data(contentsOf: cacheURL),
               let cached = try? JSONDecoder().decode(CachedScene.self, from: data) {
                doc = cached.document
            } else {
                doc = try await RegionCaptureService.recognizeLocal(image: im, canvasSize: canvasSize)
                let translatable = doc.blocks.filter { !$0.isCodeIdentifier && !RegionBlockMerger.isPureMathOrNumeric($0.source) }
                if !translatable.isEmpty, let apiKey {
                    let target = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: translatable, policy: policy)
                    let sys = RegionTranslationCodec.compactTextSystemPrompt(policy: policy, effectiveTarget: target)
                    let usr = RegionTranslationCodec.compactTextUserPayload(blocks: translatable)
                    let raw = try await callDeepSeek(system: sys, user: usr, key: apiKey)
                    let updates = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                    for i in doc.blocks.indices {
                        let id = doc.blocks[i].id
                        if let t = updates[id], !t.isEmpty {
                            doc.blocks[i].translation = t
                        }
                    }
                    doc.mode = .textLLM
                }
                if let encoded = try? JSONEncoder().encode(CachedScene(document: doc)) {
                    try? encoded.write(to: cacheURL)
                }
            }

            let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: canvasSize))
            store.inject(im, doc)
            let solved = RegionLayoutSolver.solve(document: doc, canvasSize: canvasSize)
            let callouts = solved.filter(\.useCallout)
            let kept = solved.filter(\.keepOriginalVisual)
            var overlapCount = 0
            for i in callouts.indices {
                for j in callouts.indices where j > i {
                    if let a = callouts[i].calloutFrame, let b = callouts[j].calloutFrame, a.intersects(b) {
                        overlapCount += 1
                    }
                }
            }
            var oobCount = 0
            for c in callouts {
                if let cf = c.calloutFrame {
                    if cf.minX < 0 || cf.minY < 0 || cf.maxX > canvasSize.width || cf.maxY > canvasSize.height {
                        oobCount += 1
                    }
                }
            }
            let reasons = callouts.compactMap(\.degradeReason).joined(separator: ",")
            let unif = doc.bgUniformity.map { String(format: "%.2f", $0) } ?? "nil"
            print(String(format: "%-32s blocks=%2d callouts=%2d kept=%2d overlaps=%d oob=%d bgUnif=%@ reasons=[%@]",
                         (caseID as NSString).utf8String!, doc.blocks.count, callouts.count, kept.count, overlapCount, oobCount, unif, reasons))

            try doc.prettyJSON().write(to: outDir.appendingPathComponent("\(caseID)-doc.json"), atomically: true, encoding: .utf8)
            store.showOriginal = false
            guard let cg = raster(store, scale: scale),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: outDir.appendingPathComponent("\(caseID)-overlay.png"))
        }
    }
}
