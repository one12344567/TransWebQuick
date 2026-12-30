import AppKit
import SwiftUI
import SpotTransCore

private enum SettingsPage: String, CaseIterable, Identifiable {
    case translation = "翻译与模型"
    case shortcuts = "快捷键与通用"
    case appearance = "界面"
    case favorites = "收藏夹"
    case usage = "用量"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .translation: "sparkles"
        case .shortcuts: "command"
        case .appearance: "paintpalette"
        case .favorites: "bookmark"
        case .usage: "chart.bar.xaxis"
        }
    }
}

private final class SettingsState: ObservableObject {
    @Published var page: SettingsPage = .translation
    @Published var key = ""
    @Published var connectionStatus = ""
    @Published var connectionSuccess: Bool? = nil
    @Published var isTestingConnection = false
    @Published var text = ""
    @Published var online = TranslationPreferences.onlineEnabled
    @Published var sendingMode = ServicePreferences.sendingMode
    @Published var sendSurroundingContext = ServicePreferences.sendSurroundingContext
    @Published var ocrPrewarmEnabled = ServicePreferences.ocrPrewarmEnabled
    @Published var selectionButtonEnabled = ServicePreferences.selectionButtonEnabled
    @Published var pointerLookupEnabled = ServicePreferences.pointerLookupEnabled
    @Published var pausedApps = ServicePreferences.pausedSelectionBundleIDs
    @Published var anomalyFeedbackEnabled = ServicePreferences.anomalyFeedbackEnabled
    @Published var feedbackSummary = RegionDevCaptureRecorder.FeedbackStorageSummary(recentCount: 0, flaggedCount: 0, totalBytes: 0)
    @Published var feedbackExportNote = ""
    @Published var showGatewayAdvanced = (ServicePreferences.provider == .custom || ServicePreferences.baseURL != ServicePreferences.provider.baseURL)
    @Published var showEnginePrivacyAdvanced = false
    @Published var showDiagnosticsAdvanced = false
    @Published var manual = false
    @Published var permissions = false
    @Published var gestureDemo = false
    @Published var demoKind: FeatureDemoKind = .online
    @Published var demoReplay = 0
    @Published var configured = Credentials.load(for: ServicePreferences.baseURL) != nil
    @Published var ocr = ScreenTextCapture.enabled
    @Published var target = TranslationPreferences.target
    @Published var explanation = TranslationPreferences.explanation
    @Published var alternate = TranslationPreferences.alternate
    @Published var sameLanguage = TranslationPreferences.sameLanguageTranslate
    @Published var provider = ServicePreferences.provider
    @Published var baseURL = ServicePreferences.baseURL
    @Published var model = ServicePreferences.model
    @Published var regionRoute = ServicePreferences.regionRoute
    @Published var regionVisionFallback = ServicePreferences.regionVisionFallback
    @Published var regionVisionModel = ServicePreferences.regionVisionModel
    @Published var engineMode = ServicePreferences.engineMode
    @Published var translationProviderMode = ServicePreferences.translationProviderMode
    @Published var onDeviceCapability: OnDeviceCapabilityReport?

    func refreshConfigured() {
        let isLocalhost = ServiceEndpoint.completionURL(baseURL)?.host.map {
            ["localhost", "127.0.0.1", "::1", "[::1]"].contains($0)
        } ?? false
        configured = isLocalhost || (Credentials.load(for: baseURL) != nil)
    }

    @MainActor func refreshOnDeviceCapability() {
        let resolvedTarget = target == "system" ? LanguageOptions.systemLanguage : target
        Task {
            let report = await OnDeviceTranslationCapability.evaluate(effectiveTarget: resolvedTarget)
            await MainActor.run {
                self.onDeviceCapability = report
                let sanitized = report.sanitizedMode(
                    for: self.translationProviderMode,
                    hasOnlineKey: self.configured
                )
                if sanitized != self.translationProviderMode {
                    self.translationProviderMode = sanitized
                    ServicePreferences.translationProviderMode = sanitized
                }
            }
        }
    }

    @MainActor func refreshFeedbackSummary() {
        Task {
            let summary = await RegionDevCaptureRecorder.storageSummary()
            await MainActor.run {
                self.feedbackSummary = summary
            }
        }
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

@MainActor struct SettingsView: View {
    @ObservedObject var appState: ApplicationState
    var menuVisibility: (Bool) -> Void
    var manualMode: Bool
    var changeMode: () -> Void
    var preview: () -> Void
    var regionPreview: () -> Void
    var translate: (String) -> Void
    var openFavorites = false

    @StateObject private var state = SettingsState()
    @AppStorage("settingsStyle") private var style = "glass"
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var paper: Bool { style == "paper" }
    private var accent: Color { Color.accentColor }

    var body: some View {
        HStack(spacing: 0) {
            if !paper {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(SettingsPage.allCases) { page in
                        Button { state.page = page } label: {
                            Label(L(page.rawValue), systemImage: page.symbol)
                                .font(.system(size: 13))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    state.page == page ? Color.primary.opacity(0.08) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(state.page == page ? .isSelected : [])
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.top, 24)
                .frame(width: 162)
                .background(SidebarMaterial())
                Divider()
            }
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 22) {
                    if paper {
                        ForEach(SettingsPage.allCases) { page in
                            Button { state.page = page } label: {
                                Text(L(page.rawValue))
                                    .font(.system(size: 14, weight: state.page == page ? .semibold : .regular))
                                    .foregroundStyle(state.page == page ? .primary : .secondary)
                                    .padding(.vertical, 10)
                                    .overlay(alignment: .bottom) {
                                        if state.page == page { Rectangle().frame(height: 1.5) }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(state.page == page ? .isSelected : [])
                        }
                    } else {
                        Text(L(state.page.rawValue)).font(.system(size: 22, weight: .semibold))
                    }
                    Spacer(minLength: 12)
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .padding(.bottom, 14)

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch state.page {
                        case .translation: translationAndModel
                        case .shortcuts: shortcutsAndGeneral
                        case .appearance: AppearanceView(showPopover: preview)
                        case .favorites: FavoritesView()
                        case .usage: UsageView()
                        }
                    }
                    .frame(maxWidth: 600, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.automatic)
            }
            .background(Color(nsColor: paper ? .textBackgroundColor : .windowBackgroundColor))
        }
        .frame(minWidth: 700, minHeight: 500)
        .tint(accent)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: style)
        .onAppear {
            state.manual = manualMode
            if openFavorites { state.page = .favorites }
            state.refreshConfigured()
            state.refreshOnDeviceCapability()
            state.refreshFeedbackSummary()
        }
        .sheet(isPresented: $state.manual) { manual }
        .sheet(isPresented: $state.permissions) { permissions }
        .sheet(isPresented: $state.gestureDemo) {
            VStack(spacing: 18) {
                FeatureDemo(kind: .force)
                Button(L("完成")) { state.gestureDemo = false }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            .frame(width: 450)
        }
    }

    // MARK: - Layout Helpers

    private func note(_ text: String) -> some View {
        Text(L(text))
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(3)
    }

    private func sectionHeader(_ title: String, badge: (text: String, color: Color)? = nil) -> some View {
        HStack(spacing: 8) {
            Text(L(title))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            if let badge {
                Text(badge.text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(badge.color.opacity(0.12), in: Capsule())
            }
            Spacer()
        }
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, paper ? 0 : 16)
            .padding(.vertical, paper ? 0 : 3)
            .background(
                paper ? Color.clear : Color(nsColor: .controlBackgroundColor).opacity(0.75),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay {
                if !paper { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.05), lineWidth: 0.5) }
            }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(minHeight: 36).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rule: some View { Divider().opacity(paper ? 0.55 : 0.35) }

    private func expandableSection<Content: View>(
        _ title: String,
        isExpanded: Binding<Bool>,
        inCard: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if reduceMotion {
                    isExpanded.wrappedValue.toggle()
                } else {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.wrappedValue.toggle()
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .frame(width: 12)
                    Text(L(title))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(inCard ? .primary : .secondary)
                    Spacer(minLength: 8)
                }
                .padding(.vertical, inCard ? 9 : 6)
                .frame(maxWidth: .infinity, minHeight: inCard ? 44 : 30, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded.wrappedValue ? L("已展开") : L("已收起"))

            if isExpanded.wrappedValue {
                content()
                    .padding(.top, inCard ? 2 : 6)
                    .padding(.bottom, inCard ? 12 : 0)
            }
        }
    }

    // MARK: - Tab 1: 翻译与模型

    private var resolvedTargetTitle: String {
        let resolved = state.target == "system" ? LanguageOptions.systemLanguage : state.target
        return LanguageOptions.title(resolved)
    }

    private var resolvedAlternateTitle: String {
        state.alternate.isEmpty ? L("其他语言") : LanguageOptions.title(state.alternate)
    }

    private var sameLanguagePickerTag: String {
        if !state.sameLanguage { return "explain_only" }
        let resolvedTarget = state.target == "system" ? LanguageOptions.systemLanguage : state.target
        if LanguageOptions.values.contains(state.alternate) && state.alternate != resolvedTarget {
            return "lang:\(state.alternate)"
        }
        return "custom_lang"
    }

    private var sameLanguageDisplayValue: String {
        if !state.sameLanguage { return L("不互译，仅解释词义") }
        if state.alternate.isEmpty { return L("自动译为其他语言…") }
        return "\(L("自动译为")) \(LanguageOptions.title(state.alternate))"
    }

    private var isLocalModeSelected: Bool {
        state.translationProviderMode == .appleFoundation || state.translationProviderMode == .appleTranslation
    }

    private var translationAndModel: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 1. 翻译语言
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("翻译语言")
                group {
                    row {
                        languagePicker("首选译文语言", selection: $state.target, allowSystem: true)
                            .onChange(of: state.target) { _, value in
                                TranslationPreferences.target = value
                                let resolved = value == "system" ? LanguageOptions.systemLanguage : value
                                if state.alternate == resolved {
                                    let fallback = resolved == "English" ? "Chinese (Simplified)" : "English"
                                    state.alternate = fallback
                                    TranslationPreferences.alternate = fallback
                                }
                                state.refreshOnDeviceCapability()
                            }
                    }
                    rule
                    row {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("\(L("原文已是"))\(resolvedTargetTitle)\(L("时"))")
                                Spacer(minLength: 16)
                                GlassMenuPicker(
                                    title: L("原文已是目标语言时"),
                                    value: sameLanguageDisplayValue,
                                    selection: Binding(
                                        get: { sameLanguagePickerTag },
                                        set: { tag in
                                            if tag == "explain_only" {
                                                state.sameLanguage = false
                                                TranslationPreferences.sameLanguageTranslate = false
                                            } else if tag == "custom_lang" {
                                                state.sameLanguage = true
                                                TranslationPreferences.sameLanguageTranslate = true
                                                if LanguageOptions.values.contains(state.alternate) {
                                                    state.alternate = ""
                                                    TranslationPreferences.alternate = ""
                                                }
                                            } else if tag.hasPrefix("lang:") {
                                                let lang = String(tag.dropFirst(5))
                                                state.sameLanguage = true
                                                state.alternate = lang
                                                TranslationPreferences.sameLanguageTranslate = true
                                                TranslationPreferences.alternate = lang
                                            }
                                        }
                                    )
                                ) {
                                    let resolved = state.target == "system" ? LanguageOptions.systemLanguage : state.target
                                    ForEach(LanguageOptions.values.filter { $0 != resolved }, id: \.self) { lang in
                                        Text("\(L("自动译为")) \(LanguageOptions.title(lang))").tag("lang:\(lang)")
                                    }
                                    Divider()
                                    Text(L("不互译，仅解释词义")).tag("explain_only")
                                    Text(L("自动译为其他语言…")).tag("custom_lang")
                                }
                                .frame(width: 230)
                            }
                            if state.sameLanguage && (!LanguageOptions.values.contains(state.alternate) || state.alternate.isEmpty) {
                                TextField(L("输入目标语言名称，如 Hindi"), text: $state.alternate)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: state.alternate) { _, value in
                                        TranslationPreferences.alternate = value
                                    }
                            }
                        }
                    }
                    rule
                    row {
                        languagePicker("词义解释语言", selection: $state.explanation, allowTarget: true)
                            .onChange(of: state.explanation) { _, value in TranslationPreferences.explanation = value }
                    }
                }
                if state.sameLanguage {
                    Text("\(L("阅读外文时自动译为"))\(resolvedTargetTitle)\(L("；遇到"))\(resolvedTargetTitle)\(L("时自动译为"))\(resolvedAlternateTitle)。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(L("阅读外文时自动译为"))\(resolvedTargetTitle)\(L("；遇到"))\(resolvedTargetTitle)\(L("时不互译，仅用"))\(resolvedTargetTitle)\(L("解释词义。"))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            // 2. 翻译方式
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("翻译方式")
                VStack(spacing: 8) {
                    modeCard(
                        title: "智能自动",
                        badge: "推荐",
                        badgeColor: .accentColor,
                        icon: "sparkles",
                        subtitle: "优先使用本机免费翻译；复杂长句与学术版面自动调用云端模型",
                        selected: state.translationProviderMode == .auto
                    ) {
                        selectProviderMode(.auto)
                    }

                    modeCard(
                        title: "云端大模型",
                        badge: "云端模型",
                        badgeColor: .blue,
                        icon: "icloud.fill",
                        subtitle: "使用 DeepSeek、通义千问、OpenAI 或自定义网关，论文与长难句准确度最高",
                        selected: state.translationProviderMode == .online
                    ) {
                        selectProviderMode(.online)
                    }

                    let capability = state.onDeviceCapability
                    let localAvailable = capability?.isAnyLocalEngineAvailable
                        ?? OnDeviceTranslationCapability.evaluateAppleIntelligence().isAvailable
                    let isEnglish = AppLanguage.current == "en"
                    let localReason: String? = localAvailable
                        ? nil
                        : (capability?.summaryReason(isEnglish: isEnglish)
                            ?? (isEnglish
                                ? OnDeviceTranslationCapability.evaluateAppleIntelligence().reasonEN
                                : OnDeviceTranslationCapability.evaluateAppleIntelligence().reasonZH))

                    modeCard(
                        title: "本机离线翻译",
                        badge: localAvailable ? "免配置 · 零外发" : "系统不适配",
                        badgeColor: localAvailable ? .green : .secondary,
                        icon: "cpu",
                        subtitle: localAvailable
                            ? "完全在 Mac 本机运行，无需 API Key，不消耗任何额度"
                            : (localReason ?? "当前系统环境不支持本机离线翻译"),
                        selected: localAvailable && isLocalModeSelected,
                        disabled: !localAvailable
                    ) {
                        guard localAvailable else { return }
                        if !isLocalModeSelected {
                            let preferred = capability?.preferredLocalMode(current: state.translationProviderMode)
                                ?? .appleFoundation
                            selectProviderMode(preferred)
                        }
                    }
                }

                if isLocalModeSelected,
                   state.onDeviceCapability?.isAnyLocalEngineAvailable ?? OnDeviceTranslationCapability.evaluateAppleIntelligence().isAvailable {
                    let capability = state.onDeviceCapability
                    let aiReady = capability?.isAppleFoundationAvailable
                        ?? OnDeviceTranslationCapability.evaluateAppleIntelligence().isAvailable
                    let offlineReady = capability?.isAppleTranslationAvailable ?? false
                    let isEnglish = AppLanguage.current == "en"
                    group {
                        row {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(L("本机引擎选择"))
                                    Spacer()
                                    GlassMenuPicker(
                                        title: L("本机引擎选择"),
                                        value: state.translationProviderMode == .appleFoundation
                                            ? L("Apple 智能语义翻译")
                                            : L("Apple 极速离线翻译"),
                                        selection: $state.translationProviderMode
                                    ) {
                                        Text(aiReady ? L("Apple 智能语义翻译") : "\(L("Apple 智能语义翻译")) (\(L("不可用")))")
                                            .tag(TranslationProviderMode.appleFoundation)
                                        Text(offlineReady ? L("Apple 极速离线翻译") : "\(L("Apple 极速离线翻译")) (\(L("未就绪")))")
                                            .tag(TranslationProviderMode.appleTranslation)
                                    }
                                    .frame(width: 240)
                                    .onChange(of: state.translationProviderMode) { _, value in
                                        let sanitized = capability?.sanitizedMode(
                                            for: value,
                                            hasOnlineKey: state.configured
                                        ) ?? value
                                        if sanitized != value {
                                            state.translationProviderMode = sanitized
                                        }
                                        ServicePreferences.translationProviderMode = sanitized
                                    }
                                }
                                if state.translationProviderMode == .appleFoundation, !aiReady,
                                   let reason = isEnglish ? capability?.appleIntelligence.reasonEN : capability?.appleIntelligence.reasonZH {
                                    Text(reason)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                } else if state.translationProviderMode == .appleTranslation, !offlineReady,
                                          let reason = isEnglish ? capability?.offlineTranslation.reasonEN : capability?.offlineTranslation.reasonZH {
                                    Text(reason)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            // 3. 云端模型配置（直接内联展示，无需再点“管理…”或“配置…”）
            if state.translationProviderMode == .online || state.translationProviderMode == .auto {
                VStack(alignment: .leading, spacing: 8) {
                    let cloudBadge: (text: String, color: Color) = state.configured
                        ? ("✓ \(L("已就绪")) · \(state.provider.shortDisplayName)", .green)
                        : (L("待填写 API Key"), .orange)
                    sectionHeader("云端模型配置", badge: cloudBadge)

                    group {
                        row {
                            HStack {
                                Text(L("云端服务商"))
                                Spacer()
                                GlassMenuPicker(
                                    title: L("云端服务商"),
                                    value: state.provider.displayTitle,
                                    selection: $state.provider
                                ) {
                                    ForEach(ServiceProvider.allCases, id: \.rawValue) { p in
                                        Text(p.displayTitle).tag(p)
                                    }
                                }
                                .frame(width: 240)
                                .onChange(of: state.provider) { _, newProvider in
                                    ServicePreferences.applyProviderPreset(newProvider)
                                    state.baseURL = ServicePreferences.baseURL
                                    state.model = ServicePreferences.model
                                    state.key = ""
                                    state.connectionStatus = ""
                                    state.connectionSuccess = nil
                                    state.refreshConfigured()
                                    if newProvider == .custom {
                                        state.showGatewayAdvanced = true
                                    }
                                }
                            }
                        }

                        if !state.provider.presetModels.isEmpty {
                            rule
                            row {
                                VStack(alignment: .leading, spacing: 8) {
                                    let presets = state.provider.presetModels
                                    let matchedPreset = presets.first(where: { $0.id == state.model })
                                    HStack {
                                        Text(L("推荐模型"))
                                        Spacer()
                                        GlassMenuPicker(
                                            title: L("推荐模型"),
                                            value: matchedPreset?.title ?? L("自定义模型名称…"),
                                            selection: Binding(
                                                get: { matchedPreset?.id ?? "__custom__" },
                                                set: { selected in
                                                    if selected != "__custom__" {
                                                        state.model = selected
                                                        ServicePreferences.model = selected
                                                    } else if matchedPreset != nil {
                                                        state.model = ""
                                                    }
                                                }
                                            )
                                        ) {
                                            ForEach(presets) { preset in
                                                Text(preset.title).tag(preset.id)
                                            }
                                            Divider()
                                            Text(L("自定义模型名称…")).tag("__custom__")
                                        }
                                        .frame(width: 240)
                                    }
                                    if matchedPreset == nil {
                                        TextField(L("输入模型标识，如 deepseek-chat"), text: $state.model)
                                            .textFieldStyle(.roundedBorder)
                                            .onChange(of: state.model) { _, value in
                                                ServicePreferences.model = value
                                            }
                                    }
                                }
                            }
                        }

                        rule
                        row {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text("API Key")
                                        .frame(width: 72, alignment: .leading)
                                    SecureField(
                                        state.configured ? L("已保存（输入新密钥可替换）") : L("粘贴你的 API Key"),
                                        text: $state.key
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    Button(L("保存")) {
                                        saveInlineCloudCredentials()
                                    }
                                    .disabled(state.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                    Button {
                                        runConnectionTest()
                                    } label: {
                                        if state.isTestingConnection {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Text(L("测试连接"))
                                        }
                                    }
                                    .disabled(state.isTestingConnection)
                                }

                                if !state.connectionStatus.isEmpty {
                                    HStack(spacing: 6) {
                                        Image(systemName: state.connectionSuccess == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                            .font(.system(size: 11))
                                        Text(state.connectionStatus)
                                            .font(.system(size: 11))
                                    }
                                    .foregroundStyle(state.connectionSuccess == true ? Color.green : Color.orange)
                                }
                            }
                        }

                        rule
                        expandableSection("自定义网关与高级 API 参数", isExpanded: $state.showGatewayAdvanced, inCard: true) {
                            VStack(alignment: .leading, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(L("API 网关地址 (Base URL)"))
                                                .font(.system(size: 12))
                                            Spacer()
                                            if state.provider != .custom && state.baseURL != state.provider.baseURL {
                                                Button(L("恢复默认地址")) {
                                                    state.baseURL = state.provider.baseURL
                                                    ServicePreferences.baseURL = state.provider.baseURL
                                                    state.refreshConfigured()
                                                }
                                                .buttonStyle(.link)
                                                .font(.system(size: 11))
                                            }
                                        }
                                        TextField("https://api.openai.com/v1", text: $state.baseURL)
                                            .textFieldStyle(.roundedBorder)
                                            .onChange(of: state.baseURL) { _, value in
                                                if ServiceEndpoint.completionURL(value) != nil {
                                                    ServicePreferences.baseURL = value
                                                }
                                                state.refreshConfigured()
                                            }
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(L("模型标识 (Model ID)"))
                                            .font(.system(size: 12))
                                        TextField("deepseek-flash / gpt-4.1-mini", text: $state.model)
                                            .textFieldStyle(.roundedBorder)
                                            .onChange(of: state.model) { _, value in
                                                ServicePreferences.model = value
                                            }
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(L("多模态识图模型（可选）"))
                                            .font(.system(size: 12))
                                        TextField(L("留空默认沿用主模型"), text: $state.regionVisionModel)
                                            .textFieldStyle(.roundedBorder)
                                            .onChange(of: state.regionVisionModel) { _, value in
                                                ServicePreferences.regionVisionModel = value
                                            }
                                    }

                                    note("支持 OpenAI Chat Completions 兼容网关（如 OpenRouter、SiliconFlow、OneAPI、Cloudflare AI Gateway 及本地 Ollama http://localhost:11434/v1）。")
                            }
                        }
                    }
                }
            }

            if state.sendingMode == .localOnly && state.translationProviderMode != .appleFoundation && state.translationProviderMode != .appleTranslation {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                    Text(L("当前隐私策略为「仅本机」，已拦截联网请求。可在下方「高级排版与隐私选项」中允许发送文字。"))
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("允许联网")) {
                        state.sendingMode = .allowText
                        ServicePreferences.sendingMode = .allowText
                        state.online = true
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75))
            }

            // 4. 高级排版与隐私选项（默认折叠，不干扰日常用户）
            expandableSection("高级排版与隐私选项", isExpanded: $state.showEnginePrivacyAdvanced) {
                VStack(alignment: .leading, spacing: 10) {
                    group {
                        row {
                            HStack {
                                Text(L("排版引擎"))
                                Spacer()
                                GlassMenuPicker(
                                    title: L("排版引擎"),
                                    value: engineModeTitle(state.engineMode),
                                    selection: $state.engineMode
                                ) {
                                    Text(L("v3 版面还原引擎（推荐）")).tag(EngineMode.v3)
                                    Text(L("v1 标准矢量引擎")).tag(EngineMode.legacy)
                                }
                                .frame(width: 230)
                                .onChange(of: state.engineMode) { _, value in ServicePreferences.engineMode = value }
                            }
                        }
                        rule
                        row {
                            HStack {
                                Text(L("隐私与数据外发范围"))
                                Spacer()
                                GlassMenuPicker(
                                    title: L("隐私与数据外发范围"),
                                    value: L(state.sendingMode.title),
                                    selection: $state.sendingMode
                                ) {
                                    ForEach(SendingMode.allCases, id: \.rawValue) { Text(L($0.title)).tag($0) }
                                }
                                .frame(width: 230)
                                .onChange(of: state.sendingMode) { _, value in
                                    ServicePreferences.sendingMode = value
                                    state.online = (value != .localOnly)
                                    state.regionVisionFallback = ServicePreferences.regionVisionFallback
                                }
                            }
                        }
                        if state.sendingMode != .localOnly {
                            rule
                            row {
                                HStack {
                                    Text(L("允许发送周边上下文辅助消歧"))
                                    Spacer()
                                    Toggle(L("允许发送周边上下文辅助消歧"), isOn: $state.sendSurroundingContext)
                                        .labelsHidden()
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .onChange(of: state.sendSurroundingContext) { _, value in ServicePreferences.sendSurroundingContext = value }
                                }
                            }
                        }
                        if state.sendingMode == .allowImages && (state.translationProviderMode == .online || state.translationProviderMode == .auto) {
                            rule
                            row {
                                HStack {
                                    Text(L("框选翻译路线"))
                                    Spacer()
                                    GlassMenuPicker(
                                        title: L("框选翻译路线"),
                                        value: L(state.regionRoute.title),
                                        selection: $state.regionRoute
                                    ) {
                                        ForEach(RegionTranslationRoute.allCases, id: \.rawValue) { Text(L($0.title)).tag($0) }
                                    }
                                    .frame(width: 230)
                                    .onChange(of: state.regionRoute) { _, value in ServicePreferences.regionRoute = value }
                                }
                            }
                            if state.regionRoute == .ocrThenText {
                                rule
                                row {
                                    HStack {
                                        Text(L("无文字时自动回退识图"))
                                        Spacer()
                                        Toggle(L("无文字时自动回退识图"), isOn: $state.regionVisionFallback)
                                            .labelsHidden()
                                            .toggleStyle(.switch)
                                            .controlSize(.small)
                                            .onChange(of: state.regionVisionFallback) { _, value in ServicePreferences.regionVisionFallback = value }
                                    }
                                }
                            }
                        }
                    }
                    note("「仅本机」不发送网络请求；「允许发送文字」不自动上传截图；「允许发送图片」可自动上传公式局部或框选图片。")
                }
            }
        }
    }

    // MARK: - Tab 2: 快捷键与通用

    private var shortcutsAndGeneral: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 1. 全局快捷键（全部支持点击自定义）
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("全局快捷键")
                    if ShortcutPreferences.hasAnyCustomization {
                        Button(L("恢复全部默认快捷键")) {
                            ShortcutPreferences.resetAll()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }
                }
                group {
                    row {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("划词翻译"))
                                Text(L("在其他应用选中文字后，按下快捷键翻译")).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShortcutRecorderButton(action: .selectionLookup)
                        }
                    }
                    rule
                    row {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("框选区域翻译"))
                                Text(L("框选屏幕任意区域进行 1:1 版面翻译")).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShortcutRecorderButton(action: .regionTranslate)
                        }
                    }
                    rule
                    row {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("鼠标悬停取词"))
                                Text(L("将指针停在单词上按键即查，无需提前选中")).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if state.pointerLookupEnabled {
                                ShortcutRecorderButton(action: .pointerLookup)
                            }
                            Toggle(L("鼠标悬停取词"), isOn: $state.pointerLookupEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: state.pointerLookupEnabled) { _, value in
                                    ServicePreferences.pointerLookupEnabled = value
                                    NotificationCenter.default.post(name: .shortcutsDidChange, object: nil)
                                }
                        }
                    }
                }
                if !appState.hotkeyConflicts.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                        Text(appState.hotkeyConflicts.values.first ?? L("快捷键存在冲突"))
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(.orange)
                } else {
                    note("点击快捷键框即可直接按下新组合；按 Esc 取消录制，按 Delete 清除。框选浮窗内按空格可对照原图。")
                }
            }

            // 2. 取词辅助与界面
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("取词辅助与界面")
                group {
                    row {
                        HStack {
                            Text(L("选中文字后显示「译」浮标"))
                            Spacer()
                            Toggle(L("选中文字后显示「译」浮标"), isOn: $state.selectionButtonEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: state.selectionButtonEnabled) { _, value in ServicePreferences.selectionButtonEnabled = value }
                        }
                    }
                    rule
                    row {
                        HStack {
                            Text(L("常规取词失败时启用屏幕识字 (OCR)"))
                            Spacer()
                            Toggle(L("常规取词失败时启用屏幕识字 (OCR)"), isOn: $state.ocr)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: state.ocr) { _, value in ScreenTextCapture.enabled = value }
                        }
                    }
                    rule
                    row {
                        HStack {
                            Text(L("显示菜单栏图标"))
                            Spacer()
                            Toggle(L("显示菜单栏图标"), isOn: Binding(get: { appState.menuVisible }, set: { menuVisibility($0) }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                    rule
                    row {
                        HStack {
                            Text(L("界面语言"))
                            Spacer()
                            GlassMenuPicker(
                                title: L("界面语言"),
                                value: interfaceLanguage == "system"
                                    ? L("跟随系统")
                                    : interfaceLanguage == "en" ? "English" : interfaceLanguage == "zh-Hant" ? "繁體中文" : "简体中文",
                                selection: $interfaceLanguage
                            ) {
                                Text(L("跟随系统")).tag("system")
                                Text("简体中文").tag("zh-Hans")
                                Text("繁體中文").tag("zh-Hant")
                                Text("English").tag("en")
                            }
                            .frame(width: 200)
                            .onChange(of: interfaceLanguage) { _, _ in
                                NotificationCenter.default.post(name: .interfaceLanguageChanged, object: nil)
                            }
                        }
                    }
                }
                if state.selectionButtonEnabled && !state.pausedApps.isEmpty {
                    group {
                        ForEach(state.pausedApps, id: \.self) { bundleID in
                            row {
                                HStack {
                                    Text(bundleID).font(.system(size: 12))
                                    Spacer()
                                    Button(L("恢复")) {
                                        var next = state.pausedApps
                                        next.removeAll { $0 == bundleID }
                                        ServicePreferences.pausedSelectionBundleIDs = next
                                        state.pausedApps = next
                                    }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                                }
                            }
                        }
                    }
                }
            }

            // 3. 系统权限状态
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("系统权限状态")
                group {
                    row {
                        HStack {
                            Text(L("辅助功能权限"))
                            Spacer()
                            if appState.trusted {
                                Label(L("已授权"), systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.green)
                            } else {
                                Text(L("未授权")).font(.system(size: 12)).foregroundStyle(.orange)
                                Button(L("去开启…"), action: openAccessibility)
                            }
                        }
                    }
                    rule
                    row {
                        HStack {
                            Text(L("屏幕录制权限"))
                            Spacer()
                            if CGPreflightScreenCaptureAccess() {
                                Label(L("已授权"), systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.green)
                            } else {
                                Text(L("未授权")).font(.system(size: 12)).foregroundStyle(.orange)
                                Button(L("去授权…")) { CGRequestScreenCaptureAccess() }
                            }
                        }
                    }
                }
            }

            // 4. 异常翻译反馈（默认关闭，开启后上限 50 条，点踩永久保留）
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("异常翻译反馈")
                group {
                    row {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("保存异常翻译"))
                                Text(L("开启后本机最多滚动保存最近 50 次记录，并在框选浮窗显示「点踩」按钮；点踩记录将永久保存"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle(L("保存异常翻译"), isOn: $state.anomalyFeedbackEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: state.anomalyFeedbackEnabled) { _, value in
                                    ServicePreferences.anomalyFeedbackEnabled = value
                                    state.refreshFeedbackSummary()
                                }
                        }
                    }
                    if state.anomalyFeedbackEnabled || state.feedbackSummary.recentCount > 0 || state.feedbackSummary.flaggedCount > 0 {
                        rule
                        row {
                            HStack(spacing: 10) {
                                let mbText = String(format: "%.1f MB", Double(state.feedbackSummary.totalBytes) / (1024.0 * 1024.0))
                                Text("\(L("已点踩")) \(state.feedbackSummary.flaggedCount) \(L("条")) · \(L("最近缓存")) \(state.feedbackSummary.recentCount)/50 \(L("条")) · \(L("占用")) \(mbText)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(L("一键导出反馈包…")) {
                                    exportAnomalyFeedback()
                                }
                                .disabled(state.feedbackSummary.recentCount == 0 && state.feedbackSummary.flaggedCount == 0)
                            }
                        }
                        if state.feedbackSummary.recentCount > 0 || state.feedbackSummary.flaggedCount > 0 {
                            rule
                            row {
                                HStack(spacing: 16) {
                                    Button(L("清理未点踩缓存")) {
                                        Task {
                                            await RegionDevCaptureRecorder.clearUnflagged()
                                            state.feedbackExportNote = L("已清理未点踩的最近缓存")
                                            state.refreshFeedbackSummary()
                                        }
                                    }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                                    .disabled(state.feedbackSummary.recentCount == 0)

                                    Button(L("清空全部空间")) {
                                        Task {
                                            await RegionDevCaptureRecorder.clearAll()
                                            state.feedbackExportNote = L("已清空全部反馈与缓存空间")
                                            state.refreshFeedbackSummary()
                                        }
                                    }
                                    .buttonStyle(.link)
                                    .font(.system(size: 12))
                                    Spacer()
                                }
                            }
                        }
                    }
                }
                if !state.feedbackExportNote.isEmpty {
                    Text(state.feedbackExportNote)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            // 5. 实验功能与诊断
            expandableSection("实验功能与诊断", isExpanded: $state.showDiagnosticsAdvanced) {
                VStack(alignment: .leading, spacing: 12) {
                    group {
                        row {
                            HStack {
                                Text(L("触控板重按（实验）"))
                                Spacer()
                                GlassMenuPicker(
                                    title: L("触控板重按"),
                                    value: appState.forceEnabled ? "SpotTrans" : L("系统查词"),
                                    selection: Binding(get: { appState.forceEnabled }, set: {
                                        ServicePreferences.forceTouchEnabled = $0
                                        appState.setForce($0)
                                    })
                                ) {
                                    Text(L("系统查词")).tag(false)
                                    Text("SpotTrans").tag(true)
                                }
                                .frame(width: 200)
                            }
                        }
                        rule
                        row {
                            HStack {
                                Text(L("后台 OCR 预热"))
                                Spacer()
                                Toggle(L("后台 OCR 预热"), isOn: $state.ocrPrewarmEnabled)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .onChange(of: state.ocrPrewarmEnabled) { _, value in ServicePreferences.ocrPrewarmEnabled = value }
                            }
                        }
                    }
                    note(appState.forceStatus)
                    Text(appState.captureStatus).font(.system(size: 12)).textSelection(.enabled)
                    HStack(spacing: 16) {
                        Button(L("测试取词（5 秒后）")) { appState.onCaptureTest?() }
                        Button(L("手势演示")) { state.gestureDemo = true }
                        Button(L("手动查询…")) { state.manual = true }
                        Button(L("预览浮窗"), action: preview)
                        Button(L("试一试框选翻译"), action: regionPreview)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
            }
        }
    }

    // MARK: - Actions & Components

    private func selectProviderMode(_ mode: TranslationProviderMode) {
        state.translationProviderMode = mode
        ServicePreferences.translationProviderMode = mode
        if mode == .online && state.sendingMode == .localOnly {
            state.sendingMode = .allowText
            ServicePreferences.sendingMode = .allowText
            state.online = true
        }
    }

    private func saveInlineCloudCredentials() {
        let saved = ServicePreferences.save(
            provider: state.provider,
            baseURL: state.baseURL,
            model: state.model,
            key: state.key
        )
        if saved {
            ServicePreferences.regionVisionModel = state.regionVisionModel
            state.key = ""
            state.refreshConfigured()
            state.connectionSuccess = true
            state.connectionStatus = L("密钥已安全保存到本机")
        } else {
            state.connectionSuccess = false
            state.connectionStatus = L("保存失败，请检查接口地址与模型名称")
        }
    }

    private func runConnectionTest() {
        state.isTestingConnection = true
        state.connectionStatus = ""
        state.connectionSuccess = nil
        let baseURL = state.baseURL
        let model = state.model
        let key = state.key
        let provider = state.provider
        Task {
            let result = await ServicePreferences.testConnection(baseURL: baseURL, model: model, candidateKey: key)
            await MainActor.run {
                state.isTestingConnection = false
                switch result {
                case .success(let msg):
                    ServicePreferences.provider = provider
                    if ServiceEndpoint.completionURL(baseURL) != nil {
                        ServicePreferences.baseURL = baseURL
                    }
                    ServicePreferences.model = model
                    if !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        state.key = ""
                    }
                    state.refreshConfigured()
                    state.connectionSuccess = true
                    state.connectionStatus = msg
                case .failure(let err):
                    state.connectionSuccess = false
                    state.connectionStatus = err.localizedDescription
                }
            }
        }
    }

    private func modeCard(
        title: String,
        badge: String,
        badgeColor: Color,
        icon: String,
        subtitle: String,
        selected: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(selected ? badgeColor : .secondary)
                    .frame(width: 28, height: 28)
                    .background((selected ? badgeColor : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(L(title))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(disabled ? .secondary : .primary)
                        Text(L(badge))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.12), in: Capsule())
                    }
                    Text(L(subtitle))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)
                Image(systemName: disabled ? "slash.circle" : (selected ? "checkmark.circle.fill" : "circle"))
                    .font(.system(size: 16))
                    .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : (selected ? Color.accentColor : Color.secondary.opacity(0.45)))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .opacity(disabled ? 0.65 : 1.0)
            .background(
                paper ? Color.clear : Color(nsColor: .controlBackgroundColor).opacity(selected ? 0.95 : 0.65),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 0.6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func exportAnomalyFeedback() {
        let panel = NSSavePanel()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "SpotTrans-Feedback-\(df.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let count = try await RegionDevCaptureRecorder.exportFeedbackZip(to: url)
                await MainActor.run {
                    state.feedbackExportNote = "\(L("已导出")) \(count) \(L("条记录"))：\(url.lastPathComponent)"
                    state.refreshFeedbackSummary()
                }
            } catch {
                await MainActor.run {
                    state.feedbackExportNote = error.localizedDescription
                }
            }
        }
    }

    private func engineModeTitle(_ mode: EngineMode) -> String {
        switch mode {
        case .v3, .v2: L("v3 版面还原引擎（推荐）")
        case .legacy: L("v1 标准矢量引擎")
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L("数据与权限")).font(.system(size: 20, weight: .semibold))
            HStack { Text(L("辅助功能权限")); Spacer(); Button(L("系统设置…"), action: openAccessibility) }
            HStack { Text(L("屏幕录制权限")); Spacer(); Button(L("去授权…")) { CGRequestScreenCaptureAccess() } }
            note("仅本机模式零外发；允许发送文字模式仅发送选中文字及（可选）周边上下文/场景标签，禁止自动传图；允许发送图片模式可自动上传框选区域或公式裁剪。")
            HStack { Spacer(); Button(L("完成")) { state.permissions = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(28)
        .frame(width: 470)
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L("手动查询")).font(.system(size: 20, weight: .semibold))
            TextEditor(text: $state.text)
                .font(.system(size: 16))
                .padding(10)
                .frame(height: 150)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(L("待查询文字"))
            HStack {
                note(state.text.unicodeScalars.count > 1000 ? L("\(state.text.unicodeScalars.count) 字符（将按段落分批发送）") : "\(state.text.unicodeScalars.count) / 1000")
                Spacer()
                Button(L("取消")) { state.manual = false }
                Button(L("查询释义")) { state.manual = false; translate(state.text) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(28)
        .frame(width: 470)
    }

    private func languagePicker(_ title: String, selection: Binding<String>, allowSystem: Bool = false, allowTarget: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L(title))
                Spacer(minLength: 16)
                GlassMenuPicker(
                    title: L(title),
                    value: selection.wrappedValue == "system"
                        ? L("跟随系统")
                        : selection.wrappedValue == "target"
                            ? L("与首选译文相同")
                            : selection.wrappedValue.isEmpty ? L("其他语言…") : LanguageOptions.title(selection.wrappedValue),
                    selection: Binding(
                        get: { LanguageOptions.values.contains(selection.wrappedValue) || ["system", "target"].contains(selection.wrappedValue) ? selection.wrappedValue : "custom" },
                        set: { selection.wrappedValue = $0 == "custom" ? "" : $0 }
                    )
                ) {
                    if allowSystem { Text(L("跟随系统")).tag("system") }
                    if allowTarget { Text(L("与首选译文相同")).tag("target") }
                    ForEach(LanguageOptions.values, id: \.self) { Text(LanguageOptions.title($0)).tag($0) }
                    Text(L("其他语言…")).tag("custom")
                }
                .frame(width: 230)
            }
            if !LanguageOptions.values.contains(selection.wrappedValue) && !["system", "target"].contains(selection.wrappedValue) {
                TextField(L("语言名称，如 Hindi"), text: selection).textFieldStyle(.roundedBorder)
            }
        }
    }

    private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}
