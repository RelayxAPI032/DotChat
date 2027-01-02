import SwiftUI

extension BrowserPlan {
    var host: String? {
        guard let parts = URLComponents(string: url), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }

    var summary: String {
        var items = [action.title, url]
        if let via { items.append("先打开站内链接「\(via)」") }
        if let label { items.append((action == .watch ? "关注" : "目标") + "「\(label)」") }
        if let success { items.append("成功提示「\(success)」") }
        items.append(accountId == nil ? "不使用登录状态" : "使用该网站已保存的账号")
        return items.joined(separator: " · ")
    }
}

struct WebsiteTaskDraft {
    var enabled: Bool
    var action: BrowserAction
    var url, via, label, success: String
    var accountId: String?

    init(plan: BrowserPlan?, suggestion: BrowserAction?) {
        enabled = plan != nil || suggestion != nil
        action = plan?.action ?? suggestion ?? .open
        url = plan?.url ?? ""
        via = plan?.via ?? ""
        label = plan?.label ?? ""
        success = plan?.success ?? ""
        accountId = plan?.accountId
    }

    var plan: BrowserPlan? {
        guard enabled else { return nil }
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = via.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = success.trimmingCharacters(in: .whitespacesAndNewlines)
        return BrowserPlan(action: action, url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                           via: action == .open || action == .click || link.isEmpty ? nil : link,
                           label: action == .open || action == .summarize || text.isEmpty ? nil : text,
                           success: action.reward && !marker.isEmpty ? marker : nil,
                           accountId: action == .summarize ? nil : accountId)
    }

    func account(_ config: BrowserConfig?) -> SiteAccount? {
        guard let host = plan?.host else { return nil }
        return config?.accounts.first { $0.host == host }
    }

    func valid(_ config: BrowserConfig?) -> Bool {
        guard let config, config.installed, let plan, let host = plan.host, config.hosts.contains(host),
              plan.url.utf16.count <= 2048, (plan.label?.utf16.count ?? 0) <= 48, (plan.via?.utf16.count ?? 0) <= 48,
              (plan.success?.utf16.count ?? 0) <= 48 else { return false }
        if let success = plan.success, success.utf16.count < 3 { return false }
        if action == .click, plan.label == nil { return false }
        if action.reward || plan.accountId != nil {
            guard let account = account(config), account.id == accountId else { return false }
        }
        return true
    }
}

struct WebsiteTaskFields: View {
    let api: API
    let zone: String
    @Binding var draft: WebsiteTaskDraft
    @Binding var config: BrowserConfig?
    var once = false
    @State private var failure: String?
    @State private var accounts = false
    @State private var loading = false

    var body: some View {
        Group {
            Section {
                Picker("要做什么", selection: $draft.action) {
                    ForEach(BrowserAction.allCases) { action in
                        Label(action.title, systemImage: action.symbol).tag(action)
                    }
                }
                TextField("https://example.org/daily", text: $draft.url, axis: .vertical)
                    .textContentType(.URL).keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityLabel("活动页网址")
                if let config, !config.hosts.isEmpty {
                    Menu("选择已授权网站", systemImage: "globe") {
                        ForEach(config.hosts, id: \.self) { host in
                            Button(host) { draft.url = "https://" + host + "/" }
                        }
                    }
                }
                if draft.action != .open && draft.action != .click {
                    TextField("先打开站内链接（选填）", text: $draft.via)
                        .accessibilityHint("填写链接完整文字，例如活动中心")
                }
                if draft.action == .click {
                    TextField("链接文字（必填）", text: $draft.label)
                } else if draft.action == .watch {
                    TextField("关注的文字（选填）", text: $draft.label)
                } else if draft.action.reward {
                    TextField("按钮完整文字（选填）", text: $draft.label)
                    TextField("成功提示整行文字（选填）", text: $draft.success)
                }
            } header: {
                Text("网页操作")
            } footer: {
                if let config {
                    if let hint = config.setupHint { Text(hint) }
                    else if !draft.url.isEmpty && !config.hosts.contains(draft.plan?.host ?? "") {
                        Text("请使用已授权网站的 HTTPS 地址。").foregroundStyle(.red)
                    } else if draft.action.reward {
                        Text("留空时识别常见按钮和成功提示。只允许免费操作，遇到验证或扣费提示会停止。同一站点和动作每天最多尝试一次。")
                    } else if draft.action == .watch {
                        Text("填写后仅比较包含该文字的行，留空则比较正文。没有变化时不发推送。")
                    } else if draft.action == .click {
                        Text("只打开唯一匹配的站内链接，不提交表单。")
                    } else if draft.action == .summarize {
                        Text("仅打开公开页面。服务器会将最多 16,000 个字符的正文发给已配置的 Codex 生成摘要。")
                    }
                    if draft.label.utf16.count > 48 || draft.success.utf16.count > 48 || draft.via.utf16.count > 48 {
                        Text("每项文字最多 48 个字符。").foregroundStyle(.red)
                    }
                } else if let failure {
                    Text(failure)
                }
            }
            if draft.action != .summarize {
                accountSection
            }
        }
        .task { await reload() }
        .onChange(of: draft.plan?.host) { draft.accountId = nil }
        .onChange(of: draft.action) {
            draft.label = ""
            draft.success = ""
            if draft.action == .open || draft.action == .click { draft.via = "" }
            if draft.action == .summarize { draft.accountId = nil }
        }
        .sheet(isPresented: $accounts, onDismiss: { Task { await reload() } }) {
            NavigationStack {
                SiteAccountsView(api: api, zone: TimeZone(identifier: zone) ?? .current)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { accounts = false }
                        }
                    }
            }
        }
    }

    private var accountSection: some View {
        Section {
                if loading {
                    ProgressView("正在核对网站账号…")
                } else if let account = draft.account(config) {
                    Toggle("使用 \(account.host) 的已保存账号", isOn: Binding(
                        get: { draft.accountId == account.id },
                        set: { draft.accountId = $0 ? account.id : nil }
                    ))
                    let clock = DotClock(zone: TimeZone(identifier: zone) ?? .current)
                    Text("登录保存于 \(clock.label(clock.date(account.saved)))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("网站账号", systemImage: "person.crop.circle") { accounts = true }
                if failure != nil { Button("重新载入") { Task { await reload() } } }
            } header: {
                Text("网站账号")
            } footer: {
                if draft.accountId != nil && draft.accountId != draft.account(config)?.id {
                    Text("原来的登录已变更。请重新选择并确认要使用的账号。").foregroundStyle(.red)
                } else if draft.action.reward && draft.accountId == nil {
                    Text("请在「网站账号」登录，再开启使用已保存账号。")
                } else if let plan = draft.plan, draft.valid(config) {
                    Text(verbatim: (once ? "本次操作\n" : "保存即授权服务器按下方时间执行\n") + plan.summary)
                }
            }
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result: BrowserConfig = try await api.get("/dots/browser")
            guard !Task.isCancelled else { return }
            config = result
            failure = nil
        } catch {
            if !Task.isCancelled {
                config = nil
                failure = (error as? APIError)?.statusCode == 404 ?
                    "服务器还不支持浏览器任务，请先升级后端。" : error.localizedDescription
            }
        }
    }
}

struct BrowserTarget: Identifiable {
    let id = UUID()
    let url: String
}

struct BrowserRunForm: View {
    let api: API
    let zone: TimeZone
    let submitted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WebsiteTaskDraft
    @State private var config: BrowserConfig?
    @State private var busy = false
    @State private var failure: String?
    @State private var last: Request?

    private struct Request: Encodable, Sendable {
        let requestId: String
        let plan: BrowserPlan
    }

    init(api: API, zone: TimeZone, url: String, submitted: @escaping () -> Void) {
        self.api = api
        self.zone = zone
        self.submitted = submitted
        _draft = State(initialValue: WebsiteTaskDraft(plan: BrowserPlan(action: .open, url: url), suggestion: nil))
    }

    var body: some View {
        NavigationStack {
            Form {
                WebsiteTaskFields(api: api, zone: zone.identifier, draft: $draft, config: $config, once: true)
                Section {
                    if busy {
                        ProgressView("正在提交…")
                    } else {
                        Button {
                            send()
                        } label: {
                            Label("发送给 Dot", systemImage: "arrow.up.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(!draft.valid(config))
                    }
                } footer: {
                    Text("只运行这一次。结果会回到 Dot 对话，使用网站账号前还需在对话中确认。")
                }
            }
            .disabled(busy)
            .navigationTitle("让 Dot 浏览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(busy)
                }
            }
            .alert("未能确认提交", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func send() {
        guard !busy, let plan = draft.plan, draft.valid(config) else { return }
        let request: Request
        if let last, last.plan == plan { request = last }
        else { request = Request(requestId: UUID().uuidString, plan: plan) }
        last = request
        busy = true
        Task {
            defer { busy = false }
            do {
                let ack: Ack = try await api.post("/dots/browser/run", request)
                guard ack.ok else { throw APIError("请在对话中检查任务状态。") }
                submitted()
            } catch { failure = error.localizedDescription }
        }
    }
}

struct TaskRunHistory: View {
    let api: API
    let task: DotsTask
    @Environment(\.dismiss) private var dismiss
    @State private var selected: VisitSelection?
    private struct VisitSelection: Identifiable { let id: String }

    var body: some View {
        NavigationStack {
            List {
                if let runs = task.runs, !runs.isEmpty {
                    Section {
                        ForEach(runs.indices, id: \.self) { index in
                            let run = runs[index]
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: run.status).font(.headline)
                                Text(verbatim: task.date(run.started)).foregroundStyle(.secondary)
                                if task.browser != nil, let id = run.messageId {
                                    Button("查看网页记录", systemImage: "safari") {
                                        selected = VisitSelection(id: id)
                                    }
                                    .buttonStyle(.glass)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    } header: { Text(verbatim: task.title) } footer: {
                        Text("保留最近 20 次结果。网页快照随浏览记录清理。")
                    }
                } else {
                    ContentUnavailableView("暂无运行记录", systemImage: "clock")
                }
            }
            .navigationTitle("运行记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }
                }
            }
            .sheet(item: $selected) { selection in
                DotBrowserSheet(api: api, zone: TimeZone(identifier: task.timezone) ?? .current,
                                messageID: selection.id)
            }
        }
    }
}
