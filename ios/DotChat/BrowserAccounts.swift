import SwiftUI
import UIKit

struct SiteAccountsView: View {
    let api: API
    let zone: TimeZone
    @Environment(\.scenePhase) private var phase
    @State private var config: BrowserConfig?
    @State private var failure: String?
    @State private var selected: Site?
    @State private var removing: SiteAccount?
    @State private var busy = false

    private struct Site: Identifiable {
        let id: String
        let account: SiteAccount?
    }

    var body: some View {
        List {
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                    Button("重新载入") { Task { await reload() } }
                }
            }
            if let config {
                if let hint = config.setupHint {
                    Section("浏览器尚未就绪") { Text(hint) }
                }
                Section {
                    ForEach(config.hosts, id: \.self) { host in
                        siteRow(host, config: config)
                    }
                } header: {
                    Text("已授权网站")
                } footer: {
                    Text("每个网站单独保存一个登录会话，所有配对设备共用。移除或更换登录后，原有任务需要重新选择账号。")
                }
                Section("登录与隐私") {
                    Label("登录在服务器上的专用浏览器中完成，支持点按和扫码。", systemImage: "qrcode.viewfinder")
                    Label("不要把密码、验证码或 Cookie 发给助手。本机 Safari 的账号不会自动同步。", systemImage: "lock")
                    Label("只有你开启登录后预览，才会在浏览记录里保存该账号的页面快照和摘要。", systemImage: "photo")
                }
                .font(.subheadline)
            } else if failure == nil {
                ProgressView("正在读取网站…")
            }
        }
        .disabled(busy)
        .navigationTitle("网站账号")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .task(id: phase) { if phase == .active { await reload() } }
        .refreshable { await reload() }
        .sheet(item: $selected, onDismiss: { Task { await reload() } }) { site in
            WebsiteLogin(api: api, host: site.id, previous: site.account)
        }
        .confirmationDialog("移除此网站的登录状态？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { account in
            Button("移除登录", role: .destructive) { Task { await disconnect(account) } }
            Button("取消", role: .cancel) {}
        } message: { account in
            Text("将删除服务器上 \(account.host) 的会话。该网站上的账号和已经保存的浏览记录仍然保留。")
        }
    }

    private func siteRow(_ host: String, config: BrowserConfig) -> some View {
        let account = config.accounts.first { $0.host == host }
        let clock = DotClock(zone: zone)
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: host).font(.headline)
            if let account {
                Text("已保存登录 · \(clock.label(clock.date(account.saved)))")
                    .font(.subheadline).foregroundStyle(.secondary)
                Label(account.previews ? "已开启登录后预览" : "登录后仅记录域名与结果",
                      systemImage: account.previews ? "eye" : "eye.slash")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            GlassEffectContainer(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { controls(host, account: account, installed: config.installed) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 10) { controls(host, account: account, installed: config.installed) }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func controls(_ host: String, account: SiteAccount?, installed: Bool) -> some View {
        Button(account == nil ? "登录" : "重新登录") { selected = Site(id: host, account: account) }
            .buttonStyle(.glassProminent)
            .disabled(!installed)
        if let account {
            Button("移除登录", role: .destructive) { removing = account }.buttonStyle(.glass)
        }
    }

    private func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value: BrowserConfig = try await api.get("/dots/browser")
            guard !Task.isCancelled else { return }
            config = value
            failure = nil
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func disconnect(_ account: SiteAccount) async {
        guard !busy else { return }
        busy = true
        do {
            let ack: Ack = try await api.post("/dots/browser/disconnect", ["id": account.id, "host": account.host])
            guard ack.ok else { throw APIError("未能移除登录，请刷新。") }
            busy = false
            await reload()
        } catch {
            failure = error.localizedDescription
            busy = false
        }
    }
}

private struct LoginFrame: Decodable, Sendable {
    let id, frame, host: String
    let expires: Int64
    let image: Data
}

private struct LoginStep: Encodable, Sendable {
    let action, id: String
    var frame: String?
    var x, y: Double?
    var down: Bool?
    var previews: Bool?
}

private struct WebsiteLogin: View {
    let api: API
    let host: String
    let previous: SiteAccount?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var path = "/"
    @State private var previews = false
    @State private var id: String?
    @State private var frameID: String?
    @State private var expires = Date.distantPast
    @State private var screenshot: UIImage?
    @State private var busy = false
    @State private var failure: String?
    @State private var confirming = false
    @State private var leaving = false

    private var loginURL: URL? {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\\"), !value.hasPrefix("//"),
              let base = URL(string: "https://" + host + "/"),
              let url = URL(string: value.isEmpty ? "/" : value, relativeTo: base)?.absoluteURL,
              url.scheme == "https", url.host == host, url.port == nil,
              url.user == nil, url.password == nil, url.absoluteString.utf16.count <= 2048 else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Group {
                if let id, let screenshot {
                    loginPage(id, screenshot: screenshot)
                } else {
                    setup
                }
            }
            .navigationTitle("登录网站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancel() }.disabled(busy)
                }
                if id != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存登录") { confirming = true }
                            .disabled(busy || phase != .active || expires <= .now || frameID == nil)
                    }
                }
            }
            .confirmationDialog("已确认网站和账号？", isPresented: $confirming, titleVisibility: .visible) {
                Button(previous == nil ? "保存登录" : "替换登录") {
                    if let id { send(LoginStep(action: "save", id: id, previews: previews)) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将使用 \(host) 当前登录的账号。请先确认网站已显示你的账号，再保存。更换登录后需重新确认任务账号。")
            }
            .alert("登录提示", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
        }
        .privacySensitive()
        .interactiveDismissDisabled(busy || id != nil)
        .onChange(of: phase) {
            guard let id else { return }
            if phase != .active {
                frameID = nil
                confirming = false
            } else if expires <= .now {
                expire()
            } else if !busy {
                send(LoginStep(action: "refresh", id: id))
            }
        }
        .onDisappear { if !leaving { cancel() } }
    }

    private var setup: some View {
        Form {
            Section {
                LabeledContent("网站", value: host)
                TextField("登录路径，如 /login", text: $path)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityLabel("登录路径")
            } header: {
                Text("服务器浏览器")
            } footer: {
                Text("可填本站的登录页路径。请勿填写账号密码、验证码或一次性链接。登录窗口 5 分钟后自动关闭。")
            }
            Section {
                Toggle("保存登录后的网页预览", isOn: $previews)
            } footer: {
                Text("预览可能包含账号信息，会在所有配对设备上显示。登录窗口本身不加入浏览记录。")
            }
            Section {
                if busy {
                    ProgressView("正在打开登录页…")
                } else {
                    Button("打开登录页", systemImage: "qrcode.viewfinder") { start() }
                        .buttonStyle(.glassProminent)
                        .disabled(loginURL == nil)
                }
            } footer: {
                Text("可在另一台设备扫码，或在可视化 Linux 桌面使用登录助手。涉及付费或授权的页面请先核对。")
            }
        }
        .disabled(busy)
    }

    private func loginPage(_ id: String, screenshot: UIImage) -> some View {
        VStack(spacing: 10) {
            HStack {
                Label(host, systemImage: "lock.fill").lineLimit(2)
                Spacer()
                Text(timerInterval: Date.distantPast...expires, countsDown: true)
                    .monospacedDigit().frame(idealWidth: 65, maxWidth: 110)
                    .multilineTextAlignment(.trailing)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            if phase == .active && frameID != nil {
                GeometryReader { g in
                    let size = CGSize(width: min(g.size.width, g.size.height * 390 / 700),
                                      height: min(g.size.height, g.size.width * 700 / 390))
                    Image(uiImage: screenshot).resizable().scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: 14))
                        .contentShape(Rectangle())
                        .onTapGesture { point in
                            guard size.width > 0, size.height > 0 else { return }
                            send(LoginStep(action: "tap", id: id, x: Double(point.x / size.width),
                                           y: Double(point.y / size.height)))
                        }
                        .accessibilityLabel("网站登录页，可点按页面切换到扫码登录")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay { if busy { ProgressView().controlSize(.large) } }
                }
            } else {
                ContentUnavailableView("登录画面已隐藏", systemImage: "eye.slash",
                                       description: Text("刷新后可继续操作。"))
            }
            Text("可点按网页。扫码完成后，请刷新画面并核对账号。")
                .font(.footnote).foregroundStyle(.secondary)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button("向上翻页", systemImage: "chevron.up") {
                        send(LoginStep(action: "scroll", id: id, down: false))
                    }
                    .labelStyle(.iconOnly).buttonStyle(.glass)
                    Button("刷新画面", systemImage: "arrow.clockwise") {
                        send(LoginStep(action: "refresh", id: id))
                    }
                    .buttonStyle(.glassProminent)
                    Button("向下翻页", systemImage: "chevron.down") {
                        send(LoginStep(action: "scroll", id: id, down: true))
                    }
                    .labelStyle(.iconOnly).buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
        .disabled(busy || phase != .active)
        .padding(.horizontal, 16).padding(.bottom, 12)
        .task(id: id) {
            do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow))) }
            catch { return }
            if self.id == id { expire() }
        }
    }

    private func start() {
        guard !busy, let loginURL else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var body = ["url": loginURL.absoluteString]
                body["replace"] = previous?.id
                let frame: LoginFrame = try await api.post("/dots/browser/login", body)
                try display(frame)
            } catch { failure = error.localizedDescription }
        }
    }

    private func send(_ command: LoginStep) {
        guard !busy, phase == .active, id == command.id else { return }
        var step = command
        if step.action != "refresh" {
            guard let frameID else { return }
            step.frame = frameID
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                if step.action == "save" {
                    let reply: Ack = try await api.post("/dots/browser/login/step", step)
                    guard reply.ok else { throw APIError("未能保存登录状态。") }
                    leaving = true
                    screenshot = nil
                    id = nil
                    dismiss()
                } else {
                    let frame: LoginFrame = try await api.post("/dots/browser/login/step", step)
                    guard id == step.id else { return }
                    try display(frame)
                }
            } catch let error as APIError where error.statusCode == 410 {
                expire()
            } catch {
                frameID = nil
                failure = error.localizedDescription
            }
        }
    }

    private func display(_ frame: LoginFrame) throws {
        guard frame.host == host, UUID(uuidString: frame.id) != nil, UUID(uuidString: frame.frame) != nil,
              frame.image.count <= 512 * 1024, let image = UIImage(data: frame.image) else {
            throw APIError("无法读取登录画面，请重新打开。")
        }
        id = frame.id
        frameID = phase == .active ? frame.frame : nil
        expires = Date(timeIntervalSince1970: Double(frame.expires) / 1000)
        screenshot = image
    }

    private func expire() {
        id = nil
        frameID = nil
        screenshot = nil
        failure = "登录窗口已过期，请重新打开。"
    }

    private func cancel() {
        leaving = true
        if let id {
            let api = self.api
            Task {
                let _: Ack? = try? await api.post("/dots/browser/login/step", LoginStep(action: "cancel", id: id))
            }
        }
        screenshot = nil
        id = nil
        dismiss()
    }
}
