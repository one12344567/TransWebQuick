import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(Translation)
import Translation
#endif

public enum AppleIntelligenceAvailabilityState: Equatable, Sendable {
    case available
    case unsupportedOS
    case unsupportedArchitecture
    case deviceNotEligible
    case notEnabled
    case modelNotReady
    case unavailable(String)

    public var isAvailable: Bool {
        self == .available
    }

    public var reasonZH: String {
        switch self {
        case .available:
            return "Apple Intelligence 已就绪"
        case .unsupportedOS:
            return "需要 macOS 26.0 或更高版本才能启用 Apple Intelligence"
        case .unsupportedArchitecture:
            return "需要 Apple Silicon (M 系列) Mac，Intel 机型不支持 Apple Intelligence"
        case .deviceNotEligible:
            return "当前 Mac 硬件不支持 Apple Intelligence"
        case .notEnabled:
            return "尚未在「系统设置 › Apple Intelligence 与 Siri」中开启 Apple Intelligence"
        case .modelNotReady:
            return "Apple Intelligence 本地模型正在下载或准备中，请稍候"
        case .unavailable(let detail):
            return detail.isEmpty ? "当前环境不可用" : detail
        }
    }

    public var reasonEN: String {
        switch self {
        case .available:
            return "Apple Intelligence is ready"
        case .unsupportedOS:
            return "Requires macOS 26.0 or later for Apple Intelligence"
        case .unsupportedArchitecture:
            return "Requires an Apple Silicon (M-series) Mac; Intel Macs are not supported"
        case .deviceNotEligible:
            return "This Mac hardware is not eligible for Apple Intelligence"
        case .notEnabled:
            return "Enable Apple Intelligence in System Settings › Apple Intelligence & Siri"
        case .modelNotReady:
            return "Apple Intelligence on-device model is downloading or preparing"
        case .unavailable(let detail):
            return detail.isEmpty ? "Unavailable on this Mac" : detail
        }
    }
}

public enum SystemOfflineTranslationState: Equatable, Sendable {
    case installed
    case supportedNeedsDownload
    case unsupportedOS
    case unsupportedPair
    case unavailable

    public var isUsableWithoutPrompt: Bool {
        self == .installed
    }

    public var isSupported: Bool {
        self == .installed || self == .supportedNeedsDownload
    }

    public var reasonZH: String {
        switch self {
        case .installed:
            return "系统离线翻译语言包已下载"
        case .supportedNeedsDownload:
            return "支持系统离线翻译，但当前语言包尚未下载（需在系统设置中下载或首次触发下载）"
        case .unsupportedOS:
            return "需要 macOS 26.0 或更高版本才能使用系统离线翻译"
        case .unsupportedPair:
            return "系统离线翻译不支持当前目标语言配对"
        case .unavailable:
            return "当前系统环境不支持系统离线翻译框架"
        }
    }

    public var reasonEN: String {
        switch self {
        case .installed:
            return "System offline translation language pack is installed"
        case .supportedNeedsDownload:
            return "System offline translation is supported, but the language pack is not downloaded yet"
        case .unsupportedOS:
            return "Requires macOS 26.0 or later for system offline translation"
        case .unsupportedPair:
            return "System offline translation does not support this target language pair"
        case .unavailable:
            return "System offline translation framework is unavailable"
        }
    }
}

public struct OnDeviceCapabilityReport: Equatable, Sendable {
    public let appleIntelligence: AppleIntelligenceAvailabilityState
    public let offlineTranslation: SystemOfflineTranslationState

    public init(
        appleIntelligence: AppleIntelligenceAvailabilityState,
        offlineTranslation: SystemOfflineTranslationState
    ) {
        self.appleIntelligence = appleIntelligence
        self.offlineTranslation = offlineTranslation
    }

    public var isAnyLocalEngineAvailable: Bool {
        appleIntelligence.isAvailable || offlineTranslation.isUsableWithoutPrompt
    }

    public var isAppleFoundationAvailable: Bool {
        appleIntelligence.isAvailable
    }

    public var isAppleTranslationAvailable: Bool {
        offlineTranslation.isUsableWithoutPrompt
    }

    public func preferredLocalMode(current: TranslationProviderMode) -> TranslationProviderMode? {
        switch current {
        case .appleFoundation:
            if isAppleFoundationAvailable { return .appleFoundation }
            if isAppleTranslationAvailable { return .appleTranslation }
            return nil
        case .appleTranslation:
            if isAppleTranslationAvailable { return .appleTranslation }
            if isAppleFoundationAvailable { return .appleFoundation }
            return nil
        default:
            if isAppleFoundationAvailable { return .appleFoundation }
            if isAppleTranslationAvailable { return .appleTranslation }
            return nil
        }
    }

    public func sanitizedMode(
        for mode: TranslationProviderMode,
        hasOnlineKey: Bool
    ) -> TranslationProviderMode {
        switch mode {
        case .appleFoundation:
            if isAppleFoundationAvailable { return .appleFoundation }
            if isAppleTranslationAvailable { return .appleTranslation }
            return hasOnlineKey ? .online : .auto
        case .appleTranslation:
            if isAppleTranslationAvailable { return .appleTranslation }
            if isAppleFoundationAvailable { return .appleFoundation }
            return hasOnlineKey ? .online : .auto
        case .online, .auto:
            return mode
        }
    }

    public func summaryReason(isEnglish: Bool) -> String {
        if isAnyLocalEngineAvailable {
            if isAppleFoundationAvailable && isAppleTranslationAvailable {
                return isEnglish
                    ? "Runs locally on your Mac with zero API key or cloud upload"
                    : "完全在 Mac 本机运行，无需 API Key，不消耗任何额度"
            }
            if isAppleFoundationAvailable {
                return isEnglish
                    ? "Apple Intelligence is ready (Offline Translation: \(offlineTranslation.reasonEN))"
                    : "Apple Intelligence 已就绪（系统极速离线：\(offlineTranslation.reasonZH)）"
            }
            return isEnglish
                ? "System Offline Translation is ready (Apple Intelligence: \(appleIntelligence.reasonEN))"
                : "系统极速离线翻译已就绪（Apple 智能语义：\(appleIntelligence.reasonZH)）"
        }
        return isEnglish ? appleIntelligence.reasonEN : appleIntelligence.reasonZH
    }
}

public enum OnDeviceTranslationCapability {
    public static func evaluateAppleIntelligence() -> AppleIntelligenceAvailabilityState {
        #if !arch(arm64)
        return .unsupportedArchitecture
        #else
        if #available(macOS 26.0, *) {
            #if canImport(FoundationModels)
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible:
                    return .deviceNotEligible
                case .appleIntelligenceNotEnabled:
                    return .notEnabled
                case .modelNotReady:
                    return .modelNotReady
                @unknown default:
                    return .unavailable(String(describing: reason))
                }
            }
            #else
            return .unavailable("FoundationModels framework unavailable")
            #endif
        } else {
            return .unsupportedOS
        }
        #endif
    }

    public static func evaluateOfflineTranslation(effectiveTarget: String) async -> SystemOfflineTranslationState {
        guard #available(macOS 26.0, *) else {
            return .unsupportedOS
        }
        #if canImport(Translation)
        let targetLang = AppleTranslationProvider.targetLanguage(for: effectiveTarget)
        let sourceLang = AppleTranslationProvider.inferSourceLanguage(for: "", avoiding: targetLang)
        let availability = LanguageAvailability()
        let status = await availability.status(from: sourceLang, to: targetLang)
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .supportedNeedsDownload
        case .unsupported:
            return .unsupportedPair
        @unknown default:
            return .unavailable
        }
        #else
        return .unavailable
        #endif
    }

    public static func evaluate(effectiveTarget: String) async -> OnDeviceCapabilityReport {
        let ai = evaluateAppleIntelligence()
        let offline = await evaluateOfflineTranslation(effectiveTarget: effectiveTarget)
        return OnDeviceCapabilityReport(appleIntelligence: ai, offlineTranslation: offline)
    }
}
