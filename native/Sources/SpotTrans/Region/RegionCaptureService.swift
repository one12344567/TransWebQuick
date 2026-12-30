import AppKit
import ScreenCaptureKit
import SpotTransCore

/// Headless capture, JPEG encoding, local Vision OCR, and offline dictionary fallback for selected regions.
enum RegionCaptureService {
    static func captureImage(appKitRect: CGRect) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? appKitRect.maxY
        let cgRect = HighlightGeometry.appKitRect(appKitRect, primaryTop: primaryTop)
        guard !cgRect.isEmpty, cgRect.width >= 8, cgRect.height >= 8 else { return nil }
        if #available(macOS 15.2, *) {
            return try? await SCScreenshotManager.captureImage(in: cgRect)
        }
        // Fallback for macOS 14.0–15.1 using SCShareableContent + SCDisplay filter.
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        let midpoint = CGPoint(x: cgRect.midX, y: cgRect.midY)
        guard let display = content.displays.first(where: { $0.frame.contains(midpoint) })
                ?? content.displays.first(where: { $0.frame.intersects(cgRect) })
                ?? content.displays.first else {
            return nil
        }
        let localRect = CGRect(
            x: cgRect.minX - display.frame.minX,
            y: cgRect.minY - display.frame.minY,
            width: cgRect.width,
            height: cgRect.height
        ).intersection(CGRect(origin: .zero, size: display.frame.size))
        guard !localRect.isNull, localRect.width >= 8, localRect.height >= 8 else { return nil }
        let scale = NSScreen.screens.first(where: { $0.frame.contains(appKitRect.origin) })?.backingScaleFactor ?? 2.0
        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        config.width = max(1, Int((localRect.width * scale).rounded()))
        config.height = max(1, Int((localRect.height * scale).rounded()))
        config.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: [])
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    static func recognizeLocal(image: CGImage, canvasSize: CGSize) async throws -> RegionTranslationDocument {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await RegionTextRecognizer.recognize(image: image, canvasSize: canvasSize)
        }.value
    }

    static func recognizeLocalWithSceneCues(
        image: CGImage,
        canvasSize: CGSize,
        allowSceneLabels: Bool
    ) async throws -> (document: RegionTranslationDocument, sceneLabels: [String]) {
        let ocrTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await RegionTextRecognizer.recognize(image: image, canvasSize: canvasSize)
        }
        let sceneTask: Task<[String], Never>? = allowSceneLabels ? Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return [] }
            return SceneClassifier.classify(image: image)
        } : nil

        let doc = try await withTaskCancellationHandler {
            try await ocrTask.value
        } onCancel: {
            ocrTask.cancel()
            sceneTask?.cancel()
        }

        let labels: [String]
        if let sceneTask {
            labels = await SceneClassifier.awaitWithBudget(sceneTask, budgetMs: 20)
        } else {
            labels = []
        }
        return (doc, labels)
    }

    static func makePrewarmImage() -> CGImage? {
        let w = 400, h = 100
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "SpotTrans OCR", attributes: [.font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.black]))
        ctx.textPosition = CGPoint(x: 24, y: 38)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    /// Unified pre-encoding policy gate for all outbound region images.
    static func encodeJPEGDataURLGated(
        _ image: CGImage,
        kind: OutboundPayloadKind,
        explicitUserRetry: Bool = false,
        sendingPolicy: PrivacySendingPolicy = ServicePreferences.sendingPolicy,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.82
    ) -> String? {
        guard sendingPolicy.allows(kind, explicitUserRetry: explicitUserRetry) else {
            return nil
        }
        return encodeJPEGDataURL(image, maxDimension: maxDimension, quality: quality)
    }

    private static func encodeJPEGDataURL(_ image: CGImage, maxDimension: CGFloat = 1280, quality: CGFloat = 0.82) -> String? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0 else { return nil }

        let scale = min(1.0, maxDimension / max(srcW, srcH))
        let targetW = max(1, Int((srcW * scale).rounded()))
        let targetH = max(1, Int((srcH * scale).rounded()))

        let rep: NSBitmapImageRep
        if targetW == image.width && targetH == image.height {
            rep = NSBitmapImageRep(cgImage: image)
        } else {
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: targetW * 4,
                space: space,
                bitmapInfo: info
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            guard let scaled = ctx.makeImage() else { return nil }
            rep = NSBitmapImageRep(cgImage: scaled)
        }

        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            return nil
        }
        return "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
    }

    static func applySampledColors(
        to blocks: [LayoutTextBlock],
        from image: CGImage
    ) -> (blocks: [LayoutTextBlock], theme: RegionTranslationDocument.SurfaceTheme) {
        guard let sampler = RegionColorSampler(image: image) else {
            return (blocks, .light)
        }
        let colored = blocks.map { block -> LayoutTextBlock in
            var copy = block
            if copy.bgHex == nil || copy.fgHex == nil {
                let sampled = sampler.sampleColors(in: copy.box)
                copy.bgHex = copy.bgHex ?? sampled.bgHex
                copy.fgHex = copy.fgHex ?? sampled.fgHex
            }
            return copy
        }
        return (colored, sampler.overallTheme)
    }

    static func offlineTranslateBlocks(_ blocks: [LayoutTextBlock]) async -> [LayoutTextBlock] {
        var result: [LayoutTextBlock] = []
        result.reserveCapacity(blocks.count)
        for var block in blocks {
            block.translation = await offlineTranslateText(block.source)
            result.append(block)
        }
        return result
    }

    private static func offlineTranslateText(_ text: String) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let dict = DictionaryStore.shared else { return trimmed }
        let normalized = trimmed.replacingOccurrences(of: "\n", with: " ")
        let words = normalized.split(whereSeparator: \.isWhitespace)

        if words.count <= 4 {
            let lookup = await dict.lookup(normalized)
            if lookup.kind == .exact || lookup.kind == .inflected || lookup.kind == .phrase,
               let entry = lookup.entries.first {
                let concise = compactDictionaryMeaning(entry.translation)
                if !concise.isEmpty { return concise }
            }
        }

        if words.count <= 8 {
            var glosses: [String] = []
            var hits = 0
            for token in words {
                let cleaned = String(token).trimmingCharacters(in: .punctuationCharacters)
                guard !cleaned.isEmpty else { continue }
                let lookup = await dict.lookup(cleaned)
                if (lookup.kind == .exact || lookup.kind == .inflected), let entry = lookup.entries.first {
                    let short = compactDictionaryMeaning(entry.translation, maxChars: 10)
                    if !short.isEmpty {
                        glosses.append(short)
                        hits += 1
                        continue
                    }
                }
                glosses.append(cleaned)
            }
            if hits >= max(1, words.count / 2) {
                return glosses.joined(separator: " ")
            }
        }
        return trimmed
    }

    private static func compactDictionaryMeaning(_ raw: String, maxChars: Int = 24) -> String {
        let firstLine = raw.components(separatedBy: .newlines).first ?? raw
        let stripped = firstLine.replacingOccurrences(
            of: #"^[a-zA-Z]+\.\s*"#,
            with: "",
            options: .regularExpression
        )
        let firstClause = stripped.components(separatedBy: CharacterSet(charactersIn: ";；,，")).first ?? stripped
        let cleaned = firstClause.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxChars { return cleaned }
        return String(cleaned.prefix(maxChars))
    }

    static func inferTheme(from image: CGImage?) -> RegionTranslationDocument.SurfaceTheme {
        guard let image, let sampler = RegionColorSampler(image: image) else { return .light }
        return sampler.overallTheme
    }
}
