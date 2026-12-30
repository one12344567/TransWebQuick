import Foundation

public enum SendingMode: String, CaseIterable, Sendable, Codable {
    case localOnly = "local_only"
    case allowText = "allow_text"
    case allowImages = "allow_images"

    public var title: String {
        switch self {
        case .localOnly: return "仅本机"
        case .allowText: return "允许发送文字"
        case .allowImages: return "允许发送图片"
        }
    }
}

public enum OutboundPayloadKind: String, Sendable {
    case textOnly
    case textWithContext
    case sceneLabels
    case mathMicroCrop
    case somAnnotatedImage
    case fullRegionImage

    public var isImage: Bool {
        switch self {
        case .mathMicroCrop, .somAnnotatedImage, .fullRegionImage:
            return true
        case .textOnly, .textWithContext, .sceneLabels:
            return false
        }
    }
}

public struct PrivacySendingPolicy: Sendable, Equatable {
    public let mode: SendingMode
    public let sendSurroundingContext: Bool

    public init(mode: SendingMode, sendSurroundingContext: Bool) {
        self.mode = mode
        self.sendSurroundingContext = sendSurroundingContext
    }

    public var canSendText: Bool {
        mode != .localOnly
    }

    public var canSendContext: Bool {
        mode != .localOnly && sendSurroundingContext
    }

    public var canSendSceneLabels: Bool {
        mode != .localOnly && sendSurroundingContext
    }

    public var canAutoUploadImage: Bool {
        mode == .allowImages
    }

    /// Unified pre-encoding gate for all outbound payloads.
    /// In `.allowText` mode, automatic image uploads are forbidden, while an explicit
    /// one-shot user retry (`explicitUserRetry == true`) is permitted for region images.
    public func allows(_ kind: OutboundPayloadKind, explicitUserRetry: Bool = false) -> Bool {
        switch kind {
        case .textOnly:
            return canSendText
        case .textWithContext:
            return canSendContext
        case .sceneLabels:
            return canSendSceneLabels
        case .mathMicroCrop:
            return mode == .allowImages
        case .somAnnotatedImage, .fullRegionImage:
            switch mode {
            case .localOnly:
                return false
            case .allowText:
                return explicitUserRetry
            case .allowImages:
                return true
            }
        }
    }
}

public enum PrivacySendingMigration {
    public static let sendingModeKey = "privacySendingMode"
    public static let sendContextKey = "privacySendSurroundingContext"
    public static let legacyOnlineKey = "onlineEnhancementEnabled"
    public static let legacyRegionRouteKey = "regionTranslationRoute"
    public static let legacyVisionFallbackKey = "regionVisionFallback"
    public static let migratedKey = "privacySendingMigratedV1"

    /// Conservative migration:
    /// - Preserve `.allowImages` ONLY if user previously explicitly chose `regionTranslationRoute == "vision"`.
    /// - Migrate all others (including legacy default `regionVisionFallback = true`) to `.allowText`
    ///   with automatic image fallback disabled (unless user had explicitly disabled online translation,
    ///   in which case `onlineEnabled` was false, still defaulting sendingMode to `.localOnly` or `.allowText`?
    ///   Wait: per spec, preserve `.allowImages` only if `regionRoute == .visionFirst`; migrate all others to `.allowText`
    ///   with automatic image sending disabled, and if `onlineEnabled == false`, keep `.localOnly`).
    @discardableResult
    public static func migrateIfNeeded(defaults: UserDefaults = .standard) -> SendingMode {
        if defaults.bool(forKey: migratedKey),
           let raw = defaults.string(forKey: sendingModeKey),
           let existing = SendingMode(rawValue: raw) {
            return existing
        }

        let migratedMode: SendingMode
        if let raw = defaults.string(forKey: sendingModeKey), let existing = SendingMode(rawValue: raw) {
            migratedMode = existing
        } else {
            let legacyRoute = defaults.string(forKey: legacyRegionRouteKey) ?? "ocr_text"
            let hasExplicitOnline = defaults.object(forKey: legacyOnlineKey) as? Bool
            if legacyRoute == "vision" && hasExplicitOnline != false {
                migratedMode = .allowImages
            } else if hasExplicitOnline == false {
                migratedMode = .localOnly
            } else {
                migratedMode = .allowText
            }
        }

        defaults.set(migratedMode.rawValue, forKey: sendingModeKey)
        if defaults.object(forKey: sendContextKey) == nil {
            defaults.set(true, forKey: sendContextKey)
        }
        if migratedMode != .allowImages {
            defaults.set(false, forKey: legacyVisionFallbackKey)
        }
        defaults.set(migratedMode != .localOnly, forKey: legacyOnlineKey)
        defaults.set(true, forKey: migratedKey)
        return migratedMode
    }
}
