import Foundation
import SafariServices
import SwiftUI
import UIKit

enum BrowserAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case open, click, summarize, checkin, claim, watch
    var id: String { rawValue }
    var title: String {
        switch self {
        case .open: "打开网页"
        case .click: "打开站内链接"
        case .summarize: "总结公开网页"
        case .checkin: "每日签到"
        case .claim: "领取免费福利"
        case .watch: "监测网页变化"
        }
    }
    var symbol: String {
        switch self {
        case .open: "safari"
        case .click: "link"
        case .summarize: "text.alignleft"
        case .checkin: "calendar.badge.checkmark"
        case .claim: "gift"
        case .watch: "eye"
        }
    }
    var reward: Bool { self == .claim || self == .checkin }
}

struct BrowserPlan: Codable, Equatable, Sendable {
    var action: BrowserAction
    var url: String
    var via: String?
    var label: String?
    var success: String?
    var accountId: String?
}

struct SiteAccount: Decodable, Identifiable, Sendable {
    let id, host: String
    let saved: Int64
    let previews: Bool
}

struct BrowserConfig: Decodable, Sendable {
    let installed: Bool
    let hosts: [String]
    let accounts: [SiteAccount]
    let issue: String?

    var setupHint: String? {
        if let issue { return issue }
        if hosts.isEmpty { return "请在服务器设置 DOTCHAT_BROWSER_HOSTS，填入允许访问的网站域名。" }
        if !installed { return "服务器尚未安装 Chromium，请按部署指南完成安装。" }
        return nil
    }
}

struct BrowserVisit: Decodable, Identifiable, Sendable {
    let id, messageId, title, url, excerpt, source, status: String
    let created: Int64
    let preview: Bool
    var links: [BrowserLink]? = nil

    var address: URL? {
        guard let parts = URLComponents(string: url), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, host.contains("."),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url
    }
    var host: String { address?.host ?? "网页" }
    var displayTitle: String {
        if title == host, let path = address?.path, path.count > 1 {
            return host + path
        }
        return title
    }
}

struct BrowserLink: Decodable, Identifiable, Sendable {
    let title, url: String
    var id: String { url }
}

struct BrowserPage: Decodable, Sendable {
    let items: [BrowserVisit]
    let next: String?
}

#if DEBUG && targetEnvironment(simulator)
// CI passes only the offline, signed-out Chromium test page. A ready marker
// belongs to one preview and appearance, never to a real paired session.
enum SimulatorBrowser {
    static let screen = ["Browser", "BrowserHistory", "BrowserVisit"].first {
        CommandLine.arguments.contains("-preview" + $0)
    }
    static func mark(_ name: String, scheme: ColorScheme) {
        guard screen == name else { return }
        let mode = scheme == .dark ? "dark" : "light"
        let file = URL.documentsDirectory.appendingPathComponent("ready-\(name)-\(mode).txt")
        try? "ready".write(to: file, atomically: true, encoding: .utf8)
    }
}
#endif

extension API {
    func browserHistory(messageID: String? = nil, before: String? = nil) async throws -> BrowserPage {
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorBrowser.screen != nil {
            let now = Int64(Date.now.timeIntervalSince1970 * 1000)
            return BrowserPage(items: [
                BrowserVisit(id: "sample-visit", messageId: "sample-browser", title: "周末展览与活动",
                             url: "https://example.org/", excerpt: "城市摄影展 · 周六 10:00 开放。下午的自然观察工作坊还有少量名额。",
                             source: "browser", status: "网页有变化", created: now, preview: true),
                BrowserVisit(id: "sample-home", messageId: "sample-browser", title: "本周活动日历",
                             url: "https://example.org/calendar", excerpt: "本周精选展览与公开课。",
                             source: "browser", status: "已打开", created: now - 6000, preview: false)
            ], next: nil)
        }
        #endif
        var query: [String: String] = [:]
        query["messageId"] = messageID
        query["before"] = before
        return try await get("/dots/browser/history", query: query)
    }

    fileprivate func browserPreview(_ visitID: String) async throws -> Data {
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorBrowser.screen != nil && visitID == "sample-visit" {
            return try Data(contentsOf: URL.documentsDirectory.appendingPathComponent("dotchat-public-fixture.jpg"))
        }
        #endif
        return try await raw("/dots/browser/preview", query: ["id": visitID])
    }
}

private struct SiteImage: View {
    let api: API
    let visit: BrowserVisit
    let compact: Bool
    @State private var image: UIImage?
    @State private var error = false
    @State private var retry = 0
    #if DEBUG && targetEnvironment(simulator)
    @Environment(\.colorScheme) private var scheme
    #endif

    var body: some View {
        Group {
            if let image {
                if compact {
                    Color.clear.aspectRatio(1.95, contentMode: .fit)
                        .overlay(alignment: .top) {
                            Image(uiImage: image).resizable().scaledToFill()
                                .accessibilityHidden(true)
                        }
                        .clipped()
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear { SimulatorBrowser.mark("Browser", scheme: scheme) }
                        #endif
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel("网页快照，\(visit.title)")
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear { SimulatorBrowser.mark("BrowserVisit", scheme: scheme) }
                        #endif
                }
            } else if error {
                Button("重新载入快照", systemImage: "arrow.clockwise") {
                    error = false
                    retry += 1
                }
                .buttonStyle(.glass)
                .frame(maxWidth: .infinity, minHeight: 72)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 90)
                    .accessibilityLabel("正在载入网页快照")
            }
        }
        .task(id: retry) {
            guard image == nil, !error else { return }
            do {
                let bytes = try await api.browserPreview(visit.id)
                guard !Task.isCancelled else { return }
                guard bytes.count <= 512 * 1024, let value = UIImage(data: bytes) else {
                    throw APIError("无法读取网页快照。")
                }
                image = value
            } catch {
                if !Task.isCancelled { self.error = true }
            }
        }
    }
}

struct BrowserReplyCard: View {
    let store: Store
    let messageID: String
    let reference: BrowserReference
    @State private var showing = false
    @State private var visit: BrowserVisit?
    @State private var issue: String?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let visit {
                HStack(spacing: 8) {
                    Image(systemName: "safari").foregroundStyle(.tint)
                    Text(verbatim: visit.host).lineLimit(2)
                    Spacer(minLength: 0)
                    if reference.count > 1 {
                        Label("\(reference.count)", systemImage: "square.on.square")
                            .accessibilityLabel("本次访问 \(reference.count) 个页面")
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                if visit.preview {
                    SiteImage(api: store.api, visit: visit, compact: true)
                        .id(visit.id)
                        .clipShape(.rect(cornerRadius: 14))
                }
                if visit.displayTitle != visit.host {
                    Text(verbatim: visit.displayTitle)
                        .font(.headline).lineLimit(3)
                }
                if !visit.excerpt.isEmpty {
                    Text(verbatim: visit.excerpt)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
            } else if let issue {
                Label(issue, systemImage: "safari").font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView("正在载入网页预览…").font(.callout)
            }
            Button {
                showing = true
            } label: {
                Text("打开").font(.body.weight(.semibold)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityHint("在应用内查看这条回复的浏览记录和网页快照")
        }
        .padding(14)
        .frame(maxWidth: 500, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: 24).strokeBorder(.secondary)
            }
        }
        .privacySensitive()
        .task(id: reference.visitId) {
            visit = nil
            issue = nil
            do {
                let response = try await store.api.browserHistory(messageID: messageID)
                guard !Task.isCancelled else { return }
                visit = response.items.first
                if visit == nil { issue = "这次浏览记录已过期或已清除。" }
                #if DEBUG && targetEnvironment(simulator)
                if SimulatorBrowser.screen == "BrowserVisit" { showing = true }
                #endif
            } catch {
                if !Task.isCancelled { issue = "暂时无法载入预览，打开后可重试。" }
            }
        }
        .sheet(isPresented: $showing) {
            DotBrowserSheet(api: store.api, zone: store.dotTimeZone, messageID: messageID,
                            store: store)
        }
    }
}

struct DotBrowserSheet: View {
    let api: API
    let zone: TimeZone
    var messageID: String? = nil
    var store: Store? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var allVisits = false
    @State private var items: [BrowserVisit] = []
    @State private var next: String?
    @State private var busy = false
    @State private var failure: String?
    @State private var clearing = false
    @State private var request = UUID()
    @State private var webPage: BrowserVisit?
    @State private var accounts = false
    @State private var search = ""
    @State private var browseTarget: BrowserTarget?
    @State private var submitted = false

    private var activeVisit: String? {
        guard let store, store.current.id == "dots" else { return nil }
        if let scope { return store.messages.last(where: { $0.id == scope })?.browser?.visitId }
        return store.messages.last(where: { $0.browser != nil })?.browser?.visitId
    }

    private var scope: String? { allVisits ? nil : messageID }
    private var rows: [BrowserVisit] {
        if search.isEmpty { return items }
        return items.filter {
            $0.title.localizedStandardContains(search) || $0.url.localizedStandardContains(search)
                || $0.excerpt.localizedStandardContains(search)
        }
    }

    var body: some View {
        NavigationStack {
            history
                .navigationTitle(scope == nil ? "浏览器" : "本次浏览")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("网站账号", systemImage: "person.crop.circle") { accounts = true }
                            Button("刷新", systemImage: "arrow.clockwise") { Task { await load() } }
                            if store != nil {
                                Button("让 Dot 浏览", systemImage: "safari") {
                                    browseTarget = BrowserTarget(url: "")
                                }
                                Button("清空全部记录", systemImage: "trash", role: .destructive) { clearing = true }
                                    .disabled(busy || items.isEmpty)
                            }
                        } label: {
                            Label("更多操作", systemImage: "ellipsis")
                        }
                    }
                }
                .confirmationDialog("清空全部浏览记录？", isPresented: $clearing, titleVisibility: .visible) {
                    Button("清空全部记录", role: .destructive) { Task { await clear() } }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("所有配对设备上的浏览记录、网页快照和监测对比记录都会移除。聊天文字、网站登录、任务和防重复点击记录会保留。")
                }
                .navigationDestination(isPresented: $accounts) {
                    SiteAccountsView(api: api, zone: zone)
                }
                .sheet(item: $webPage) { visit in
                    if let url = visit.address {
                        SiteReader(url: url).ignoresSafeArea()
                    }
                }
                .sheet(item: $browseTarget, onDismiss: {
                    if submitted { dismiss() }
                }) { target in
                    BrowserRunForm(api: api, zone: zone, url: target.url) {
                        store?.synchronize()
                        submitted = true
                        browseTarget = nil
                    }
                }
                .task(id: phase) { if phase == .active { await load() } }
                .onChange(of: activeVisit) {
                    if phase == .active { Task { await load() } }
                }
                .onChange(of: allVisits) {
                    search = ""
                    items = []
                    next = nil
                    Task { await load() }
                }
                .privacySensitive()
        }
    }

    private var history: some View {
        List {
            if messageID != nil {
                Picker("浏览范围", selection: $allVisits) {
                    Text("这条回复").tag(false)
                    Text("全部记录").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            if scope == nil {
                Section {
                    if store != nil {
                        Button("让 Dot 浏览", systemImage: "safari") { browseTarget = BrowserTarget(url: "") }
                    }
                    Button("网站账号", systemImage: "person.crop.circle") { accounts = true }
                    NavigationLink {
                        BrowserHelp(api: api)
                    } label: {
                        Label("如何让 Dot 操作网页", systemImage: "questionmark.circle")
                    }
                } footer: {
                    Text("最近 30 天内的 120 次访问。打开原网页使用本机浏览器，服务器上的登录状态不会传到手机。")
                }
            }
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle").font(.callout)
                    Button("重试") { Task { await load() } }
                }
            }
            if !busy && rows.isEmpty && failure == nil {
                ContentUnavailableView(search.isEmpty ? "还没有浏览记录" : "未找到匹配记录",
                                       systemImage: "safari",
                                       description: Text(search.isEmpty ? "在 Dot 对话里发送“打开”加上网页地址。" : "可继续载入更早的记录。"))
                    .listRowBackground(Color.clear)
            }
            if scope == nil {
                ForEach(rows) { visit in
                    NavigationLink {
                        ScrollView {
                            detail(visit)
                                .padding()
                        }
                        .navigationTitle("网页记录")
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        VisitLabel(visit: visit, zone: zone)
                    }
                }
            } else {
                ForEach(rows) { visit in
                    Section {
                        detail(visit)
                    }
                }
            }
            if busy {
                ProgressView().frame(maxWidth: .infinity)
            } else if let next {
                Button("载入更早记录") { Task { await load(before: next) } }
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索已载入的网页")
        .refreshable { await load() }
    }

    private func detail(_ visit: BrowserVisit) -> some View {
        VisitDetail(api: api, visit: visit, zone: zone, open: { webPage = visit },
                    canBrowse: store != nil, browse: { url in browseTarget = BrowserTarget(url: url) })
    }

    private func load(before: String? = nil) async {
        let id = UUID()
        request = id
        busy = true
        failure = nil
        defer { if request == id { busy = false } }
        do {
            let page = try await api.browserHistory(messageID: scope, before: before)
            guard !Task.isCancelled, request == id else { return }
            if before == nil { items = page.items } else { items += page.items }
            next = page.next
        } catch {
            if !Task.isCancelled, request == id { failure = error.localizedDescription }
        }
    }

    private func clear() async {
        request = UUID()
        busy = true
        defer { busy = false }
        do {
            let result: Ack = try await api.post("/dots/browser/clear", ["confirm": true])
            guard result.ok else { throw APIError("清空失败，请刷新后再试。") }
            items = []
            next = nil
            search = ""
            failure = nil
            store?.clearBrowserReferences()
            if messageID != nil { dismiss() }
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct VisitLabel: View {
    let visit: BrowserVisit
    let zone: TimeZone
    #if DEBUG && targetEnvironment(simulator)
    @Environment(\.colorScheme) private var scheme
    #endif

    var body: some View {
        let clock = DotClock(zone: zone)
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(verbatim: visit.displayTitle).lineLimit(2)
            } icon: { Image(systemName: visit.source == "search" ? "globe" : "safari") }
            .font(.headline)
            Text(verbatim: visit.host + " · " + clock.label(clock.date(visit.created)))
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: visit.status).font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if DEBUG && targetEnvironment(simulator)
        .onAppear { SimulatorBrowser.mark("BrowserHistory", scheme: scheme) }
        #endif
    }
}

private struct VisitDetail: View {
    let api: API
    let visit: BrowserVisit
    let zone: TimeZone
    let open: () -> Void
    let canBrowse: Bool
    let browse: (String) -> Void
    @State private var scheduling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VisitLabel(visit: visit, zone: zone)
            if visit.preview {
                SiteImage(api: api, visit: visit, compact: false)
                    .clipShape(.rect(cornerRadius: 16))
            }
            if !visit.excerpt.isEmpty {
                Text(verbatim: visit.excerpt).textSelection(.enabled)
            }
            if let address = visit.address {
                Text(verbatim: visit.url)
                    .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                GlassEffectContainer(spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { actions(address) }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 12) { actions(address) }
                    }
                }
                Button("用此网页创建定时任务", systemImage: "calendar.badge.plus") {
                    scheduling = true
                }
                .buttonStyle(.glass)
                .sheet(isPresented: $scheduling) {
                    ScheduleEditor(api: api, task: nil, timezone: zone.identifier, webpage: visit)
                }
                if canBrowse {
                    Button("让 Dot 再次浏览", systemImage: "arrow.clockwise") { browse(visit.url) }
                        .buttonStyle(.glass)
                    if let links = visit.links, !links.isEmpty {
                        DisclosureGroup("站内链接（\(links.count)）") {
                            ForEach(links) { link in
                                Button {
                                    browse(link.url)
                                } label: {
                                    Label {
                                        Text(verbatim: link.title).lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    } icon: { Image(systemName: "link") }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityHint("选择操作并确认后，让 Dot 继续浏览")
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    @ViewBuilder private func actions(_ url: URL) -> some View {
        Button("查看原网页", systemImage: "safari", action: open)
            .buttonStyle(.glassProminent)
        ShareLink(item: url) { Label("分享链接", systemImage: "square.and.arrow.up") }
            .buttonStyle(.glass)
    }
}

// The web content is presented by the system browser. Never pass API headers,
// the device bearer or the server-side website session into Safari.
private struct SiteReader: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

private struct BrowserHelp: View {
    let api: API
    @State private var config: BrowserConfig?
    @State private var failure: String?

    var body: some View {
        List {
            Section("授权网站") {
                if let config {
                    if let hint = config.setupHint { Text(hint) }
                    ForEach(config.hosts, id: \.self) { host in
                        Label(host, systemImage: "lock")
                    }
                } else if let failure { Text(failure) }
                else { ProgressView() }
            }
            Section("在 Dot 里试试") {
                Text("打开 https://example.org/news")
                Text("总结 https://example.org/news")
                Text("打开 https://example.org/ 点击「活动中心」")
                Text("每天早上九点去 https://example.org/daily 签到")
                Text("每天九点打开 https://example.org/ 进入「活动中心」再点击「免费领取」")
                Text("每个工作日下午五点监测 https://example.org/offers 关注「限免」")
            }
            .textSelection(.enabled)
            Section("使用已登录账号") {
                Text("先在「网站账号」完成登录。将示例地址换成真实活动页，再确认账号、按钮和时间。")
                Text("只支持网站允许的免费操作。出现验证码、付款提示或登录过期时需要你处理。")
                Text("同一网站每天只尝试一次签到和一次领取。未确认成功时，请打开记录手动核对。")
            }
        }
        .navigationTitle("浏览器使用说明")
        .task {
            do { config = try await api.get("/dots/browser") }
            catch { failure = error.localizedDescription }
        }
    }
}
