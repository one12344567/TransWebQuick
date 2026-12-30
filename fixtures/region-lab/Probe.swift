import AppKit
import SpotTransCore
import Vision

struct Scene: Decodable {
    let id: String
    let scale: CGFloat
    let width, height: CGFloat
    let labels: [Label]
    struct Label: Decodable { let src, dst: String }

    func replacement(_ source: String) -> String {
        func norm(_ str: String) -> String {
            str.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let key = norm(source)
        for start in labels.indices {
            var text = "", result = ""
            for label in labels[start...] {
                text += (text.isEmpty ? "" : " ") + norm(label.src)
                if !key.hasPrefix(text) { break }
                result += label.dst
                if text == key { return result }
            }
        }
        return source
    }

    var size: CGSize { CGSize(width: width, height: height) }

    func image() throws -> CGImage {
        let url = URL(fileURLWithPath: "assets/\(id).png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let im = CGImageSourceCreateImageAtIndex(src, 0, nil),
              im.width == Int(width * scale), im.height == Int(height * scale)
        else { throw CocoaError(.fileReadCorruptFile) }
        return im
    }
}

@main struct Probe {
    static func parseEngineMode() -> EngineMode {
        let raw = (ProcessInfo.processInfo.environment["SPOTTRANS_ENGINE"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_ENGINE"])?.lowercased() ?? "v2"
        return EngineMode(rawValue: raw) ?? .v2
    }

    static func performOCR(on srgb: CGImage) throws -> [VNRecognizedTextObservation] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.minimumTextHeight = min(req.minimumTextHeight, 8.0 / Float(max(1, srgb.height)))
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        req.recognitionLanguages = ["zh-Hans", "en-US", "ja-JP", "ko-KR"]
        try VNImageRequestHandler(cgImage: srgb, options: [:]).perform([req])
        return req.results ?? []
    }

    static func timedLegacy(_ image: CGImage, _ size: CGSize) async throws -> (RegionTranslationDocument, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let doc = try await RegionCaptureService.recognizeLocal(image: image, canvasSize: size)
        return (doc, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }

    static func timedV2Local(_ image: CGImage, _ size: CGSize) async throws -> (RegionTranslationDocument, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let srgb = LocalCoordinateSystem.normalizeSRGB(image)
        let obs = try performOCR(on: srgb)
        let segments = await LocalCoordinateSystem.extractWordSegments(from: srgb, canvasSize: size, observations: obs)
        let docAnalysis = await DocumentStructureVoter.analyze(image: srgb, segments: segments, canvasSize: size)
        let buf = RGBA8Buffer(cgImage: srgb)
        let grouping = UnitGrouper.finalizeUnits(
            segments: docAnalysis.segments,
            documentHints: docAnalysis.hints,
            adjudication: nil,
            buffer: buf,
            canvasSize: size,
            effectiveTarget: "Chinese (Simplified)"
        )
        let ink = InkLayering.process(image: srgb, units: grouping.units, canvasSize: size)
        _ = TerritoryMapBuilder.build(
            units: ink.units,
            canvasSize: size,
            sourceBuffer: buf,
            protectedPixelMask: ink.protectedMask
        )
        let scene = SceneIR(
            canvasSize: size,
            segments: docAnalysis.segments,
            candidateEdges: grouping.candidateEdges,
            units: ink.units,
            styleGroups: grouping.styleGroups
        )
        return (scene.toLegacyDocument(), Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }

    static func resolvedSourceText(for unit: LayoutUnit) -> String {
        var s = LayoutTextBlock.stripBoldMarkers(unit.source)
        for atom in unit.atoms {
            s = s.replacingOccurrences(of: atom.placeholder, with: atom.sourceHint)
        }
        return s
    }

    static func adaptReplacement(_ rep: String, for unit: LayoutUnit) -> String? {
        if unit.atoms.isEmpty { return rep }
        if AtomDetector.validatePlaceholders(in: rep, expectedAtoms: unit.atoms).isValid {
            return rep
        }
        var adjusted = rep
        for atom in unit.atoms where !atom.sourceHint.isEmpty {
            if let r = adjusted.range(of: atom.sourceHint) {
                adjusted.replaceSubrange(r, with: atom.placeholder)
            }
        }
        if AtomDetector.validatePlaceholders(in: adjusted, expectedAtoms: unit.atoms).isValid {
            return adjusted
        }
        return nil
    }

    @MainActor static func main() async throws {
        let mode = CommandLine.arguments[1]
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let engine = parseEngineMode()
        let cases = try JSONDecoder().decode([Scene].self, from: Data(contentsOf: URL(fileURLWithPath: "assets/truth.json")))

        if mode != "suite" {
            let sample = cases.first { $0.id == "paper" }!
            let im = try sample.image()
            var prep = 0.0
            if mode == "warm" {
                let tiny = cases.first { $0.id == "seed" }!
                prep = engine == .v2
                    ? try await timedV2Local(tiny.image(), tiny.size).1
                    : try await timedLegacy(tiny.image(), tiny.size).1
            }
            var ms: [Double] = [], counts: [Int] = []
            for _ in 0..<3 {
                let (d, t) = engine == .v2
                    ? try await timedV2Local(im, sample.size)
                    : try await timedLegacy(im, sample.size)
                ms.append(t)
                counts.append(d.blocks.count)
            }
            let record: [String: Any] = ["mode": mode, "prep": prep, "ms": ms, "counts": counts]
            print(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
            return
        }

        _ = NSApplication.shared
        for scene in cases where scene.id != "seed" {
            let im = try scene.image()
            if engine == .legacy {
                try await runLegacyScene(scene, im: im, out: out)
            } else {
                try await runV2Scene(scene, im: im, out: out)
            }
        }
        let bad = RegionTranslationCodec.parseCompactUpdates(from: "a|第一版\na|覆盖\nunknown|越界\nb|\n")
        print("codec", bad)
    }

    @MainActor static func runV2Scene(_ scene: Scene, im: CGImage, out: URL) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        let srgb = LocalCoordinateSystem.normalizeSRGB(im)
        let obs = try performOCR(on: srgb)
        let segments = await LocalCoordinateSystem.extractWordSegments(from: srgb, canvasSize: scene.size, observations: obs)
        let docAnalysis = await DocumentStructureVoter.analyze(image: srgb, segments: segments, canvasSize: scene.size)
        let sourceBuffer = RGBA8Buffer(cgImage: srgb)
        let colorSampler = RegionColorSampler(image: srgb)
        let grouping = UnitGrouper.finalizeUnits(
            segments: docAnalysis.segments,
            documentHints: docAnalysis.hints,
            adjudication: nil,
            buffer: sourceBuffer,
            canvasSize: scene.size,
            effectiveTarget: "Chinese (Simplified)"
        )
        let recognizeMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6

        // Isolate rendering/erasure/grouping from LLM variability using truth.json replacements
        var units = grouping.units
        var substituted = 0
        for i in units.indices {
            let rawSrc = resolvedSourceText(for: units[i])
            let rep = scene.replacement(rawSrc)
            if rep != rawSrc, let adapted = adaptReplacement(rep, for: units[i]) {
                units[i].translation = adapted
                substituted += 1
            } else {
                // Leave unmatched/unchanged units untouched on the original image
                units[i].translation = nil
                units[i].degradation = .preserveOriginal
            }
        }

        let prepStart = DispatchTime.now().uptimeNanoseconds
        let ink = InkLayering.process(image: srgb, units: units, canvasSize: scene.size)
        let territory = TerritoryMapBuilder.build(
            units: ink.units,
            canvasSize: scene.size,
            sourceBuffer: sourceBuffer,
            protectedPixelMask: ink.protectedMask
        )
        // Important: disable ElasticCanvas in region-lab so overlay.png matches truth.json exact width*scale x height*scale
        let solveResult = await CoreTextSolver.solveAll(
            units: ink.units,
            styleGroups: grouping.styleGroups,
            sourceImage: srgb,
            erasedImage: ink.erasedBaseImage,
            territoryMap: territory.territoryMap,
            atomCutouts: grouping.atomCutouts,
            canvasSize: scene.size,
            protectedPixelMask: ink.protectedMask,
            obstacleMutationCount: ink.obstacleMutationCount,
            residualRollbackCount: ink.residualRollbackCount,
            tableHeaderCols: docAnalysis.tableHeaderCols,
            tableDataCols: docAnalysis.tableDataCols,
            effectiveTarget: "Chinese (Simplified)",
            conciseRewriter: nil,
            enableElasticCanvas: false
        )
        let localSolveMs = Double(DispatchTime.now().uptimeNanoseconds - prepStart) / 1e6

        let finalScene = SceneIR(
            canvasSize: scene.size,
            theme: colorSampler?.overallTheme ?? .light,
            canvasBgHex: colorSampler?.dominantBgHex,
            bgUniformity: colorSampler?.backgroundUniformity,
            segments: docAnalysis.segments,
            candidateEdges: grouping.candidateEdges,
            units: solveResult.units,
            styleGroups: solveResult.styleGroups,
            elasticSeams: solveResult.elasticSeams,
            diagnostics: solveResult.diagnostics
        )
        let finalAssets = SceneRenderAssets(
            erasedBaseImage: ink.erasedBaseImage,
            renderedOverlayImage: solveResult.renderedOverlayImage,
            atomCutouts: grouping.atomCutouts,
            territoryMap: solveResult.territoryMap,
            obstacleMask: territory.obstacleMask
        )

        let legacyDoc = finalScene.toLegacyDocument()
        try legacyDoc.prettyJSON().write(to: out.appendingPathComponent(scene.id + ".json"), atomically: true, encoding: .utf8)

        let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: scene.size))
        store.injectV2(im, scene: finalScene, assets: finalAssets)

        let clean = !finalScene.elasticSeams.isEmpty
        print(scene.id, legacyDoc.blocks.count, "blocks", substituted, "substitutions, reflow:", clean, "obsMut:", solveResult.diagnostics.obstacleMutationCount)

        for layer in ["original", "overlay"] {
            store.showOriginal = (layer == "original")
            guard let cg = raster(store, scale: scene.scale),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: out.appendingPathComponent(scene.id + "-" + layer + ".png"))
        }

        let meta: [String: Any] = [
            "recognizeMs": recognizeMs,
            "localSolveMs": localSolveMs,
            "clean": clean,
            "substituted": substituted
        ]
        try JSONSerialization.data(withJSONObject: meta).write(to: out.appendingPathComponent(scene.id + "-meta.json"))

        let v2Meta: [String: Any] = [
            "id": scene.id,
            "recognizeMs": recognizeMs,
            "localSolveMs": localSolveMs,
            "units": finalScene.units.count,
            "verified": finalScene.units.filter(\.verified).count,
            "obstacleMutationCount": solveResult.diagnostics.obstacleMutationCount,
            "residualRollbackCount": solveResult.diagnostics.residualRollbackCount,
            "overlapCount": solveResult.diagnostics.overlapCount,
            "truncationCount": solveResult.diagnostics.truncationCount,
            "halfErasedParagraphs": solveResult.diagnostics.halfErasedParagraphs,
            "coverageRatio": solveResult.diagnostics.coverageRatio
        ]
        try JSONSerialization.data(withJSONObject: v2Meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: out.appendingPathComponent(scene.id + "-v2-meta.json"))
    }

    @MainActor static func runLegacyScene(_ scene: Scene, im: CGImage, out: URL) async throws {
        let (doc, elapsed) = try await timedLegacy(im, scene.size)
        try doc.prettyJSON().write(to: out.appendingPathComponent(scene.id + ".json"), atomically: true, encoding: .utf8)
        let store = RegionSessionStore(screenRect: CGRect(origin: .zero, size: scene.size))
        var fixed = doc
        fixed.mode = .textLLM
        for i in fixed.blocks.indices {
            let source = LayoutTextBlock.stripBoldMarkers(fixed.blocks[i].source)
            fixed.blocks[i].translation = scene.replacement(source)
        }
        store.inject(im, fixed)
        let clean = RegionLayoutSolver.isCleanDocumentPage(fixed, canvasSize: scene.size)
        let translated = fixed.blocks.filter { $0.translation != $0.source }.count
        print(scene.id, doc.blocks.count, "blocks", translated, "substitutions, reflow:", clean)
        for layer in ["original", "overlay"] {
            store.showOriginal = layer == "original"
            guard let cg = raster(store, scale: scene.scale),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: out.appendingPathComponent(scene.id + "-" + layer + ".png"))
        }
        let meta: [String: Any] = ["recognizeMs": elapsed, "clean": clean, "substituted": translated]
        try JSONSerialization.data(withJSONObject: meta).write(to: out.appendingPathComponent(scene.id + "-meta.json"))
    }
}
