import AppKit
import SwiftUI
import SpotTransCore

@MainActor final class LookupModel: ObservableObject {
    struct DisclosureProgress:Equatable {var detail:CGFloat=0;var context:CGFloat=0;var dictionary:CGFloat=0}
    @Published var disclosure=DisclosureProgress()
    var onDisclosureChange:(()->Void)?
    var openFavorites: (() -> Void)?
    @Published var selection=""
    // Full translation (preserving blank lines across paragraphs) is kept separate from on-demand explanation.
    var answerParts:(meaning:String,explanation:String) { (answer, explanation) }
    @Published var answer=""
    @Published var explanation=""
    @Published var explanationLoading=false
    @Published var rangeDisclosure=""
    @Published var incompleteStream=false
    private(set) var onlineAvailableForLookup = false
    @Published var source=""
    @Published var context=""
    @Published var message=""
    @Published var loading=false
    @Published var complete=false
    @Published var limited=true
    @Published var preview=false
    @Published var expanded=false
    @Published var contextExpanded=false
    @Published var isPinned=false
    @Published var isHovered=false
    @Published var offline=false
    @Published var matchNote=""
    @Published var dictionaryText=""
    @Published var dictionaryNote=""
    @Published var dictionaryExpanded=false
    @Published var usageRecord:UsageRecord?
    private var task:Task<Void,Never>?
    private var explanationTask:Task<Void,Never>?
    private var generation=UUID()
    private(set) var studyItem: StudyItem?
    var snapshot: CapturedContext? {
        didSet { studyItem = snapshot.map { StudyItem($0, answer: "") } }
    }
    var isShortWordSelection: Bool {
        let words = selection.split(whereSeparator: \.isWhitespace)
        return !selection.isEmpty && words.count <= 3 && selection.count <= 40 && !selection.contains("\n")
    }
    var isCompactLayout: Bool {
        isShortWordSelection && !expanded && !contextExpanded && !dictionaryExpanded && !preview && rangeDisclosure.isEmpty && message.isEmpty
    }
    var desiredPanelWidth: CGFloat {
        guard isCompactLayout else { return LookupPlacement.standardWidth }
        let meaningFont = PopupAppearance.nsFont(size: PopupAppearance.size, weight: .medium)
        let selWidth = (selection as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        let ansText = answer.isEmpty ? dictionaryText : answer
        let ansWidth = (ansText.components(separatedBy: .newlines).first ?? ansText as String)
            .isEmpty ? 0 : ((ansText.components(separatedBy: .newlines).first ?? ansText) as NSString).size(withAttributes: [.font: meaningFont]).width
        let contentW = max(selWidth + 52, ansWidth) + 40
        return min(LookupPlacement.compactMaxWidth, max(LookupPlacement.compactMinWidth, ceil(contentW)))
    }
    func toggleDetails() {
        expanded.toggle()
        if expanded && explanation.isEmpty && !preview && !explanationLoading && onlineAvailableForLookup {
            requestExplanation(detail: false)
        }
        onDisclosureChange?()
    }
    func toggleContext() {contextExpanded.toggle();onDisclosureChange?()}
    func toggleDictionary() {dictionaryExpanded.toggle();onDisclosureChange?()}
    func cancel() { generation=UUID(); task?.cancel(); task=nil; explanationTask?.cancel(); explanationTask=nil; loading=false; explanationLoading=false }
    func clear() { cancel(); selection=""; answer=""; explanation=""; rangeDisclosure=""; incompleteStream=false; context=""; source=""; snapshot=nil; message=""; complete=false; expanded=false; contextExpanded=false; isPinned=false; preview=false; offline=false; matchNote="";dictionaryText="";dictionaryNote="";dictionaryExpanded=false;usageRecord=nil }
    func show(_ value:CapturedContext) {
        clear(); snapshot=value; selection=value.selection; context=value.context; source=value.sourceApp; limited=value.limited; rangeDisclosure=value.rangeDisclosure ?? ""
        query()
    }
    func query(detail:Bool=false) {
        guard let snapshot else { return }
        if detail {
            if !expanded { expanded = true }
            requestExplanation(detail: true)
            onDisclosureChange?()
            return
        }
        cancel(); let id=generation; loading=true; complete=false; answer=""; explanation=""; incompleteStream=false; message=""; matchNote=""; offline=false;dictionaryText="";dictionaryNote="";dictionaryExpanded=false;usageRecord=nil
        let policy=TranslationPreferences.policy
        let sendingPolicy=ServicePreferences.sendingPolicy
        let providerMode = ServicePreferences.translationProviderMode
        let onDeviceReady = AppleFoundationModelSession.isAvailable || providerMode == .appleTranslation || providerMode == .auto
        let enabled = (sendingPolicy.canSendText && Credentials.load() != nil) || onDeviceReady
        onlineAvailableForLookup = enabled
        let online:LookupEngine.Online?
        if enabled {
            online = { [weak self] sink in try await Translator.run(snapshot,detail:false,policy:policy,sendingPolicy:sendingPolicy,sessionID:id,onText:sink,onRecord:{[weak self] record in
                await MainActor.run { [weak self] in guard let self,self.generation==id else{return};self.usageRecord=record}
            }) }
        } else { online=nil }
        let shortWord = isShortWordSelection
        task=Task { [weak self] in
            let supported=TranslationPreferences.supportsOffline
            await LookupEngine.runParallel(isShortWord: shortWord, local:{(supported && shortWord) ? await DictionaryStore.shared?.lookup(snapshot.selection):nil},online:online) { [weak self] update in
                await MainActor.run { [weak self] in
                    guard let self, self.generation==id else {return}
                    let note = update.offline ? (supported ? L(update.note) : L("离线词典仅支持英语到简体中文；当前语言需要在线服务。")) : ""
                    let message = !supported && update.offline && !update.loading ? L("当前语言的在线释义不可用，请检查服务配置或稍后重试。") : L(update.message)
                    let dictionary = update.reference?.text ?? ""
                    let dictionaryNote = update.reference.map { L($0.note) } ?? ""
                    if update.offline && !self.answer.isEmpty && update.text.isEmpty {
                        // Preserve partial streaming translation when interrupted instead of wiping it.
                        self.incompleteStream = true
                    } else if self.answer != update.text {
                        self.answer = update.text
                    }
                    if self.matchNote != note { self.matchNote = note }
                    if self.message != message { self.message = message }
                    if self.loading != update.loading { self.loading = update.loading }
                    if self.complete != update.complete {
                        self.complete = update.complete
                        if update.complete && !self.incompleteStream, let item = self.studyItem, !update.text.isEmpty {
                            Task {
                                let library = StudyLibrary.shared
                                if (try? await library.store().fillMissingAnswer(update.text, for: item.id)) == true {
                                    library.changed()
                                }
                            }
                        }
                    }
                    if self.offline != update.offline { self.offline = update.offline }
                    if self.dictionaryText != dictionary { self.dictionaryText = dictionary }
                    if self.dictionaryNote != dictionaryNote { self.dictionaryNote = dictionaryNote }
                }
            }
            guard let self, self.generation==id else {return}
            if sendingPolicy.canSendText && Credentials.load() == nil && !AppleFoundationModelSession.isAvailable && supported {
                self.message=L("在线增强尚未配置，当前使用离线词典。")
            }
            self.task=nil
        }
    }

    func requestExplanation(detail:Bool=false) {
        guard let snapshot else { return }
        explanationTask?.cancel()
        let id = generation
        explanationLoading = true
        let policy = TranslationPreferences.policy
        let sendingPolicy = ServicePreferences.sendingPolicy
        explanationTask = Task { @MainActor [weak self] in
            guard let model = self else { return }
            do {
                try await Translator.explain(snapshot, detail: detail, policy: policy, sendingPolicy: sendingPolicy, sessionID: id, onText: { text in
                    await MainActor.run { [weak model] in
                        guard let model, model.generation == id else { return }
                        if model.explanation != text { model.explanation = text }
                    }
                }, onRecord: { _ in })
            } catch {
                guard model.generation == id else { return }
                if model.explanation.isEmpty { model.message = error.localizedDescription }
            }
            guard model.generation == id else { return }
            model.explanationLoading = false
            model.explanationTask = nil
        }
    }

    func demo() {
        clear(); preview=true; selection="That’s a hill to die on."; source=L("设计预览"); limited=false
        context="That’s a hill to die on. I would rather keep the discussion open and listen to what the rest of the team thinks."
        answer="那是值得坚持到底的立场。"
        explanation="“hill to die on” 指一个人愿意为之坚持、甚至付出代价的立场。结合后文，作者更倾向于开放讨论，而不是为此争执。"
        if AppLanguage.current == "en" {
            answer="A position worth defending, even at a cost."
            explanation="A ‘hill to die on’ is a belief someone is prepared to defend firmly. Here, the next sentence suggests the speaker would rather keep the discussion open."
        }
        complete=true
    }
}
struct LookupView: View {
    @AppStorage("interfaceLanguage") private var interfaceLanguage="system"
    @AppStorage("popupFont") private var popupFont="system"
    @AppStorage("popupFontSize") private var popupFontSize=20.0
    @AppStorage("popupInk") private var popupInk="automatic"
    @AppStorage("popupStyle") private var popupStyle="glass"
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model:LookupModel
    var close:()->Void
    private var parts:(meaning:String,explanation:String) {model.answerParts}
    private func copy(_ text:String) {NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)}
    var body:some View {
        let compact = model.isCompactLayout
        VStack(alignment:.leading,spacing:0) {
            if !compact {
                HStack(alignment:.top,spacing:12) {
                    Text(model.selection.isEmpty ? L("未获取文字"):model.selection)
                        .font(.system(size:12)).foregroundStyle(.secondary).lineLimit(2)
                        .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                    if !model.loading && !model.preview && (!model.answer.isEmpty || model.offline) {
                        let isCloud = !model.offline && (model.usageRecord != nil || ServicePreferences.translationProviderMode == .online)
                        HStack(spacing:4) {
                            Image(systemName: model.offline ? "book.closed" : (isCloud ? "icloud.fill" : "cpu"))
                                .font(.system(size:9,weight:.semibold))
                            Text(model.offline ? L("离线词典") : (isCloud ? L("云端模型") : L("本机翻译")))
                                .font(.system(size:10,weight:.medium))
                        }
                        .padding(.horizontal,7).padding(.vertical,3)
                        .foregroundStyle(isCloud ? Color.accentColor : .secondary)
                        .background((isCloud ? Color.accentColor : Color.secondary).opacity(0.10), in: Capsule())
                        .help(isCloud ? "\(L("云端模型")) · \(ServicePreferences.provider.shortDisplayName) (\(ServicePreferences.model))" : L("Mac 本机端侧翻译"))
                    }
                    Button(action:close) {Image(systemName:"xmark").font(.system(size:11,weight:.medium)).foregroundStyle(.secondary).frame(width:32,height:32).contentShape(Rectangle())}
                        .buttonStyle(LookupButtonStyle()).help(L("关闭 · Esc")).accessibilityLabel(L("关闭释义"))
                }.frame(minHeight:32).padding(.bottom,8)
            }
            ScrollView {
                VStack(alignment:.leading,spacing:0) {
                    if !model.rangeDisclosure.isEmpty {
                        Text(model.rangeDisclosure).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).padding(.bottom,6)
                    }
                    if model.loading && model.answer.isEmpty {
                        if compact && !model.dictionaryText.isEmpty {
                            Text(model.dictionaryText.components(separatedBy: .newlines).first ?? model.dictionaryText)
                                .font(.system(size:min(17,PopupAppearance.size),weight:.medium,design:PopupAppearance.design))
                                .foregroundStyle(PopupAppearance.ink(dark:popupStyle == "graphite" || colorScheme == .dark))
                                .lineLimit(2)
                                .frame(maxWidth:.infinity,alignment:.leading)
                        } else {
                            HStack(spacing:9){ProgressView().controlSize(.small);Text(L("正在查询…")).font(.system(size:13)).foregroundStyle(.secondary)}.padding(.vertical,4)
                        }
                    }
                    if !parts.meaning.isEmpty {
                        Text(parts.meaning)
                            .font(.system(size:compact ? min(17,PopupAppearance.size):PopupAppearance.size,weight:.medium,design:PopupAppearance.design))
                            .foregroundStyle(PopupAppearance.ink(dark:popupStyle == "graphite" || colorScheme == .dark))
                            .lineSpacing(3)
                            .lineLimit(compact ? 2 : nil)
                            .textSelection(.enabled)
                            .fixedSize(horizontal:false,vertical:true)
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .onTapGesture { if compact { copy(parts.meaning) } }
                            .help(compact ? L("点击复制译文") : "")
                    }
                    if model.incompleteStream {
                        Text(L("传输未完成，已保留已接收内容。")).font(.system(size:11)).foregroundStyle(.orange).padding(.top,6)
                    }
                    LookupDisclosure(progress:model.disclosure.detail, isExpanded:model.expanded) {
                      VStack(alignment:.leading,spacing:14) {
                        if model.explanationLoading && parts.explanation.isEmpty {
                            HStack(spacing:8){ProgressView().controlSize(.mini);Text(L("正在生成解释…")).font(.system(size:12)).foregroundStyle(.secondary)}
                        }
                        if !parts.explanation.isEmpty {Text(parts.explanation).font(.system(size:max(12,PopupAppearance.size*0.7),design:PopupAppearance.design)).foregroundStyle(.secondary).lineSpacing(4).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}
                        if !model.matchNote.isEmpty {Text(model.matchNote).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
                        if !model.dictionaryText.isEmpty {
                            VStack(alignment:.leading,spacing:0) {
                            Button(action:model.toggleDictionary) {
                                HStack(spacing:6){Text(L("词典参考"));Image(systemName:"chevron.right").font(.system(size:9,weight:.semibold)).rotationEffect(.degrees(model.disclosure.dictionary*90));Spacer()}.font(.system(size:12)).foregroundStyle(.secondary).padding(.horizontal,6).frame(maxWidth:.infinity,minHeight:32,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(LookupButtonStyle()).accessibilityValue(model.dictionaryExpanded ? L("已展开"):L("已收起"))
                            LookupDisclosure(progress:model.disclosure.dictionary, isExpanded:model.dictionaryExpanded) {
                              VStack(alignment:.leading,spacing:8) {
                                Text(model.dictionaryText).font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                                Text(model.dictionaryNote).font(.system(size:11)).foregroundStyle(.tertiary).fixedSize(horizontal:false,vertical:true)
                              }.padding(.top,8)
                            }
                            }
                        }
                        if !model.context.isEmpty {
                            VStack(alignment:.leading,spacing:0) {
                            Button(action:model.toggleContext) {
                                HStack(spacing:6){Text(L("上下文"));Image(systemName:"chevron.right").font(.system(size:9,weight:.semibold)).rotationEffect(.degrees(model.disclosure.context*90));Spacer()}.font(.system(size:12)).foregroundStyle(.secondary).padding(.horizontal,6).frame(maxWidth:.infinity,minHeight:32,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(LookupButtonStyle()).accessibilityValue(model.contextExpanded ? L("已展开"):L("已收起"))
                            LookupDisclosure(progress:model.disclosure.context, isExpanded:model.contextExpanded) {
                              VStack(alignment:.leading,spacing:8) {
                                if !model.source.isEmpty && !model.preview {Text(model.source + (model.limited ? " · " + L("上下文有限"):"")).font(.system(size:11)).foregroundStyle(.tertiary)}
                                Text(model.context).font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                              }.padding(.top,8)
                            }
                            }
                        }
                        if let record=model.usageRecord {
                            Text(record.usage.map{L("本次用量")+" · \($0.total.formatted()) tokens · "+L("输入")+" \($0.input.formatted()) / "+L("输出")+" \($0.output.formatted())"} ?? L("本次用量未返回"))
                                .font(.system(size:10)).foregroundStyle(.tertiary).fixedSize(horizontal:false,vertical:true)
                        }
                      }.padding(.top,14)
                    }
                    if !model.message.isEmpty && !model.loading {
                        LookupDisclosure(progress:model.answer.isEmpty ? 1:model.disclosure.detail,
                                         isExpanded:model.answer.isEmpty || model.expanded) {
                            Text(model.message).font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).padding(.top,14)
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.scrollIndicators(.never)
            if !compact || model.isHovered {
                Divider().opacity(0.4).padding(.top,compact ? 4:8).padding(.bottom,compact ? 2:4)
                HStack(spacing:6) {
                    Button(action:model.toggleDetails) {HStack(spacing:5){Text(model.expanded ? L("收起"):L("解释"));Image(systemName:"chevron.right").font(.system(size:9,weight:.medium)).rotationEffect(.degrees(model.disclosure.detail * -90))}.padding(.horizontal,8).frame(minWidth:compact ? 54:72,minHeight:compact ? 28:36,alignment:.leading).contentShape(Rectangle())}
                        .buttonStyle(LookupButtonStyle()).disabled(model.answer.isEmpty).accessibilityValue(model.expanded ? L("已展开"):L("已收起"))
                    if model.loading && !model.answer.isEmpty {ProgressView().controlSize(.mini)}
                    Spacer()
                    if let item = model.studyItem, (!compact || model.isHovered || model.expanded) {
                        SaveLookupButton(model: model, item: item).id(item.id)
                    }
                        Menu {
                            Button(model.isPinned ? L("取消固定") : L("固定悬浮窗")) { model.isPinned.toggle() }
                            if model.studyItem != nil {
                                Button(L("收藏夹")) { model.openFavorites?() }
                                Divider()
                            }
                            if !model.selection.isEmpty {Button(L("复制原文")){copy(model.selection)}}
                            if !model.answer.isEmpty {Button(L("复制译文")){copy(model.answer)}}
                            if !model.explanation.isEmpty {Button(L("复制完整释义")){copy(model.answer + "\n\n" + model.explanation)}}
                            if !model.context.isEmpty {Button(L("复制上下文")){copy(model.context)}}
                            if !model.preview && model.snapshot != nil && model.onlineAvailableForLookup {
                                Divider()
                                Button(L("进一步解释")){model.query(detail:true)}.disabled(model.loading || model.explanationLoading)
                                Button(L("重试在线")){model.query()}.disabled(model.loading)
                            }
                        } label:{Image(systemName:"ellipsis").frame(width:compact ? 28:36,height:compact ? 28:36).contentShape(Rectangle())}
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width:compact ? 28:36,height:compact ? 28:36).help(L("更多操作"))
                        .opacity(model.expanded || model.isHovered || (!model.message.isEmpty && model.answer.isEmpty) ? 1:0)
                        .allowsHitTesting(model.expanded || model.isHovered || (!model.message.isEmpty && model.answer.isEmpty))
                        .accessibilityHidden(!model.expanded && !model.isHovered && (model.message.isEmpty || !model.answer.isEmpty))
                    Button {copy(model.answer)} label:{Image(systemName:"doc.on.doc").frame(width:compact ? 28:36,height:compact ? 28:36).contentShape(Rectangle())}
                        .buttonStyle(LookupButtonStyle()).disabled(model.answer.isEmpty).help(L("复制译文")).accessibilityLabel(L("复制译文"))
                }.font(.system(size:12)).foregroundStyle(.secondary)
            }
        }.padding(.horizontal,compact ? 14:20).padding(.top,compact ? 10:14).padding(.bottom,compact ? 8:12)
            .frame(width:model.desiredPanelWidth).frame(maxHeight:.infinity,alignment:.top).background(Color.clear)
            .onHover{model.isHovered=$0}
            .transaction{$0.animation=nil;$0.disablesAnimations=true}
    }
}
