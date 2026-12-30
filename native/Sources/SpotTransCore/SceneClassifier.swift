import CoreGraphics
import Foundation
import Vision

/// Local Vision image scene classifier for weak disambiguation cues on region photos.
/// Never infers or emits identity, age, health, or precise location labels.
public enum SceneClassifier {
    private static let suppressCategories: Set<String> = [
        "document", "screenshot", "chart", "diagram", "graph",
        "handwriting", "receipt", "newspaper", "book_page", "web_page",
        "whiteboard", "blackboard", "presentation", "slide", "spreadsheet",
        "screen", "computer_screen", "monitor"
    ]

    private static let blockedSensitivePrefixes: [String] = [
        "person", "people", "man", "woman", "child", "baby", "boy", "girl",
        "face", "portrait", "crowd", "human", "age", "medical", "hospital"
    ]

    public static func classify(image: CGImage) -> [String] {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results else { return [] }
        return filterObservations(observations.map { ($0.identifier, Double($0.confidence)) })
    }

    /// Pure filtering helper (also directly unit-testable without Vision).
    public static func filterObservations(_ observations: [(identifier: String, confidence: Double)]) -> [String] {
        // Drop all labels if the image looks like a document, chart, or screen (>= 0.50).
        for (id, conf) in observations {
            let normalized = id.lowercased()
            if conf >= 0.50 && (suppressCategories.contains(normalized) || suppressCategories.contains(where: { normalized.contains($0) })) {
                return []
            }
        }

        var selected: [String] = []
        let sorted = observations.sorted { $0.confidence > $1.confidence }
        for (id, conf) in sorted {
            guard conf >= 0.70 else { break }
            let normalized = id.lowercased()
            if blockedSensitivePrefixes.contains(where: { normalized.contains($0) }) {
                continue
            }
            if suppressCategories.contains(normalized) {
                continue
            }
            let readable = normalized.replacingOccurrences(of: "_", with: " ")
            if !selected.contains(readable) {
                selected.append(readable)
            }
            if selected.count >= 3 { break }
        }
        return selected
    }

    /// Awaits an already-running classification task up to `budgetMs` milliseconds.
    /// Returns `[]` on timeout so OCR-first translation never stalls on classification.
    public static func awaitWithBudget(
        _ classificationTask: Task<[String], Never>,
        budgetMs: Int = 20
    ) async -> [String] {
        let clampedMs = max(1, budgetMs)
        return await withTaskGroup(of: [String]?.self) { group in
            group.addTask {
                await classificationTask.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(clampedMs) * 1_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil {
                classificationTask.cancel()
                return []
            }
            return first ?? []
        }
    }
}
