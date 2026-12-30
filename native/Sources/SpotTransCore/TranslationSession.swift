import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum TranslationSessionOutcome: Sendable {
    case completed(String)
    case unavailable
    case cancelled
}

public protocol TextTranslationSession: Sendable {
    func translate(
        prompt: String,
        userPayload: String,
        onSnapshot: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationSessionOutcome
}

/// Apple Foundation Models session provider.
/// Creates a fresh `LanguageModelSession` per lookup so previous context never leaks across lookups.
/// Returns `.unavailable` transparently when the device/OS is ineligible or model is not ready.
public struct AppleFoundationModelSession: TextTranslationSession {
    public init() {}

    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    public func translate(
        prompt: String,
        userPayload: String,
        onSnapshot: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationSessionOutcome {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else {
                return .unavailable
            }
            let session = LanguageModelSession(instructions: prompt)
            var latest = ""
            let stream = session.streamResponse(to: userPayload)
            for try await snapshot in stream {
                try Task.checkCancellation()
                let candidate = snapshot.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && candidate != latest {
                    latest = candidate
                    await onSnapshot(latest)
                }
            }
            try Task.checkCancellation()
            return latest.isEmpty ? .unavailable : .completed(latest)
        }
        #endif
        return .unavailable
    }
}
