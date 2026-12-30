import CoreGraphics
import Foundation
import ImageIO
import SpotTransCore
import UniformTypeIdentifiers

/// Persists opt-in region-translation feedback captures into
/// `~/Library/Application Support/SpotTrans/dev-captures/<YYYYMMDD-HHmmss-shortID>/`.
/// - Default OFF in release builds unless the user enables "保存异常翻译" (or `PRESSTRANS_DEV_CAPTURES=1`).
/// - Unflagged recent captures are strictly capped at 50; disliked captures (`flagged.json`) are kept permanently
///   until manually cleared.
/// - Stores compact `layout-summary.json` (never multi-megabyte raw `[UInt8]` masks).
enum RegionDevCaptureRecorder {
    struct FeedbackStorageSummary: Sendable, Equatable {
        let recentCount: Int
        let flaggedCount: Int
        let totalBytes: Int64
    }

    static var isEnabled: Bool {
        if (ProcessInfo.processInfo.environment["SPOTTRANS_DEV_CAPTURES"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_DEV_CAPTURES"]) == "1" {
            return true
        }
        return ServicePreferences.anomalyFeedbackEnabled
    }

    static var baseDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("SpotTrans", isDirectory: true)
            .appendingPathComponent("dev-captures", isDirectory: true)
    }

    private static let store = RecorderActor()

    static func beginSession(
        sessionID: UUID,
        capturedImage: CGImage,
        screenRect: CGRect,
        engineMode: EngineMode,
        providerMode: TranslationProviderMode,
        model: String
    ) {
        guard isEnabled else { return }
        Task.detached(priority: .utility) {
            await store.beginSession(
                sessionID: sessionID,
                capturedImage: capturedImage,
                screenRect: screenRect,
                engineMode: engineMode,
                providerMode: providerMode,
                model: model
            )
        }
    }

    static func recordLLMExchange(
        sessionID: UUID?,
        stage: String,
        model: String,
        systemPrompt: String,
        userPrompt: String,
        rawResponse: String?,
        error: String? = nil
    ) {
        guard isEnabled, let sessionID else { return }
        Task.detached(priority: .utility) {
            await store.recordLLMExchange(
                sessionID: sessionID,
                stage: stage,
                model: model,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                rawResponse: rawResponse,
                error: error
            )
        }
    }

    static func completeV3Session(
        sessionID: UUID,
        scene: V3Scene,
        assets: V3RenderAssets,
        route: String,
        elapsedMs: Int,
        usage: UsageRecord?
    ) {
        guard isEnabled else { return }
        Task.detached(priority: .utility) {
            await store.completeV3Session(
                sessionID: sessionID,
                scene: scene,
                assets: assets,
                route: route,
                elapsedMs: elapsedMs,
                usage: usage
            )
        }
    }

    static func completeLegacyOrV2Session(
        sessionID: UUID,
        engineMode: String,
        route: String,
        elapsedMs: Int,
        unitCount: Int,
        translatedCount: Int,
        summaryNote: String? = nil
    ) {
        guard isEnabled else { return }
        Task.detached(priority: .utility) {
            await store.completeLegacyOrV2Session(
                sessionID: sessionID,
                engineMode: engineMode,
                route: route,
                elapsedMs: elapsedMs,
                unitCount: unitCount,
                translatedCount: translatedCount,
                summaryNote: summaryNote
            )
        }
    }

    static func failSession(sessionID: UUID, error: String, elapsedMs: Int) {
        guard isEnabled else { return }
        Task.detached(priority: .utility) {
            await store.failSession(sessionID: sessionID, error: error, elapsedMs: elapsedMs)
        }
    }

    static func setFlagged(_ flagged: Bool, for sessionID: UUID) async -> Bool {
        await store.setFlagged(flagged, for: sessionID)
    }

    static func storageSummary() async -> FeedbackStorageSummary {
        await store.storageSummary()
    }

    static func clearUnflagged() async {
        await store.clearUnflagged()
    }

    static func clearAll() async {
        await store.clearAll()
    }

    static func exportFeedbackZip(to destinationURL: URL) async throws -> Int {
        try await store.exportFeedbackZip(to: destinationURL)
    }
}

private actor RecorderActor {
    private let maxRetainedRecentSessions = 50
    private let maxIndexLines = 500
    private var sessionDirs: [UUID: URL] = [:]
    private var initialMeta: [UUID: [String: Any]] = [:]

    private static let timestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso
    }()

    private func isFlaggedDir(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("flagged.json").path)
    }

    private func sessionDirectories(in base: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return (vals?.isDirectory == true) && (vals?.isSymbolicLink != true)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func resolveSessionDir(for sessionID: UUID) -> URL? {
        if let cached = sessionDirs[sessionID],
           FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        let suffix = "-\(sessionID.uuidString.prefix(8).lowercased())"
        return sessionDirectories(in: RegionDevCaptureRecorder.baseDirectory)
            .first { $0.lastPathComponent.hasSuffix(suffix) }
    }

    func beginSession(
        sessionID: UUID,
        capturedImage: CGImage,
        screenRect: CGRect,
        engineMode: EngineMode,
        providerMode: TranslationProviderMode,
        model: String
    ) {
        let base = RegionDevCaptureRecorder.baseDirectory
        let fm = FileManager.default
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)

        let stamp = Self.timestampFormatter.string(from: Date())
        let folderName = "\(stamp)-\(sessionID.uuidString.prefix(8).lowercased())"
        let dir = base.appendingPathComponent(folderName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        sessionDirs[sessionID] = dir
        writePNG(capturedImage, to: dir.appendingPathComponent("input.png"))

        let meta: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "timestamp": Self.isoFormatter.string(from: Date()),
            "status": "started",
            "flagged": false,
            "engineMode": engineMode.rawValue,
            "providerMode": providerMode.rawValue,
            "model": model,
            "screenRect": [
                "x": screenRect.origin.x,
                "y": screenRect.origin.y,
                "width": screenRect.size.width,
                "height": screenRect.size.height
            ],
            "canvasSizePt": [
                "width": screenRect.size.width,
                "height": screenRect.size.height
            ],
            "imageWidthPx": capturedImage.width,
            "imageHeightPx": capturedImage.height
        ]
        initialMeta[sessionID] = meta
        writeJSON(meta, to: dir.appendingPathComponent("meta.json"))

        let latestLink = base.appendingPathComponent("latest")
        try? fm.removeItem(at: latestLink)
        try? fm.createSymbolicLink(atPath: latestLink.path, withDestinationPath: folderName)

        pruneOldSessions(in: base)
    }

    func recordLLMExchange(
        sessionID: UUID,
        stage: String,
        model: String,
        systemPrompt: String,
        userPrompt: String,
        rawResponse: String?,
        error: String?
    ) {
        guard let dir = sessionDirs[sessionID] else { return }
        var entry: [String: Any] = [
            "timestamp": Self.isoFormatter.string(from: Date()),
            "stage": stage,
            "model": model,
            "systemPrompt": systemPrompt,
            "userPrompt": userPrompt
        ]
        if let rawResponse { entry["rawResponse"] = rawResponse }
        if let error { entry["error"] = error }
        appendJSONLine(entry, to: dir.appendingPathComponent("llm-exchanges.jsonl"))
    }

    func completeV3Session(
        sessionID: UUID,
        scene: V3Scene,
        assets: V3RenderAssets,
        route: String,
        elapsedMs: Int,
        usage: UsageRecord?
    ) {
        guard let dir = sessionDirs[sessionID] else { return }

        writePNG(assets.renderedOverlayImage, to: dir.appendingPathComponent("output.png"))

        let unitSummaries: [[String: Any]] = scene.units.map { u in
            var item: [String: Any] = [
                "id": u.id,
                "containerID": u.containerID,
                "mode": u.mode.isFlow ? "flow" : "anchor(\(u.mode.anchorEdge.rawValue))",
                "modeReason": u.modeReason,
                "background": u.background.label,
                "isTranslatable": u.isTranslatable,
                "degradation": u.degradation.rawValue,
                "source": u.source
            ]
            if let t = u.translation { item["translation"] = t }
            if let cf = u.solved?.canvasFramePt {
                item["solvedFramePt"] = [cf.minX, cf.minY, cf.width, cf.height]
            }
            return item
        }
        let layoutSummary: [String: Any] = [
            "canvasSizePt": [scene.canvasSize.width, scene.canvasSize.height],
            "localPrepMs": scene.localPrepMs,
            "units": unitSummaries
        ]
        writeJSON(layoutSummary, to: dir.appendingPathComponent("layout-summary.json"))

        let translatable = scene.units.filter(\.isTranslatable)
        let drawnInPlace = translatable.filter { $0.degradation == .none && $0.solved != nil }
        let hoverUnits: [[String: Any]] = translatable.filter { $0.degradation == .hoverCard }.map { u in
            [
                "id": u.id,
                "mode": u.mode.isFlow ? "flow" : "anchor(\(u.mode.anchorEdge.rawValue))",
                "modeReason": u.modeReason,
                "background": u.background.label,
                "source": u.source,
                "translation": u.translation as Any
            ]
        }

        var meta = initialMeta[sessionID] ?? ["sessionID": sessionID.uuidString]
        meta["status"] = "ready"
        meta["flagged"] = isFlaggedDir(dir)
        meta["elapsedMs"] = elapsedMs
        meta["localPrepMs"] = scene.localPrepMs
        meta["route"] = route
        meta["unitCount"] = scene.units.count
        meta["translatableCount"] = translatable.count
        meta["drawnInPlaceCount"] = drawnInPlace.count
        meta["hoverCardCount"] = hoverUnits.count
        if let u = usage?.usage {
            meta["usage"] = ["input": u.input, "output": u.output, "total": u.total]
        }
        writeJSON(meta, to: dir.appendingPathComponent("meta.json"))

        let indexEntry: [String: Any] = [
            "timestamp": Self.isoFormatter.string(from: Date()),
            "folder": dir.lastPathComponent,
            "status": "ready",
            "engineMode": "v3",
            "route": route,
            "elapsedMs": elapsedMs,
            "localPrepMs": scene.localPrepMs,
            "unitCount": scene.units.count,
            "translatableCount": translatable.count,
            "drawnInPlaceCount": drawnInPlace.count,
            "hoverCardCount": hoverUnits.count
        ]
        appendBoundedJSONLine(indexEntry, to: RegionDevCaptureRecorder.baseDirectory.appendingPathComponent("index.jsonl"))
    }

    func completeLegacyOrV2Session(
        sessionID: UUID,
        engineMode: String,
        route: String,
        elapsedMs: Int,
        unitCount: Int,
        translatedCount: Int,
        summaryNote: String?
    ) {
        guard let dir = sessionDirs[sessionID] else { return }
        var meta = initialMeta[sessionID] ?? ["sessionID": sessionID.uuidString]
        meta["status"] = "ready"
        meta["flagged"] = isFlaggedDir(dir)
        meta["engineMode"] = engineMode
        meta["route"] = route
        meta["elapsedMs"] = elapsedMs
        meta["unitCount"] = unitCount
        meta["translatedCount"] = translatedCount
        if let summaryNote { meta["note"] = summaryNote }
        writeJSON(meta, to: dir.appendingPathComponent("meta.json"))

        let indexEntry: [String: Any] = [
            "timestamp": Self.isoFormatter.string(from: Date()),
            "folder": dir.lastPathComponent,
            "status": "ready",
            "engineMode": engineMode,
            "route": route,
            "elapsedMs": elapsedMs,
            "unitCount": unitCount,
            "translatedCount": translatedCount
        ]
        appendBoundedJSONLine(indexEntry, to: RegionDevCaptureRecorder.baseDirectory.appendingPathComponent("index.jsonl"))
    }

    func failSession(sessionID: UUID, error: String, elapsedMs: Int) {
        guard let dir = sessionDirs[sessionID] else { return }
        var meta = initialMeta[sessionID] ?? ["sessionID": sessionID.uuidString]
        meta["status"] = "error"
        meta["flagged"] = isFlaggedDir(dir)
        meta["elapsedMs"] = elapsedMs
        meta["error"] = error
        writeJSON(meta, to: dir.appendingPathComponent("meta.json"))

        let indexEntry: [String: Any] = [
            "timestamp": Self.isoFormatter.string(from: Date()),
            "folder": dir.lastPathComponent,
            "status": "error",
            "elapsedMs": elapsedMs,
            "error": error
        ]
        appendBoundedJSONLine(indexEntry, to: RegionDevCaptureRecorder.baseDirectory.appendingPathComponent("index.jsonl"))
    }

    func setFlagged(_ flagged: Bool, for sessionID: UUID) -> Bool {
        guard let dir = resolveSessionDir(for: sessionID) else { return false }
        let flagURL = dir.appendingPathComponent("flagged.json")
        if flagged {
            writeJSON([
                "flagged": true,
                "sessionID": sessionID.uuidString,
                "timestamp": Self.isoFormatter.string(from: Date())
            ], to: flagURL)
        } else {
            try? FileManager.default.removeItem(at: flagURL)
            pruneOldSessions(in: RegionDevCaptureRecorder.baseDirectory)
        }

        let metaURL = dir.appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: metaURL),
           var meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            meta["flagged"] = flagged
            writeJSON(meta, to: metaURL)
        }
        return true
    }

    func storageSummary() -> RegionDevCaptureRecorder.FeedbackStorageSummary {
        let base = RegionDevCaptureRecorder.baseDirectory
        let dirs = sessionDirectories(in: base)
        var flaggedCount = 0
        var recentCount = 0
        for dir in dirs {
            if isFlaggedDir(dir) {
                flaggedCount += 1
            } else {
                recentCount += 1
            }
        }
        var totalBytes: Int64 = 0
        if let enumerator = FileManager.default.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey])
                if vals?.isRegularFile == true {
                    totalBytes += Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
                }
            }
        }
        return RegionDevCaptureRecorder.FeedbackStorageSummary(
            recentCount: recentCount,
            flaggedCount: flaggedCount,
            totalBytes: totalBytes
        )
    }

    func clearUnflagged() {
        let base = RegionDevCaptureRecorder.baseDirectory
        let fm = FileManager.default
        let dirs = sessionDirectories(in: base)
        for dir in dirs where !isFlaggedDir(dir) {
            try? fm.removeItem(at: dir)
        }
        let remaining = sessionDirectories(in: base)
        if remaining.isEmpty {
            try? fm.removeItem(at: base.appendingPathComponent("latest"))
            try? fm.removeItem(at: base.appendingPathComponent("index.jsonl"))
        }
    }

    func clearAll() {
        sessionDirs.removeAll()
        initialMeta.removeAll()
        try? FileManager.default.removeItem(at: RegionDevCaptureRecorder.baseDirectory)
    }

    func exportFeedbackZip(to destinationURL: URL) throws -> Int {
        let base = RegionDevCaptureRecorder.baseDirectory
        let fm = FileManager.default
        let dirs = sessionDirectories(in: base)
        let flaggedDirs = dirs.filter { isFlaggedDir($0) }
        let selected = flaggedDirs.isEmpty ? Array(dirs.suffix(10)) : flaggedDirs
        guard !selected.isEmpty else {
            throw NSError(
                domain: "SpotTrans.FeedbackExport",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L("当前没有可导出的异常翻译记录")]
            )
        }

        let staging = fm.temporaryDirectory.appendingPathComponent("SpotTrans-Feedback-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        for dir in selected {
            try fm.copyItem(at: dir, to: staging.appendingPathComponent(dir.lastPathComponent, isDirectory: true))
        }
        let exportInfo: [String: Any] = [
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.0",
            "exportedAt": Self.isoFormatter.string(from: Date()),
            "flaggedOnly": !flaggedDirs.isEmpty,
            "sessionCount": selected.count
        ]
        writeJSON(exportInfo, to: staging.appendingPathComponent("export-info.json"))

        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--keepParent", staging.path, destinationURL.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(
                domain: "SpotTrans.FeedbackExport",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: L("打包反馈文件失败，请重试")]
            )
        }
        return selected.count
    }

    private func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    private func writeJSON(_ dict: [String: Any], to url: URL) {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    private func appendJSONLine(_ dict: [String: Any], to url: URL) {
        guard JSONSerialization.isValidJSONObject(dict),
              var data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return
        }
        data.append(0x0A)
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func appendBoundedJSONLine(_ dict: [String: Any], to url: URL) {
        appendJSONLine(dict, to: url)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if lines.count > maxIndexLines {
            let trimmed = lines.suffix(maxIndexLines).joined(separator: "\n") + "\n"
            try? trimmed.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func pruneOldSessions(in base: URL) {
        let fm = FileManager.default
        let unflagged = sessionDirectories(in: base).filter { !isFlaggedDir($0) }
        if unflagged.count > maxRetainedRecentSessions {
            for old in unflagged.prefix(unflagged.count - maxRetainedRecentSessions) {
                try? fm.removeItem(at: old)
            }
        }
    }
}
