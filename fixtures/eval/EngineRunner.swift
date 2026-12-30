import AppKit
import Foundation
import SpotTransCore
import Vision

// MARK: - Engine-Agnostic Eval Export Schema

struct EvalRect: Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ r: CGRect) {
        self.x = Double(r.origin.x)
        self.y = Double(r.origin.y)
        self.width = Double(r.size.width)
        self.height = Double(r.size.height)
    }
}

struct EvalPoint: Codable {
    var x: Double
    var y: Double

    init(_ p: CGPoint) {
        self.x = Double(p.x)
        self.y = Double(p.y)
    }
}

struct EvalSolvedLine: Codable {
    var text: String
    var framePt: EvalRect
    var baselineY: Double
}

struct EvalUnit: Codable {
    var id: String
    var mode: String                 // "flow" | "anchor"
    var anchorEdge: String           // "leading" | "center" | "trailing"
    var backgroundKind: String       // "flat" | "gradient" | "textured"
    var styleGroupID: String
    var source: String
    var translation: String
    var isTranslatable: Bool
    var translatableSourceChars: Int
    var degradation: String          // "none" | "hoverCard" | "callout" | "preserveOriginal"
    var drawnAsTranslation: Bool
    var sourceBoxPt: EvalRect
    var sourceAnchorPt: EvalPoint
    var sourceAngleDeg: Double
    var solvedFramePt: EvalRect
    var solvedAnchorPt: EvalPoint
    var solvedAngleDeg: Double
    var finalFontPt: Double
    var inkHex: String
    var territoryRectsPt: [EvalRect]
    var lines: [EvalSolvedLine]
}

struct EvalLayoutDocument: Codable {
    var caseID: String
    var engine: String
    var canvasWidthPt: Double
    var canvasHeightPt: Double
    var pixelScale: Double
    var localPrepMs: Int
    var units: [EvalUnit]
}

// MARK: - Translation Cache & DeepSeek

final class EvalTranslationCache: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var entries: [String: String] = [:]

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.entries = decoded
        }
    }

    func get(caseID: String, source: String) -> String? {
        let norm = Self.normalize(source)
        lock.lock()
        defer { lock.unlock() }
        return entries["\(caseID)||\(norm)"] ?? entries[norm]
    }

    func set(caseID: String, source: String, translation: String) {
        let norm = Self.normalize(source)
        lock.lock()
        defer { lock.unlock() }
        entries["\(caseID)||\(norm)"] = translation
        if entries[norm] == nil {
            entries[norm] = translation
        }
    }

    func save() {
        lock.lock()
        let snapshot = entries
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: url)
        }
    }

    static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

private struct EvalV3TextBackend: V3TranslationBackend, Sendable {
    let apiKey: String?
    let caseID: String
    let cache: EvalTranslationCache

    func translate(
        units: [V3Unit],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        var out: [String: String] = [:]
        var missing: [V3Unit] = []
        for u in units {
            let plainSrc = V3TranslationProtocol.stripStyleTags(from: u.source)
            if let cached = cache.get(caseID: caseID, source: u.source), !cached.isEmpty {
                out[u.id] = cached
            } else if let plainCached = cache.get(caseID: caseID, source: plainSrc), !plainCached.isEmpty {
                out[u.id] = plainCached.replacingOccurrences(of: "**", with: "")
            } else {
                missing.append(u)
            }
        }
        if !missing.isEmpty, let apiKey {
            let sameLangClause = policy.sameLanguageTranslate
                ? "If all items are already purely in \(policy.targetLanguage), translate into \(policy.alternateLanguage)."
                : "Keep items already purely in \(effectiveTarget) natural in \(effectiveTarget)."
            let sys = """
            Translate every input line `ID|text` into \(effectiveTarget). \(sameLangClause)
            Rules:
            - `[C]` prefix: output concise pure \(effectiveTarget) WITHOUT parenthetical original English.
            - Preserve EVERY `⟦sN⟧...⟦/sN⟧` paired tag and EVERY `⟦AN⟧` atom token verbatim.
            - For any un-tagged inline math variables, subscripts/superscripts, or obvious OCR-misread short math symbols remaining in plain text (e.g. `between time to and t1` -> `在时刻 $t_0$ 到 $t_1$ 之间`, `fixed At` -> `固定的 $\\Delta t$`), wrap them in clean inline LaTeX `$...$`. NEVER leave bare `t_0` or `x^2` outside `$...$`.
            - Output ONLY `ID|translated text`.
            """
            let usr = missing.map { u in
                let raw = u.source.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = u.mode.isFlow ? "" : "[C] "
                return "\(u.id)|\(prefix)\(raw)"
            }.joined(separator: "\n")
            if let raw = try? await EngineRunner.callDeepSeek(system: sys, user: usr, key: apiKey) {
                let parsed = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                for u in missing {
                    if let t = parsed[u.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        out[u.id] = t
                        cache.set(caseID: caseID, source: u.source, translation: t)
                    }
                }
            }
        }
        return out
    }

    func rewriteConcise(
        units: [(unit: V3Unit, maxChars: Int)],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        var out: [String: String] = [:]
        var missing: [(unit: V3Unit, maxChars: Int)] = []
        for item in units {
            let key = "concise:\(item.maxChars)||\(item.unit.source)"
            if let cached = cache.get(caseID: caseID, source: key), !cached.isEmpty {
                out[item.unit.id] = cached
            } else {
                missing.append(item)
            }
        }
        if !missing.isEmpty, let apiKey {
            let sys = """
            Shorten each translation into concise \(effectiveTarget) within the given character budget `maxChars` without parenthetical English.
            Output ONLY `ID|concise translation`.
            """
            let usr = missing.map { item in
                let cur = (item.unit.translation ?? item.unit.source).replacingOccurrences(of: "\n", with: " ")
                return "\(item.unit.id)|[max \(item.maxChars) chars] src=\(item.unit.source) cur=\(cur)"
            }.joined(separator: "\n")
            if let raw = try? await EngineRunner.callDeepSeek(system: sys, user: usr, key: apiKey) {
                let parsed = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                for item in missing {
                    if let t = parsed[item.unit.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        out[item.unit.id] = t
                        cache.set(caseID: caseID, source: "concise:\(item.maxChars)||\(item.unit.source)", translation: t)
                    }
                }
            }
        }
        return out
    }
}

private struct EvalV2TextBackend: V2TextTranslationBackend, Sendable {
    let apiKey: String?
    let caseID: String
    let cache: EvalTranslationCache

    func streamTranslateGroups(
        _ units: [LayoutUnit],
        policy: TranslationPolicy,
        effectiveTarget: String,
        sceneLabels: [String],
        image: CGImage?,
        onGroupPartial: @escaping @Sendable (_ groupID: String, _ translations: [String: String]) async -> Void
    ) async throws -> [String: String] {
        var out: [String: String] = [:]
        var missing: [LayoutUnit] = []
        for u in units {
            let keyText = u.styledSource ?? u.source
            if let cached = cache.get(caseID: caseID, source: keyText) ?? cache.get(caseID: caseID, source: u.source),
               !cached.isEmpty,
               AtomDetector.validatePlaceholders(in: cached, expectedAtoms: u.atoms).isValid {
                out[u.id] = cached
            } else {
                missing.append(u)
            }
        }
        if !missing.isEmpty, let apiKey {
            let sameLangClause = policy.sameLanguageTranslate
                ? "If all items are already purely in \(policy.targetLanguage), translate into \(policy.alternateLanguage)."
                : "Keep items already purely in \(effectiveTarget) natural in \(effectiveTarget)."
            let sys = """
            Translate every input line `ID|text` into \(effectiveTarget). \(sameLangClause)
            Rules:
            - `[C]` prefix (diagrams, charts, tables, short UI labels): output concise pure \(effectiveTarget) WITHOUT parenthetical original English.
            - Preserve EVERY atom placeholder token like `⟦A0⟧`, `⟦A1⟧` VERBATIM in the translation.
            - Preserve `**bold**` markers on the exact corresponding translated phrases.
            - NEVER output raw LaTeX (`$...$`, `\\frac`, `\\alpha`, `_{}`, `^{}`).
            - Output ONLY `ID|translated text`.
            """
            let usr = missing.map { u in
                let raw = (u.styledSource ?? u.source)
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = (!u.isProse || u.isTableCell) ? "[C] " : ""
                return "\(u.id)|\(prefix)\(raw)"
            }.joined(separator: "\n")
            if let raw = try? await EngineRunner.callDeepSeek(system: sys, user: usr, key: apiKey) {
                let parsed = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                for u in missing {
                    if let t = parsed[u.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !t.isEmpty,
                       AtomDetector.validatePlaceholders(in: t, expectedAtoms: u.atoms).isValid {
                        out[u.id] = t
                        cache.set(caseID: caseID, source: u.styledSource ?? u.source, translation: t)
                    }
                }
            }
        }
        var byGroup: [String: [String: String]] = [:]
        for u in units {
            if let t = out[u.id] {
                byGroup[u.groupID, default: [:]][u.id] = t
            }
        }
        for (gid, map) in byGroup {
            await onGroupPartial(gid, map)
        }
        return out
    }
}

private struct EvalV2ConciseBackend: V2ConciseRewriteBackend, Sendable {
    let apiKey: String?
    func rewriteConcise(unit: LayoutUnit, currentTranslation: String, maxEmWidthRatio: Double, effectiveTarget: String) async throws -> String? {
        guard let apiKey else { return nil }
        let placeholders = unit.atoms.map(\.placeholder)
        let phRule = placeholders.isEmpty ? "Do not add any ⟦A0⟧ placeholders." : "Preserve EVERY placeholder token verbatim: \(placeholders.joined(separator: ", "))."
        let targetLen = max(4, Int((Double(currentTranslation.count) * max(0.35, min(0.9, maxEmWidthRatio))).rounded()))
        let sys = "Shorten the given \(effectiveTarget) translation to roughly \(targetLen) characters while keeping core meaning. \(phRule) Output ONLY the shortened translation string."
        let usr = "Source: \(unit.source)\nCurrent: \(currentTranslation)"
        let raw = try await EngineRunner.callDeepSeek(system: sys, user: usr, key: apiKey)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, AtomDetector.validatePlaceholders(in: trimmed, expectedAtoms: unit.atoms).isValid else { return nil }
        return trimmed
    }
}

// MARK: - Runner

@main struct EngineRunner {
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
            throw NSError(domain: "DeepSeek", code: code)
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

    static func savePNG(_ image: CGImage, to url: URL) throws {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    static func anchorPoint(for rect: CGRect, edge: String) -> CGPoint {
        switch edge {
        case "center": return CGPoint(x: rect.midX, y: rect.midY)
        case "trailing": return CGPoint(x: rect.maxX, y: rect.midY)
        default: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    static func alignString(_ a: LayoutTextBlock.TextAlign) -> String {
        switch a {
        case .leading: return "leading"
        case .center: return "center"
        case .trailing: return "trailing"
        }
    }

    static func translatableCount(_ text: String) -> Int {
        let stripped = LayoutTextBlock.plainCopyText(text)
            .replacingOccurrences(of: #"⟦[A-Za-z0-9_]+⟧"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"⟦/?s\d+⟧"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.count
    }

    static func renderDebugOverlay(
        origImage: CGImage,
        canvasSize: CGSize,
        scale: CGFloat,
        units: [EvalUnit]
    ) -> CGImage? {
        let w = origImage.width
        let h = origImage.height
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else {
            return nil
        }
        ctx.draw(origImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)

        for u in units {
            let srcRect = CGRect(x: u.sourceBoxPt.x, y: u.sourceBoxPt.y, width: u.sourceBoxPt.width, height: u.sourceBoxPt.height)
            let frameRect = CGRect(x: u.solvedFramePt.x, y: u.solvedFramePt.y, width: u.solvedFramePt.width, height: u.solvedFramePt.height)

            // Territory rects
            ctx.setStrokeColor(CGColor(red: 0.1, green: 0.7, blue: 0.2, alpha: 0.65))
            ctx.setLineWidth(1.0)
            for tr in u.territoryRectsPt {
                ctx.stroke(CGRect(x: tr.x, y: tr.y, width: tr.width, height: tr.height))
            }

            // Source box (blue dashed)
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(red: 0.15, green: 0.45, blue: 0.95, alpha: 0.7))
            ctx.setLineDash(phase: 0, lengths: [3, 2])
            ctx.stroke(srcRect)
            ctx.restoreGState()

            // Solved box (orange if drawn, gray if degraded)
            if u.drawnAsTranslation {
                ctx.setStrokeColor(CGColor(red: 0.95, green: 0.45, blue: 0.1, alpha: 0.9))
            } else {
                ctx.setStrokeColor(CGColor(red: 0.55, green: 0.55, blue: 0.6, alpha: 0.7))
            }
            ctx.setLineWidth(1.0)
            ctx.stroke(frameRect)

            // Label badge
            let tag = "\(u.mode == "flow" ? "F" : "A")|\(u.styleGroupID)|\(Int(u.finalFontPt.rounded()))pt|\(u.backgroundKind.prefix(4))"
            let attr = NSAttributedString(
                string: tag,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .semibold),
                    .foregroundColor: NSColor.white,
                    .backgroundColor: NSColor.black.withAlphaComponent(0.72)
                ]
            )
            let line = CTLineCreateWithAttributedString(attr)
            ctx.saveGState()
            ctx.translateBy(x: srcRect.minX, y: max(9, srcRect.minY - 2))
            ctx.scaleBy(x: 1, y: -1)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
        ctx.restoreGState()
        return ctx.makeImage()
    }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        var engine = "v1"
        var datasetPath = "fixtures/visual-suite"
        var outPath = "test-results/eval/v1"
        var cachePath = "fixtures/eval/cache/translations.json"
        var cjkScale: Double = V3StyleGrouper.defaultCJKFontScale
        var v3Fallback: V3FallbackPolicy = .hoverCard

        var i = 1
        let args = CommandLine.arguments
        while i < args.count {
            switch args[i] {
            case "--engine":
                if i + 1 < args.count { engine = args[i + 1]; i += 1 }
            case "--dataset":
                if i + 1 < args.count { datasetPath = args[i + 1]; i += 1 }
            case "--out":
                if i + 1 < args.count { outPath = args[i + 1]; i += 1 }
            case "--cache":
                if i + 1 < args.count { cachePath = args[i + 1]; i += 1 }
            case "--cjk-scale":
                if i + 1 < args.count, let v = Double(args[i + 1]) { cjkScale = v; i += 1 }
            case "--v3-fallback":
                if i + 1 < args.count {
                    v3Fallback = (args[i + 1] == "overflow") ? .overflowAndPillFill : .hoverCard
                    i += 1
                }
            default:
                break
            }
            i += 1
        }

        let datasetURL = URL(fileURLWithPath: datasetPath, isDirectory: true)
        let outURL = URL(fileURLWithPath: outPath, isDirectory: true)
        let cacheURL = URL(fileURLWithPath: cachePath)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let cache = EvalTranslationCache(url: cacheURL)
        let apiKey = loadEnvKey()
        let policy = TranslationPolicy(
            targetLanguage: "Simplified Chinese",
            explanationLanguage: "Simplified Chinese",
            sameLanguageTranslate: true,
            alternateLanguage: "English"
        )

        let files = try FileManager.default.contentsOfDirectory(at: datasetURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "png" && !$0.lastPathComponent.contains("-mask") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for fileURL in files {
            let caseID = fileURL.deletingPathExtension().lastPathComponent
            let im = try loadCGImage(fileURL.path)
            let scale: CGFloat = 2.0
            let canvasSize = CGSize(width: CGFloat(im.width) / scale, height: CGFloat(im.height) / scale)

            if engine == "v1" || engine == "legacy" {
                let (layout1, img1) = try await runV1Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cache: cache, apiKey: apiKey, policy: policy)
                let (_, img2) = try await runV1Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cache: cache, apiKey: apiKey, policy: policy)
                try savePNG(img1, to: outURL.appendingPathComponent("\(caseID)-output.png"))
                try savePNG(img2, to: outURL.appendingPathComponent("\(caseID)-output-run2.png"))
                if let dbg = renderDebugOverlay(origImage: im, canvasSize: canvasSize, scale: scale, units: layout1.units) {
                    try savePNG(dbg, to: outURL.appendingPathComponent("\(caseID)-debug.png"))
                }
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(layout1).write(to: outURL.appendingPathComponent("\(caseID)-layout.json"))
                print("[eval:\(engine)] \(caseID): units=\(layout1.units.count) prepMs=\(layout1.localPrepMs)")
            } else if engine == "v2" {
                let (layout1, img1) = try await runV2Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cache: cache, apiKey: apiKey, policy: policy)
                let (_, img2) = try await runV2Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cache: cache, apiKey: apiKey, policy: policy)
                try savePNG(img1, to: outURL.appendingPathComponent("\(caseID)-output.png"))
                try savePNG(img2, to: outURL.appendingPathComponent("\(caseID)-output-run2.png"))
                if let dbg = renderDebugOverlay(origImage: im, canvasSize: canvasSize, scale: scale, units: layout1.units) {
                    try savePNG(dbg, to: outURL.appendingPathComponent("\(caseID)-debug.png"))
                }
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(layout1).write(to: outURL.appendingPathComponent("\(caseID)-layout.json"))
                print("[eval:\(engine)] \(caseID): units=\(layout1.units.count) prepMs=\(layout1.localPrepMs)")
            } else if engine == "v3" {
                let (layout1, img1, dbg1) = try await runV3Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cjkScale: cjkScale, v3Fallback: v3Fallback, cache: cache, apiKey: apiKey, policy: policy)
                let (_, img2, _) = try await runV3Once(caseID: caseID, image: im, canvasSize: canvasSize, scale: scale, cjkScale: cjkScale, v3Fallback: v3Fallback, cache: cache, apiKey: apiKey, policy: policy)
                try savePNG(img1, to: outURL.appendingPathComponent("\(caseID)-output.png"))
                try savePNG(img2, to: outURL.appendingPathComponent("\(caseID)-output-run2.png"))
                if let dbg = dbg1 ?? renderDebugOverlay(origImage: im, canvasSize: canvasSize, scale: scale, units: layout1.units) {
                    try savePNG(dbg, to: outURL.appendingPathComponent("\(caseID)-debug.png"))
                }
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(layout1).write(to: outURL.appendingPathComponent("\(caseID)-layout.json"))
                print("[eval:\(engine)] \(caseID): units=\(layout1.units.count) prepMs=\(layout1.localPrepMs)")
            } else {
                throw NSError(domain: "EngineRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported engine: \(engine)"])
            }
        }
        cache.save()
    }

    @MainActor static func runV1Once(
        caseID: String,
        image: CGImage,
        canvasSize: CGSize,
        scale: CGFloat,
        cache: EvalTranslationCache,
        apiKey: String?,
        policy: TranslationPolicy
    ) async throws -> (EvalLayoutDocument, CGImage) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var doc = try await RegionCaptureService.recognizeLocal(image: image, canvasSize: canvasSize)
        let prepMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)

        let translatable = doc.blocks.filter { !$0.isCodeIdentifier && !RegionBlockMerger.isPureMathOrNumeric($0.source) }
        var missing: [LayoutTextBlock] = []
        for idx in doc.blocks.indices {
            let b = doc.blocks[idx]
            if let cached = cache.get(caseID: caseID, source: b.styledSource ?? b.source) ?? cache.get(caseID: caseID, source: b.source), !cached.isEmpty {
                doc.blocks[idx].translation = cached
            } else if translatable.contains(where: { $0.id == b.id }) {
                missing.append(b)
            }
        }
        if !missing.isEmpty, let apiKey {
            let target = RegionTranslationCache.resolveEffectiveTargetLanguage(blocks: missing, policy: policy)
            let sys = RegionTranslationCodec.compactTextSystemPrompt(policy: policy, effectiveTarget: target)
            let usr = RegionTranslationCodec.compactTextUserPayload(blocks: missing)
            if let raw = try? await callDeepSeek(system: sys, user: usr, key: apiKey) {
                let updates = RegionTranslationCodec.parseCompactUpdates(from: raw, isFinal: true)
                for idx in doc.blocks.indices {
                    let id = doc.blocks[idx].id
                    if let t = updates[id], !t.isEmpty {
                        doc.blocks[idx].translation = t
                        cache.set(caseID: caseID, source: doc.blocks[idx].styledSource ?? doc.blocks[idx].source, translation: t)
                    }
                }
            }
        }

        let solved = RegionLayoutSolver.solve(document: doc, canvasSize: canvasSize)
        let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: canvasSize))
        store.inject(image, doc)
        store.showOriginal = false
        guard let cg = raster(store, scale: scale) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let units: [EvalUnit] = solved.map { s in
            let b = s.block
            let srcRect = b.box.rect(in: canvasSize)
            let isTrans = !b.isCodeIdentifier && !RegionBlockMerger.isPureMathOrNumeric(b.source)
            let isUnchanged = b.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(b.source.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            let drawn = isTrans && !s.keepOriginalVisual && !s.useCallout && !isUnchanged && !b.translation.isEmpty
            let deg: String = s.keepOriginalVisual ? "preserveOriginal" : (s.useCallout ? "callout" : "none")
            let mode = (b.lines >= 2 && b.role == .body && abs(b.angleDeg) < 2.0) ? "flow" : "anchor"
            let edge = alignString(b.align)
            let bgKind = (doc.bgUniformity ?? 0) >= 0.72 ? "flat" : "gradient"
            let drawnFrame = s.useCallout ? (s.calloutFrame ?? s.frame) : s.frame
            let lineTexts = s.refittedLines ?? [LayoutTextBlock.plainCopyText(b.translation)]
            let lh = drawnFrame.height / CGFloat(max(1, lineTexts.count))
            let lines = lineTexts.enumerated().map { lIdx, lt in
                let lr = CGRect(x: drawnFrame.minX, y: drawnFrame.minY + CGFloat(lIdx) * lh, width: drawnFrame.width, height: lh)
                return EvalSolvedLine(text: lt, framePt: EvalRect(lr), baselineY: Double(lr.maxY - s.fontSize * 0.2))
            }
            return EvalUnit(
                id: b.id,
                mode: mode,
                anchorEdge: edge,
                backgroundKind: bgKind,
                styleGroupID: "\(b.role.rawValue)_\(Int((s.fontSize * 2).rounded()))",
                source: b.source,
                translation: b.translation,
                isTranslatable: isTrans,
                translatableSourceChars: isTrans ? translatableCount(b.source) : 0,
                degradation: deg,
                drawnAsTranslation: drawn,
                sourceBoxPt: EvalRect(srcRect),
                sourceAnchorPt: EvalPoint(anchorPoint(for: srcRect, edge: edge)),
                sourceAngleDeg: b.angleDeg,
                solvedFramePt: EvalRect(drawnFrame),
                solvedAnchorPt: EvalPoint(anchorPoint(for: drawnFrame, edge: edge)),
                solvedAngleDeg: s.angleDeg,
                finalFontPt: Double(s.fontSize),
                inkHex: b.fgHex ?? "#18181B",
                territoryRectsPt: [EvalRect(drawnFrame)],
                lines: lines
            )
        }
        return (EvalLayoutDocument(
            caseID: caseID,
            engine: "v1",
            canvasWidthPt: Double(canvasSize.width),
            canvasHeightPt: Double(canvasSize.height),
            pixelScale: Double(scale),
            localPrepMs: prepMs,
            units: units
        ), cg)
    }

    @MainActor static func runV3Once(
        caseID: String,
        image: CGImage,
        canvasSize: CGSize,
        scale: CGFloat,
        cjkScale: Double,
        v3Fallback: V3FallbackPolicy,
        cache: EvalTranslationCache,
        apiKey: String?,
        policy: TranslationPolicy
    ) async throws -> (EvalLayoutDocument, CGImage, CGImage?) {
        let backend = EvalV3TextBackend(apiKey: apiKey, caseID: caseID, cache: cache)
        let result = try await V3Pipeline.run(
            image: image,
            canvasSize: canvasSize,
            scale: scale,
            cjkFontScale: cjkScale,
            policy: policy,
            backend: backend,
            renderDebugOverlay: true,
            fallbackPolicy: v3Fallback
        )
        let scene = result.scene
        let groupMap = Dictionary(uniqueKeysWithValues: scene.styleGroups.map { ($0.id, $0) })
        let units: [EvalUnit] = scene.units.map { u in
            let srcRect = u.quad.boundingRectPt(in: canvasSize)
            let trans = u.translation ?? ""
            let plainSrc = V3TranslationProtocol.stripStyleTags(from: u.source)
                .replacingOccurrences(of: #"⟦A\d+⟧"#, with: "\u{FFFC}", options: .regularExpression)
            let isUnchanged = trans.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(plainSrc.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            let drawn = u.isTranslatable && u.degradation == .none && u.solved != nil && !isUnchanged && !trans.isEmpty
            let deg = u.degradation == .hoverCard ? "hoverCard" : "none"
            let mode = u.mode.isFlow ? "flow" : "anchor"
            let edge = u.mode.anchorEdge.rawValue
            let bgKind = u.background.label
            let frameRect = u.solved?.canvasFramePt ?? srcRect
            let angle = u.quad.angleDeg(in: canvasSize)
            let fontPt = u.solved?.fontPt ?? (groupMap[u.styleGroupID]?.style.fontPt ?? 12.0)
            let inkHex = groupMap[u.styleGroupID]?.style.ink.hex ?? "#18181B"
            let terrRects = u.territory.toRectsPt().map { EvalRect($0) }
            let lines = (u.solved?.lines ?? []).map { l in
                EvalSolvedLine(text: l.text, framePt: EvalRect(l.framePt), baselineY: Double(l.baselineOriginPt.y))
            }
            return EvalUnit(
                id: u.id,
                mode: mode,
                anchorEdge: edge,
                backgroundKind: bgKind,
                styleGroupID: u.styleGroupID,
                source: u.source,
                translation: trans,
                isTranslatable: u.isTranslatable,
                translatableSourceChars: u.isTranslatable ? translatableCount(u.source) : 0,
                degradation: deg,
                drawnAsTranslation: drawn,
                sourceBoxPt: EvalRect(srcRect),
                sourceAnchorPt: EvalPoint(anchorPoint(for: srcRect, edge: edge)),
                sourceAngleDeg: angle,
                solvedFramePt: EvalRect(frameRect),
                solvedAnchorPt: EvalPoint(anchorPoint(for: frameRect, edge: edge)),
                solvedAngleDeg: u.solved?.angleDeg ?? angle,
                finalFontPt: fontPt,
                inkHex: inkHex,
                territoryRectsPt: drawn ? (terrRects.isEmpty ? [EvalRect(frameRect)] : terrRects) : [],
                lines: lines
            )
        }
        return (EvalLayoutDocument(
            caseID: caseID,
            engine: "v3",
            canvasWidthPt: Double(canvasSize.width),
            canvasHeightPt: Double(canvasSize.height),
            pixelScale: Double(scale),
            localPrepMs: scene.localPrepMs,
            units: units
        ), result.assets.renderedOverlayImage, result.assets.debugOverlayImage)
    }

    @MainActor static func runV2Once(
        caseID: String,
        image: CGImage,
        canvasSize: CGSize,
        scale: CGFloat,
        cache: EvalTranslationCache,
        apiKey: String?,
        policy: TranslationPolicy
    ) async throws -> (EvalLayoutDocument, CGImage) {
        let backends = V2PipelineBackends(
            appleTranslation: AppleTranslationProvider(fallbackBackend: AppleFoundationAdjudicator()),
            appleFoundationTranslation: AppleFoundationAdjudicator(),
            appleFoundationAdjudication: AppleFoundationAdjudicator(),
            appleFoundationConcise: AppleFoundationAdjudicator(),
            onlineTranslation: EvalV2TextBackend(apiKey: apiKey, caseID: caseID, cache: cache),
            onlineAdjudication: nil,
            onlineConcise: EvalV2ConciseBackend(apiKey: apiKey),
            offlineFallback: nil
        )
        let sendingPolicy = PrivacySendingPolicy(mode: .allowText, sendSurroundingContext: false)
        let result = try await V2PipelineEngine.run(
            image: image,
            canvasSize: canvasSize,
            policy: policy,
            sendingPolicy: sendingPolicy,
            providerMode: .online,
            enableModelAdjudication: false,
            enableElasticCanvas: false,
            backends: backends
        )
        let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: canvasSize))
        store.injectV2(image, scene: result.scene, assets: result.assets)
        store.showOriginal = false
        guard let cg = raster(store, scale: scale) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let units: [EvalUnit] = result.scene.units.map { u in
            let srcRect = u.quad.boundingRectPt(in: canvasSize)
            let isTrans = !u.isStandaloneFormulaOrCode && !u.isCurvedOrWordArt
            let trans = u.translation ?? ""
            let plainSrc = V3TranslationProtocol.stripStyleTags(from: u.source)
                .replacingOccurrences(of: #"⟦A\d+⟧"#, with: "\u{FFFC}", options: .regularExpression)
            let isUnchanged = trans.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(plainSrc.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            let drawn = isTrans && (u.degradation == .inPlace || u.degradation == .elasticCanvas) && !isUnchanged && !trans.isEmpty
            let deg: String = switch u.degradation {
            case .inPlace: "none"
            case .elasticCanvas: "none"
            case .lens: "hoverCard"
            case .preserveOriginal: "preserveOriginal"
            }
            let bgKind: String = switch u.bgModel {
            case .solid: "flat"
            case .linearGradient2D: "gradient"
            case .textured: "textured"
            }
            let mode = (u.isProse && !u.isTableCell) ? "flow" : "anchor"
            let edge = alignString(u.align)
            let frameRect = u.solvedLayout?.canvasFramePt ?? srcRect
            let angle = u.quad.angleDeg(in: canvasSize)
            let lines: [EvalSolvedLine] = (u.solvedLayout?.lines ?? []).map { l in
                let f = CGRect(x: frameRect.minX + l.boundsPt.minX, y: frameRect.minY + l.boundsPt.minY, width: l.boundsPt.width, height: l.boundsPt.height)
                return EvalSolvedLine(text: l.text, framePt: EvalRect(f), baselineY: Double(frameRect.minY + l.originPt.y))
            }
            return EvalUnit(
                id: u.id,
                mode: mode,
                anchorEdge: edge,
                backgroundKind: bgKind,
                styleGroupID: u.styleGroupID,
                source: u.source,
                translation: trans,
                isTranslatable: isTrans,
                translatableSourceChars: isTrans ? translatableCount(u.source) : 0,
                degradation: deg,
                drawnAsTranslation: drawn,
                sourceBoxPt: EvalRect(srcRect),
                sourceAnchorPt: EvalPoint(anchorPoint(for: srcRect, edge: edge)),
                sourceAngleDeg: angle,
                solvedFramePt: EvalRect(frameRect),
                solvedAnchorPt: EvalPoint(anchorPoint(for: frameRect, edge: edge)),
                solvedAngleDeg: angle,
                finalFontPt: u.solvedLayout?.fontPt ?? u.resolvedFontPt,
                inkHex: u.fgHex,
                territoryRectsPt: [EvalRect(frameRect)],
                lines: lines
            )
        }
        return (EvalLayoutDocument(
            caseID: caseID,
            engine: "v2",
            canvasWidthPt: Double(canvasSize.width),
            canvasHeightPt: Double(canvasSize.height),
            pixelScale: Double(scale),
            localPrepMs: result.metrics.localPrepMs,
            units: units
        ), cg)
    }
}
