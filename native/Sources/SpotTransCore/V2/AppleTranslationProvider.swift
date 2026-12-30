import CoreGraphics
import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif
#if canImport(Translation)
import Translation
#endif

public enum AppleTranslationProviderError: Error, Sendable, Equatable {
    case unsupportedOS
    case languagePackNotInstalled
    case sessionNotReady
    case emptyTranslation
}

/// On-device Apple `Translation` framework provider for Layout Engine v2.
/// Never triggers interactive download UI in background/headless paths: checks
/// `LanguageAvailability().status(from:to:) == .installed` and `session.isReady` first.
public struct AppleTranslationProvider: V2TextTranslationBackend, Sendable {
    public let fallbackBackend: (any V2TextTranslationBackend)?

    public init(fallbackBackend: (any V2TextTranslationBackend)? = nil) {
        self.fallbackBackend = fallbackBackend
    }

    // MARK: - Language Mapping & Availability

    public static func targetLanguage(for effectiveTarget: String) -> Locale.Language {
        let lower = effectiveTarget.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("traditional") || lower.contains("繁") || lower.contains("zh-hant") {
            return Locale.Language(identifier: "zh-Hant")
        }
        if lower.contains("chinese") || lower.contains("中文") || lower.contains("zh-hans") || lower == "zh" {
            return Locale.Language(identifier: "zh-Hans")
        }
        if lower.contains("english") || lower == "en" || lower.contains("英语") {
            return Locale.Language(identifier: "en")
        }
        if lower.contains("japanese") || lower == "ja" || lower.contains("日语") {
            return Locale.Language(identifier: "ja")
        }
        if lower.contains("korean") || lower == "ko" || lower.contains("韩语") {
            return Locale.Language(identifier: "ko")
        }
        if lower.contains("french") || lower == "fr" || lower.contains("法语") {
            return Locale.Language(identifier: "fr")
        }
        if lower.contains("german") || lower == "de" || lower.contains("德语") {
            return Locale.Language(identifier: "de")
        }
        if lower.contains("spanish") || lower == "es" || lower.contains("西班牙语") {
            return Locale.Language(identifier: "es")
        }
        return Locale.Language(identifier: "zh-Hans")
    }

    public static func inferSourceLanguage(for text: String, avoiding target: Locale.Language) -> Locale.Language {
        let stripped = stripPlaceholders(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else {
            return isChinese(target) ? Locale.Language(identifier: "en") : Locale.Language(identifier: "zh-Hans")
        }

        // Script heuristics first for short tokens (more reliable than NLLanguageRecognizer on 1-3 words)
        var cjkCount = 0
        var kanaCount = 0
        var hangulCount = 0
        var latinCount = 0
        for scalar in stripped.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) {
                kanaCount += 1
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) {
                hangulCount += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                cjkCount += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || (0x00C0...0x024F).contains(v) {
                latinCount += 1
            }
        }

        if kanaCount > 0 { return Locale.Language(identifier: "ja") }
        if hangulCount > 0 { return Locale.Language(identifier: "ko") }
        if cjkCount > 0 && cjkCount >= latinCount {
            return Locale.Language(identifier: "zh-Hans")
        }

        #if canImport(NaturalLanguage)
        if stripped.count >= 16 {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(stripped)
            if let dom = recognizer.dominantLanguage, dom != .undetermined {
                let candidate = Locale.Language(identifier: dom.rawValue)
                if candidate.languageCode != target.languageCode {
                    return candidate
                }
            }
        }
        #endif

        if latinCount > 0 {
            return Locale.Language(identifier: "en")
        }
        return isChinese(target) ? Locale.Language(identifier: "en") : Locale.Language(identifier: "zh-Hans")
    }

    public func isAvailableForPair(source: Locale.Language, target: Locale.Language) async -> Bool {
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            let availability = LanguageAvailability()
            let status = await availability.status(from: source, to: target)
            return status == .installed
        }
        #endif
        return false
    }

    public func isAvailable(forSourceText text: String, effectiveTarget: String) async -> Bool {
        let target = Self.targetLanguage(for: effectiveTarget)
        let source = Self.inferSourceLanguage(for: text, avoiding: target)
        return await isAvailableForPair(source: source, target: target)
    }

    // MARK: - Single-Text Translation API (Direct & Testable)

    public func translateText(
        _ text: String,
        sourceLanguage: Locale.Language? = nil,
        effectiveTarget: String = "Chinese (Simplified)",
        atoms: [Atom] = []
    ) async throws -> String {
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            let target = Self.targetLanguage(for: effectiveTarget)
            let source = sourceLanguage ?? Self.inferSourceLanguage(for: text, avoiding: target)
            guard source.minimalIdentifier != target.minimalIdentifier else {
                return text
            }
            let availability = LanguageAvailability()
            let status = await availability.status(from: source, to: target)
            guard status == .installed else {
                throw AppleTranslationProviderError.languagePackNotInstalled
            }

            let session = TranslationSession(installedSource: source, target: target)
            guard await session.isReady else {
                throw AppleTranslationProviderError.sessionNotReady
            }
            return try await translateSingleWithSession(
                text: text,
                atoms: atoms,
                session: session,
                policy: TranslationPolicy(targetLanguage: effectiveTarget),
                effectiveTarget: effectiveTarget,
                sceneLabels: [],
                image: nil
            )
        }
        #endif
        throw AppleTranslationProviderError.unsupportedOS
    }

    // MARK: - V2TextTranslationBackend

    public func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        #if canImport(Translation)
        if #available(macOS 26.0, *) {
            try Task.checkCancellation()
            let target = Self.targetLanguage(for: effectiveTarget)
            let availability = LanguageAvailability()

            // Group units preserving order
            var groupOrder: [String] = []
            var unitsByGroup: [String: [LayoutUnit]] = [:]
            for u in units {
                if unitsByGroup[u.groupID] == nil {
                    groupOrder.append(u.groupID)
                }
                unitsByGroup[u.groupID, default: []].append(u)
            }

            struct PendingUnitTask: Sendable {
                let groupID: String
                let unit: LayoutUnit
                let sourceLang: Locale.Language
                let cacheKey: String
            }

            var immediateByGroup: [String: [String: String]] = [:]
            var pendingTasks: [PendingUnitTask] = []
            var uniquePairs: [String: Locale.Language] = [:]

            for gid in groupOrder {
                guard let groupUnits = unitsByGroup[gid] else { continue }
                for unit in groupUnits {
                    if unit.isStandaloneFormulaOrCode || unit.degradation == .preserveOriginal {
                        continue
                    }
                    let src = unit.source.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !src.isEmpty else { continue }

                    if Self.shouldPreserveUntranslatedToken(src) || Self.isAlreadyInTargetLanguage(src, target: target) {
                        immediateByGroup[gid, default: [:]][unit.id] = unit.source
                        continue
                    }

                    let sourceLang = Self.inferSourceLanguage(for: src, avoiding: target)
                    let cacheKey = "\(sourceLang.minimalIdentifier)->\(target.minimalIdentifier)"
                    uniquePairs[cacheKey] = sourceLang
                    pendingTasks.append(PendingUnitTask(
                        groupID: gid,
                        unit: unit,
                        sourceLang: sourceLang,
                        cacheKey: cacheKey
                    ))
                }
            }

            // Pre-check LanguageAvailability & warm TranslationSession once per unique language pair
            var sessionCache: [String: SendableTranslationSession] = [:]
            for (cacheKey, sourceLang) in uniquePairs {
                try Task.checkCancellation()
                let status = await availability.status(from: sourceLang, to: target)
                guard status == .installed else { continue }
                let created = TranslationSession(installedSource: sourceLang, target: target)
                guard await created.isReady else { continue }
                sessionCache[cacheKey] = SendableTranslationSession(created)
            }

            if !pendingTasks.isEmpty && sessionCache.isEmpty {
                throw AppleTranslationProviderError.languagePackNotInstalled
            }

            let activeTasks = pendingTasks.filter { sessionCache[$0.cacheKey] != nil }
            var pendingCountByGroup: [String: Int] = [:]
            for task in activeTasks {
                pendingCountByGroup[task.groupID, default: 0] += 1
            }

            var allTranslations: [String: String] = [:]
            var groupBuffers: [String: [String: String]] = [:]

            // Emit groups that only contained preserved/already-target tokens immediately
            for gid in groupOrder where pendingCountByGroup[gid, default: 0] == 0 {
                if let imm = immediateByGroup[gid], !imm.isEmpty {
                    for (k, v) in imm { allTranslations[k] = v }
                    await onGroupPartial(gid, imm)
                }
            }

            guard !activeTasks.isEmpty else {
                if allTranslations.isEmpty && !units.isEmpty && !pendingTasks.isEmpty {
                    throw AppleTranslationProviderError.languagePackNotInstalled
                }
                return allTranslations
            }

            // Translate concurrently across/within groups with bounded concurrency (max 4)
            // while emitting onGroupPartial as soon as each group completes.
            let maxConcurrency = 4
            let providerCopy = self
            let sessionsCopy = sessionCache

            try await withThrowingTaskGroup(of: (groupID: String, unitID: String, translation: String?).self) { group in
                var nextIdx = 0

                func enqueueNext() throws {
                    try Task.checkCancellation()
                    guard nextIdx < activeTasks.count else { return }
                    let task = activeTasks[nextIdx]
                    nextIdx += 1
                    guard let sessionBox = sessionsCopy[task.cacheKey] else { return }
                    group.addTask {
                        try Task.checkCancellation()
                        let translated = try? await providerCopy.translateSingleWithSession(
                            text: task.unit.source,
                            atoms: task.unit.atoms,
                            session: sessionBox.session,
                            policy: policy,
                            effectiveTarget: effectiveTarget,
                            sceneLabels: sceneLabels,
                            image: image,
                            unitForFallback: task.unit
                        )
                        let clean = translated?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return (task.groupID, task.unit.id, (clean?.isEmpty == false) ? clean : nil)
                    }
                }

                let initialBatch = min(maxConcurrency, activeTasks.count)
                for _ in 0..<initialBatch {
                    try enqueueNext()
                }

                while let finished = try await group.next() {
                    try Task.checkCancellation()
                    if let translated = finished.translation {
                        groupBuffers[finished.groupID, default: [:]][finished.unitID] = translated
                    }
                    let remainingInGroup = max(0, (pendingCountByGroup[finished.groupID] ?? 1) - 1)
                    pendingCountByGroup[finished.groupID] = remainingInGroup

                    if remainingInGroup == 0 {
                        var completedMap = immediateByGroup[finished.groupID] ?? [:]
                        if let buf = groupBuffers[finished.groupID] {
                            for (k, v) in buf { completedMap[k] = v }
                        }
                        if !completedMap.isEmpty {
                            for (k, v) in completedMap { allTranslations[k] = v }
                            await onGroupPartial(finished.groupID, completedMap)
                        }
                    }

                    try enqueueNext()
                }
            }

            return allTranslations
        }
        #endif
        throw AppleTranslationProviderError.unsupportedOS
    }

    // MARK: - macOS 26.4+ skipsTranslation & Fallback Reassembly

    #if canImport(Translation)
    @available(macOS 26.0, *)
    private func translateSingleWithSession(
        text: String,
        atoms: [Atom],
        session: TranslationSession,
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        unitForFallback: LayoutUnit? = nil
    ) async throws -> String {
        let containsPlaceholders = text.contains("⟦")
        var rawCandidate: String? = nil

        if #available(macOS 26.4, *) {
            let attr = Self.buildProtectedAttributedString(text: text)
            let response = try await session.translate(attr)
            if let attrTarget = response.attributedTargetText {
                rawCandidate = String(attrTarget.characters)
            } else {
                rawCandidate = response.targetText
            }
        } else if !containsPlaceholders {
            let response = try await session.translate(text)
            rawCandidate = response.targetText
        } else {
            // macOS 26.0-26.3: run once with placeholders, then validate cleanly (never retry identical call).
            let response = try await session.translate(text)
            rawCandidate = response.targetText
        }

        if let candidate = rawCandidate?.trimmingCharacters(in: .whitespacesAndNewlines),
           !candidate.isEmpty {
            if atoms.isEmpty && !containsPlaceholders && !AtomDetector.containsRawLatexLeakage(candidate) {
                return candidate
            }
            let validation = AtomDetector.validatePlaceholders(in: candidate, expectedAtoms: atoms)
            if validation.isValid {
                return candidate
            }
        }

        // Validation failed or on macOS 26.0-26.3 placeholder was altered:
        // NEVER retry the identical TranslationSession call!
        // 1. Delegate to fallbackBackend (e.g., FoundationModels / online) if provided.
        if let fallbackBackend, let unit = unitForFallback {
            if let fallbackMap = try? await fallbackBackend.streamTranslateGroups(
                [unit],
                policy: policy,
                effectiveTarget: effectiveTarget,
                sceneLabels: sceneLabels,
                image: image,
                onGroupPartial: { _, _ in }
            ), let fb = fallbackMap[unit.id],
               AtomDetector.validatePlaceholders(in: fb, expectedAtoms: atoms).isValid {
                return fb
            }
        }

        // 2. Otherwise translate non-placeholder sub-segments independently and reassemble around original atoms.
        let reassembled = try await translateSubSegmentsAroundPlaceholders(
            text: text,
            atoms: atoms,
            session: session
        )
        if let reassembled, AtomDetector.validatePlaceholders(in: reassembled, expectedAtoms: atoms).isValid {
            return reassembled
        }

        throw AppleTranslationProviderError.emptyTranslation
    }

    @available(macOS 26.4, *)
    private static func buildProtectedAttributedString(text: String) -> AttributedString {
        var attr = AttributedString(text)
        let patterns = [
            #"⟦(?:A\d+|M\d+)⟧"#,
            #"\*\*"#,
            // UUIDs & ISO-8601 timestamps
            #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            #"\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?\b"#,
            // CLI flags and flag+argument pairs (e.g. "-c release", "--product SpotTrans")
            #"(?:^|(?<=[\s(]))--[a-zA-Z][a-zA-Z0-9-]*(?:\s+[A-Za-z0-9._/-]+)?"#,
            #"(?:^|(?<=[\s(]))-[a-zA-Z](?:\s+(?:release|debug|all|force|strict|json|text|none|[A-Za-z0-9._/-]*[/_-][A-Za-z0-9._/-]*))?"#,
            // Unix / relative paths (e.g. "/packaging/comparison", "fixtures/visual-suite")
            #"(?:^|(?<=[\s(\["']))(?:/[A-Za-z0-9._-]+){2,}"#,
            #"\b[A-Za-z0-9._-]+/[A-Za-z0-9._/-]+\b"#,
            // camelCase, PascalCase code symbols, and snake_case identifiers
            #"\b[a-z]+[A-Z][A-Za-z0-9]*\b"#,
            #"\b[A-Z][a-z]+[A-Z][A-Za-z0-9]*\b"#,
            #"\b[A-Za-z0-9]+(?:_[A-Za-z0-9]+)+\b"#,
            // Technical kebab-case identifiers (filtered below to exclude normal English hyphenated words)
            #"\b[a-z][a-z0-9]*(?:-[a-z0-9]+)+\b"#,
            #"\b(?:BASH|NDS|mAP|IoU|mIoU|API|SDK|JSON|HTTP|HTTPS|URL|URI|CPU|GPU|NPU|TPU|RGB|RGBA|OCR|IDE|CLI|GUI|SQL|SSH|TLS|SSL|TCP|UDP|DNS|LLM|VLM|NLP|CUDA|SIMD|LLVM|WASM|HTML|CSS|XML|YAML|TOML|CSV|PDF|PNG|SVG|FPS|RAM|VRAM|SSD|USB|JWT|UUID|CORS|REST|RPC|gRPC|POSIX|ASCII|UTF8)\b"#,
            #"https?://[^\s]+"#
        ]
        let proseHyphenWords: Set<String> = [
            "re-run", "re-activated", "re-enable", "re-render", "re-check",
            "real-time", "well-known", "up-to-date", "end-to-end", "built-in",
            "edge-case", "high-level", "low-level", "multi-line", "single-line",
            "non-overlapping", "on-device", "in-place", "one-click", "cross-container",
            "self-check", "fine-grained", "long-running", "open-source", "two-column",
            "left-aligned", "right-aligned", "full-text", "top-level", "zero-shot"
        ]
        let ns = text as NSString
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let isKebabPattern = (pattern == #"\b[a-z][a-z0-9]*(?:-[a-z0-9]+)+\b"#)
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                guard let strRange = Range(m.range, in: text) else { continue }
                if isKebabPattern {
                    let tok = String(text[strRange]).lowercased()
                    if proseHyphenWords.contains(tok) { continue }
                    // Protect kebab-case tokens when they look like tool/suite/file/branch slugs
                    let parts = tok.split(separator: "-")
                    let looksLikeTechSlug = parts.count >= 3
                        || parts.contains(where: { ["suite", "lab", "build", "run", "test", "core", "app", "cli", "sdk", "api", "v1", "v2", "js", "ts", "py", "swift", "native", "engine", "layout", "region", "visual", "local", "cache", "bench", "probe", "check", "checks", "script", "scripts", "config", "plugin", "refactor"].contains(String($0)) })
                        || tok.contains(where: \.isNumber)
                    if !looksLikeTechSlug { continue }
                }
                guard let lower = AttributedString.Index(strRange.lowerBound, within: attr),
                      let upper = AttributedString.Index(strRange.upperBound, within: attr) else {
                    continue
                }
                attr[lower..<upper].translation.skipsTranslation = true
            }
        }
        return attr
    }

    @available(macOS 26.0, *)
    private func translateSubSegmentsAroundPlaceholders(
        text: String,
        atoms: [Atom],
        session: TranslationSession
    ) async throws -> String? {
        let pattern = #"⟦(?:A\d+|M\d+)⟧"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return nil }

        var result = ""
        var loc = 0
        for m in matches {
            if m.range.location > loc {
                let chunk = ns.substring(with: NSRange(location: loc, length: m.range.location - loc))
                let translatedChunk = await translatePlainChunkSafely(chunk, session: session)
                result += translatedChunk
            }
            result += ns.substring(with: m.range)
            loc = m.range.location + m.range.length
        }
        if loc < ns.length {
            let tail = ns.substring(from: loc)
            result += await translatePlainChunkSafely(tail, session: session)
        }

        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, AtomDetector.validatePlaceholders(in: trimmed, expectedAtoms: atoms).isValid else {
            return nil
        }
        return trimmed
    }

    @available(macOS 26.0, *)
    private func translatePlainChunkSafely(_ chunk: String, session: TranslationSession) async -> String {
        let leadingWS = String(chunk.prefix(while: \.isWhitespace))
        let trailingWS = String(chunk.reversed().prefix(while: \.isWhitespace).reversed())
        let core = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty, core.contains(where: { $0.isLetter }) else {
            return chunk
        }
        do {
            let resp = try await session.translate(core)
            let out = resp.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !out.isEmpty else { return chunk }
            return leadingWS + out + trailingWS
        } catch {
            return chunk
        }
    }
    #endif

    // MARK: - Helpers

    private static let knownTechnicalTokens: Set<String> = [
        "BASH", "ZSH", "SH", "NDS", "mAP", "IoU", "mIoU",
        "API", "SDK", "JSON", "HTTP", "HTTPS", "URL", "URI",
        "CPU", "GPU", "NPU", "TPU", "RGB", "RGBA", "BGR", "HSV",
        "OCR", "IDE", "CLI", "GUI", "TUI", "SQL", "SSH", "SSL", "TLS",
        "TCP", "UDP", "DNS", "FTP", "IP", "VPN", "HTML", "CSS", "XML",
        "YAML", "TOML", "CSV", "TSV", "PDF", "PNG", "JPG", "JPEG", "SVG",
        "GIF", "WEBP", "FPS", "RAM", "VRAM", "DRAM", "SSD", "HDD", "NVME",
        "USB", "HDMI", "LLM", "VLM", "NLP", "RAG", "CUDA", "SIMD", "LLVM",
        "WASM", "JWT", "UUID", "CORS", "REST", "RPC", "GRPC", "gRPC", "IPC",
        "PID", "UID", "GID", "ENV", "EOF", "TTY", "ASCII", "UTF8", "UTF16",
        "POSIX", "UI", "UX", "AI", "ML", "DL", "RL", "CV", "OS", "IO", "DB",
        "QA", "CI", "CD", "NMS", "FPN", "CLIP", "BERT", "GPT", "PPO", "DPO",
        "SFT", "MOE", "KV", "HDR", "SDR", "FOV", "ROI", "MLP", "CNN", "RNN",
        "LSTM", "GRU", "GNN", "SVM", "SVD", "PCA", "KNN", "BFS", "DFS",
        "LRU", "FIFO", "LIFO", "CRC", "SHA", "MD5", "AES", "RSA", "AWS",
        "GCP", "K8S", "NPM", "PIP", "GIT", "AWK", "SED", "iOS", "macOS",
        "iPadOS", "watchOS", "tvOS", "LaTeX", "ResNet", "ViT", "LoRA", "QLoRA"
    ]

    /// Returns true for non-letter tokens, URLs, domains, IPs, file paths,
    /// and short technical acronyms that should stay verbatim rather than being translated.
    public static func shouldPreserveUntranslatedToken(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if !trimmed.contains(where: { $0.isLetter }) {
            return true
        }

        // Single-token (no internal whitespace) checks
        if !trimmed.contains(where: \.isWhitespace) {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("http://")
                || lower.hasPrefix("https://")
                || lower.hasPrefix("ftp://")
                || lower.hasPrefix("ws://")
                || lower.hasPrefix("wss://")
                || lower.hasPrefix("mailto:")
                || lower.hasPrefix("file://")
                || lower.hasPrefix("www.") {
                return true
            }
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
                return true
            }

            // IPv4 (with optional :port / /cidr)
            if trimmed.range(of: #"^(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?(?:/\d+)?$"#, options: .regularExpression) != nil {
                return true
            }
            // Email
            if trimmed.range(of: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil {
                return true
            }
            // Domain / host with optional port or path
            if trimmed.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,10}(?::\d+)?(?:/[^\s]*)?$"#, options: .regularExpression) != nil {
                return true
            }

            let tokenCore = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}:,;\"'"))
            if knownTechnicalTokens.contains(trimmed) || knownTechnicalTokens.contains(tokenCore) {
                return true
            }

            // Short pure-uppercase ASCII technical acronym without vowels (e.g. NDS, SDK, CPU, GPU, RGB, FPS, 2D, 3D)
            if tokenCore.count >= 2 && tokenCore.count <= 5 {
                let scalars = tokenCore.unicodeScalars
                let allUpperOrDigit = scalars.allSatisfy {
                    ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x30 && $0.value <= 0x39)
                }
                let hasUpper = scalars.contains { $0.value >= 0x41 && $0.value <= 0x5A }
                let hasVowel = scalars.contains {
                    $0 == "A" || $0 == "E" || $0 == "I" || $0 == "O" || $0 == "U" || $0 == "Y"
                }
                if allUpperOrDigit && hasUpper && !hasVowel {
                    return true
                }
            }
        }

        return false
    }

    private static func stripPlaceholders(_ text: String) -> String {
        text.replacingOccurrences(of: #"⟦(?:A\d+|M\d+)⟧"#, with: " ", options: .regularExpression)
    }

    private static func isChinese(_ lang: Locale.Language) -> Bool {
        lang.languageCode?.identifier == "zh"
    }

    private static func isAlreadyInTargetLanguage(_ text: String, target: Locale.Language) -> Bool {
        let clean = stripPlaceholders(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return true }
        if isChinese(target) {
            let hasCJK = clean.unicodeScalars.contains {
                (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
            }
            let asciiWords = clean.split(whereSeparator: { !$0.isLetter })
                .filter { $0.count >= 3 && $0.unicodeScalars.allSatisfy(\.isASCII) }
                .count
            return hasCJK && asciiWords == 0
        }
        if target.languageCode?.identifier == "en" {
            let hasCJKOrKana = clean.unicodeScalars.contains {
                (0x4E00...0x9FFF).contains($0.value) || (0x3040...0x30FF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
            }
            return !hasCJKOrKana && clean.unicodeScalars.allSatisfy(\.isASCII)
        }
        return false
    }
}

#if canImport(Translation)
@available(macOS 26.0, *)
private final class SendableTranslationSession: @unchecked Sendable {
    let session: TranslationSession
    init(_ session: TranslationSession) {
        self.session = session
    }
}
#endif
