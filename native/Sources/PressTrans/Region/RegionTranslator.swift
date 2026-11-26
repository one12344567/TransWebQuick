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

/// Streams region block translations via Text LLM (zero image tokens) or Multimodal VLM.
struct RegionTranslator {
    static func translateBlocks(
        _ blocks: [LayoutTextBlock],
        policy: TranslationPolicy,
        onPartial: @escaping @Sendable ([String: String]) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws -> [String: String] {
        let model = ServicePreferences.model
        let messages: [[String: Any]] = [
            ["role": "system", "content": RegionTranslationCodec.textSystemPrompt(policy: policy)],
            ["role": "user", "content": RegionTranslationCodec.textUserPayload(blocks: blocks)]
        ]
        let tracker = PartialTracker<[String: String]>()
        let dynamicMaxTokens = min(4096, max(1800, blocks.count * 120 + 600))
        let raw = try await streamCompletion(
            model: model,
            messages: messages,
            maxTokens: dynamicMaxTokens,
            isVision: false,
            onText: { accumulated in
                let parsed = RegionTranslationCodec.parseTextUpdates(from: accumulated)
                if !parsed.isEmpty, await tracker.acceptIfChanged(parsed) {
                    await onPartial(parsed)
                }
            },
            onRecord: onRecord
        )
        let final = RegionTranslationCodec.parseTextUpdates(from: raw)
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
