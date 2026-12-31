import SwiftUI

struct SettingsView: View {
    let store: Store
    @Binding var revoking: Bool
    let onPair: () -> Void
    let resetDevice: () -> Void
    @AppStorage("appearance") private var appearance = "auto"
    @State private var pairingExpanded = false
    @State private var imageConfigExpanded = false
    @State private var loggingOut = false
    @State private var revokeFailed = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var paired: Bool { !store.api.token.isEmpty }
    private var connected: Bool { paired && store.online && store.connectionIssue == nil }
    private var syncStatus: String {
        if !paired { return "未配对" }
        if connected { return "已连接" }
        return store.connectionIssue == nil ? "连接中" : "同步异常"
    }
    private var syncColor: Color { !paired ? .secondary : connected ? .green : .orange }
    private var modeName: String { appearance == "light" ? "浅色" : appearance == "dark" ? "深色" : "跟随系统" }
    private var imageReady: Bool { store.imageConfig.configured }

    var body: some View {
        NavigationStack {
            Form {
                overview
                appearanceSection
                pairingSection
                imageSection
                about
            }
            .contentMargins(.bottom, 76, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("我的")
            .interactiveDismissDisabled(revoking)
            .alert("无法确认服务器已撤销授权", isPresented: $revokeFailed) {
                Button("仅清除本机数据", role: .destructive) { resetDevice() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("请检查网络后重试。若仅清除本机数据，请在服务器上手动撤销此设备。")
            }
            .confirmationDialog("解除设备配对并清除本机缓存、草稿和待发送消息？",
                                isPresented: $loggingOut, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) { revoke() }
            }
        }
        .onChange(of: store.requestedImageSettings) { imageConfigExpanded = true }
    }

    private var overview: some View {
        Section {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                summary("实时同步", icon: connected ? "checkmark.icloud.fill" : "icloud", value: syncStatus, color: syncColor)
                summary("图像服务", icon: "wand.and.stars", value: imageReady ? "已配置" : "未配置",
                        color: imageReady ? .indigo : .secondary)
            }
            .padding(.vertical, 8)
        }
    }

    private func summary(_ title: String, icon: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.headline).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var appearanceSection: some View {
        Section("外观") {
            VStack(spacing: 12) {
                SettingsLabel(title: "主题", symbol: "circle.lefthalf.filled", tint: .indigo, status: modeName)
                Picker("主题", selection: $appearance) {
                    Image(systemName: "circle.lefthalf.filled").accessibilityLabel("跟随系统").tag("auto")
                    Image(systemName: "sun.max.fill").accessibilityLabel("浅色").tag("light")
                    Image(systemName: "moon.fill").accessibilityLabel("深色").tag("dark")
                }
                .pickerStyle(.segmented)
                .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: appearance)
            }
            .padding(.vertical, 5)
        }
    }

    private var pairingSection: some View {
        Section {
            DisclosureGroup(isExpanded: $pairingExpanded) {
                if paired {
                    LabeledContent("地址", value: store.api.url.host ?? "")
                    LabeledContent("实时同步", value: store.connectionIssue ?? syncStatus)
                    if revoking {
                        ProgressView("正在撤销设备授权")
                    } else {
                        Button("重新配对", systemImage: "qrcode.viewfinder", action: onPair)
                        Button("解除配对", role: .destructive) { loggingOut = true }
                    }
                } else {
                    Text("配对后可同步聊天记录，使用服务器上的项目和文件。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("配对服务器", systemImage: "qrcode.viewfinder", action: onPair)
                        .buttonStyle(.glassProminent)
                }
            } label: {
                SettingsLabel(title: "服务器配对", symbol: "server.rack", tint: .blue, status: syncStatus,
                              subtitle: paired ? store.api.url.host : "同步对话和项目", statusColor: syncColor)
            }
        }
    }

    private var imageSection: some View {
        Section {
            DisclosureGroup(isExpanded: $imageConfigExpanded) {
                ImageSettingsEditor(store: store)
            } label: {
                SettingsLabel(title: "图像生成", symbol: "wand.and.stars", tint: .purple,
                              status: imageReady ? store.imageConfig.model : "未配置",
                              subtitle: "OpenAI 或兼容接口", statusColor: imageReady ? .indigo : .secondary)
            }
        }
    }

    private var about: some View {
        Section("关于") {
            SettingsLabel(title: "DotChat", symbol: "bubble.left.and.bubble.right.fill", tint: .blue,
                          status: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            Label("输入 /生图 加空格，再描述想要的画面。", systemImage: "lightbulb")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func revoke() {
        revoking = true
        Task {
            defer { revoking = false }
            do {
                let result: Ack = try await store.api.post("/logout", [String: String]())
                if result.ok { resetDevice() } else { revokeFailed = true }
            } catch {
                if (error as? APIError)?.statusCode == 401 { resetDevice() }
                else { revokeFailed = true }
            }
        }
    }
}

private struct SettingsLabel: View {
    let title: String
    let symbol: String
    let tint: Color
    let status: String
    var subtitle: String?
    var statusColor: Color = .secondary
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 6))
        layout {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(tint.opacity(contrast == .increased ? 0.22 : 0.12), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(.primary).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
            .layoutPriority(1)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text(status).font(.caption.weight(.medium)).foregroundStyle(contrast == .increased ? Color.primary : statusColor)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(statusColor.opacity(0.12), in: .capsule)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct ImageSettingsEditor: View {
    let store: Store
    @State private var draft: ImageGenConfig
    @State private var reveal = false
    @State private var modelExpanded = false
    @State private var fetching = false
    @State private var saving = false
    @State private var saved = false
    @State private var confirmation = false
    @State private var notice: String?
    @State private var revision = 0
    @State private var fetchTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    init(store: Store) {
        self.store = store
        _draft = State(initialValue: store.imageConfig)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            credentials
            Divider()
            modelPicker
            Divider()
            preferences
            saveControls
        }
        .buttonStyle(.borderless)
        .disabled(saving)
        .onDisappear { fetchTask?.cancel(); reveal = false }
        .onChange(of: phase) { _, value in if value != .active { reveal = false } }
        .onChange(of: draft.baseURL) { previous, next in
            if (try? ImageGenConfig.normalized(previous)) != (try? ImageGenConfig.normalized(next)) {
                if !previous.isEmpty && draft.apiKey == store.imageConfig.apiKey { draft.apiKey = "" }
                draft.fetchedModels = []
            }
        }
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("API 地址").font(.subheadline.weight(.medium))
            TextField("https://api.openai.com/v1 或中转站地址", text: $draft.baseURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.callout).accessibilityLabel("API 地址")
            endpointPreview
            Divider()
            Text("API 密钥").font(.subheadline.weight(.medium))
            HStack {
                Group {
                    if reveal { TextField("输入 API 密钥", text: $draft.apiKey) }
                    else { SecureField("输入 API 密钥", text: $draft.apiKey) }
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                .accessibilityLabel("API 密钥")
                Button(reveal ? "隐藏密钥" : "显示密钥", systemImage: reveal ? "eye.slash" : "eye") { reveal.toggle() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
            }
            Text("密钥仅存于本机钥匙串。提示词和参考图会发送到所填接口，配对后对话与结果也会同步到服务器。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var endpointPreview: some View {
        if let url = try? ImageGenConfig.normalized(draft.baseURL) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "生图：\(url.absoluteString)/images/generations")
                Text(verbatim: "编辑：\(url.absoluteString)/images/edits")
                Text(verbatim: "模型：\(url.absoluteString)/models")
                if url.scheme == "http" {
                    Text("HTTP 会明文传输密钥和图片，建议使用 HTTPS。").foregroundStyle(.orange)
                }
            }.font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private var modelPicker: some View {
        DisclosureGroup(isExpanded: $modelExpanded) {
            Picker("选择模型", selection: $draft.model) {
                ForEach(draft.models, id: \.self) { id in Text(verbatim: id).tag(id) }
                if draft.model.isEmpty { Text("默认模型").tag("") }
            }.pickerStyle(.menu)
            Button(action: fetchModels) {
                HStack {
                    Label("从接口拉取模型", systemImage: "arrow.clockwise")
                    if fetching { ProgressView().controlSize(.small) }
                }
            }.disabled(fetching)
            VStack(alignment: .leading, spacing: 6) {
                Text("自定义模型 ID").font(.subheadline)
                TextField("例如 gpt-image-1", text: $draft.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        } label: {
            LabeledContent("生图模型", value: draft.model.isEmpty ? "gpt-image-1" : draft.model)
                .lineLimit(2).truncationMode(.middle)
        }
    }

    @ViewBuilder private var preferences: some View {
        Picker("尺寸", selection: $draft.size) {
            Text("自动").tag("auto")
            Text("1024×1024").tag("1024x1024")
            Text("1536×1024").tag("1536x1024")
            Text("1024×1536").tag("1024x1536")
        }.pickerStyle(.menu)
        Picker("画质", selection: $draft.quality) {
            Text("自动").tag("auto")
            Text("标准 medium").tag("medium")
            Text("高清 high").tag("high")
        }.pickerStyle(.menu)
    }

    private var saveControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
            Button(saved ? "已保存" : "保存配置", systemImage: saved ? "checkmark" : "checkmark.circle") { save() }
                .buttonStyle(.glassProminent).disabled(fetching)
                .sensoryFeedback(.success, trigger: revision)
                .task(id: revision) {
                    guard revision > 0 else { return }
                    do { try await Task.sleep(for: .seconds(2)); saved = false } catch {}
                }
            if store.imageConfig.configured {
                Button("清除密钥", role: .destructive) { confirmation = true }
                    .buttonStyle(.borderless)
                    .confirmationDialog("清除本机保存的图像服务密钥？", isPresented: $confirmation, titleVisibility: .visible) {
                        Button("清除密钥", role: .destructive) { clearKey() }
                    }
            }
        }.padding(.vertical, 6)
    }

    private func fetchModels() {
        let settings = draft
        fetching = true
        notice = nil
        fetchTask = Task {
            defer { fetching = false }
            do {
                let models = try await ImageGenService.models(settings)
                guard !Task.isCancelled, draft.apiKey == settings.apiKey, draft.baseURL == settings.baseURL else { return }
                draft.fetchedModels = models
                notice = models.isEmpty ? "接口没有返回模型，可手动输入模型 ID。" : "已获取 \(models.count) 个模型，请在「选择模型」中选择。"
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
    }

    private func save() {
        let settings = draft
        saving = true
        notice = nil
        Task {
            defer { saving = false }
            do {
                let value = try await Task.detached { try settings.save() }.value
                store.imageConfig = value
                draft = value
                reveal = false
                saved = true
                revision += 1
            } catch { notice = error.localizedDescription }
        }
    }

    private func clearKey() {
        fetchTask?.cancel()
        do {
            try ImageGenConfig.clear()
            draft.apiKey = ""
            store.imageConfig = ImageGenConfig()
            reveal = false
            saved = false
            notice = "已清除密钥。"
        } catch { notice = error.localizedDescription }
    }
}
