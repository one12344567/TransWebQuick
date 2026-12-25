import SwiftUI
import UniformTypeIdentifiers
import PressTransCore

@MainActor final class StudyLibrary: ObservableObject {
    static let shared = StudyLibrary()
    @Published private(set) var revision = 0
    private var database: Favorites?

    func store() throws -> Favorites {
        if let database { return database }
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true).appendingPathComponent("PressTrans")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let store = try Favorites(path: folder.appendingPathComponent("favorites.sqlite").path)
        database = store
        return store
    }

    func changed() { revision += 1 }
}

private final class SaveLookupButtonState: ObservableObject {
    @Published var saved: Bool?
    @Published var writing = false
    @Published var failed = false
}

struct SaveLookupButton: View {
    @ObservedObject var model: LookupModel
    let item: StudyItem

    var body: some View {
        StudyBookmark(item: item, compact: false) {
            guard let capture = model.snapshot, model.studyItem?.id == item.id else { return nil }
            return StudyItem(capture, answer: model.complete ? model.answer : "")
        }
    }
}

struct StudyBookmark: View {
    @StateObject private var state = SaveLookupButtonState()
    @ObservedObject private var library = StudyLibrary.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: StudyItem
    let compact: Bool
    let current: () -> StudyItem?

    var body: some View {
        let label = state.failed ? L("收藏失败，点按重试") : state.saved == true ? L("取消收藏") : L("加入收藏")
        Button {
            guard !state.writing, let entry = current(), entry.id == item.id else { return }
            state.writing = true
            let removing = state.saved == true
            Task {
                defer { state.writing = false }
                do {
                    let store = try library.store()
                    if removing {
                        try await store.remove(item.id)
                    } else {
                        try await store.save(entry)
                        if entry.answer.isEmpty, let latest = current(), latest.id == item.id, !latest.answer.isEmpty {
                            _ = try await store.fillMissingAnswer(latest.answer, for: item.id)
                        }
                    }
                    state.saved = !removing
                    state.failed = false
                    library.changed()
                } catch { state.failed = true }
            }
        } label: {
            Image(systemName: state.failed ? "exclamationmark.circle" : state.saved == true ? "bookmark.fill" : "bookmark")
                .foregroundStyle(state.failed ? Color.red : state.saved == true ? Color.accentColor : Color.secondary)
                .symbolEffect(.bounce, value: !reduceMotion && state.saved == true)
                .font(compact ? .system(size: 12, weight: .medium) : nil)
                .frame(width: compact ? 28 : 36, height: compact ? 26 : 36).contentShape(Rectangle())
        }
        .buttonStyle(LookupButtonStyle()).help(label).accessibilityLabel(label)
        .disabled(state.writing || (state.saved == nil && !state.failed))
        .task(id: library.revision) {
            do {
                let exists = try await library.store().contains(item.id)
                if !Task.isCancelled { state.saved = exists; state.failed = false }
            } catch { state.failed = true }
        }
    }
}

private final class FavoritesViewState: ObservableObject {
    @Published var search = ""
    @Published var days = 0
    @Published var review = false
    @Published var revealed = Set<String>()
    @Published var entries: [StudyItem] = []
    @Published var loading = true
    @Published var failureText = ""
    @Published var removing: StudyItem?
    @Published var exporting = false
}

struct FavoritesView: View {
    @StateObject private var state = FavoritesViewState()
    @ObservedObject private var library = StudyLibrary.shared

    private struct Filter: Equatable {
        let search: String
        let days: Int
        let revision: Int
    }

    var body: some View {
        let filter = Filter(search: state.search, days: state.days, revision: library.revision)
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                TextField(L("搜索原文或释义"), text: $state.search)
                    .textFieldStyle(.roundedBorder)
                Picker("", selection: $state.days) {
                    Text(L("全部时间")).tag(0)
                    Text(L("今天")).tag(1)
                    Text(L("最近 7 天")).tag(7)
                    Text(L("最近 30 天")).tag(30)
                }.labelsHidden().fixedSize().accessibilityLabel(L("收藏时间"))
                Menu {
                    Button(L("表格 CSV…")) { export(.csv) }
                    Button("Anki TSV…") { export(.tsv) }
                } label: { Label(L("导出"), systemImage: "square.and.arrow.up") }
                .fixedSize().disabled(state.entries.isEmpty || state.loading || state.exporting)
            }
            HStack {
                Text("\(state.entries.count) " + L("条收藏")).foregroundStyle(.secondary)
                Spacer()
                Toggle(L("隐藏释义"), isOn: $state.review).toggleStyle(.switch).controlSize(.small)
                    .onChange(of: state.review) { _, _ in state.revealed.removeAll() }
            }
            if state.entries.isEmpty && !state.loading {
                ContentUnavailableView(state.search.isEmpty && state.days == 0 ? L("还没有收藏") : L("没有符合条件的收藏"),
                                       systemImage: "bookmark",
                                       description: Text(L("在查词或框选浮窗点按书签，保存单词、短语或整句。")))
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(state.entries) { item in
                    Divider()
                    row(item)
                }
            }
        }
        .task(id: filter) {
            state.loading = true
            do {
                if !state.search.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
                let calendar = Calendar.current
                let start = calendar.startOfDay(for: Date())
                let since = state.days == 0 ? Date.distantPast : calendar.date(byAdding: .day, value: 1-state.days, to: start) ?? start
                let result = try await library.store().items(search: state.search, since: since)
                try Task.checkCancellation()
                state.entries = result
                state.revealed.formIntersection(result.map(\.id))
            } catch {
                if Task.isCancelled { return }
                state.entries = []
                state.failureText = L("无法读取收藏夹")
            }
            state.loading = false
        }
        .alert(L("移除这条收藏？"), isPresented: Binding(get: { state.removing != nil }, set: { if !$0 { state.removing = nil } }), presenting: state.removing) { item in
            Button(L("移除"), role: .destructive) {
                Task {
                    do { try await library.store().remove(item.id); library.changed() }
                    catch { state.failureText = L("无法移除收藏") }
                }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { item in Text(item.original) }
        .alert(state.failureText, isPresented: Binding(get: { !state.failureText.isEmpty }, set: { if !$0 { state.failureText = "" } })) { Button(L("完成")) {} }
    }

    private func row(_ item: StudyItem) -> some View {
        let open = state.revealed.contains(item.id)
        let parts = AnswerParts.split(item.answer)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.original).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text(item.saved, style: .date).font(.caption).foregroundStyle(.secondary).fixedSize()
                Menu {
                    Button(L("复制原文")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.original, forType: .string)
                    }
                    Button(L("移除收藏"), role: .destructive) { state.removing = item }
                } label: { Image(systemName: "ellipsis").frame(width: 28, height: 22) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(L("更多操作"))
            }
            if !state.review || open {
                Text(parts.meaning.isEmpty ? L("仅保存原文") : parts.meaning)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if open && !parts.explanation.isEmpty {
                Text(parts.explanation).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if (state.review || open) && !item.example.isEmpty {
                Text(item.example).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if state.review || !parts.explanation.isEmpty || !item.example.isEmpty {
                Button(open ? L("收起") : state.review ? L("查看释义") : L("查看详情")) {
                    if open { state.revealed.remove(item.id) } else { state.revealed.insert(item.id) }
                }.buttonStyle(.link).controlSize(.small)
            }
        }.padding(.vertical, 12)
    }

    private func export(_ format: StudyExport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .csv ? .commaSeparatedText : .tabSeparatedText]
        panel.nameFieldStringValue = "PressTrans-\(Date().ISO8601Format().prefix(10)).\(format.rawValue)"
        let snapshot = state.entries
        let headings = ["原文","释义","解释","例句","收藏时间"].map(L)
        state.exporting = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { state.exporting = false; return }
            Task {
                defer { state.exporting = false }
                do {
                    try await Task.detached {
                        try format.render(snapshot, headings: headings).write(to: url, atomically: true, encoding: .utf8)
                    }.value
                } catch { state.failureText = L("导出失败，请重新选择位置") }
            }
        }
    }
}
