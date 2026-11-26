import CoreGraphics
import Foundation
import PressTransCore

enum RegionTranslationError: LocalizedError {
    case missingKey
    case auth
    case rateLimit
    case visionUnsupported
    case incomplete
    case emptyResult
    case network
    case imageEncodingFailed

    var errorDescription: String? {
        switch self {
        case .missingKey:
            L("在线增强尚未配置，请先配置 API Key。")
        case .auth:
            L("密钥或账户验证失败，请检查设置。")
        case .rateLimit:
            L("服务暂时限流，请稍后重试。")
        case .visionUnsupported:
            L("当前模型不支持图片输入，请在服务设置中指定支持视觉的多模态模型。")
        case .incomplete:
            L("回答未完整返回。请稍后手动重试。")
        case .emptyResult:
            L("模型未返回有效的排版译文，请重试。")
        case .network:
            L("连接暂不可用，请稍后重试。")
        case .imageEncodingFailed:
            L("截图编码失败，请重新框选。")
        }
    }
}

private actor PartialTracker<Value: Equatable & Sendable> {
    private var last: Value?
    func acceptIfChanged(_ value: Value) -> Bool {
        guard last != value else { return false }
        last = value
        return true
    }
}

private actor PartialMergeActor {
    private var merged: [String: String] = [:]

    func merge(_ updates: [String: String]) -> [String: String]? {
        var changed = false
        for (k, v) in updates where !v.isEmpty {
            if merged[k] != v {
                merged[k] = v
                changed = true
            }
        }
        return changed ? merged : nil
    }

    func snapshot() -> [String: String] { merged }
}

/// Streams region block translations via Text LLM (zero image tokens) or Multimodal VLM.
struct RegionTranslator {
    static func translateBlocks(
        _ blocks: [LayoutTextBlock],
        policy: TranslationPolicy,
        onPartial: @escaping @Sendable ([String: String]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> [String: String] {
        let effectiveTarget = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: blocks, policy: policy)
        var cachedMap: [String: String] = [:]
        var uncached: [LayoutTextBlock] = []
        uncached.reserveCapacity(blocks.count)

        for block in blocks {
            let key = RegionTranslationCache.CacheKey(
                source: block.styledSource ?? block.source,
                effectiveTargetLanguage: effectiveTarget,
                concise: block.concise
            )
            if let hit = await RegionTranslationCache.shared.get(key) {
                cachedMap[block.id] = hit
            } else {
                uncached.append(block)
            }
        }

        if !cachedMap.isEmpty {
            await onPartial(cachedMap)
        }
        if uncached.isEmpty {
            return cachedMap
        }

        let model = ServicePreferences.model
        let systemPrompt = RegionTranslationCodec.compactTextSystemPrompt(policy: policy, effectiveTarget: effectiveTarget)
        let merger = PartialMergeActor()
        if !cachedMap.isEmpty {
            _ = await merger.merge(cachedMap)
        }

        let chunks: [[LayoutTextBlock]]
        if uncached.count > 20 {
            let mid = (uncached.count + 1) / 2
            chunks = [Array(uncached[..<mid]), Array(uncached[mid...])]
        } else {
            chunks = [uncached]
        }

        if chunks.count == 1 {
            let chunkMap = try await streamCompactChunk(
                chunks[0],
                model: model,
                systemPrompt: systemPrompt,
                onPartial: { partial in
                    if let snap = await merger.merge(partial) {
                        await onPartial(snap)
                    }
                },
                onRecord: onRecord
            )
            _ = await merger.merge(chunkMap)
        } else {
            try await withThrowingTaskGroup(of: [String: String].self) { group in
                for chunk in chunks {
                    group.addTask {
                        try await streamCompactChunk(
                            chunk,
                            model: model,
                            systemPrompt: systemPrompt,
                            onPartial: { partial in
                                if let snap = await merger.merge(partial) {
                                    await onPartial(snap)
                                }
                            },
                            onRecord: onRecord
                        )
                    }
                }
                for try await chunkMap in group {
                    _ = await merger.merge(chunkMap)
                }
            }
        }

        let finalMap = await merger.snapshot()
        guard !finalMap.isEmpty else { throw RegionTranslationError.emptyResult }

        for block in uncached {
            if let translated = finalMap[block.id], !translated.isEmpty {
                let key = RegionTranslationCache.CacheKey(
                    source: block.styledSource ?? block.source,
                    effectiveTargetLanguage: effectiveTarget,
                    concise: block.concise
                )
                await RegionTranslationCache.shared.set(translated, for: key)
            }
        }
        return finalMap
    }

    private static func streamCompactChunk(
        _ chunk: [LayoutTextBlock],
        model: String,
        systemPrompt: String,
        onPartial: @escaping @Sendable ([String: String]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> [String: String] {
        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": RegionTranslationCodec.compactTextUserPayload(blocks: chunk)]
        ]
        let tracker = PartialTracker<[String: String]>()
        let dynamicMaxTokens = min(4096, max(1024, chunk.count * 70 + 300))
        let raw = try await streamCompletion(
            model: model,
            messages: messages,
            maxTokens: dynamicMaxTokens,
            isVision: false,
            onText: { accumulated in
                let parsed = RegionTranslationCodec.parseCompactUpdates(from: accumulated, isFinal: false)
                if !parsed.isEmpty, await tracker.acceptIfChanged(parsed) {
                    await onPartial(parsed)
                }
            },
            onRecord: onRecord
        )
        return RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
    }

    static func refineMathBlocks(
        image: CGImage,
        blocks: [LayoutTextBlock],
        effectiveTarget: String,
        onUpdate: @escaping @Sendable ([String: String]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async {
        // Skip doomed vision calls on text-only DeepSeek endpoint unless a separate vision model is configured.
        let visionModel = ServicePreferences.effectiveVisionModel
        guard !blocks.isEmpty,
              (!ServicePreferences.regionVisionModel.isEmpty || ServicePreferences.provider != .deepseek) else {
            return
        }

        let targets = Array(blocks.prefix(4))
        let systemPrompt = RegionTranslationCodec.mathMicroCropSystemPrompt(effectiveTarget: effectiveTarget)
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW > 10, imgH > 10 else { return }

        await withTaskGroup(of: Void.self) { group in
            for block in targets {
                group.addTask {
                    let pad: CGFloat = 10
                    let x = max(0, CGFloat(block.box.x) / 1000.0 * imgW - pad)
                    let y = max(0, CGFloat(block.box.y) / 1000.0 * imgH - pad)
                    let r = min(imgW, CGFloat(block.box.right) / 1000.0 * imgW + pad)
                    let b = min(imgH, CGFloat(block.box.bottom) / 1000.0 * imgH + pad)
                    let cropRect = CGRect(x: x, y: y, width: max(8, r - x), height: max(8, b - y)).integral
                    guard let cropped = image.cropping(to: cropRect),
                          let dataURL = RegionCaptureService.encodeJPEGDataURL(cropped, maxDimension: 512, quality: 0.88) else {
                        return
                    }
                    let messages: [[String: Any]] = [
                        ["role": "system", "content": systemPrompt],
                        [
                            "role": "user",
                            "content": [
                                ["type": "text", "text": "ID: \(block.id)\nOCR hint: \(block.source)"],
                                ["type": "image_url", "image_url": ["url": dataURL]]
                            ]
                        ]
                    ]
                    guard let raw = try? await streamCompletion(
                        model: visionModel,
                        messages: messages,
                        maxTokens: 320,
                        isVision: true,
                        onText: { _ in },
                        onRecord: onRecord
                    ) else { return }
                    let parsed = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                    if !parsed.isEmpty {
                        await onUpdate(parsed)
                    }
                }
            }
        }
    }

    static func translateSoMImage(
        _ image: CGImage,
        blocks: [LayoutTextBlock],
        policy: TranslationPolicy,
        onPartial: @escaping @Sendable ([String: RegionTranslationCodec.BlockUpdate]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> [String: RegionTranslationCodec.BlockUpdate] {
        let annotated = RegionSoMRenderer.annotate(image: image, blocks: blocks) ?? image
        guard let dataURL = RegionCaptureService.encodeJPEGDataURL(annotated, maxDimension: 1536, quality: 0.85) else {
            throw RegionTranslationError.imageEncodingFailed
        }
        let model = ServicePreferences.effectiveVisionModel
        let payload = RegionTranslationCodec.somVisionUserPayload(blocks: blocks)
        let messages: [[String: Any]] = [
            ["role": "system", "content": RegionTranslationCodec.somVisionSystemPrompt(policy: policy)],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": "Annotated SoM blocks JSON:\n\(payload)\nOutput NDJSON only."],
                    ["type": "image_url", "image_url": ["url": dataURL]]
                ]
            ]
        ]
        let tracker = PartialTracker<[String: RegionTranslationCodec.BlockUpdate]>()
        let dynamicMaxTokens = min(4096, max(2048, blocks.count * 130 + 700))
        let raw = try await streamCompletion(
            model: model,
            messages: messages,
            maxTokens: dynamicMaxTokens,
            isVision: true,
            onText: { accumulated in
                let parsed = RegionTranslationCodec.parseSoMUpdates(from: accumulated)
                if !parsed.isEmpty, await tracker.acceptIfChanged(parsed) {
                    await onPartial(parsed)
                }
            },
            onRecord: onRecord
        )
        let final = RegionTranslationCodec.parseSoMUpdates(from: raw)
        guard !final.isEmpty else { throw RegionTranslationError.emptyResult }
        return final
    }

    static func translateImage(
        _ image: CGImage,
        policy: TranslationPolicy,
        onPartial: @escaping @Sendable ([LayoutTextBlock]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> [LayoutTextBlock] {
        guard let dataURL = RegionCaptureService.encodeJPEGDataURL(image) else {
            throw RegionTranslationError.imageEncodingFailed
        }
        let model = ServicePreferences.effectiveVisionModel
        let messages: [[String: Any]] = [
            ["role": "system", "content": RegionTranslationCodec.visionSystemPrompt(policy: policy)],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": "Image size: \(image.width)x\(image.height). Normalize all bbox [x1, y1, x2, y2] coordinates to 0..1000 across the full width and full height of this image. Output NDJSON only."],
                    ["type": "image_url", "image_url": ["url": dataURL]]
                ]
            ]
        ]
        let tracker = PartialTracker<[LayoutTextBlock]>()
        let raw = try await streamCompletion(
            model: model,
            messages: messages,
            maxTokens: 3072,
            isVision: true,
            onText: { accumulated in
                let parsed = RegionTranslationCodec.parseVisionBlocks(from: accumulated)
                if !parsed.isEmpty, await tracker.acceptIfChanged(parsed) {
                    await onPartial(parsed)
                }
            },
            onRecord: onRecord
        )
        let final = RegionTranslationCodec.parseVisionBlocks(from: raw)
        guard !final.isEmpty else { throw RegionTranslationError.emptyResult }
        return final
    }

    private static func streamCompletion(
        model: String,
        messages: [[String: Any]],
        maxTokens: Int,
        isVision: Bool,
        onText: @escaping @Sendable (String) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> String {
        guard let key = Credentials.load(), !key.isEmpty else { throw RegionTranslationError.missingKey }
        guard let endpoint = ServiceEndpoint.completionURL(ServicePreferences.baseURL) else {
            throw RegionTranslationError.network
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": maxTokens,
            "temperature": 0.0,
            "messages": messages
        ]
        if endpoint.host == "api.deepseek.com" {
            body["thinking"] = ["type": "disabled"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoServiceRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        try Task.checkCancellation()
        var record = UsageRecord(provider: ServicePreferences.provider.rawValue, model: model, detail: isVision)
        await UsageHistory.shared.save(record)

        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw RegionTranslationError.network }
            guard http.statusCode == 200 else {
                if http.statusCode == 401 || http.statusCode == 403 { throw RegionTranslationError.auth }
                if http.statusCode == 429 { throw RegionTranslationError.rateLimit }
                if isVision && (http.statusCode == 400 || http.statusCode == 422) {
                    throw RegionTranslationError.visionUnsupported
                }
                throw RegionTranslationError.network
            }

            let text: String
            do {
                text = try await withTaskCancellationHandler {
                    try await CompletionStream.read(bytes, usage: &record.usage, onText: onText)
                } onCancel: {
                    session.invalidateAndCancel()
                }
            } catch CompletionStream.Failure.incomplete {
                throw RegionTranslationError.incomplete
            }

            try Task.checkCancellation()
            record.status = "completed"
            await UsageHistory.shared.save(record)
            await onRecord(record)
            return text
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            record.status = cancelled ? "cancelled" : "failed"
            await UsageHistory.shared.save(record)
            await onRecord(record)
            throw error
        }
    }
}
