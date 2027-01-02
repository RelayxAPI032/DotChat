import Foundation
import SwiftUI

struct DotsProfile: Codable, Equatable, Sendable {
    var name: String?
    var role: String
    var user: String
    var memory: String
    var timezone: String
    let revision: Int
}

struct DotsConfiguration: Decodable, Sendable {
    let profile: DotsProfile
    let tasks: [DotsTask]

    private enum Keys: CodingKey { case tasks }
    init(from decoder: Decoder) throws {
        profile = try DotsProfile(from: decoder)
        tasks = try decoder.container(keyedBy: Keys.self).decode([DotsTask].self, forKey: .tasks)
    }
}

struct DotsTask: Identifiable, Decodable, Sendable {
    let id: String
    let revision: Int
    let title, prompt, cron, timezone: String
    let enabled: Bool
    let nextRun: Int64
    let lastRun: Int64?
    let lastStatus: String?
    let browser: BrowserPlan?
    let needsAttention: Bool?
    let runs: [DotTaskRun]?

    func date(_ milliseconds: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(identifier: timezone) ?? .current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }
}

struct DotTaskRun: Decodable, Sendable {
    let started, finished: Int64
    let status: String
    let messageId: String?
}

struct TaskChange: Encodable, Sendable {
    enum Action: String, Encodable, Sendable { case create, update, pause, resume, run, delete }
    let action: Action
    let id: String?
    let revision: Int?
    var title, prompt, cron, timezone: String?
    var browser: BrowserPlan?
}

private extension API {
    func saveDots<Body: Encodable & Sendable>(_ route: String, _ body: Body) async throws {
        let result: Ack = try await post(route, body)
        guard result.ok else { throw APIError("服务器未确认操作，请刷新后重试。") }
    }
}

struct DotsSettings: View {
    let api: API
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack { DotsPane(api: api, page: .settings(close: { dismiss() })) }
    }
}

struct ScheduledTasks: View {
    let store: Store
    let menu: () -> Void
    let pair: () -> Void

    var body: some View {
        NavigationStack {
            DotsPane(api: store.api, page: .tasks(name: store.dotName, menu: menu, pair: pair))
                .id(ObjectIdentifier(store))
        }
    }
}

struct DotProfilePage: View {
    let store: Store
    let memory: Bool

    var body: some View {
        DotsPane(api: store.api, page: .profile(store: store, memory: memory))
            .id(ObjectIdentifier(store))
    }
}

// These destinations use the same server snapshot, revision checks and editors.
private struct DotsPane: View {
    enum Page {
        case settings(close: () -> Void)
        case tasks(name: String, menu: () -> Void, pair: () -> Void)
        case profile(store: Store, memory: Bool)

        var title: String {
            switch self {
            case .settings: "Dots 设置"
            case .tasks: ""
            case .profile(_, let memory): memory ? "记忆" : "个性"
            }
        }
    }

    let api: API
    let page: Page
    @Environment(\.scenePhase) private var scenePhase
    @State private var configuration: DotsConfiguration?
    @State private var editor: Editor?
    @State private var deleting: DotsTask?
    @State private var runHistory: DotsTask?
    @State private var confirmingRun: DotsTask?
    @State private var forgetRevision: Int?
    @State private var resetRevision: Int?
    @State private var resetDone = false
    @State private var changingID: String?
    @State private var requestID = UUID()
    @State private var failure: String?

    private enum Editor: Identifiable {
        case profile(DotsProfile)
        case task(DotsTask?, String, ScheduleTemplate? = nil)

        var id: String {
            switch self {
            case .profile: "profile"
            case .task(let task, _, let template): task?.id ?? template?.id ?? "new"
            }
        }
    }

    private var running: Bool {
        configuration?.tasks.contains { $0.lastStatus == "运行中" } == true
    }

    private var refreshAt: Int64? {
        guard scenePhase == .active, editor == nil, changingID == nil, failure == nil else { return nil }
        if running { return 0 }
        guard case .tasks = page else { return nil }
        return configuration?.tasks.lazy.filter(\.enabled).map(\.nextRun).min()
    }

    var body: some View {
        content
            .navigationTitle(page.title)
            .confirmationDialog("重新开始上下文？", isPresented: Binding(
                get: { resetRevision != nil }, set: { if !$0 { resetRevision = nil } }
            ), titleVisibility: .visible, presenting: resetRevision) { revision in
                Button("重新开始") { resetContext(revision: revision) }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("从下一条消息开始使用新上下文，清除近期摘要。长期记忆、原对话、已保存的账号和定时任务都会保留。")
            }
            .alert("下一条消息将使用新上下文", isPresented: $resetDone) {
                Button("好", role: .cancel) {}
            }
            .alert("清除全部记忆？", isPresented: Binding(
                get: { forgetRevision != nil }, set: { if !$0 { forgetRevision = nil } }
            ), presenting: forgetRevision) { version in
                Button("取消",role:.cancel) {}
                Button("清除记忆",role:.destructive) {
                    clearMemory(revision: version)
                }
            } message: { _ in
                Text("长期记忆、每日记忆和近期摘要将被删除。后续回复会使用新的 Codex 上下文。保留聊天记录、Codex 原线程、角色、偏好与定时任务。")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if case .settings(let close) = page {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭", systemImage: "xmark", action: close)
                    }
                }
                if case .tasks(_, let menu, _) = page {
                    ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: menu) }
                }
                if case .profile = page {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("编辑") {
                            if let configuration { editor = .profile(configuration.profile) }
                        }
                        .disabled(configuration == nil || changingID != nil)
                    }
                }
            }
            .sheet(item: $editor, onDismiss: { Task { await reload() } }) { item in
                switch item {
                case .profile(let profile):
                    if case let .profile(store, memory) = page {
                        ProfileEditor(api: api, initial: profile, memory: memory) {
                            store.synchronize()
                            Task { await store.refreshLegacyDotZone() }
                        }
                    } else {
                        ProfileEditor(api: api, initial: profile)
                    }
                case .task(let task, let timezone, let template):
                    ScheduleEditor(api: api, task: task, timezone: timezone, template: template)
                }
            }
            .sheet(item: $runHistory) { task in
                TaskRunHistory(api: api, task: task)
            }
            .confirmationDialog("立即运行一次？", isPresented: Binding(
                get: { confirmingRun != nil }, set: { if !$0 { confirmingRun = nil } }
            ), titleVisibility: .visible, presenting: confirmingRun) { task in
                Button("运行一次") { change(task, .run) }
                Button("取消", role: .cancel) {}
            } message: { task in
                if let plan = task.browser { Text(verbatim: plan.summary) }
            }
            .confirmationDialog("删除定时任务？", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { task in
                Button("删除任务", role: .destructive) { change(task, .delete) }
                Button("取消", role: .cancel) {}
            } message: { task in
                Text("“\(task.title)”将从服务器删除，此操作无法撤销。")
            }
            .task(id: scenePhase) {
                if scenePhase == .active { await reload() }
            }
            .task(id: refreshAt) {
                while let next = refreshAt, !Task.isCancelled {
                    // The server claims due tasks on its five-second tick.
                    let due = Date(timeIntervalSince1970: Double(next) / 1000)
                    let delay = min(86_400, max(5, due.timeIntervalSinceNow + 5))
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard !Task.isCancelled, refreshAt == next else { return }
                    await reload()
                }
            }
    }

    private func resetContext(revision: Int) {
        guard changingID == nil else { return }
        changingID = "context"
        requestID = UUID()
        Task {
            do {
                try await api.saveDots("/dots/context/reset", ["revision": revision])
                changingID = nil
                resetDone = true
                await reload()
            } catch {
                changingID = nil
                failure = error.localizedDescription
            }
        }
    }

    private func clearMemory(revision: Int) {
        guard changingID == nil else { return }
        changingID = "forget"
        requestID = UUID()
        Task {
            do {
                try await api.saveDots("/dots/forget", ["revision": revision])
                configuration = nil
                changingID = nil
                await reload()
            } catch {
                changingID = nil
                failure = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var content: some View {
        if case let .tasks(name, _, pair) = page {
            ScheduleGallery(name: name, hasTasks: configuration?.tasks.isEmpty == false,
                            creationEnabled: api.token.isEmpty || (configuration != nil && changingID == nil)) { template in
                guard !api.token.isEmpty else { pair(); return }
                if let configuration {
                    editor = .task(nil, configuration.profile.timezone, template)
                }
            } existing: {
                if let failure {
                    reloadNotice(failure)
                } else if configuration == nil && !api.token.isEmpty {
                    ProgressView("正在载入任务…")
                }
                if let configuration, !configuration.tasks.isEmpty {
                    taskGroups(configuration.tasks)
                }
            }
            .refreshable { await reload() }
        } else if let configuration {
            if case let .profile(_, memory) = page {
                profileSummary(configuration.profile, memory: memory)
                    .refreshable { await reload() }
            } else {
                settings(configuration)
                    .refreshable { await reload() }
            }
        } else if let failure {
            ContentUnavailableView {
                Label("无法载入\(page.title)", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("重试") { Task { await reload() } }
            }
        } else {
            ProgressView("正在载入设置…")
        }
    }

    @ViewBuilder private func taskGroups(_ tasks: [DotsTask]) -> some View {
        let attention = tasks.filter { $0.needsAttention == true }
        let other = tasks.filter { $0.needsAttention != true }
        if !attention.isEmpty {
            Label("需要你处理", systemImage: "exclamationmark.circle")
                .font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(attention) { task in taskCard(task) }
            if !other.isEmpty {
                Text("其他任务").font(.headline).accessibilityAddTraits(.isHeader)
                    .padding(.top, 8)
            }
        }
        ForEach(other) { task in taskCard(task) }
    }

    private func taskCard(_ task: DotsTask) -> some View {
        taskRow(task)
            .padding(16)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 24))
            .disabled(changingID != nil)
    }

    private func reloadNotice(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
            Button("刷新") { Task { await reload() } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func profileSummary(_ profile: DotsProfile, memory: Bool) -> some View {
        List {
            if let failure { reloadNotice(failure) }
            if memory {
                Section {
                    profileText(profile.memory, empty: "还没有长期记忆。点按“编辑”添加希望记住的内容。")
                } header: {
                    Text("长期记忆")
                } footer: {
                    Text("编辑仅影响长期记忆。清除全部记忆还会删除每日记忆和近期摘要。")
                }
                Section {
                    Button("清除全部记忆", role: .destructive) { forgetRevision = profile.revision }
                        .disabled(running)
                    if running { Text("请等待定时任务结束后再清除记忆。").foregroundStyle(.secondary) }
                }
            } else {
                Section {
                    LabeledContent("助手名称", value: profile.name ?? "Dot")
                    LabeledContent("默认时区", value: profile.timezone)
                }
                Section("角色与回答方式") { profileText(profile.role, empty: "尚未设置角色") }
                Section("个人偏好") { profileText(profile.user, empty: "可在编辑中填写称呼、语言和工作习惯。") }
            }
        }
        .disabled(changingID != nil)
        .privacySensitive()
        .overlay { if changingID != nil { ProgressView("正在清除记忆…") } }
    }

    @ViewBuilder private func profileText(_ value: String, empty: String) -> some View {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(empty).foregroundStyle(.secondary)
        } else {
            Text(verbatim: value).textSelection(.enabled)
        }
    }

    private func settings(_ data: DotsConfiguration) -> some View {
        List {
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                    Button("刷新") { Task { await reload() } }
                }
            }
            Section {
                Button {
                    editor = .profile(data.profile)
                } label: {
                    Label("角色、个人偏好与长期记忆", systemImage: "person.text.rectangle")
                }
                LabeledContent("默认时区", value: data.profile.timezone)
                Button("重新开始上下文", systemImage: "arrow.counterclockwise") {
                    resetRevision = data.profile.revision
                }
                .disabled(running)
            }
            if data.tasks.contains(where: { $0.needsAttention == true }) {
                Section("需要你处理") {
                    ForEach(data.tasks.filter { $0.needsAttention == true }) { task in taskRow(task) }
                }
            }
            Section {
                ForEach(data.tasks.filter { $0.needsAttention != true }) { task in
                    taskRow(task)
                }
                Button("新建定时任务", systemImage: "plus") {
                    editor = .task(nil, data.profile.timezone)
                }
            } header: {
                Text("定时任务")
            } footer: {
                Text("任务由服务器按指定时区运行，结果会发到 Dots 对话中。")
            }
            Section {
                Button("清除 Dots 记忆", role:.destructive) { forgetRevision = data.profile.revision }
                    .disabled(running)
            }
        }
        .disabled(changingID != nil)
    }

    private func taskRow(_ task: DotsTask) -> some View {
        HStack(alignment: .top) {
            Button {
                editor = .task(task, task.timezone)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(task.title).font(.headline)
                    if let plan = task.browser {
                        Label(plan.action.title + " · " + (plan.host ?? plan.url), systemImage: plan.action.symbol)
                            .foregroundStyle(.secondary)
                    }
                    Text(Schedule(task.cron).summary + " · " + task.timezone)
                    if task.enabled {
                        Text("下次运行 \(task.date(task.nextRun))")
                    } else {
                        Label("已暂停", systemImage: "pause.circle")
                    }
                    if let status = task.lastStatus {
                        Text([task.lastRun.map(task.date), status].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("编辑任务")
            if changingID == task.id {
                ProgressView().accessibilityLabel("正在更新任务")
            } else {
                Menu {
                    Button("编辑", systemImage: "pencil") { editor = .task(task, task.timezone) }
                    Button(task.enabled ? "暂停" : "恢复", systemImage: task.enabled ? "pause" : "play") {
                        change(task, task.enabled ? .pause : .resume)
                    }
                    Button("运行记录", systemImage: "clock.arrow.circlepath") { runHistory = task }
                    Button("立即运行一次", systemImage: "play.circle") {
                        if task.browser != nil { confirmingRun = task }
                        else { change(task, .run) }
                    }
                        .disabled(running)
                    Button("删除任务", systemImage: "trash", role: .destructive) { deleting = task }
                        .disabled(task.lastStatus == "运行中")
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(task.title)的更多操作")
            }
        }
    }

    private func reload() async {
        if case .tasks = page, api.token.isEmpty { return }
        guard changingID == nil else { return }
        let id = UUID()
        requestID = id
        failure = nil
        do {
            let result: DotsConfiguration = try await api.get("/dots")
            guard requestID == id, !Task.isCancelled else { return }
            configuration = result
        } catch {
            if requestID == id && !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func change(_ task: DotsTask, _ action: TaskChange.Action) {
        guard changingID == nil else { return }
        changingID = task.id
        requestID = UUID()
        Task {
            do {
                try await api.saveDots("/dots/task", TaskChange(action: action, id: task.id, revision: task.revision))
                changingID = nil
                await reload()
            } catch {
                changingID = nil
                failure = error.localizedDescription
            }
        }
    }
}

private struct DotsEditor<Content: View>: View {
    let title: String
    let dirty: Bool
    let valid: Bool
    let save: @MainActor () async throws -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var discard = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form { content() }
                .disabled(saving)
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            if dirty { discard = true } else { dismiss() }
                        }
                        .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving {
                            ProgressView().accessibilityLabel("正在保存")
                        } else {
                            Button("保存") { submit() }.disabled(!dirty || !valid)
                        }
                    }
                }
                .confirmationDialog("放弃未保存的更改？", isPresented: $discard, titleVisibility: .visible) {
                    Button("放弃更改", role: .destructive) { dismiss() }
                    Button("继续编辑", role: .cancel) {}
                }
                .alert("未能保存", isPresented: Binding(
                    get: { failure != nil }, set: { if !$0 { failure = nil } }
                )) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text(failure ?? "")
                }
        }
        .interactiveDismissDisabled(saving || dirty)
    }

    private func submit() {
        guard !saving, dirty, valid else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save()
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct ProfileEditor: View {
    let api: API
    let initial: DotsProfile
    // nil presents the complete editor in Dot settings.
    let memory: Bool?
    let saved: @MainActor () -> Void
    @State private var draft: DotsProfile

    init(api: API, initial: DotsProfile, memory: Bool? = nil, saved: @escaping @MainActor () -> Void = {}) {
        self.api = api
        self.initial = initial
        self.memory = memory
        self.saved = saved
        _draft = State(initialValue: initial)
    }

    private var valid: Bool {
        let name = (draft.name ?? "Dot").trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...24).contains(name.unicodeScalars.count) &&
            (draft.name ?? "").rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil &&
            draft.role.utf16.count <= 6000 && draft.user.utf16.count <= 4000 &&
            draft.memory.utf16.count <= 16000 && !draft.timezone.isEmpty
    }

    var body: some View {
        DotsEditor(title: memory == true ? "编辑记忆" : "个性化", dirty: draft != initial, valid: valid) {
            try await api.saveDots("/dots/profile", draft)
            saved()
        } content: {
            if memory != true {
                Section {
                    TextField("Dot 名称", text: Binding(get: { draft.name ?? "Dot" }, set: { draft.name = $0 }))
                } header: { Text("Dot 名称") } footer: { Text("请输入 1 至 24 个字符。") }
                DotsField("Dots 的角色", hint: "希望 Dots 如何回答？", text: $draft.role, limit: 6000)
                DotsField("个人偏好", hint: "称呼、语言和工作习惯", text: $draft.user, limit: 4000)
            }
            if memory != false {
                DotsField("长期记忆", hint: "希望 Dots 记住的内容", text: $draft.memory, limit: 16000)
            }
            if memory != true {
                Section {
                    DotsTimeZone(selection: $draft.timezone)
                } header: {
                    Text("默认时区")
                } footer: {
                    Text("Dot 对话时间和新建任务使用此时区。已有任务和 iPhone 提醒保留原来的时区。")
                }
            }
        }
        .privacySensitive()
    }
}

private struct DotsField: View {
    let title: String
    let hint: String
    @Binding var text: String
    let limit: Int

    init(_ title: String, hint: String, text: Binding<String>, limit: Int) {
        self.title = title
        self.hint = hint
        _text = text
        self.limit = limit
    }

    var body: some View {
        Section {
            TextField(hint, text: $text, axis: .vertical)
                .lineLimit(3...12)
                .accessibilityLabel(title)
        } header: {
            Text(title)
        } footer: {
            if text.utf16.count > limit {
                Label("内容过长，请缩短至 \(limit) 个字符以内。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct DotsTimeZone: View {
    @Binding var selection: String
    @State private var search = ""

    private var zones: [String] {
        let identifiers = Set(TimeZone.knownTimeZoneIdentifiers + [selection, TimeZone.current.identifier, "UTC"])
        return identifiers.filter { search.isEmpty || $0.localizedStandardContains(search) }.sorted()
    }

    var body: some View {
        NavigationLink {
            List {
                Section {
                    zone(TimeZone.current.identifier, label: "使用本机时区")
                }
                ForEach(zones, id: \.self) { identifier in
                    zone(identifier, label: identifier)
                }
            }
            .navigationTitle("选择时区")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "搜索时区，如 Shanghai")
        } label: {
            LabeledContent("时区", value: selection)
        }
    }

    private func zone(_ identifier: String, label: String) -> some View {
        Button {
            selection = identifier
        } label: {
            HStack {
                Text(label).foregroundStyle(.primary)
                Spacer()
                if selection == identifier { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selection == identifier ? .isSelected : [])
    }
}

private struct Schedule: Equatable {
    enum Frequency: String, CaseIterable {
        case daily = "每天"
        case weekdays = "周一至周五"
        case weekly = "每周"
        case custom = "自定义"
    }

    static let days = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
    var frequency: Frequency = .custom
    var weekday = 1
    var expression: String
    // A clock reading, independent of the phone's time zone and today's DST transitions.
    var clock = Date(timeIntervalSince1970: 9 * 3600)

    init(_ cron: String) {
        expression = cron
        let parts = cron.split(separator: " ")
        guard parts.count == 5, parts[2] == "*", parts[3] == "*",
              let minute = Int(parts[0]), (0...59).contains(minute),
              let hour = Int(parts[1]), (0...23).contains(hour) else { return }
        switch parts[4] {
        case "*": frequency = .daily
        case "1-5": frequency = .weekdays
        default:
            guard let day = Int(parts[4]), (0...7).contains(day) else { return }
            frequency = .weekly
            weekday = day % 7
        }
        clock = Date(timeIntervalSince1970: Double((hour * 60 + minute) * 60))
    }

    private var minutes: Int { (Int(clock.timeIntervalSince1970) / 60 % 1440 + 1440) % 1440 }
    var cron: String {
        let days: String
        switch frequency {
        case .daily: days = "*"
        case .weekdays: days = "1-5"
        case .weekly: days = String(weekday)
        case .custom: return expression.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "\(minutes % 60) \(minutes / 60) * * \(days)"
    }

    var summary: String {
        if frequency == .custom { return expression }
        let period = frequency == .weekly ? "每" + Self.days[weekday] : frequency.rawValue
        return period + String(format: " %02d:%02d", minutes / 60, minutes % 60)
    }
}

struct ScheduleEditor: View {
    let api: API
    let task: DotsTask?
    let defaultZone: String
    @State private var title: String
    @State private var prompt: String
    @State private var schedule: Schedule
    @State private var zone: String
    @State private var website: WebsiteTaskDraft
    @State private var config: BrowserConfig?

    init(api: API, task: DotsTask?, timezone: String, template: ScheduleTemplate? = nil,
         webpage: BrowserVisit? = nil) {
        self.api = api
        self.task = task
        defaultZone = timezone
        let suggestedTitle = webpage.map { String($0.title.prefix(48)) }
        _title = State(initialValue: task?.title ?? template?.title ?? suggestedTitle ?? "")
        _prompt = State(initialValue: task?.prompt ?? template?.prompt ?? "")
        _schedule = State(initialValue: Schedule(task?.cron ?? template?.cron ?? "0 9 * * *"))
        _zone = State(initialValue: timezone)
        let initial = webpage.map { BrowserPlan(action: .watch, url: $0.url) }
        _website = State(initialValue: WebsiteTaskDraft(plan: task?.browser ?? initial, suggestion: template?.browser))
    }

    private var dirty: Bool {
        title != (task?.title ?? "") || prompt != (task?.prompt ?? "") ||
            schedule != Schedule(task?.cron ?? "0 9 * * *") || zone != defaultZone ||
            website.plan != task?.browser
    }

    private var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf16.count <= 100 &&
            (website.enabled ? website.valid(config) :
                (!prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && prompt.utf16.count <= 4000)) &&
            !schedule.cron.isEmpty && schedule.cron.utf16.count <= 100
    }

    var body: some View {
        DotsEditor(title: task == nil ? "新建定时任务" : "编辑定时任务", dirty: dirty, valid: valid) {
            let change = TaskChange(action: task == nil ? .create : .update,
                                    id: task?.id, revision: task?.revision,
                                    title: title, prompt: website.plan?.summary ?? prompt, cron: schedule.cron, timezone: zone,
                                    browser: website.plan)
            try await api.saveDots("/dots/task", change)
        } content: {
            Section {
                TextField("任务名称", text: $title)
            } footer: {
                if title.utf16.count > 100 {
                    Text("名称不能超过 100 个字符。").foregroundStyle(.red)
                }
            }
            if task?.browser == nil {
                Section {
                    Picker("执行方式", selection: $website.enabled) {
                        Text("助手").tag(false)
                        Text("浏览器").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
            if website.enabled {
                WebsiteTaskFields(api: api, zone: zone, draft: $website, config: $config)
            } else {
                DotsField("任务内容", hint: "希望 Dots 做什么？", text: $prompt, limit: 4000)
            }
            Section {
                Picker("重复", selection: $schedule.frequency) {
                    ForEach(Schedule.Frequency.allCases, id: \.self) { frequency in
                        Text(frequency.rawValue).tag(frequency)
                    }
                }
                if schedule.frequency == .weekly {
                    Picker("星期", selection: $schedule.weekday) {
                        ForEach(Schedule.days.indices, id: \.self) { index in
                            Text(Schedule.days[index]).tag(index)
                        }
                    }
                }
                if schedule.frequency == .custom {
                    TextField("Cron 表达式", text: $schedule.expression)
                        .font(.body.monospaced())
                        .keyboardType(.asciiCapable)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } else {
                    DatePicker("运行时间", selection: $schedule.clock, displayedComponents: .hourAndMinute)
                        .environment(\.timeZone, .gmt)
                }
                DotsTimeZone(selection: $zone)
            } header: {
                Text("时间安排")
            } footer: {
                if schedule.frequency == .custom {
                    Text("依次填写分、时、日、月、星期，最多 100 个字符。例如 0 9 * * 1-5 表示周一至周五早上 9 点。")
                }
                if task?.enabled == false {
                    Text("保存后任务仍会暂停。")
                } else if task == nil {
                    Text("保存后，服务器会按所选时区运行任务，结果会发到助手对话中。")
                }
            }
        }
    }
}

struct DotsProposal<Actions: View>: View {
    let api: API
    let json: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        if let proposal = try? JSONDecoder().decode(Proposal.self, from: Data(json.utf8)),
           UUID(uuidString: proposal.id) != nil {
            ProposalReview(api: api, proposal: proposal).id(proposal.id)
                .contextMenu {
                    Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = proposal.body }
                    actions()
                }
        } else {
            Label("无法读取这项建议，请重新发送。", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .contextMenu { actions() }
        }
    }
}

private struct Proposal: Decodable {
    let id, title, body: String
    let detail: String?
    let destructive: Bool
}

private struct ProposalReview: View {
    let api: API
    let proposal: Proposal

    private struct Response: Decodable, Sendable {
        enum Status: String, Decodable, Sendable { case pending, accepted, cancelled, expired }
        let status: Status
    }
    private struct Decision: Encodable, Sendable {
        let id: String
        let accept: Bool
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var status: Response.Status?
    @State private var submitting = false
    @State private var failure: String?
    @State private var requestID = UUID()

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: proposal.body)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = proposal.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                }
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(proposal.title, systemImage: proposal.destructive ? "trash" : "checklist")
                .font(.headline)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await checkStatus() }
        }
    }

    @ViewBuilder private var controls: some View {
        if submitting {
            ProgressView("正在提交…")
        } else {
            switch status {
            case .accepted:
                Label("已确认", systemImage: "checkmark.circle.fill")
            case .cancelled:
                Label("已取消", systemImage: "xmark.circle")
            case .expired:
                Label("建议已过期，请重新发送。", systemImage: "clock")
            case .pending:
                ViewThatFits(in: .horizontal) {
                    HStack { actions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { actions }
                }
            case nil:
                if failure == nil {
                    ProgressView("正在核对状态…")
                } else {
                    Button("重新核对状态") { Task { await checkStatus() } }
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if proposal.destructive {
            Button("确认删除", role: .destructive) { decide(true) }
                .buttonStyle(.glassProminent)
        } else {
            Button("确认") { decide(true) }.buttonStyle(.glassProminent)
        }
        Button("取消") { decide(false) }.buttonStyle(.glass)
    }

    private func checkStatus(afterFailure: String? = nil) async {
        guard !submitting else { return }
        let id = UUID()
        requestID = id
        status = nil
        failure = nil
        do {
            let response: Response = try await api.get("/dots/proposal", query: ["id": proposal.id])
            guard id == requestID, !Task.isCancelled else { return }
            status = response.status
            if status == .pending { failure = afterFailure }
        } catch {
            if id == requestID && !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func decide(_ accept: Bool) {
        guard status == .pending, !submitting else { return }
        requestID = UUID()
        submitting = true
        failure = nil
        Task {
            do {
                try await api.saveDots("/dots/confirm", Decision(id: proposal.id, accept: accept))
                status = accept ? .accepted : .cancelled
                submitting = false
            } catch {
                // A lost response or another device may already have completed this decision.
                submitting = false
                await checkStatus(afterFailure: error.localizedDescription)
            }
        }
    }
}
