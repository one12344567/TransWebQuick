import CoreGraphics
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum AppleFoundationError: Error, Sendable, Equatable {
    case unavailable
    case visionUnavailable
    case generationFailed
    case invalidPlaceholders
}

/// On-device Apple Intelligence (`FoundationModels`) backend for Layout Engine v2:
/// - `V2AdjudicationBackend` (`@Generable` structured grouping adjudication)
/// - `V2ConciseRewriteBackend` (placeholder-preserving concise rewrite for overflowing units)
/// - `V2TextTranslationBackend` (on-device streaming translation + macOS 27+ `Attachment(cgImage)` photo disambiguation)
public struct AppleFoundationAdjudicator:
    V2AdjudicationBackend,
    V2ConciseRewriteBackend,
    V2TextTranslationBackend,
    Sendable
{
    public init() {}

    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    public static var supportsVision: Bool {
        #if canImport(FoundationModels) && compiler(>=6.4)
        if #available(macOS 27.0, *) {
            return SystemLanguageModel.default.availability == .available
                && SystemLanguageModel.default.capabilities.contains(.vision)
        }
        #endif
        return false
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func greedyOptions(maxTokens: Int) -> GenerationOptions {
        #if compiler(>=6.4)
        return GenerationOptions(samplingMode: .greedy, temperature: 0.0, maximumResponseTokens: maxTokens)
        #else
        return GenerationOptions(sampling: .greedy, temperature: 0.0, maximumResponseTokens: maxTokens)
        #endif
    }
    #endif

    // MARK: - V2AdjudicationBackend

    public func adjudicateGrouping(
        segments: [WordSegment],
        candidateEdges: [CandidateEdge],
        documentHints: [DocumentHint],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> GroupingAdjudicationResult? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else {
                return nil
            }
            guard !segments.isEmpty, segments.count <= 48 else {
                return nil
            }
            _ = policy

            let segLines = segments.map { seg -> String in
                let b = seg.quad.toNormalizedBox()
                let flags = [
                    seg.isBold ? "bold" : nil,
                    seg.isVertical ? "vert" : nil,
                    seg.isCodeIdentifier ? "code" : nil,
                    seg.isStandaloneFormula ? "formula" : nil,
                    seg.tableCell.map { "cell(\($0.tableID):r\($0.row)c\($0.col))" }
                ].compactMap { $0 }.joined(separator: ",")
                let cleanText = seg.text.replacingOccurrences(of: "\n", with: " ")
                return "\(seg.id)|box=[\(b.x),\(b.y),\(b.w),\(b.h)]|pt=\(Int(seg.fontPt.rounded()))|\(flags)|\(cleanText)"
            }.joined(separator: "\n")

            let edgeLines = candidateEdges.prefix(120).map { "\($0.a)<->\($0.b)(\($0.reason))" }.joined(separator: ", ")
            let hintLines = documentHints.prefix(40).map { h in
                "\(h.id)(\(h.kind.rawValue)):[\(h.segmentIDs.joined(separator: ","))]"
            }.joined(separator: "; ")

            let instructions = """
            You are a document layout grouping adjudicator.
            Group the given WordSegment IDs into coherent layout units (paragraphs, headings, table cells, or standalone labels).
            Hard rules:
            1. Every input segment ID must appear EXACTLY ONCE across all output groups (no omissions, no duplicates, no invented IDs).
            2. Only merge segments that are connected via the provided candidateEdges.
            3. Never merge different table cells, distinct columns, code identifiers, or standalone formulas with prose.
            4. Leave translation empty unless trivially certain.
            """

            let prompt = """
            Segments:
            \(segLines)

            CandidateEdges:
            \(edgeLines.isEmpty ? "(none)" : edgeLines)

            VisionHints:
            \(hintLines.isEmpty ? "(none)" : hintLines)
            """

            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = Self.greedyOptions(maxTokens: 1200)
                let response = try await session.respond(
                    to: prompt,
                    generating: FMGroupingResponse.self,
                    options: options
                )
                let groups = response.content.groups.enumerated().map { idx, item -> AdjudicatedGroup in
                    let gid = item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "g\(idx + 1)" : item.id
                    let role = item.role.flatMap { LayoutTextBlock.BlockRole(rawValue: $0.lowercased()) }
                    let align = item.align.flatMap { LayoutTextBlock.TextAlign(rawValue: $0.lowercased()) }
                    let trans = item.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return AdjudicatedGroup(
                        id: gid,
                        segmentIDs: item.segmentIDs,
                        translation: (trans?.isEmpty == false) ? trans : nil,
                        isProse: item.isProse,
                        role: role,
                        align: align
                    )
                }
                guard !groups.isEmpty else { return nil }
                return GroupingAdjudicationResult(groups: groups)
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - V2ConciseRewriteBackend

    public func rewriteConcise(
        unit: LayoutUnit,
        currentTranslation: String,
        maxEmWidthRatio: Double,
        effectiveTarget: String
    ) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else {
                return nil
            }
            let placeholders = unit.atoms.map(\.placeholder)
            let placeholderClause = placeholders.isEmpty
                ? "Do not invent any placeholders like ⟦A0⟧."
                : "You MUST preserve EVERY placeholder token verbatim in the output: \(placeholders.joined(separator: ", "))."

            let targetCharHint = max(4, Int((Double(currentTranslation.count) * max(0.35, min(0.9, maxEmWidthRatio))).rounded()))

            let instructions = """
            You concisely shorten translations strictly in \(effectiveTarget) while preserving core meaning.
            \(placeholderClause)
            Keep the exact output language (\(effectiveTarget)); NEVER switch languages.
            NEVER output raw LaTeX ($...$, \\frac, \\alpha, subscripts _{}, superscripts ^{}).
            Return only the shortened \(effectiveTarget) translation string.
            """

            let prompt = """
            Language: \(effectiveTarget)
            Current translation (\(currentTranslation.count) chars): \(currentTranslation)
            Shorten this \(effectiveTarget) text to at most ~\(targetCharHint) characters while keeping its meaning and any placeholders intact.
            """

            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = Self.greedyOptions(maxTokens: 240)
                let response = try await session.respond(
                    to: prompt,
                    generating: FMConciseRewriteResponse.self,
                    options: options
                )
                let rewritten = response.content.rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rewritten.isEmpty else { return nil }
                let validation = AtomDetector.validatePlaceholders(in: rewritten, expectedAtoms: unit.atoms)
                guard validation.isValid else { return nil }
                return rewritten
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - V2TextTranslationBackend (Streaming + Multimodal Disambiguation)

    public func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else {
                throw AppleFoundationError.unavailable
            }

            var groupOrder: [String] = []
            var unitsByGroup: [String: [LayoutUnit]] = [:]
            for u in units {
                if unitsByGroup[u.groupID] == nil {
                    groupOrder.append(u.groupID)
                }
                unitsByGroup[u.groupID, default: []].append(u)
            }

            var allTranslations: [String: String] = [:]

            for gid in groupOrder {
                try Task.checkCancellation()
                guard let groupUnits = unitsByGroup[gid] else { continue }
                var groupResult: [String: String] = [:]

                var visionTasks: [(unit: LayoutUnit, crop: CGImage)] = []
                var textBatch: [LayoutUnit] = []
                for unit in groupUnits {
                    if unit.isStandaloneFormulaOrCode || unit.degradation == .preserveOriginal {
                        continue
                    }
                    let trimmed = unit.source.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }

                    if shouldUseMultimodalDisambiguation(unit: unit, sceneLabels: sceneLabels, image: image),
                       let crop = image.flatMap({ Self.cropContextImage(from: $0, around: unit.quad) }) {
                        visionTasks.append((unit, crop))
                    } else {
                        textBatch.append(unit)
                    }
                }

                let adjudicator = self
                let textBatchImmutable = textBatch
                let visionTasksImmutable = visionTasks
                async let textBatchTask: [String: String] = {
                    guard !textBatchImmutable.isEmpty else { return [:] }
                    return await adjudicator.translateTextBatch(
                        textBatchImmutable,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        sceneLabels: sceneLabels
                    )
                }()

                var visionFallbackUnits: [LayoutUnit] = []
                if !visionTasksImmutable.isEmpty {
                    let maxVisionConcurrency = 3
                    let visionMap = try await withThrowingTaskGroup(of: (String, String?).self) { group in
                        var nextIdx = 0
                        func enqueueNext() throws {
                            try Task.checkCancellation()
                            guard nextIdx < visionTasksImmutable.count else { return }
                            let item = visionTasksImmutable[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                try Task.checkCancellation()
                                let out = await adjudicator.disambiguatePhotoUnit(
                                    text: item.unit.source,
                                    atoms: item.unit.atoms,
                                    image: item.crop,
                                    effectiveTarget: effectiveTarget,
                                    sceneLabels: sceneLabels
                                )
                                return (item.unit.id, out)
                            }
                        }

                        for _ in 0..<min(maxVisionConcurrency, visionTasksImmutable.count) {
                            try enqueueNext()
                        }

                        var collected: [String: String] = [:]
                        while let (uid, val) = try await group.next() {
                            try Task.checkCancellation()
                            if let val, !val.isEmpty {
                                collected[uid] = val
                            }
                            try enqueueNext()
                        }
                        return collected
                    }

                    for item in visionTasksImmutable {
                        if let v = visionMap[item.unit.id] {
                            groupResult[item.unit.id] = v
                        } else {
                            visionFallbackUnits.append(item.unit)
                        }
                    }
                }

                let initialTextMap = await textBatchTask
                for (k, v) in initialTextMap {
                    groupResult[k] = v
                }

                if !visionFallbackUnits.isEmpty {
                    let fbMap = await translateTextBatch(
                        visionFallbackUnits,
                        policy: policy,
                        effectiveTarget: effectiveTarget,
                        sceneLabels: sceneLabels
                    )
                    for (k, v) in fbMap {
                        groupResult[k] = v
                    }
                }

                if !groupResult.isEmpty {
                    for (k, v) in groupResult { allTranslations[k] = v }
                    await onGroupPartial(gid, groupResult)
                }
            }

            return allTranslations
        }
        #endif
        throw AppleFoundationError.unavailable
    }

    // MARK: - Multimodal Photo Context Disambiguation (macOS 27.0+)

    /// Uses on-device `FoundationModels` `Attachment(cgImage)` (`@available(macOS 27.0, *)`)
    /// + `SceneClassifier` cues to disambiguate short scene/photo tokens (e.g., `PLATE`, `STAGE`).
    public func disambiguatePhotoUnit(
        text: String,
        atoms: [Atom] = [],
        image: CGImage,
        effectiveTarget: String = "Chinese (Simplified)",
        sceneLabels: [String] = []
    ) async -> String? {
        #if canImport(FoundationModels) && compiler(>=6.4)
        if #available(macOS 27.0, *) {
            guard SystemLanguageModel.default.availability == .available,
                  SystemLanguageModel.default.capabilities.contains(.vision) else {
                return nil
            }
            let placeholders = atoms.map(\.placeholder)
            let placeholderHint = placeholders.isEmpty
                ? ""
                : " Preserve placeholders verbatim: \(placeholders.joined(separator: ", "))."
            let sceneHint = sceneLabels.isEmpty ? "" : " Scene cues: \(sceneLabels.joined(separator: ", "))."
            let resized = Self.limitImageDimension(image, maxDimension: 640)

            let instructions = """
            You are an on-device visual context translator.
            Look at the attached image to understand the exact physical object or scene where the text appears (for example: vehicle license plate vs dining plate, rocket stage vs theater stage, road sign vs UI button).
            You MUST translate the word or phrase into concise natural \(effectiveTarget) matching that physical object — NEVER leave the original foreign text untranslated.\(placeholderHint)
            NEVER output raw LaTeX ($...$ or \\frac) or explanations.
            """

            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = Self.greedyOptions(maxTokens: 120)
                let response = try await session.respond(
                    generating: FMPhotoDisambiguationResponse.self,
                    options: options
                ) {
                    "Translate this text from the image into \(effectiveTarget): \"\(text)\".\(sceneHint)"
                    Attachment(resized)
                }
                let candidate = Self.sanitizeTranslationCandidate(
                    response.content.translation,
                    source: text
                )
                guard !candidate.isEmpty,
                      !Self.isLikelyUntranslatedEcho(source: text, candidate: candidate, effectiveTarget: effectiveTarget) else {
                    return nil
                }
                let validation = AtomDetector.validatePlaceholders(in: candidate, expectedAtoms: atoms)
                guard validation.isValid else { return nil }
                return candidate
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Internal Helpers

    private func shouldUseMultimodalDisambiguation(
        unit: LayoutUnit,
        sceneLabels: [String],
        image: CGImage?
    ) -> Bool {
        guard image != nil, Self.supportsVision else { return false }
        if unit.bgModel == .textured { return true }
        let wordCount = unit.source.split(whereSeparator: \.isWhitespace).count
        if !sceneLabels.isEmpty && !unit.isProse && !unit.isTableCell && unit.atoms.isEmpty && wordCount <= 3 {
            return true
        }
        return false
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func translateTextBatch(
        _ batch: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String]
    ) async -> [String: String] {
        guard SystemLanguageModel.default.availability == .available, !batch.isEmpty else {
            return [:]
        }
        _ = policy
        var results: [String: String] = [:]

        // Process in compact chunks of <= 4 units so Apple's on-device ~3B model
        // stays fast, accurate, and well inside its context window.
        let chunkSize = 4
        var start = 0
        while start < batch.count {
            let end = min(batch.count, start + chunkSize)
            let chunk = Array(batch[start..<end])
            start = end

            if chunk.count == 1, let only = chunk.first {
                if let single = await translateSingleUnitText(only, effectiveTarget: effectiveTarget) {
                    results[only.id] = single
                }
                continue
            }

            let hasAnyPlaceholders = chunk.contains { !$0.atoms.isEmpty || $0.source.contains("⟦") }
            let isSimplifiedChinese = Self.isSimplifiedChineseTarget(effectiveTarget)
            let isTraditionalChinese = Self.isTraditionalChineseTarget(effectiveTarget)

            let instructions: String
            if isSimplifiedChinese || isTraditionalChinese {
                let zhName = isTraditionalChinese ? "繁體中文" : "简体中文"
                let phRule = hasAnyPlaceholders
                    ? "\n3. 必须原样保留 ⟦A0⟧、⟦M0⟧ 等占位符，不要修改或删除。"
                    : ""
                let sceneNote = sceneLabels.isEmpty ? "" : "\n场景参考：\(sceneLabels.prefix(4).joined(separator: "、"))。"
                instructions = """
                你是专业翻译助手。把下面每条带编号的原文准确翻译成自然、简洁的\(zhName)。
                规则：
                1. 严格保持每行开头的编号（如 [1] [2]），每条只输出\(zhName)译文，绝不保留英文原文、不添加解释。
                2. 每条必须独立翻译，严禁把其他编号的内容合并或跨条借用过来。
                3. 代码名、命令行参数（如 -c release）、文件路径、URL 和专有名词保持原样不翻。\(phRule)\(sceneNote)
                """
            } else {
                let phRule = hasAnyPlaceholders
                    ? "\n4. Preserve every placeholder token like ⟦A0⟧, ⟦M0⟧ verbatim."
                    : ""
                let sceneNote = sceneLabels.isEmpty ? "" : "\nScene cues: \(sceneLabels.prefix(4).joined(separator: ", "))."
                instructions = """
                You are a professional translator. Translate each numbered item into natural, concise \(effectiveTarget).
                Rules:
                1. Keep the exact leading tag ([1], [2], ...) on each line and output ONLY the \(effectiveTarget) translation. Never copy the source text or add explanations.
                2. Translate each item independently; never merge or borrow content from other numbered items.
                3. Keep code identifiers, CLI flags, file paths, URLs, and proper names verbatim.\(phRule)\(sceneNote)
                """
            }

            let promptLines = chunk.enumerated().map { idx, u -> String in
                let clean = u.source.replacingOccurrences(of: "\n", with: " ")
                return "[\(idx + 1)] \(clean)"
            }.joined(separator: "\n")

            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = Self.greedyOptions(maxTokens: 700)
                let response = try await session.respond(to: promptLines, options: options)
                let parsed = Self.parseNumberedBatchOutput(response.content, count: chunk.count)
                for (idx, unit) in chunk.enumerated() {
                    guard let raw = parsed[idx + 1] else { continue }
                    let text = Self.sanitizeTranslationCandidate(raw, source: unit.source)
                    guard !text.isEmpty,
                          !Self.isLikelyUntranslatedEcho(source: unit.source, candidate: text, effectiveTarget: effectiveTarget),
                          !Self.isLikelyModelRefusal(text) else {
                        continue
                    }
                    // Reject cross-item bleed where a short English item pulled in neighboring batch items.
                    if (isSimplifiedChinese || isTraditionalChinese)
                        && unit.source.count <= 100
                        && text.count > max(42, Int(Double(unit.source.count) * 1.45)) {
                        continue
                    }
                    let validation = AtomDetector.validatePlaceholders(in: text, expectedAtoms: unit.atoms)
                    if validation.isValid {
                        results[unit.id] = text
                    }
                }
            } catch {
                // Fall through to per-unit single translation below
            }

            // Rescue any missed or rejected items individually with a clean direct prompt
            for unit in chunk where results[unit.id] == nil {
                if let single = await translateSingleUnitText(unit, effectiveTarget: effectiveTarget) {
                    results[unit.id] = single
                }
            }
        }
        return results
    }

    @available(macOS 26.0, *)
    private func translateSingleUnitText(_ unit: LayoutUnit, effectiveTarget: String) async -> String? {
        let placeholders = unit.atoms.map(\.placeholder)
        let isSimplifiedChinese = Self.isSimplifiedChineseTarget(effectiveTarget)
        let isTraditionalChinese = Self.isTraditionalChineseTarget(effectiveTarget)

        let instructions: String
        if isSimplifiedChinese || isTraditionalChinese {
            let zhName = isTraditionalChinese ? "繁體中文" : "简体中文"
            let phRule = placeholders.isEmpty ? "" : "必须原样保留占位符：\(placeholders.joined(separator: ", "))。"
            instructions = "你是专业翻译助手。将用户输入准确翻译为自然简洁的\(zhName)。保留代码名、命令行参数、路径和专有名词不翻。\(phRule)只输出\(zhName)译文，不要重复原文，不要解释。"
        } else {
            let phRule = placeholders.isEmpty ? "" : " Preserve verbatim: \(placeholders.joined(separator: ", "))."
            instructions = "Translate the user's text into natural, concise \(effectiveTarget). Keep code identifiers, CLI flags, file paths, and proper names verbatim.\(phRule) Output ONLY the translation, no explanations."
        }

        do {
            let session = LanguageModelSession(instructions: instructions)
            let options = Self.greedyOptions(maxTokens: 280)
            let response = try await session.respond(to: unit.source, options: options)
            let out = Self.sanitizeTranslationCandidate(response.content, source: unit.source)
            guard !out.isEmpty,
                  !Self.isLikelyUntranslatedEcho(source: unit.source, candidate: out, effectiveTarget: effectiveTarget),
                  !Self.isLikelyModelRefusal(out),
                  AtomDetector.validatePlaceholders(in: out, expectedAtoms: unit.atoms).isValid else {
                return nil
            }
            return out
        } catch {
            return nil
        }
    }
    #endif

    // MARK: - Output Parsing & Echo Guards

    public static func parseNumberedBatchOutput(_ raw: String, count: Int) -> [Int: String] {
        var result: [Int: String] = [:]
        var currentIdx: Int?
        var currentLines: [String] = []

        func flush() {
            if let idx = currentIdx {
                let joined = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    result[idx] = joined
                }
            }
            currentIdx = nil
            currentLines = []
        }

        let pattern = #"^\s*(?:\[(\d+)\]|(\d+)[\.\)\:\|])\s*(.*)$"#
        let regex = try? NSRegularExpression(pattern: pattern, options: [])

        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let ns = line as NSString
            if let match = regex?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let idxStr: String
                if match.range(at: 1).location != NSNotFound {
                    idxStr = ns.substring(with: match.range(at: 1))
                } else if match.range(at: 2).location != NSNotFound {
                    idxStr = ns.substring(with: match.range(at: 2))
                } else {
                    idxStr = ""
                }
                if let idx = Int(idxStr), idx >= 1, idx <= count {
                    flush()
                    currentIdx = idx
                    let body = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty {
                        currentLines.append(body)
                    }
                    continue
                }
            }
            if currentIdx != nil {
                currentLines.append(line)
            }
        }
        flush()
        return result
    }

    public static func sanitizeTranslationCandidate(_ raw: String, source: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Strip accidental internal tags or markdown fences if echoed
        if text.hasPrefix("```") {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 2 {
                text = lines.dropFirst().dropLast(lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true ? 1 : 0)
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let stripPatterns = [
            #"^(?:b\d+|u\d+)\s*\|\s*"#,
            #"^\[concise\]\s*"#,
            #"^(?:译文|中文译文|翻译|Translation)\s*[:：]\s*"#
        ]
        for p in stripPatterns {
            text = text.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Unwrap matching outer quotes when source wasn't quoted
        if text.count >= 2,
           ((text.hasPrefix("\"") && text.hasSuffix("\"") && !source.hasPrefix("\""))
            || (text.hasPrefix("「") && text.hasSuffix("」") && !source.hasPrefix("「"))) {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    public static func isLikelyUntranslatedEcho(source: String, candidate: String, effectiveTarget: String) -> Bool {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let out = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !out.isEmpty else { return true }

        // Reject if internal prompt syntax leaked through
        if out.contains("|[concise]") || out.range(of: #"^b\d+\|"#, options: .regularExpression) != nil {
            return true
        }

        let targetLower = effectiveTarget.lowercased()
        let wantsChinese = targetLower.contains("chinese") || targetLower.contains("中文") || targetLower.contains("zh")
        let wantsJapanese = targetLower.contains("japanese") || targetLower.contains("日语") || targetLower == "ja"
        let wantsKorean = targetLower.contains("korean") || targetLower.contains("韩语") || targetLower == "ko"
        let wantsEnglish = targetLower.contains("english") || targetLower.contains("英语") || targetLower == "en"

        if wantsChinese || wantsJapanese || wantsKorean {
            // Check whether source actually contains ordinary translatable Latin words
            let words = src.split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "_" && $0 != "/" })
                .map(String.init)
            let ordinaryEnglishWords = words.filter { word in
                word.count >= 3
                    && word.unicodeScalars.allSatisfy { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }
                    && !AppleTranslationProvider.shouldPreserveUntranslatedToken(word)
                    && word != word.uppercased() // ignore all-caps acronyms like AGENTCOMM
            }
            guard !ordinaryEnglishWords.isEmpty else {
                return false
            }

            let hasTargetScript = out.unicodeScalars.contains { s in
                let v = s.value
                if wantsChinese {
                    return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                }
                if wantsJapanese {
                    return (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v)
                }
                if wantsKorean {
                    return (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v)
                }
                return false
            }
            if !hasTargetScript {
                return true
            }
        } else if wantsEnglish {
            let srcHasCJK = src.unicodeScalars.contains { s in
                let v = s.value
                return (0x4E00...0x9FFF).contains(v) || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v)
            }
            if srcHasCJK {
                let outHasLatin = out.unicodeScalars.contains { s in
                    (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
                }
                if !outHasLatin {
                    return true
                }
            }
        }

        return false
    }

    public static func isLikelyModelRefusal(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [
            "i'm sorry, i cannot",
            "i cannot fulfill",
            "i can't assist with",
            "as an ai",
            "抱歉，我无法",
            "对不起，我无法"
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private static func isSimplifiedChineseTarget(_ target: String) -> Bool {
        let lower = target.lowercased()
        if lower.contains("traditional") || lower.contains("繁") || lower.contains("zh-hant") {
            return false
        }
        return lower.contains("chinese") || lower.contains("中文") || lower.contains("zh")
    }

    private static func isTraditionalChineseTarget(_ target: String) -> Bool {
        let lower = target.lowercased()
        return lower.contains("traditional") || lower.contains("繁") || lower.contains("zh-hant")
    }

    public static func cropContextImage(from image: CGImage, around quad: Quad) -> CGImage? {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW > 4, imgH > 4 else { return nil }
        let r = quad.boundingRect
        let marginX = max(0.20, r.width * 2.5)
        let marginY = max(0.20, r.height * 2.5)
        let normCrop = CGRect(
            x: max(0.0, r.minX - marginX),
            y: max(0.0, r.minY - marginY),
            width: min(1.0 - max(0.0, r.minX - marginX), r.width + marginX * 2.0),
            height: min(1.0 - max(0.0, r.minY - marginY), r.height + marginY * 2.0)
        )
        let pxRect = CGRect(
            x: normCrop.minX * imgW,
            y: normCrop.minY * imgH,
            width: max(8.0, normCrop.width * imgW),
            height: max(8.0, normCrop.height * imgH)
        ).integral
        return image.cropping(to: pxRect) ?? image
    }

    private static func limitImageDimension(_ image: CGImage, maxDimension: CGFloat) -> CGImage {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let longest = max(w, h)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let outW = max(1, Int((w * scale).rounded()))
        let outH = max(1, Int((h * scale).rounded()))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: space,
            bitmapInfo: info
        ) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage() ?? image
    }
}

// MARK: - Generable Structured Schemas (macro-free for CommandLineTools + Xcode compatibility)

#if canImport(FoundationModels)
@available(macOS 26.0, *)
private func fmOptionalContent(_ value: (any ConvertibleToGeneratedContent)?) -> GeneratedContent {
    if let value {
        return value.generatedContent
    }
    return GeneratedContent(kind: .null)
}

@available(macOS 26.0, *)
private struct FMGroupingItem: Generable, Sendable {
    var id: String
    var segmentIDs: [String]
    var translation: String?
    var isProse: Bool?
    var role: String?
    var align: String?

    static var generationSchema: GenerationSchema {
        GenerationSchema(
            type: FMGroupingItem.self,
            description: "One merged layout group of WordSegment IDs",
            properties: [
                GenerationSchema.Property(name: "id", description: "Short group ID such as g1, g2", type: String.self),
                GenerationSchema.Property(name: "segmentIDs", description: "Ordered list of WordSegment IDs in this group", type: [String].self),
                GenerationSchema.Property(name: "translation", description: "Optional natural translation of the merged group", type: String?.self),
                GenerationSchema.Property(name: "isProse", description: "Whether this group is prose body text", type: Bool?.self),
                GenerationSchema.Property(name: "role", description: "One of: heading, body, caption, badge, button", type: String?.self),
                GenerationSchema.Property(name: "align", description: "One of: leading, center, trailing", type: String?.self)
            ]
        )
    }

    init(
        id: String,
        segmentIDs: [String],
        translation: String? = nil,
        isProse: Bool? = nil,
        role: String? = nil,
        align: String? = nil
    ) {
        self.id = id
        self.segmentIDs = segmentIDs
        self.translation = translation
        self.isProse = isProse
        self.role = role
        self.align = align
    }

    init(_ content: GeneratedContent) throws {
        self.id = try content.value(String.self, forProperty: "id")
        self.segmentIDs = try content.value([String].self, forProperty: "segmentIDs")
        self.translation = try? content.value(String?.self, forProperty: "translation")
        self.isProse = try? content.value(Bool?.self, forProperty: "isProse")
        self.role = try? content.value(String?.self, forProperty: "role")
        self.align = try? content.value(String?.self, forProperty: "align")
    }

    var generatedContent: GeneratedContent {
        GeneratedContent(properties: [
            "id": id,
            "segmentIDs": segmentIDs,
            "translation": fmOptionalContent(translation),
            "isProse": fmOptionalContent(isProse),
            "role": fmOptionalContent(role),
            "align": fmOptionalContent(align)
        ])
    }
}

@available(macOS 26.0, *)
private struct FMGroupingResponse: Generable, Sendable {
    var groups: [FMGroupingItem]

    static var generationSchema: GenerationSchema {
        GenerationSchema(
            type: FMGroupingResponse.self,
            description: "Partition of all input segment IDs into layout groups",
            properties: [
                GenerationSchema.Property(name: "groups", description: "Ordered list of layout groups", type: [FMGroupingItem].self)
            ]
        )
    }

    init(groups: [FMGroupingItem]) {
        self.groups = groups
    }

    init(_ content: GeneratedContent) throws {
        self.groups = try content.value([FMGroupingItem].self, forProperty: "groups")
    }

    var generatedContent: GeneratedContent {
        GeneratedContent(properties: [
            "groups": groups
        ])
    }
}

@available(macOS 26.0, *)
private struct FMConciseRewriteResponse: Generable, Sendable {
    var rewritten: String

    static var generationSchema: GenerationSchema {
        GenerationSchema(
            type: FMConciseRewriteResponse.self,
            description: "Shortened translation preserving placeholders",
            properties: [
                GenerationSchema.Property(name: "rewritten", description: "Shortened translation preserving all ⟦A0⟧ placeholders and without LaTeX", type: String.self)
            ]
        )
    }

    init(rewritten: String) {
        self.rewritten = rewritten
    }

    init(_ content: GeneratedContent) throws {
        self.rewritten = try content.value(String.self, forProperty: "rewritten")
    }

    var generatedContent: GeneratedContent {
        GeneratedContent(properties: [
            "rewritten": rewritten
        ])
    }
}

@available(macOS 26.0, *)
private struct FMPhotoDisambiguationResponse: Generable, Sendable {
    var translation: String
    var sceneContext: String

    static var generationSchema: GenerationSchema {
        GenerationSchema(
            type: FMPhotoDisambiguationResponse.self,
            description: "Visual context disambiguated translation",
            properties: [
                GenerationSchema.Property(name: "translation", description: "Context-accurate concise translation matching the visual scene", type: String.self),
                GenerationSchema.Property(name: "sceneContext", description: "Brief 2-4 word description of the visual context", type: String.self)
            ]
        )
    }

    init(translation: String, sceneContext: String) {
        self.translation = translation
        self.sceneContext = sceneContext
    }

    init(_ content: GeneratedContent) throws {
        self.translation = try content.value(String.self, forProperty: "translation")
        self.sceneContext = try content.value(String.self, forProperty: "sceneContext")
    }

    var generatedContent: GeneratedContent {
        GeneratedContent(properties: [
            "translation": translation,
            "sceneContext": sceneContext
        ])
    }
}
#endif
