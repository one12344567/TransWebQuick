import Foundation
import SpotTransCore

enum ServiceProvider:String,CaseIterable {
    case deepseek="DeepSeek",openAI="OpenAI",bailian="Alibaba Cloud",moonshot="Moonshot / Kimi",custom="Custom"
    var baseURL:String {switch self {
    case .deepseek:"https://api.deepseek.com"
    case .openAI:"https://api.openai.com/v1"
    case .bailian:"https://dashscope.aliyuncs.com/compatible-mode/v1"
    case .moonshot:"https://api.moonshot.cn/v1"
    case .custom:""
    }}
    var model:String {switch self {
    case .deepseek:"deepseek-flash"
    case .openAI:"gpt-4.1-mini"
    case .bailian:"qwen-plus"
    case .moonshot:"kimi-k3.1-pro"
    case .custom:""
    }}
    var displayTitle:String {switch self {
    case .deepseek: L("DeepSeek（默认推荐）")
    case .bailian: L("通义千问（阿里云百炼）")
    case .moonshot: L("Kimi（月之暗面）")
    case .openAI: L("OpenAI（ChatGPT）")
    case .custom: L("自定义网关 / 兼容接口")
    }}
    var shortDisplayName:String {switch self {
    case .deepseek: "DeepSeek"
    case .bailian: L("通义千问")
    case .moonshot: "Kimi"
    case .openAI: "OpenAI"
    case .custom: L("自定义网关")
    }}
    struct PresetModel:Identifiable,Equatable {
        let id:String
        let title:String
    }
    var presetModels:[PresetModel] {switch self {
    case .deepseek: [
        PresetModel(id: "deepseek-flash", title: L("DeepSeek 极速版（默认推荐）")),
        PresetModel(id: "deepseek-chat", title: L("DeepSeek V3 通用模型")),
        PresetModel(id: "deepseek-reasoner", title: L("DeepSeek R1 深度推理"))
    ]
    case .bailian: [
        PresetModel(id: "qwen-plus", title: L("通义千问 Plus（默认推荐）")),
        PresetModel(id: "qwen-turbo", title: L("通义千问 Turbo 极速")),
        PresetModel(id: "qwen-max", title: L("通义千问 Max 高精度"))
    ]
    case .moonshot: [
        PresetModel(id: "kimi-k3.1-pro", title: L("Kimi 默认推荐（kimi-k3.1-pro）")),
        PresetModel(id: "moonshot-v1-8k", title: L("Moonshot V1 8K"))
    ]
    case .openAI: [
        PresetModel(id: "gpt-4.1-mini", title: L("GPT-4.1 mini（默认推荐）")),
        PresetModel(id: "gpt-4.1", title: L("GPT-4.1 高精度")),
        PresetModel(id: "gpt-4o-mini", title: L("GPT-4o mini"))
    ]
    case .custom: []
    }}
}
enum RegionTranslationRoute:String,CaseIterable {
    case ocrThenText="ocr_text", visionFirst="vision"
    var title:String {switch self {
    case .ocrThenText: "OCR + 纯文本（省成本）"
    case .visionFirst: "多模态识图（1:1 版式）"
    }}
}

enum ServicePreferences {
    static var sendingMode:SendingMode {
        get { PrivacySendingMigration.migrateIfNeeded() }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: PrivacySendingMigration.sendingModeKey)
            UserDefaults.standard.set(newValue != .localOnly, forKey: PrivacySendingMigration.legacyOnlineKey)
            if newValue != .allowImages {
                UserDefaults.standard.set(false, forKey: PrivacySendingMigration.legacyVisionFallbackKey)
            }
        }
    }
    static var sendSurroundingContext:Bool {
        get {
            _ = PrivacySendingMigration.migrateIfNeeded()
            return UserDefaults.standard.object(forKey: PrivacySendingMigration.sendContextKey) as? Bool ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: PrivacySendingMigration.sendContextKey) }
    }
    static var sendingPolicy:PrivacySendingPolicy {
        PrivacySendingPolicy(mode: sendingMode, sendSurroundingContext: sendSurroundingContext)
    }
    static var ocrPrewarmEnabled:Bool {
        get { UserDefaults.standard.object(forKey:"ocrPrewarmEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey:"ocrPrewarmEnabled") }
    }
    static var anomalyFeedbackEnabled:Bool {
        get { UserDefaults.standard.bool(forKey:"saveAnomalyFeedback") }
        set { UserDefaults.standard.set(newValue, forKey:"saveAnomalyFeedback") }
    }
    static func ensureDefaultMenuBarVisibleIfNeeded() {
        let key = "menuBarVisibleDefaultV070"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        UserDefaults.standard.set(false, forKey: "menuBarHidden")
    }
    static var menuBarVisible:Bool {
        get {
            ensureDefaultMenuBarVisibleIfNeeded()
            return !UserDefaults.standard.bool(forKey:"menuBarHidden")
        }
        set {
            ensureDefaultMenuBarVisibleIfNeeded()
            UserDefaults.standard.set(!newValue, forKey:"menuBarHidden")
        }
    }
    static var hasCompletedOnboarding:Bool {
        get { UserDefaults.standard.bool(forKey:"hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey:"hasCompletedOnboarding") }
    }
    static var selectionButtonEnabled:Bool {
        get { UserDefaults.standard.bool(forKey:"selectionButtonEnabled") }
        set { UserDefaults.standard.set(newValue, forKey:"selectionButtonEnabled") }
    }
    static var pausedSelectionBundleIDs:[String] {
        get { UserDefaults.standard.stringArray(forKey:"pausedSelectionBundleIDs") ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue)).sorted(), forKey:"pausedSelectionBundleIDs") }
    }
    static var pointerLookupEnabled:Bool {
        get {
            if let explicit = UserDefaults.standard.object(forKey:"pointerLookupEnabled") as? Bool { return explicit }
            // Preserve for existing users who already completed onboarding; default OFF for new users.
            return UserDefaults.standard.bool(forKey:"hasCompletedOnboarding")
        }
        set { UserDefaults.standard.set(newValue, forKey:"pointerLookupEnabled") }
    }
    static var forceTouchEnabled:Bool {
        get { UserDefaults.standard.bool(forKey:"forceTouchEnabled") }
        set { UserDefaults.standard.set(newValue, forKey:"forceTouchEnabled") }
    }
    static var provider:ServiceProvider {
        get { ServiceProvider(rawValue:UserDefaults.standard.string(forKey:"serviceProvider") ?? "") ?? .deepseek }
        set { UserDefaults.standard.set(newValue.rawValue, forKey:"serviceProvider") }
    }
    static var baseURL:String {
        get { UserDefaults.standard.string(forKey:"serviceBaseURL") ?? ServiceProvider.deepseek.baseURL }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in:.whitespacesAndNewlines), forKey:"serviceBaseURL") }
    }
    static var model:String {
        get { UserDefaults.standard.string(forKey:"serviceModel") ?? ServiceProvider.deepseek.model }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in:.whitespacesAndNewlines), forKey:"serviceModel") }
    }
    static func applyProviderPreset(_ newProvider:ServiceProvider) {
        provider = newProvider
        if newProvider != .custom {
            baseURL = newProvider.baseURL
            model = newProvider.model
        }
    }
    static var regionRoute:RegionTranslationRoute {
        get { RegionTranslationRoute(rawValue:UserDefaults.standard.string(forKey:"regionTranslationRoute") ?? "") ?? .ocrThenText }
        set { UserDefaults.standard.set(newValue.rawValue, forKey:"regionTranslationRoute") }
    }
    static var regionVisionFallback:Bool {
        get {
            _ = PrivacySendingMigration.migrateIfNeeded()
            return UserDefaults.standard.object(forKey:"regionVisionFallback") as? Bool ?? false
        }
        set { UserDefaults.standard.set(newValue, forKey:"regionVisionFallback") }
    }
    static var regionVisionModel:String {
        get { UserDefaults.standard.string(forKey:"regionVisionModel") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in:.whitespacesAndNewlines), forKey:"regionVisionModel") }
    }
    private static func migrateEngineModeToV3IfNeeded() {
        let key = "regionEngineMigratedV3"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        UserDefaults.standard.set(EngineMode.v3.rawValue, forKey: "regionEngineMode")
    }

    static var engineMode:EngineMode {
        get {
            if let env = (ProcessInfo.processInfo.environment["SPOTTRANS_ENGINE"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_ENGINE"]),
               let mode = EngineMode(rawValue: env) {
                return mode
            }
            migrateEngineModeToV3IfNeeded()
            if let raw = UserDefaults.standard.string(forKey:"regionEngineMode"),
               let mode = EngineMode(rawValue: raw) {
                if mode == .v2 {
                    UserDefaults.standard.set(EngineMode.v3.rawValue, forKey:"regionEngineMode")
                    return .v3
                }
                return mode
            }
            return .v3
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey:"regionEngineMode") }
    }
    static var translationProviderMode:TranslationProviderMode {
        get {
            if let env = (ProcessInfo.processInfo.environment["SPOTTRANS_PROVIDER"] ?? ProcessInfo.processInfo.environment["PRESSTRANS_PROVIDER"]),
               let mode = TranslationProviderMode(rawValue: env) {
                return mode
            }
            if let raw = UserDefaults.standard.string(forKey:"translationProviderMode"),
               let mode = TranslationProviderMode(rawValue: raw) {
                return mode
            }
            return .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey:"translationProviderMode") }
    }
    static var effectiveVisionModel:String {
        let custom = regionVisionModel.trimmingCharacters(in:.whitespacesAndNewlines)
        return custom.isEmpty ? model : custom
    }
    static func save(provider:ServiceProvider,baseURL:String,model:String,key:String)->Bool {
        guard let endpoint=ServiceEndpoint.completionURL(baseURL),!model.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return false}
        let cleaned=key.trimmingCharacters(in:.whitespacesAndNewlines)
        let savedKey=cleaned.isEmpty && endpoint == ServiceEndpoint.completionURL(Self.baseURL) ? Credentials.load():cleaned
        guard let savedKey,!savedKey.isEmpty,Credentials.save(savedKey,endpoint:endpoint.absoluteString) else{return false}
        UserDefaults.standard.set(provider.rawValue,forKey:"serviceProvider")
        UserDefaults.standard.set(baseURL.trimmingCharacters(in:.whitespacesAndNewlines),forKey:"serviceBaseURL")
        UserDefaults.standard.set(model.trimmingCharacters(in:.whitespacesAndNewlines),forKey:"serviceModel")
        return true
    }

    enum ConnectionTestError: LocalizedError {
        case invalidURL
        case emptyModel
        case missingKey
        case httpError(Int)
        case network(String)
        var errorDescription: String? {
            switch self {
            case .invalidURL: return L("接口地址无效，需以 https:// 开头（本机调试可用 http://localhost）")
            case .emptyModel: return L("请先填写或选择一个模型名称")
            case .missingKey: return L("请先输入 API Key")
            case .httpError(let code):
                if code == 401 || code == 403 { return L("API Key 无效或无权限 (HTTP \(code))") }
                if code == 404 { return L("网关路径或模型名称不存在 (HTTP 404)") }
                if code == 429 { return L("请求过于频繁或额度不足 (HTTP 429)") }
                return L("服务返回异常状态 (HTTP \(code))")
            case .network(let msg): return msg
            }
        }
    }

    static func testConnection(baseURL: String, model: String, candidateKey: String) async -> Result<String, Error> {
        guard let endpoint = ServiceEndpoint.completionURL(baseURL) else {
            return .failure(ConnectionTestError.invalidURL)
        }
        let cleanedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedModel.isEmpty else {
            return .failure(ConnectionTestError.emptyModel)
        }
        let trimmedKey = candidateKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocalhost = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(endpoint.host ?? "")
        let effectiveKey: String
        if !trimmedKey.isEmpty {
            _ = Credentials.save(trimmedKey, endpoint: endpoint.absoluteString)
            effectiveKey = trimmedKey
        } else if let stored = Credentials.load(for: baseURL), !stored.isEmpty {
            effectiveKey = stored
        } else if isLocalhost {
            effectiveKey = "ollama"
        } else {
            return .failure(ConnectionTestError.missingKey)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(effectiveKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": cleanedModel,
            "stream": false,
            "max_tokens": 4,
            "messages": [["role": "user", "content": "Hi"]]
        ]
        if endpoint.host == "api.deepseek.com" { body["thinking"] = ["type": "disabled"] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoServiceRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(ConnectionTestError.network(L("未收到有效响应")))
            }
            if http.statusCode == 200 {
                return .success(L("连接成功，模型可正常响应"))
            }
            return .failure(ConnectionTestError.httpError(http.statusCode))
        } catch {
            return .failure(ConnectionTestError.network(error.localizedDescription))
        }
    }
}
/// Never forward a stored API key through a redirect to another endpoint.
final class NoServiceRedirect:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void){completionHandler(nil)}
}
