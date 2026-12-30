import Foundation
import CoreGraphics
import Vision

public enum ScreenTextRecognizer {
    public enum RecognitionFailure:Error {case noText}
    public static func recognize(
        image: CGImage, region: CGRect, point: CGPoint, isolation: isolated (any Actor)? = #isolation
    ) async throws -> (word:String,line:String,rect:CGRect) {
        try Task.checkCancellation()
        let request=VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection=false
        request.automaticallyDetectsLanguage=true
        request.recognitionLanguages=["en-US","zh-Hans","zh-Hant","ja-JP","ko-KR","fr-FR","de-DE","es-ES","pt-BR","it-IT"]
        // perform() is synchronous. Keep it on the caller's OCR actor and forward cancellation
        // directly to Vision even while that actor is busy inside the system call.
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try autoreleasepool {
                    try VNImageRequestHandler(cgImage:image).perform([request])
                    try Task.checkCancellation()
                    return try word(at: point, in: region, observations: request.results ?? [])
                }
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            request.cancel()
        }
    }
    private static func word(at point: CGPoint, in region: CGRect, observations: [VNRecognizedTextObservation]) throws -> (word:String,line:String,rect:CGRect) {
        func screenRect(_ normalized:CGRect)->CGRect {
            CGRect(x:region.minX+normalized.minX*region.width,y:region.minY+(1-normalized.maxY)*region.height,width:normalized.width*region.width,height:normalized.height*region.height)
        }
        guard region.width > 0, region.height > 0, region.contains(point) else { throw RecognitionFailure.noText }
        var best: (word: String, line: String, rect: CGRect, score: CGFloat)?
        for observation in observations {
            try Task.checkCancellation()
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.35,
                  screenRect(observation.boundingBox).insetBy(dx: -2, dy: -2).contains(point) else { continue }
            let text = candidate.string
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, stop in
                guard !Task.isCancelled else { stop = true; return }
                guard let word, let box = try? candidate.boundingBox(for: range) else { return }
                let rect = screenRect(box.boundingBox).intersection(region)
                guard !rect.isEmpty, rect.insetBy(dx: -1, dy: -1).contains(point) else { return }
                // An exact hit outranks the tolerance band of a neighbouring row.
                let distance = abs(point.y - rect.midY) / rect.height + abs(point.x - rect.midX) / rect.width
                let score = (rect.contains(point) ? 2.0 : 0.0) + CGFloat(candidate.confidence) - distance
                if score > (best?.score ?? -.infinity) { best = (word, text, rect, score) }
            }
        }
        try Task.checkCancellation()
        if let best { return (best.word, best.line, best.rect) }
        throw RecognitionFailure.noText
    }
}
