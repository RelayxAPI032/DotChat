import SwiftUI

struct AppConnector: Decodable, Identifiable, Sendable {
    let id, name, description: String
    let isAccessible, isEnabled: Bool
    let installUrl: String?

    var available: Bool { isAccessible && isEnabled }
    var link: URL? {
        guard let installUrl, let parts = URLComponents(string: installUrl),
              parts.scheme == "https", parts.host == "chatgpt.com",
              parts.port == nil, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.query == nil else { return nil }
        return parts.url
    }
}

private struct CatalogEntry: Identifiable {
    let id, title, subtitle, symbol: String
    let color: Color
    var app: AppConnector?

    static let local: [Self] = [
        Self(id: "images", title: "创建图像", subtitle: "按描述生成图像，或用照片进行编辑", symbol: "photo.fill", color: .blue),
        Self(id: "search", title: "搜索", subtitle: "请求 Codex 查找资料并列出来源", symbol: "globe", color: .teal),
        Self(id: "thinking", title: "深入思考", subtitle: "使用当前模型支持的高推理强度", symbol: "brain", color: .purple),
        Self(id: "files", title: "服务器文件", subtitle: "查看项目文件并添加到对话", symbol: "server.rack", color: .indigo),
        Self(id: "projects", title: "选择项目", subtitle: "在指定工作区中打开对话", symbol: "folder.fill", color: .orange),
        Self(id: "tasks", title: "定时任务", subtitle: "安排服务器按时执行的任务", symbol: "clock.fill", color: .blue),
        Self(id: "browser", title: "浏览器", subtitle: "打开网页、查看记录、管理网站账号", symbol: "safari.fill", color: .blue),
        Self(id: "reminders", title: "iPhone 提醒", subtitle: "在本机设置和管理提醒", symbol: "bell.fill", color: .orange),
        Self(id: "phone", title: "iPhone 操作", subtitle: "查看闹钟、短信和快捷指令", symbol: "iphone", color: .mint)
    ]

    static func remote(_ app: AppConnector) -> Self {
        let icon: (String, Color)
        switch app.name.lowercased() {
        case let s where s.contains("drive"): icon = ("externaldrive.fill", .green)
        case let s where s.contains("calendar"): icon = ("calendar", .blue)
        case let s where s.contains("gmail"): icon = ("envelope.fill", .red)
        case let s where s.contains("outlook"): icon = ("envelope.open.fill", .blue)
        case let s where s.contains("shop"): icon = ("bag.fill", .purple)
        default: icon = ("puzzlepiece.extension.fill", .teal)
        }
        return Self(id: "remote:" + app.id, title: app.name, subtitle: app.description,
                    symbol: icon.0, color: icon.1, app: app)
    }
}

struct PluginCatalog: View {
    let store: Store
    let menu: () -> Void
    let use: (String) -> Void
    static let key = "dotchat.plugins.installed"
    static let defaults = "images,search,thinking,files,projects,browser"
    static func installed(_ id: String) -> Bool {
        let selection = UserDefaults.standard.string(forKey: key) ?? defaults
        return selection.split(separator: ",").contains(Substring(id))
    }
    static var installedCount: Int {
        CatalogEntry.local.filter { installed($0.id) }.count
    }
    @AppStorage(PluginCatalog.key) private var saved = PluginCatalog.defaults
    @State private var query = ""
    @State private var apps: [AppConnector] = []
    @State private var loading = false
    @State private var issue: String?
    @State private var category = Category.all
    @State private var detail: CatalogEntry?
    @State private var pendingActivation: String?
    @State private var fetchID = UUID()
    @Environment(\.scenePhase) private var phase
    @FocusState private var searching: Bool

    private enum Category: String, CaseIterable {
        case all = "插件", installed = "已安装", popular = "热门", featured = "新品推荐"
    }
    private var addedIDs: Set<String> { Set(saved.split(separator: ",").map(String.init)) }
    private var entries: [CatalogEntry] {
        apps.map(CatalogEntry.remote) + CatalogEntry.local
    }
    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filtered: [CatalogEntry] {
        entries.filter { item in
            needle.isEmpty || item.title.localizedCaseInsensitiveContains(needle) ||
                item.subtitle.localizedCaseInsensitiveContains(needle)
        }
    }
    private func isInstalled(_ item: CatalogEntry) -> Bool {
        item.app?.available ?? addedIDs.contains(item.id)
    }
    private func toggle(_ entry: CatalogEntry) {
        guard entry.app == nil else { return }
        var ids = addedIDs
        if !ids.insert(entry.id).inserted { ids.remove(entry.id) }
        saved = ids.sorted().joined(separator: ",")
    }
    private func group(_ category: Category) -> [CatalogEntry] {
        switch category {
        case .all: filtered
        case .installed: filtered.filter { isInstalled($0) }
        case .popular: filtered.filter { $0.app != nil || ["images","search","thinking","files","projects"].contains($0.id) }
        case .featured: filtered.filter { ["tasks","browser","reminders","phone"].contains($0.id) }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if category == .all && needle.isEmpty {
                        let added = group(.installed)
                        if !added.isEmpty {
                            header(.installed)
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 12) {
                                    ForEach(added) { item in
                                        Button { detail = item } label: { badge(item) }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(item.title)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                        }
                        section(.popular)
                        section(.featured)
                    } else if group(category).isEmpty {
                        if needle.isEmpty {
                            ContentUnavailableView("还没有添加插件", systemImage: "puzzlepiece.extension")
                            Button("查看全部插件") { category = .all }.frame(maxWidth: .infinity)
                        } else {
                            ContentUnavailableView.search(text: needle)
                        }
                    } else {
                        ForEach(group(category)) { item in row(item) }
                    }
                    status
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .refreshable { await refresh() }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(category.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: menu) }
                ToolbarItem(placement: .principal) {
                    Menu {
                        Picker("分类", selection: $category) {
                            ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(category.rawValue).font(.headline)
                            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                        }.foregroundStyle(.primary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("管理已安装的插件", systemImage: "slider.horizontal.3") {
                            category = .installed
                            query = ""
                        }
                        Button("恢复默认插件", systemImage: "arrow.counterclockwise") { saved = Self.defaults }
                        Button("刷新服务器目录", systemImage: "arrow.clockwise") { Task { await refresh() } }
                            .disabled(loading || store.api.token.isEmpty)
                    } label: { Label("插件设置", systemImage: "gearshape") }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索插件", text: $query, prompt: Text("搜索插件").foregroundStyle(.secondary)).focused($searching).submitLabel(.search)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    if !query.isEmpty {
                        Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                }
                .padding(.horizontal, 16).frame(minHeight: 48)
                .glassEffect(.regular, in: .capsule)
                .padding(.horizontal, 32).padding(.vertical, 8)
            }
            .sheet(item: $detail, onDismiss: {
                guard let action = pendingActivation else { return }
                pendingActivation = nil
                use(action)
            }) { item in
                pluginDetail(entries.first(where: { $0.id == item.id }) ?? item)
            }
            .task(id: phase) {
                if phase == .active { await refresh() }
            }
        }
    }

    private func header(_ group: Category) -> some View {
        Button { category = group } label: {
            HStack(spacing: 5) {
                Text(group.rawValue).font(.headline)
                Image(systemName: "chevron.forward").font(.caption.bold())
            }.foregroundStyle(.secondary).frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .padding(.top, 18).padding(.bottom, 8)
    }

    @ViewBuilder private func section(_ category: Category) -> some View {
        let items = group(category)
        header(category)
        ForEach(items.prefix(4)) { item in row(item) }
    }

    private func row(_ item: CatalogEntry) -> some View {
        HStack(spacing: 6) {
            Button { detail = item } label: {
                HStack(spacing: 14) {
                    badge(item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.title).font(.body).foregroundStyle(.primary)
                        Text(verbatim: item.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            let added = isInstalled(item)
            Button {
                if item.app != nil || added { detail = item } else { toggle(item) }
            } label: {
                Image(systemName: added ? "checkmark.circle" : "plus")
                    .font(.title3).foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel((added ? "管理" : "添加") + item.title)
        }.padding(.vertical, 10)
    }

    private func badge(_ item: CatalogEntry) -> some View {
        Image(systemName: item.symbol)
            .font(.title2.weight(.medium)).foregroundStyle(item.color)
            .frame(width: 48, height: 48)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 13))
            .accessibilityHidden(true)
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading {
                ProgressView("正在读取服务器插件…")
            } else if store.api.token.isEmpty {
                Button("配对服务器以查看已连接的应用") { use("pair") }
            } else if let issue {
                Text(issue).foregroundStyle(.secondary)
                Button("重新载入插件") { Task { await refresh() } }
            } else if apps.isEmpty {
                Text("服务器暂未提供更多插件。").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline).padding(.top, 24)
    }

    private func pluginDetail(_ item: CatalogEntry) -> some View {
        NavigationStack {
            List {
                Section {
                    HStack { badge(item); Text(verbatim: item.title).font(.headline) }
                    if !item.subtitle.isEmpty { Text(verbatim: item.subtitle) }
                }
                if let app = item.app {
                    Section {
                        if loading { ProgressView("正在确认连接状态…") }
                        else if !apps.contains(where: { $0.id == app.id }) {
                            Text("此插件当前不可用。请在目录中下拉刷新。")
                        } else if app.available {
                            launch(item)
                        } else if let url = app.link {
                            Link("前往 ChatGPT 管理连接", destination: url)
                        } else {
                            Text(app.isAccessible ? "请在服务器的 Codex 中启用此应用。" : "请使用服务器上的 Codex 账号连接此应用。")
                        }
                    } header: {
                        Text("服务器连接")
                    } footer: {
                        Text("连接由服务器上的 Codex 账号管理。返回后会重新检查状态。")
                    }
                } else {
                    Section {
                        if isInstalled(item) { launch(item) }
                        Button(isInstalled(item) ? "从插件中移除" : "添加插件") { toggle(item) }
                    } footer: {
                        Text("插件偏好仅保存在这台 iPhone 上。")
                    }
                }
            }
            .navigationTitle("插件详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { detail = nil } }
        }
    }

    private func launch(_ item: CatalogEntry) -> some View {
        Button("使用\(item.title)") {
            pendingActivation = item.app.map { "remote:[$\($0.name)](app://\($0.id))" } ?? item.id
            detail = nil
        }
    }

    private func refresh() async {
        guard !store.api.token.isEmpty else { return }
        let id = UUID()
        fetchID = id
        loading = true
        issue = nil
        defer { if fetchID == id { loading = false } }
        do {
            let result: [AppConnector] = try await store.api.get("/plugins")
            guard !Task.isCancelled, id == fetchID else { return }
            apps = result
        } catch {
            guard !Task.isCancelled, id == fetchID else { return }
            apps = []
            issue = "无法读取服务器插件，请检查连接及后端版本。"
        }
    }
}
