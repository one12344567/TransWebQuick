import Foundation
import SpotTransCore

enum TranslationFailure: LocalizedError {
    case missingKey, auth, rateLimit, incomplete, network, localOnly, onDeviceUnavailable
    var errorDescription: String? {
        switch self {
        case .missingKey: return L("在线增强尚未配置，仍可使用离线词典。")
        case .auth: return L("密钥或账户验证失败，请检查设置。")
        case .rateLimit: return L("服务暂时限流，请稍后重试。")
        case .incomplete: return L("回答未完整返回。请稍后手动重试。")
        case .network: return L("连接暂不可用，请稍后重试。")
        case .localOnly: return L("当前为「仅本机」模式，未发送网络请求。")
        case .onDeviceUnavailable: return L("端侧模型暂时无法翻译当前内容，可缩短选区或切换翻译引擎重试。")
        }
    }
}

struct Translator {
    /// First-pass translation: returns ONLY the full translation (preserving blank lines across paragraphs).
    /// Respects `PrivacySendingPolicy` and supports per-paragraph-ID batched streaming for oversized selections.
    static func run(
        _ rawContext: CapturedContext,
        detail: Bool,
        policy: TranslationPolicy,
        sendingPolicy: PrivacySendingPolicy = ServicePreferences.sendingPolicy,
        providerMode: TranslationProviderMode = ServicePreferences.translationProviderMode,
        sessionID: UUID = UUID(),
        onText: @escaping @Sendable (String) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws {
        let effectiveContext = sendingPolicy.canSendContext ? rawContext : rawContext.strippingContext()
        let systemPrompt = detail ? policy.explanationPrompt(detail: true) : policy.translationOnlyPrompt
        let localPayload = buildUserPayload(
            effectiveContext,
            detail: detail,
            includeContext: sendingPolicy.canSendContext,
            includeSceneLabels: sendingPolicy.canSendSceneLabels
        )
        let effectiveTarget = policy.targetLanguage

        // Strictly respect user's Translation Engine selection (never sneakily bill online API
        // when Apple Intelligence, Apple Offline Translation, or Auto (Apple First) can handle it on-device).
        let preferOnDevice: Bool = {
            if !sendingPolicy.canSendText { return true }
            switch providerMode {
            case .appleFoundation, .appleTranslation:
                return true
            case .auto:
                return AppleFoundationModelSession.isAvailable
            case .online:
                return false
            }
        }()

        if preferOnDevice {
            if providerMode == .appleTranslation && !detail {
                if let translated = try? await AppleTranslationProvider().translateText(
                    effectiveContext.selection,
                    effectiveTarget: effectiveTarget
                ), !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await onText(translated)
                    return
                }
            }
            if let onDeviceText = try await runAppleFoundationSelection(
                effectiveContext,
                detail: detail,
                policy: policy,
                includeContext: sendingPolicy.canSendContext,
                onText: onText
            ) {
                await onText(onDeviceText)
                return
            }
            if !detail {
                if let translated = try? await AppleTranslationProvider().translateText(
                    effectiveContext.selection,
                    effectiveTarget: effectiveTarget
                ), !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await onText(translated)
                    return
                }
            }
            if !sendingPolicy.canSendText {
                throw TranslationFailure.localOnly
            }
            // Explicit on-device mode must NOT silently fall back to paid online APIs
            if providerMode == .appleFoundation || providerMode == .appleTranslation {
                throw TranslationFailure.onDeviceUnavailable
            }
        }

        guard let key = Credentials.load(), !key.isEmpty else {
            if let onDeviceText = try await runAppleFoundationSelection(
                effectiveContext,
                detail: detail,
                policy: policy,
                includeContext: sendingPolicy.canSendContext,
                onText: onText
            ) {
                await onText(onDeviceText)
                return
            }
            throw TranslationFailure.missingKey
        }

        // If oversized or explicitly multi-batch, stream per-paragraph-ID in ordered batches.
        if effectiveContext.isOversized || effectiveContext.paragraphBatches.count > 4 {
            try await runBatchedParagraphs(
                effectiveContext,
                policy: policy,
                sendingPolicy: sendingPolicy,
                key: key,
                sessionID: sessionID,
                onText: onText,
                onRecord: onRecord
            )
            return
        }

        try await streamSingleRequest(
            systemPrompt: systemPrompt,
            userPayload: localPayload,
            maxTokens: detail ? 900 : 1200,
            detail: detail,
            key: key,
            sessionID: sessionID,
            onText: onText,
            onRecord: onRecord
        )
    }

    /// On-demand explanation for an already-translated selection.
    static func explain(
        _ rawContext: CapturedContext,
        detail: Bool,
        policy: TranslationPolicy,
        sendingPolicy: PrivacySendingPolicy = ServicePreferences.sendingPolicy,
        providerMode: TranslationProviderMode = ServicePreferences.translationProviderMode,
        sessionID: UUID = UUID(),
        onText: @escaping @Sendable (String) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws {
        let effectiveContext = sendingPolicy.canSendContext ? rawContext : rawContext.strippingContext()
        let user = buildUserPayload(
            effectiveContext,
            detail: detail,
            includeContext: sendingPolicy.canSendContext,
            includeSceneLabels: sendingPolicy.canSendSceneLabels
        )
        let prompt = policy.explanationPrompt(detail: detail)

        let preferOnDevice = !sendingPolicy.canSendText
            || providerMode == .appleFoundation
            || providerMode == .appleTranslation
            || (providerMode == .auto && AppleFoundationModelSession.isAvailable)

        if preferOnDevice {
            if let onDeviceText = try await runAppleFoundationExplain(
                effectiveContext,
                detail: detail,
                policy: policy,
                includeContext: sendingPolicy.canSendContext,
                onText: onText
            ) {
                await onText(onDeviceText)
                return
            }
            if !sendingPolicy.canSendText {
                throw TranslationFailure.localOnly
            }
            if providerMode == .appleFoundation || providerMode == .appleTranslation {
                throw TranslationFailure.onDeviceUnavailable
            }
        }

        guard sendingPolicy.canSendText, let key = Credentials.load(), !key.isEmpty else {
            if let onDeviceText = try await runAppleFoundationExplain(
                effectiveContext,
                detail: detail,
                policy: policy,
                includeContext: sendingPolicy.canSendContext,
                onText: onText
            ) {
                await onText(onDeviceText)
                return
            }
            throw sendingPolicy.canSendText ? TranslationFailure.missingKey : TranslationFailure.localOnly
        }

        try await streamSingleRequest(
            systemPrompt: prompt,
            userPayload: user,
            maxTokens: detail ? 900 : 500,
            detail: detail,
            key: key,
            sessionID: sessionID,
            onText: onText,
            onRecord: onRecord
        )
    }

    private static func runAppleFoundationSelection(
        _ context: CapturedContext,
        detail: Bool,
        policy: TranslationPolicy,
        includeContext: Bool,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> String? {
        guard AppleFoundationModelSession.isAvailable else { return nil }
        if detail {
            return try await runAppleFoundationExplain(
                context,
                detail: true,
                policy: policy,
                includeContext: includeContext,
                onText: onText
            )
        }
        let target = policy.targetLanguage
        let lower = target.lowercased()
        let isZh = lower.contains("chinese") || lower.contains("中文") || lower.contains("zh")
        let isTrad = lower.contains("traditional") || lower.contains("繁") || lower.contains("zh-hant")

        let instructions: String
        if isZh {
            let zhName = isTrad ? "繁體中文" : "简体中文"
            instructions = "你是专业翻译助手。将用户选中的文字准确翻译成自然流畅的\(zhName)。保留代码标识符、命令行参数、文件路径和专有名词不翻。如果提供了上下文，仅用于消除歧义，不要翻译上下文。只输出选中文字的\(zhName)译文，不要解释。"
        } else {
            instructions = "You are a professional translator. Translate the selected text into natural \(target). Keep code identifiers, CLI flags, file paths, and proper names verbatim. If context is provided, use it only to disambiguate — never translate the context. Output ONLY the translation."
        }

        let trimmedSelection = context.selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: String
        if includeContext {
            let before = String(context.beforeContext.suffix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
            let after = String(context.afterContext.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty || !after.isEmpty {
                payload = "Context: \(before) [[\(trimmedSelection)]] \(after)\nTranslate ONLY: \(trimmedSelection)"
            } else {
                payload = trimmedSelection
            }
        } else {
            payload = trimmedSelection
        }

        let apple = AppleFoundationModelSession()
        do {
            if case .completed(let text) = try await apple.translate(prompt: instructions, userPayload: payload, onSnapshot: onText) {
                let clean = AppleFoundationAdjudicator.sanitizeTranslationCandidate(text, source: trimmedSelection)
                guard !clean.isEmpty,
                      !AppleFoundationAdjudicator.isLikelyUntranslatedEcho(source: trimmedSelection, candidate: clean, effectiveTarget: target),
                      !AppleFoundationAdjudicator.isLikelyModelRefusal(clean) else {
                    return nil
                }
                return clean
            }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private static func runAppleFoundationExplain(
        _ context: CapturedContext,
        detail: Bool,
        policy: TranslationPolicy,
        includeContext: Bool,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> String? {
        guard AppleFoundationModelSession.isAvailable else { return nil }
        let expLang = policy.explanationLanguage
        let isZh = expLang.lowercased().contains("chinese") || expLang.contains("中文") || expLang.lowercased().contains("zh")
        let instructions: String
        if isZh {
            instructions = detail
                ? "请用简体中文清晰解释用户选中的文字的含义、用法、语境或技术概念，并给出简短例句或辨析（不超过200字）。"
                : "请用简体中文简明解释用户选中的文字的含义、用法或技术概念（1到3句话）。"
        } else {
            instructions = detail
                ? "Explain the meaning, usage, nuance, or technical concept of the selected text in \(expLang) with brief examples (under 200 words)."
                : "Briefly explain the meaning, usage, or technical concept of the selected text in \(expLang) in 1 to 3 sentences."
        }
        let trimmedSelection = context.selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: String
        if includeContext {
            let snippet = String(context.context.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
            payload = snippet.isEmpty || snippet == trimmedSelection
                ? trimmedSelection
                : "Selected: \(trimmedSelection)\nContext: \(snippet)"
        } else {
            payload = trimmedSelection
        }

        let apple = AppleFoundationModelSession()
        do {
            if case .completed(let text) = try await apple.translate(prompt: instructions, userPayload: payload, onSnapshot: onText) {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private static func buildUserPayload(
        _ context: CapturedContext,
        detail: Bool,
        includeContext: Bool,
        includeSceneLabels: Bool
    ) -> String {
        var payload: [String: Any] = [
            "selectedText": context.selection,
            "mode": detail ? "detail" : "brief"
        ]
        if includeContext {
            payload["before"] = context.beforeContext
            payload["after"] = context.afterContext
            payload["sources"] = [["kind": "paragraph", "text": context.context]]
            payload["contextStatus"] = context.limited ? "limited" : "complete"
        } else {
            payload["contextStatus"] = "disabled"
        }
        if includeSceneLabels && !context.sceneLabels.isEmpty {
            payload["sceneLabels"] = context.sceneLabels
        }
        return String(data: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }

    private static func runBatchedParagraphs(
        _ context: CapturedContext,
        policy: TranslationPolicy,
        sendingPolicy: PrivacySendingPolicy,
        key: String,
        sessionID: UUID,
        onText: @escaping @Sendable (String) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws {
        actor BatchTranslationState {
            var translatedByID: [String: String] = [:]
            var chunkUsage: UsageRecord?

            func merge(
                _ parsed: [String: String],
                allowedIDs: Set<String>,
                batchIDs: [String]
            ) -> String? {
                var changed = false
                for (k, v) in parsed where allowedIDs.contains(k) && !v.isEmpty {
                    if translatedByID[k] != v {
                        translatedByID[k] = v
                        changed = true
                    }
                }
                guard changed else { return nil }
                return renderOrdered(batchIDs: batchIDs)
            }

            func renderOrdered(batchIDs: [String]) -> String {
                batchIDs.compactMap { id in
                    guard let val = translatedByID[id], !val.isEmpty else { return nil }
                    return val
                }.joined(separator: "\n\n")
            }

            func setChunkUsage(_ rec: UsageRecord) {
                chunkUsage = rec
            }

            func takeChunkUsage() -> UsageRecord? {
                let rec = chunkUsage
                chunkUsage = nil
                return rec
            }
        }

        let batches = context.paragraphBatches
        let batchIDs = batches.map(\.id)
        let chunkSize = 4
        let batchState = BatchTranslationState()
        var totalInput = 0
        var totalOutput = 0
        var totalTokens = 0
        var hasAnyUsage = false

        var idx = 0
        while idx < batches.count {
            try Task.checkCancellation()
            let end = min(batches.count, idx + chunkSize)
            let slice = Array(batches[idx..<end])
            let sliceIDs = Set(slice.map(\.id))
            let payload = slice.map { "\($0.id)|\($0.text.replacingOccurrences(of: "\n", with: " "))" }.joined(separator: "\n")

            try await streamSingleRequest(
                systemPrompt: policy.batchedParagraphPrompt,
                userPayload: payload,
                maxTokens: min(3200, max(600, slice.count * 450)),
                detail: false,
                key: key,
                sessionID: sessionID,
                onText: { accumulated in
                    let parsed = RegionTranslationCodec.parseCompactUpdates(from: accumulated, isFinal: false)
                    if let rendered = await batchState.merge(parsed, allowedIDs: sliceIDs, batchIDs: batchIDs),
                       !rendered.isEmpty {
                        await onText(rendered)
                    }
                },
                onRecord: { rec in await batchState.setChunkUsage(rec) }
            )
            if let u = await batchState.takeChunkUsage()?.usage {
                hasAnyUsage = true
                totalInput += u.input
                totalOutput += u.output
                totalTokens += u.total
            }
            idx = end
        }

        let finalRendered = await batchState.renderOrdered(batchIDs: batchIDs)
        if !finalRendered.isEmpty {
            await onText(finalRendered)
        }
        var aggRecord = UsageRecord(provider: ServicePreferences.provider.rawValue, model: ServicePreferences.model, detail: false)
        aggRecord.status = "completed"
        if hasAnyUsage {
            aggRecord.usage = TokenUsage(input: totalInput, output: totalOutput, total: totalTokens)
        }
        await onRecord(aggRecord)
    }

    private static func streamSingleRequest(
        systemPrompt: String,
        userPayload: String,
        maxTokens: Int,
        detail: Bool,
        key: String,
        sessionID: UUID,
        onText: @escaping @Sendable (String) async -> Void,
        onRecord: @escaping @Sendable (UsageRecord) async -> Void
    ) async throws {
        guard let endpoint = ServiceEndpoint.completionURL(ServicePreferences.baseURL) else { throw TranslationFailure.network }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let model = ServicePreferences.model
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPayload]
            ]
        ]
        if endpoint.host == "api.deepseek.com" { body["thinking"] = ["type": "disabled"] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoServiceRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        try Task.checkCancellation()
        var record = UsageRecord(provider: ServicePreferences.provider.rawValue, model: model, detail: detail)
        await UsageHistory.shared.save(record)
        let reqStart = Date()
        var recordedFirstFrame = false

        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw TranslationFailure.network }
            guard http.statusCode == 200 else {
                throw http.statusCode == 401 || http.statusCode == 403 ? TranslationFailure.auth : http.statusCode == 429 ? TranslationFailure.rateLimit : TranslationFailure.network
            }
            let text: String
            do {
                text = try await withTaskCancellationHandler {
                    try await CompletionStream.read(bytes, usage: &record.usage, onText: { partial in
                        if !recordedFirstFrame && !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            recordedFirstFrame = true
                            await StageDiagnostics.shared.record(StageLatencyEntry(
                                sessionID: sessionID,
                                kind: "lookup",
                                stage: "onlineFirst",
                                elapsedMs: Int(Date().timeIntervalSince(reqStart) * 1000)
                            ))
                        }
                        await onText(partial)
                    })
                } onCancel: {
                    session.invalidateAndCancel()
                }
            } catch CompletionStream.Failure.incomplete {
                throw TranslationFailure.incomplete
            }
            try Task.checkCancellation()
            await onText(text)
            try Task.checkCancellation()
            record.status = "completed"
            await UsageHistory.shared.save(record)
            await onRecord(record)
        } catch {
            record.status = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled ? "cancelled" : "failed"
            await UsageHistory.shared.save(record)
            await onRecord(record)
            throw error
        }
    }
}
