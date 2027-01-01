import SwiftUI

struct SettingsView: View {
    let store: Store
    let active: Bool
    @Binding var revoking: Bool
    let onPair: () -> Void
    let resetDevice: () -> Void
    @AppStorage("appearance") private var appearance = "auto"
    @State private var pairingExpanded = false
    @State private var imageExpanded = false
    @State private var loggingOut = false
    @State private var revokeFailed = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var paired: Bool { !store.api.token.isEmpty }
    private var connected: Bool { paired && store.online && store.connectionIssue == nil }
    private var syncStatus: String {
        if !paired { return "未配对" }
        if connected { return "已连接" }
        return store.connectionIssue == nil ? "连接中" : "同步异常"
    }
    private var syncColor: Color { !paired ? .secondary : connected ? .green : .orange }
    private var modeName: String { appearance == "light" ? "浅色" : appearance == "dark" ? "深色" : "跟随系统" }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    GlassEffectContainer(spacing: 8) {
                        VStack(spacing: 16) {
                            overview
                            appearanceCard
                            pairingCard
                            ImageSettingsCard(store: store, active: active, expanded: $imageExpanded)
                                .id(ObjectIdentifier(store))
                                .id("image-settings")
                            about
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    }
                }
                .contentMargins(.bottom, 80, for: .scrollContent)
                .scrollDismissesKeyboard(.interactively)
                .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
                .onChange(of: store.requestedImageSettings) {
                    imageExpanded = true
                    withAnimation(reduced ? nil : .smooth(duration: 0.28)) {
                        scroll.scrollTo("image-settings", anchor: .top)
                    }
                }
            }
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
    }

    private var overview: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        let ready = store.imageConfig.configured
        return layout {
            statusCard("实时同步", icon: connected ? "checkmark.icloud.fill" : "icloud",
                       value: syncStatus, tint: syncColor, badge: paired ? syncColor : .blue)
            statusCard("图像服务", icon: "photo.fill", value: ready ? "已配置" : "未配置",
                       tint: ready ? .indigo : .secondary, badge: .indigo)
        }
    }

    private func statusCard(_ title: String, icon: String, value: String, tint: Color, badge: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                SettingsBadge(symbol: icon, tint: badge)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(value).font(.title3.weight(.semibold)).foregroundStyle(tint)
                .contentTransition(.opacity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .combine)
    }

    private var appearanceCard: some View {
        SettingsCard {
            SettingsLabel(title: "外观", symbol: "circle.lefthalf.filled", tint: .indigo, status: modeName)
            Picker("外观", selection: $appearance) {
                Image(systemName: "circle.lefthalf.filled").accessibilityLabel("跟随系统").tag("auto")
                Image(systemName: "sun.max.fill").accessibilityLabel("浅色").tag("light")
                Image(systemName: "moon.fill").accessibilityLabel("深色").tag("dark")
            }
            .pickerStyle(.segmented)
            .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: appearance)
        }
    }

    private var pairingCard: some View {
        SettingsCard {
            SettingsDisclosure(expanded: $pairingExpanded) {
                SettingsLabel(title: "服务器配对", symbol: "server.rack", tint: .blue, status: syncStatus,
                              subtitle: paired ? store.api.url.host : "同步对话和项目", statusColor: syncColor)
            }
            if pairingExpanded {
                Divider()
                pairingControls.transition(.opacity)
            }
        }
    }

    @ViewBuilder private var pairingControls: some View {
        if revoking {
            ProgressView("正在撤销设备授权").frame(maxWidth: .infinity)
        } else {
            if paired {
                if let issue = store.connectionIssue {
                    Text(issue).font(.subheadline).foregroundStyle(.secondary)
                }
            } else {
                Text("配对后可同步聊天记录，使用服务器上的项目和文件。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Button(action: onPair) {
                Label(paired ? "重新配对" : "配对服务器", systemImage: "qrcode.viewfinder")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            if paired {
                Button(role: .destructive) { loggingOut = true } label: {
                    Text("解除配对").frame(maxWidth: .infinity).padding(.vertical, 5)
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
    }

    private var about: some View {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return SettingsCard {
            SettingsLabel(title: "关于 DotChat", symbol: "bubble.left.and.bubble.right.fill",
                          tint: .blue, status: version)
            Label("输入 /生图 和空格开始创作，输入 @ 打开插件。", systemImage: "lightbulb")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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

private struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

private struct SettingsBadge: View {
    let symbol: String
    let tint: Color
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium)).foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(contrast == .increased ? 0.22 : 0.12), in: .circle)
            .accessibilityHidden(true)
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
        let stacked = typeSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            HStack(spacing: 10) {
                SettingsBadge(symbol: symbol, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    if let subtitle {
                        Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(stacked ? nil : 2).truncationMode(.middle)
                    }
                }
            }
            if !stacked { Spacer(minLength: 0) }
            Text(status)
                .font(.caption.weight(.semibold))
                .foregroundStyle(contrast == .increased ? Color.primary : statusColor)
                .fixedSize(horizontal: !stacked, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(statusColor.opacity(0.12), in: .capsule)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsDisclosure<Content: View>: View {
    @Binding var expanded: Bool
    @ViewBuilder var label: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button {
            withAnimation(reduced ? .easeOut(duration: 0.14) : .spring(duration: 0.34, bounce: 0)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 10) {
                label()
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }
}

struct ImageSettingsCard: View {
    @Bindable var store: Store
    let active: Bool
    @Binding var expanded: Bool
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
    @FocusState private var focused: Field?
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Field: Hashable { case address, key, model }

    init(store: Store, active: Bool, expanded: Binding<Bool>) {
        self.store = store
        self.active = active
        _expanded = expanded
        _draft = State(initialValue: store.imageConfig)
    }

    var body: some View {
        SettingsCard {
            SettingsDisclosure(expanded: $expanded) {
                let ready = store.imageConfig.configured
                SettingsLabel(title: "图像生成", symbol: "wand.and.stars", tint: .purple,
                              status: ready ? "已配置" : "未配置",
                              subtitle: ready ? store.imageConfig.model : "OpenAI 或兼容接口",
                              statusColor: ready ? .indigo : .secondary)
            }
            if expanded { editor.transition(.opacity) }
        }
        .onChange(of: active) { _, visible in if !visible { endEditing() } }
        .onChange(of: store.imageConfig) { previous, value in
            // Mirror provider saves from the studio without replacing unsaved
            // account edits when the chat composer changes just the aspect ratio.
            guard !active, previous.baseURL != value.baseURL || previous.apiKey != value.apiKey ||
                previous.model != value.model || previous.fetchedModels != value.fetchedModels else { return }
            draft = value
            notice = nil
            saved = false
        }
        .onChange(of: expanded) { _, visible in if !visible { endEditing() } }
        .onChange(of: phase) { _, value in if value != .active { reveal = false } }
        .onDisappear { endEditing() }
        .onChange(of: draft.baseURL) { previous, next in
            if draft != store.imageConfig,
               (try? ImageGenConfig.normalized(previous)) != (try? ImageGenConfig.normalized(next)) {
                fetchTask?.cancel()
                if !previous.isEmpty && draft.apiKey == store.imageConfig.apiKey { draft.apiKey = "" }
                draft.fetchedModels = []
                notice = nil
            }
        }
        .onChange(of: draft.apiKey) {
            fetchTask?.cancel()
            if !draft.apiKey.isEmpty { notice = nil }
        }
        .onChange(of: draft) { if !saving && draft != store.imageConfig { saved = false } }
        .onChange(of: store.imageOptions) { saved = false }
        .task(id: revision) {
            guard revision > 0 else { return }
            do { try await Task.sleep(for: .seconds(2)); saved = false } catch {}
        }
    }

    private func endEditing() {
        focused = nil
        reveal = false
        fetchTask?.cancel()
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 18) {
            Divider()
            credentials
            Divider()
            modelPicker
            Divider()
            ImagePreferences(options: $store.imageOptions)
            saveControls
        }
        .disabled(saving)
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("API 地址").font(.subheadline.weight(.semibold))
            TextField("https://api.openai.com/v1", text: $draft.baseURL)
                .focused($focused, equals: .address)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.next).onSubmit { focused = .key }
                .accessibilityLabel("API 地址")
                .modifier(SettingsFieldStyle())
            endpointPreview
            Text("API 密钥").font(.subheadline.weight(.semibold)).padding(.top, 6)
            HStack(spacing: 4) {
                Group {
                    if reveal { TextField("输入 API 密钥", text: $draft.apiKey) }
                    else { SecureField("输入 API 密钥", text: $draft.apiKey) }
                }
                .focused($focused, equals: .key)
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                .accessibilityLabel("API 密钥")
                Button {
                    reveal.toggle()
                } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye")
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(reveal ? "隐藏密钥" : "显示密钥")
            }
            .modifier(SettingsFieldStyle())
            Text("密钥仅存于本机钥匙串。提示词和参考图会发送至所填接口，配对后对话与结果也会同步至服务器。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var endpointPreview: some View {
        if let url = try? ImageGenConfig.normalized(draft.baseURL) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "生图  \(url.absoluteString)/images/generations")
                Text(verbatim: "编辑  \(url.absoluteString)/images/edits")
                Text(verbatim: "模型  \(url.absoluteString)/models")
                if url.scheme == "http" {
                    Text("HTTP 会明文传输密钥和图片，建议使用 HTTPS。").foregroundStyle(.orange)
                }
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        } else if !draft.baseURL.isEmpty {
            Text("请填写完整的 API 地址，包括 https:// 或 http://。").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsDisclosure(expanded: $modelExpanded) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("生图模型").font(.subheadline.weight(.semibold))
                    Text(verbatim: draft.model.isEmpty ? "gpt-image-1" : draft.model)
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            if modelExpanded {
                modelControls.transition(.opacity)
            }
        }
    }

    private var modelControls: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                Menu {
                    Picker("选择模型", selection: $draft.model) {
                        ForEach(draft.models, id: \.self) { id in Text(verbatim: id).tag(id) }
                        if draft.model.isEmpty { Text("默认模型").tag("") }
                    }
                } label: {
                    Label("选择模型", systemImage: "list.bullet")
                }
                .menuStyle(.button).buttonStyle(.glass)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Button(action: fetchModels) {
                    HStack(spacing: 6) {
                        if fetching { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text("拉取模型")
                    }
                }
                .buttonStyle(.glass).disabled(fetching)
            }
            Button {
                draft.model = "nano-banana-3"
                store.imageOptions.resolution = .eight
            } label: {
                Label("Nano 香蕉 3 (8K)", systemImage: "sparkles")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.glass).tint(.indigo)
            Text("自定义模型 ID").font(.subheadline.weight(.semibold))
            TextField("例如 gpt-image-1", text: $draft.model)
                .focused($focused, equals: .model)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityLabel("自定义模型 ID")
                .modifier(SettingsFieldStyle())
        }
        .font(.subheadline)
    }

    private var saveControls: some View {
        VStack(spacing: 12) {
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: save) {
                HStack(spacing: 8) {
                    Image(systemName: saved ? "checkmark" : "checkmark.circle.fill")
                    Text(saved ? "已保存" : "保存配置")
                }
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent).disabled(fetching)
            .sensoryFeedback(.success, trigger: revision)
            if store.imageConfig.configured {
                Button(role: .destructive) { confirmation = true } label: {
                    Text("清除密钥").frame(maxWidth: .infinity).padding(.vertical, 5)
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                .confirmationDialog("清除本机保存的图像服务密钥？", isPresented: $confirmation, titleVisibility: .visible) {
                    Button("清除密钥", role: .destructive) { clearKey() }
                }
            }
        }
    }

    private func fetchModels() {
        let settings = draft
        focused = nil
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
        var settings = draft
        settings.options = store.imageOptions
        let snapshot = settings
        focused = nil
        saving = true
        notice = nil
        Task {
            defer { saving = false }
            do {
                var value = try await Task.detached { try snapshot.save() }.value
                // A quick pick in chat may have happened while Keychain was writing.
                value.options = store.imageOptions
                store.imageConfig = value
                draft = value
                reveal = false
                saved = true
                revision += 1
            } catch { notice = error.localizedDescription }
        }
    }

    private func clearKey() {
        endEditing()
        do {
            try ImageGenConfig.clear()
            draft.apiKey = ""
            var empty = ImageGenConfig()
            empty.options = store.imageOptions
            store.imageConfig = empty
            saved = false
            notice = "已清除密钥。"
        } catch { notice = error.localizedDescription }
    }
}

private struct SettingsFieldStyle: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.font(.callout).textFieldStyle(.plain)
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background(Color.primary.opacity(contrast == .increased ? 0.12 : 0.055), in: .rect(cornerRadius: 14))
    }
}

private struct ImagePreferences: View {
    @Binding var options: ImageOptions
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Text("宽高比").font(.subheadline.weight(.semibold))
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                ImageAspectMenu(options: $options, compact: false)
            }
            layout {
                Text("画质").font(.subheadline.weight(.semibold))
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                ImageResolutionMenu(options: $options, compact: false)
            }
            if let size = ImageGenService.resolveSize(options) {
                let dimensions = size.replacingOccurrences(of: "x", with: " × ")
                Text("请求尺寸 \(dimensions) 像素，实际输出取决于模型支持。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("自动时由模型决定尺寸。").font(.footnote).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("思考强度").font(.subheadline.weight(.semibold))
                Picker("思考强度", selection: $options.thinkingEffort) {
                    ForEach(ImageEffort.allCases, id: \.self) { effort in
                        Text(effort.title).tag(effort)
                    }
                }
                .pickerStyle(.segmented)
            }
            Text("这里的选项与聊天输入栏同步。更改接口、密钥或模型后请保存配置。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ImageOptionLabel: View {
    let title: String
    let icon: String
    let compact: Bool

    var body: some View {
        HStack(spacing: 5) {
            if compact { Image(systemName: icon).accessibilityHidden(true) }
            Text(verbatim: title).lineLimit(1).monospacedDigit()
            Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
        }
        .font(compact ? .footnote.weight(.medium) : .callout.weight(.medium))
        .foregroundStyle(compact ? Color.primary : Color.accentColor)
        .padding(.horizontal, compact ? 8 : 12)
        .frame(minHeight: 44)
        .contentShape(.capsule)
    }
}

struct ImageAspectMenu: View {
    @Binding var options: ImageOptions
    let compact: Bool
    @State private var customizing = false

    var body: some View {
        Menu {
            ForEach(ImageAspect.allCases, id: \.self) { aspect in
                Button {
                    if aspect == .custom { customizing = true }
                    else { options.size = aspect }
                } label: {
                    if options.size == aspect { Label(aspect.title, systemImage: "checkmark") }
                    else { Text(aspect.title) }
                }
            }
        } label: {
            ImageOptionLabel(title: options.sizeTitle, icon: "aspectratio", compact: compact)
        }
        .accessibilityLabel("宽高比")
        .accessibilityValue(options.sizeTitle)
        .sheet(isPresented: $customizing) {
            ImageRatioEditor(options: $options)
        }
    }
}

struct ImageResolutionMenu: View {
    @Binding var options: ImageOptions
    let compact: Bool

    var body: some View {
        Menu {
            Picker("画质", selection: $options.resolution) {
                ForEach(ImageResolution.allCases, id: \.self) { level in
                    Text(level.menuTitle).tag(level)
                }
            }
        } label: {
            ImageOptionLabel(title: options.resolution.title, icon: "photo", compact: compact)
        }
        .accessibilityLabel("画质")
        .accessibilityValue(options.resolution.menuTitle)
    }
}

private struct ImageRatioEditor: View {
    @Binding var options: ImageOptions
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: String
    @State private var height: String
    @FocusState private var focus: Field?

    private enum Field: Hashable { case width, height }

    init(options: Binding<ImageOptions>) {
        _options = options
        let ratio = options.wrappedValue.customRatio
        _width = State(initialValue: String(ratio.width))
        _height = State(initialValue: String(ratio.height))
    }

    private var selection: ImageOptions? {
        guard let w = Int(width), let h = Int(height), w > 0, h > 0 else { return nil }
        var result = options
        result.customRatio = ImageRatio(width: w, height: h)
        result.size = .custom
        return result
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .bottom, spacing: 12) {
                        numberField("宽", text: $width, field: .width)
                        Text("∶").font(.title2.bold()).frame(minHeight: 46)
                        numberField("高", text: $height, field: .height)
                    }
                    if let selection, let pixels = ImageGenService.resolveSize(selection) {
                        Text(verbatim: "\(selection.sizeTitle)   ·   \(pixels.replacingOccurrences(of: "x", with: " × "))")
                            .font(.headline.monospacedDigit()).foregroundStyle(.tint)
                    }
                    Text("宽和高取 1 到 100 的整数，比例限制在 1:4 到 4:1。尺寸按 64 像素对齐。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(22)
            }
            .navigationTitle("自定义宽高比")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if let selection { options = selection; dismiss() }
                    }.disabled(selection == nil)
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func numberField(_ title: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.medium))
            TextField(title, text: text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .focused($focus, equals: field)
                .accessibilityLabel(title)
                .modifier(SettingsFieldStyle())
        }
    }
}
