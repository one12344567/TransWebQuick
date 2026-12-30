import Foundation

/// Bounded in-memory LRU translation cache keyed by `(normalizedSource, effectiveTargetLanguage, concise, model, promptVersion, terminologyVersion, contextHash)`.
public actor RegionTranslationCache {
    public static let currentPromptVersion = "v3.1"
    public static let currentTerminologyVersion = "t1"

    public struct CacheKey: Hashable, Sendable {
        public let normalizedSource: String
        public let effectiveTargetLanguage: String
        public let concise: Bool
        public let model: String
        public let promptVersion: String
        public let terminologyVersion: String
        public let contextHash: UInt64

        public init(
            source: String,
            effectiveTargetLanguage: String,
            concise: Bool,
            model: String = "",
            promptVersion: String = RegionTranslationCache.currentPromptVersion,
            terminologyVersion: String = RegionTranslationCache.currentTerminologyVersion,
            contextHash: UInt64 = 0
        ) {
            self.normalizedSource = RegionTranslationCache.normalizeSource(source)
            self.effectiveTargetLanguage = effectiveTargetLanguage
            self.concise = concise
            self.model = model
            self.promptVersion = promptVersion
            self.terminologyVersion = terminologyVersion
            self.contextHash = contextHash
        }
    }

    /// Computes a deterministic 64-bit FNV-1a hash of surrounding context, scene labels, and background policy
    /// so cache keys stay context-aware without retaining raw context strings.
    public static func hashContext(
        surrounding: String? = nil,
        sceneLabels: [String] = [],
        sendContext: Bool = true
    ) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        func mix(_ string: String) {
            for byte in string.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            hash ^= 0xFF
            hash &*= 1099511628211
        }
        mix(sendContext ? "ctx:1" : "ctx:0")
        if sendContext {
            if let surrounding, !surrounding.isEmpty {
                mix(normalizeSource(surrounding))
            }
            for label in sceneLabels {
                mix(label)
            }
        }
        return hash
    }

    public static let shared = RegionTranslationCache(capacity: 512)

    private struct Entry {
        let value: String
        var stamp: UInt64
    }

    private let capacity: Int
    private var entries: [CacheKey: Entry] = [:]
    private var counter: UInt64 = 0

    public init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    public func get(_ key: CacheKey) -> String? {
        guard var entry = entries[key] else { return nil }
        counter &+= 1
        entry.stamp = counter
        entries[key] = entry
        return entry.value
    }

    public func set(_ value: String, for key: CacheKey) {
        guard !key.normalizedSource.isEmpty, !value.isEmpty else { return }
        counter &+= 1
        if entries[key] == nil && entries.count >= capacity {
            if let oldestKey = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key {
                entries.removeValue(forKey: oldestKey)
            }
        }
        entries[key] = Entry(value: value, stamp: counter)
    }

    public func clear() {
        entries.removeAll()
        counter = 0
    }

    public static func normalizeSource(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Resolves the single unified output language for an entire region before translating or caching.
    public static func resolveEffectiveTargetLanguage(
        blocks: [LayoutTextBlock],
        policy: TranslationPolicy
    ) -> String {
        guard policy.sameLanguageTranslate, !blocks.isEmpty else {
            return policy.targetLanguage
        }
        let targetIsChinese = policy.targetLanguage.lowercased().contains("chinese")
            || policy.targetLanguage.contains("中文")
        let allPureTarget = blocks.allSatisfy { block in
            let text = LayoutTextBlock.stripBoldMarkers(block.source)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            if targetIsChinese {
                let hasCJK = text.unicodeScalars.contains {
                    (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
                }
                let asciiWordCount = text.split(whereSeparator: { !$0.isLetter })
                    .filter { word in word.count >= 3 && word.unicodeScalars.allSatisfy { $0.isASCII } }
                    .count
                return hasCJK && asciiWordCount <= 2
            } else {
                let hasCJK = text.unicodeScalars.contains {
                    (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
                }
                return !hasCJK
            }
        }
        return allPureTarget ? policy.alternateLanguage : policy.targetLanguage
    }
}
