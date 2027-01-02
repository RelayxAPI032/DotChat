import AVFoundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct Composer: View {
    @Bindable var store: Store
    let active: Bool
    let showFiles: () -> Void
    let showProjects: () -> Void
    let showCatalog: () -> Void
    let showExtra: (String) -> Void
    @AppStorage(PluginCatalog.key) private var savedPlugins = PluginCatalog.defaults
    let showSettings: () -> Void
    var requestPairing: (() -> Void)? = nil
    var focus: Binding<Bool>
    @Binding var systemInteraction: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .body) private var menuLabelSize: CGFloat = 18
    @ScaledMetric(relativeTo: .body) private var menuIconSize: CGFloat = 20
    @State private var menu: ComposerMenu?
    @State private var needsConfig = false
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    @State private var requestingCamera = false
    @State private var openingSettings = false
    @State private var cameraDenied = false
    @State private var pending: AttachmentImport?
    @State private var gallery: PhotoSelection?
    @State private var dictation = Dictation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var interactingWithSystem: Bool {
        gallery != nil || pickingPhotos || pickingFiles || takingPhoto || requestingCamera || openingSettings ||
        dictation.phase == .permission || pending != nil
    }

    private var showingVoice: Bool {
        dictation.phase != .idle || (store.deliveryFailure == nil && !store.presentingReply &&
                                    store.draftAttachments.isEmpty && store.draftStatus.isEmpty)
    }

    private var available: Int { AttachmentImport.maxCount - store.draftAttachments.count }
    private var canSend: Bool {
        !store.composing && pending == nil && (store.readyForInput || (store.api.token.isEmpty && (store.imageMode || requestPairing != nil)))
            && (!store.draftAttachments.isEmpty || store.draftStatus.hasText)
    }

    var body: some View {
        inputBarWithPresentations
            .onChange(of: store.current.id) { menu = nil; pending = nil; dictation.cancel() }
            .onChange(of: ObjectIdentifier(store)) { menu = nil; dictation.cancel() }
            .onChange(of: active) { _, visible in if !visible { menu = nil; dictation.cancel() } }
            .onChange(of: reduced) { _, value in dictation.reduced = value }
            .onChange(of: scenePhase) { _, p in
                if p == .background { menu = nil; dictation.cancel() }
                if p == .active { openingSettings = false }
            }
            .onDisappear {
                menu = nil
                dictation.cancel()
                if gallery == nil && !takingPhoto && !pickingFiles && !pickingPhotos && !openingSettings {
                    systemInteraction = false
                }
            }
            .task(id: ImportKey(job: pending?.id, owner: ObjectIdentifier(store))) {
                await importPending()
            }
    }

    private var inputBarWithPresentations: some View {
        importControls
        .fullScreenCover(item: $gallery) { ImageLightbox(store: store, selection: $0) }
        .onChange(of:interactingWithSystem) { _, value in systemInteraction = value }
    }

    private var importControls: some View {
        commandControls
        .photosPicker(isPresented: $pickingPhotos, selection: $photos,
                      maxSelectionCount: max(1, available), selectionBehavior: .ordered,
                      matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            prepare(selection.map { .photo($0) })
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): prepare(urls.map { .file($0) })
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { store.error = "无法打开所选文件。" }
            }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { photo in
                takingPhoto = false
                if let photo { prepare([.capture(photo)]) }
            }
            .ignoresSafeArea()
        }
        .alert("允许使用相机", isPresented: $cameraDenied) {
            Button("取消", role: .cancel) {}
            Button("打开设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openingSettings = true
                    openURL(url) { accepted in if !accepted { openingSettings = false } }
                }
            }
        } message: {
            Text("要拍摄照片，请在设置中允许 DotChat 使用相机。")
        }
    }

    private func importPending() async {
        guard let job = pending else { return }
        do {
            let files = try await job.read()
            guard !Task.isCancelled, job.id == pending?.id, job.chat == store.current.id else { return }
            try AttachmentImport.validate(store.attachments + files)
            store.draftAttachments.append(contentsOf: files.map { DraftAttachment(file: $0) })
        } catch {
            guard !Task.isCancelled, job.id == pending?.id else { return }
            store.error = (error as? AttachmentImport.Failure)?.message ?? "无法读取附件，请重新选择。"
        }
        pending = nil
    }

    private var commandControls: some View {
        inputBar
            .onChange(of: focus.wrappedValue) { _, focused in if focused && menu == .add { menu = nil } }
            .sensoryFeedback(.selection, trigger: menu) { _, next in next != nil }
            .alert("尚未配置图像生成", isPresented: $needsConfig) {
                Button("前往「我的」", action: showSettings)
                Button("取消", role: .cancel) {}
            } message: { Text("请先在「我的 → 图像生成」中填写 API 地址和密钥") }
    }

    private var showingChips: Bool {
        store.imageMode || store.deepThinking || store.webSearchMode || store.draftStatus.isImageCommand
    }

    private var modeChips: some View {
        ScrollView(.horizontal) {
            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 8) {
                    if store.imageMode || store.draftStatus.isImageCommand {
                        let title = store.draftAttachments.isEmpty ? "创建图像" : "编辑图像"
                        modeChip(title, symbol: "photo.fill", tint: .blue, active: store.imageMode) {
                            if store.imageMode { store.imageMode = false }
                            else { store.useImageCommand() }
                        }
                    }
                    if store.deepThinking {
                        modeChip("思考", symbol: "brain", tint: .indigo) { store.deepThinking = false }
                    }
                    if store.webSearchMode {
                        modeChip("搜索", symbol: "globe", tint: .teal) { store.webSearchMode = false }
                    }
                }
                .padding(.horizontal, 9)
            }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func modeChip(_ title: String, symbol: String, tint: Color, active: Bool = true,
                          perform: @escaping () -> Void) -> some View {
        Button {
            perform()
            focus.wrappedValue = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title)
                if active { Image(systemName: "xmark").font(.caption.bold()) }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(contrast == .increased ? Color.primary : tint)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .glassEffect(.regular.tint(tint.opacity(0.12)).interactive(), in: .capsule)
            .frame(minHeight: 44).contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(active ? "关闭\(title)" : "进入\(title)")
    }

    @ViewBuilder private var leadingControl: some View {
        if dictation.phase == .recording || dictation.phase == .transcribing {
            Image(systemName: "waveform")
                .font(.title2).foregroundStyle(.tint)
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating,
                              isActive: !reduced && dictation.phase == .recording)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        } else {
            addButton.disabled(dictation.phase != .idle)
        }
    }

    private var canSteer: Bool {
        !store.imageMode && !store.generatingImage && store.draftAttachments.isEmpty &&
        dictation.phase == .idle && store.current.status == "running" && store.messages.last?.role == "assistant" &&
        store.deliveryFailure == nil && store.draftStatus.hasText && !store.draftStatus.hasImagePrefix
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 2) {
            leadingControl
            ComposerTextField(store: store, active: active, dictating: dictation.phase != .idle,
                              focus: focus, menu: $menu)
            if canSteer {
                Button("追加指令", systemImage: "arrow.turn.down.right") { store.steer() }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(store.steering || pending != nil || store.composing)
            }
            HStack(spacing: 0) {
                if showingVoice { voiceControls }
                else {
                    if !store.presentingReply && store.deliveryFailure == nil { voiceControls }
                    action.transition(.opacity)
                }
            }
            .animation(reduced ? nil : .spring(duration: 0.2, bounce: 0), value: showingVoice)
        }
    }

    private var inputBar: some View {
        let presented = active ? menu : nil
        let close: @MainActor () -> Void = { menu = nil }
        let makeCard: @MainActor (ComposerMenu, CGSize) -> AnyView = { kind, bounds in
            AnyView(menuCard(kind: kind, bounds: bounds))
        }
        return GlassEffectContainer(spacing: 4) {
            VStack(spacing: 7) {
                if store.imageMode {
                    ImageQuickOptions(options: $store.imageOptions)
                        .transition(.opacity)
                }
                inputPanel
            }
        }
        .anchorPreference(key: ComposerMenuKey.self, value: .bounds) { anchor in
            guard let presented else { return nil }
            return ComposerMenuPresentation(kind: presented, anchor: anchor, dismiss: close, card: makeCard)
        }
        .padding(.horizontal, typeSize.isAccessibilitySize ? 10 : 18)
        .padding(.vertical, 5)
        .animation(reduced ? nil : .spring(duration: 0.26, bounce: 0), value: store.imageMode)
        .animation(reduced ? nil : .snappy(duration: 0.2), value: showingChips)
        .sensoryFeedback(trigger: dictation.feedback) { _, feedback in
            // SwiftUI's .start and .stop only play on watchOS.
            switch feedback {
            case .started: .impact(weight: .light)
            case .stopped: .impact(flexibility: .rigid, intensity: 0.9)
            case .success: .success
            case .error: .error
            case .cancelled: .selection
            case nil: nil
            }
        }
    }

    private var inputPanel: some View {
        VStack(spacing: 0) {
            if !store.draftAttachments.isEmpty || pending != nil {
                DraftAttachmentStrip(store: store, focus: focus, pending: $pending, gallery: $gallery)
            }
            if showingChips { modeChips }
            inputRow
        }
        .padding(3)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }

    private struct ImportKey: Equatable {
        let job: UUID?
        let owner: ObjectIdentifier
    }

    private var addButton: some View {
        let menuOpen = menu != nil
        return Button { menu = menuOpen ? nil : .add } label: {
            Image(systemName: "plus")
                .font(.title2.weight(.medium))
                .rotationEffect(.degrees(menuOpen && !reduced ? 45 : 0))
                .foregroundStyle(menuOpen ? Color.accentColor : Color.primary)
                .animation(reduced ? nil : .snappy(duration: 0.24), value: menuOpen)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel(menuOpen ? "关闭菜单" : "添加附件或插件")
        .accessibilityValue(menuOpen ? "已展开" : "已折叠")
    }

    private func menuCard(kind: ComposerMenu, bounds: CGSize) -> some View {
        let preferred: CGFloat = typeSize.isAccessibilitySize ? 292 : 276
        let width = kind == .plugins ? bounds.width : min(preferred, bounds.width)
        return GlassEffectContainer {
            ViewThatFits(in: .vertical) {
                menuContent(kind).fixedSize(horizontal: false, vertical: true)
                ScrollView { menuContent(kind) }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: bounds.height)
            }
            .frame(width: width)
            .glassEffect(.regular, in: .rect(cornerRadius: kind == .add ? 34 : 28))
        }
        .accessibilityAction(.escape) { menu = nil }
        .onChange(of: bounds.height < 80, initial: true) { _, cramped in
            if cramped && focus.wrappedValue { focus.wrappedValue = false }
        }
    }

    @ViewBuilder private func menuContent(_ kind: ComposerMenu) -> some View {
        if kind == .add { menuItems }
        else { pluginItems }
    }

    private var menuItems: some View {
        let blocked = available <= 0 || pending != nil
        return VStack(spacing: 0) {
            menuItem("相机", "camera", disabled: blocked) { Task { await openCamera() } }
            menuItem("照片", "photo.on.rectangle", disabled: blocked) { pickingPhotos = true }
            menuItem("文件", "paperclip", disabled: blocked) { pickingFiles = true }
            menuItem("插件", "at") { menu = .plugins }
            menuItem("深入思考", "brain", selected: store.deepThinking) {
                store.deepThinking.toggle()
                focus.wrappedValue = true
            }
        }
        .padding(.vertical, 14).padding(.horizontal, 18)
    }

    private func menuItem(_ title: String, _ icon: String, disabled: Bool = false, selected: Bool = false,
                          perform: @escaping () -> Void) -> some View {
        Button {
            menu = nil
            perform()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: min(28, menuIconSize), weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(Color.primary.opacity(contrast == .increased ? 0.15 : 0.07), in: .circle)
                    .accessibilityHidden(true)
                Text(title).font(.system(size: menuLabelSize, weight: .medium))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").foregroundStyle(.blue) }
            }
            .foregroundStyle(.primary)
            .frame(minHeight: 60).contentShape(Rectangle())
        }
        .buttonStyle(ComposerMenuRowStyle())
        .disabled(disabled).opacity(disabled ? 0.45 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var pluginItems: some View {
        let installed = Set(savedPlugins.split(separator: ",").map(String.init))
        return VStack(spacing: 2) {
            if installed.contains("images") {
                plugin("创建图像", "photo.fill", tint: .blue, selected: store.imageMode) {
                    store.imageMode = true
                    focus.wrappedValue = true
                }
            }
            if store.current.id != "dots" {
                if installed.contains("files") {
                    plugin("服务器文件", "server.rack", tint: .indigo, disabled: available <= 0 || pending != nil) {
                        focus.wrappedValue = false
                        showFiles()
                    }
                }
                if installed.contains("projects") {
                    plugin("选择项目", "folder.fill", tint: .orange) {
                        focus.wrappedValue = false
                        showProjects()
                    }
                }
            }
            if installed.contains("thinking") {
                plugin("深入思考", "brain", tint: .purple, selected: store.deepThinking) {
                    store.deepThinking.toggle()
                    focus.wrappedValue = true
                }
            }
            if installed.contains("search") {
                plugin("搜索", "globe", tint: .teal, selected: store.webSearchMode) {
                    store.webSearchMode.toggle()
                    focus.wrappedValue = true
                }
            }
            if installed.contains("browser") {
                plugin("浏览器", "safari.fill", tint: .blue) { focus.wrappedValue = false; showExtra("browser") }
            }
            if installed.contains("tasks") {
                plugin("定时任务", "clock.fill", tint: .blue) { focus.wrappedValue = false; showExtra("tasks") }
            }
            if installed.contains("reminders") {
                plugin("iPhone 提醒", "bell.fill", tint: .orange) { focus.wrappedValue = false; showExtra("reminders") }
            }
            if installed.contains("phone") {
                plugin("iPhone 操作", "iphone", tint: .mint) { focus.wrappedValue = false; showExtra("phone") }
            }
            plugin("探索插件", "square.grid.2x2", tint: .blue) {
                focus.wrappedValue = false
                showCatalog()
            }
        }
        .padding(9)
    }

    private func plugin(_ title: String, _ icon: String, tint: Color, selected: Bool = false, disabled: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button {
            menu = nil
            if isPluginTrigger(store.draft) { store.draft = "" }
            perform()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title3.weight(.medium)).foregroundStyle(tint)
                    .frame(width: 28).accessibilityHidden(true)
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Text("插件").font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 13).padding(.vertical, 6)
            .frame(minHeight: 53)
            .background(Color.primary.opacity(selected ? (contrast == .increased ? 0.16 : 0.08) : 0),
                        in: .rect(cornerRadius: 19))
            .contentShape(.rect(cornerRadius: 19))
        }
        .buttonStyle(ComposerMenuRowStyle())
        .disabled(disabled).opacity(disabled ? 0.45 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var voiceControls: some View {
        if dictation.phase != .idle {
            Button { dictation.cancel(restoring: store) } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Circle())
            }.buttonStyle(PressFeedback()).accessibilityLabel("取消听写")
        }
        switch dictation.phase {
        case .idle:
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                focus.wrappedValue = false
                dictation.begin(store, reduced: reduced)
            } label: {
                Image(systemName: "mic").font(.title2.weight(.medium)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44).contentShape(Circle())
            }.buttonStyle(PressFeedback()).disabled(store.composing).accessibilityLabel("开始听写")
        case .recording:
            Button { dictation.finish(store) } label: {
                Image(systemName: "stop.fill").foregroundStyle(.white)
                    .frame(width: 34, height: 34).background(.red, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Circle())
            }.buttonStyle(PressFeedback()).accessibilityLabel("正在录音，结束听写")
        case .permission, .transcribing:
            ProgressView().frame(width: 44, height: 44)
                .accessibilityLabel(dictation.phase == .permission ? "正在请求权限" : "正在转文字")
        }
    }

    private func submit() {
        guard !store.composing else { return }
        menu = nil
        store.useImageCommand()
        if store.imageMode {
            guard store.draftStatus.hasText else { focus.wrappedValue = true; return }
            guard store.imageConfig.configured else { needsConfig = true; return }
            focus.wrappedValue = false
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.72)
            store.generateImage()
        } else if store.handlePhoneCommand() {
            focus.wrappedValue = false
        } else if store.api.token.isEmpty {
            requestPairing?()
        } else {
            focus.wrappedValue = false
            store.send()
        }
    }

    private var action: some View {
        let busy = store.presentingReply
        return Button {
            if store.deliveryFailure != nil {
                store.cancelSend()
            } else if busy {
                store.stop()
            } else { submit() }
        } label: {
            Image(systemName: store.deliveryFailure != nil ? "xmark.circle.fill" : busy ? "stop.circle.fill" : "arrow.up.circle.fill")
                .contentTransition(.symbolEffect(.replace))
                .font(.largeTitle)
                .foregroundStyle(.blue)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel(store.deliveryFailure != nil ? "取消发送" : busy ? "停止生成" : "发送消息")
        .disabled(store.deliveryFailure == nil && !busy && !canSend)
    }

    private func openCamera() async {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            store.error = "此设备无法使用相机，请从照片中选择。"
            return
        }
        requestingCamera = true
        defer { requestingCamera = false }
        if await AVCaptureDevice.requestAccess(for: .video) {
            takingPhoto = true
        } else {
            cameraDenied = true
        }
    }

    private func prepare(_ items: [AttachmentImport.Item]) {
        guard !items.isEmpty else { return }
        guard items.count <= available else {
            store.error = AttachmentImport.Failure.count.message
            return
        }
        pending = AttachmentImport(chat: store.current.id, items: items, existing: store.attachments,
                                   forEdit: store.imageMode)
    }
}

private func isPluginTrigger(_ text: String) -> Bool { text == "@" || text == "＠" }

private extension Store {
    func useImageCommand() {
        guard draftStatus.hasImagePrefix else { return }
        imageMode = true
        draft = String(draft.dropFirst(3).drop(while: { $0.isWhitespace }))
    }
}

private struct ComposerTextField: View {
    let store: Store
    let active: Bool
    let dictating: Bool
    var focus: Binding<Bool>
    @Binding var menu: ComposerMenu?
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize

    private var placeholder: String {
        if store.imageMode { return "描述你想生成的画面…" }
        return store.current.id == "dots" ? "给 \(store.dotName) 发消息" : "询问 Codex"
    }

    // A restored multi-line TextKit layout can still report the previous chat's
    // height in the same pass that SwiftUI applies an empty draft. Resolve this
    // case from the model without constraining live marked text or dictation.
    private var emptyHeight: CGFloat? {
        guard store.draftStatus.isEmpty, !store.composing, !dictating else { return nil }
        return ComposerInput.singleLineHeight
    }

    var body: some View {
        let centered = !store.imageMode && store.current.id == "dots" && !focus.wrappedValue
        let short = verticalSize == .compact || typeSize.isAccessibilitySize
        ComposerInput(store: store, chat: store.current.id, revision: store.draftRevision,
                      enabled: active && !dictating, focus: focus, maxLines: short ? 2 : 6,
                      label: placeholder) { value in
            if active, store.draft.isEmpty, isPluginTrigger(value) { menu = .plugins }
            else if menu != nil { menu = nil }
            store.acceptKeyboardText(value)
            if value.hasPrefix("/生图"), value.dropFirst(3).first?.isWhitespace == true {
                store.useImageCommand()
            }
        }
        .frame(height: emptyHeight)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .overlay(alignment: centered ? .center : .leading) {
            if store.draftStatus.isEmpty && !store.composing {
                Text(placeholder).font(.body).foregroundStyle(.tertiary)
                    .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .padding(.leading, 1)
    }
}

private struct DraftAttachmentStrip: View {
    let store: Store
    var focus: Binding<Bool>
    @Binding var pending: AttachmentImport?
    @Binding var gallery: PhotoSelection?

    var body: some View {
        let items = store.draftAttachments
        let photos = photoSources(items)
        let byIndex = Dictionary(uniqueKeysWithValues: photos.map { ($0.media.index, $0) })
        ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
                if pending != nil { cancelImport }
                ForEach(items.enumerated(), id: \.element.id) { index, item in
                    if let source = byIndex[index] {
                        thumbnail(item, source: source, photos: photos)
                    } else {
                        fileChip(item)
                    }
                }
            }
            .frame(minHeight: photos.isEmpty ? 44 : 68)
            .padding(.horizontal, 8)
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 6)
    }

    private func photoSources(_ items: [DraftAttachment]) -> [PhotoSource] {
        let media = MessageMedia.images(items.map(\.file), project: store.current.projectId)
        return media.map { entry in
            let item = items[entry.index]
            return PhotoSource(chat: store.current.id, message: "draft", media: entry,
                               base64: item.file.data, draftKey: item.id.uuidString)
        }
    }

    private var cancelImport: some View {
        Button { pending = nil } label: {
            HStack {
                ProgressView().controlSize(.small)
                Text("取消导入")
            }
        }
        .buttonStyle(.bordered)
    }

    private func remove(_ id: UUID) {
        store.draftAttachments.removeAll { $0.id == id }
    }

    private func thumbnail(_ item: DraftAttachment, source: PhotoSource, photos: [PhotoSource]) -> some View {
        PhotoThumbnail(store: store, source: source, size: 68) {
            focus.wrappedValue = false
            gallery = PhotoSelection(photos: photos, id: source.id)
        }
        .overlay(alignment: .topTrailing) {
            Button { remove(item.id) } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.7)).font(.title3)
                    .frame(width: 36, height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("移除附件 \(item.file.name)")
        }
    }

    private func fileChip(_ item: DraftAttachment) -> some View {
        HStack(spacing: 5) {
            Image(systemName: item.file.path == nil ? "paperclip" : "server.rack")
            Text(verbatim: item.file.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140)
            Button { remove(item.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除附件 \(item.file.name)")
        }
        .font(.subheadline)
        .padding(.leading, 12)
        .background(.quaternary, in: Capsule())
    }
}

private struct ComposerMenuRowStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.primary.opacity(configuration.isPressed ? 0.09 : 0), in: .rect(cornerRadius: 19))
            .scaleEffect(!reduced && configuration.isPressed ? 0.985 : 1)
            .animation(reduced ? nil : .snappy(duration: 0.14), value: configuration.isPressed)
    }
}

private struct ImageQuickOptions: View {
    @Binding var options: ImageOptions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls.fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal) { controls }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 5)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("图像选项")
        .sensoryFeedback(.selection, trigger: options)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            ImageAspectMenu(options: $options, compact: true)
            Divider().frame(height: 16)
            ImageResolutionMenu(options: $options, compact: true)
            Divider().frame(height: 16)
            Menu {
                Picker("思考强度", selection: $options.thinkingEffort) {
                    ForEach(ImageEffort.allCases, id: \.self) { level in
                        Text(level.title).tag(level)
                    }
                }
            } label: {
                ImageOptionLabel(title: options.thinkingEffort.title, icon: "brain", compact: true)
            }
            .accessibilityLabel("思考强度")
            .accessibilityValue(options.thinkingEffort.title)
        }
        .buttonStyle(.plain)
    }
}

struct AttachmentImport: Sendable {
    enum Item: Sendable {
        case file(URL)
        case photo(PhotosPickerItem)
        case capture(UIImage)
    }

    enum Failure: Error {
        case count, size, read
        var message: String {
            switch self {
            case .count: "每条消息最多添加 12 个附件。"
            case .size: "附件总大小不能超过 12 MiB，请减少附件或压缩文件。"
            case .read: "无法读取附件，请重新选择。"
            }
        }
    }

    static let maxCount = 12
    private static let maxBytes = 12 * 1024 * 1024
    let id = UUID()
    let chat: String
    let items: [Item]
    let existing: [Attachment]
    let forEdit: Bool

    // Project-relative references have no local payload. The server checks their size.
    private static func byteCount(_ files: [Attachment]) -> Int {
        files.reduce(0) { total, file in
            guard let data = file.data else { return total }
            let padding = data.hasSuffix("==") ? 2 : (data.hasSuffix("=") ? 1 : 0)
            return total + data.utf8.count / 4 * 3 - padding
        }
    }

    static func validate(_ files: [Attachment]) throws {
        guard files.count <= maxCount else { throw Failure.count }
        guard byteCount(files) <= maxBytes else { throw Failure.size }
    }

    @concurrent
    func read() async throws -> [Attachment] {
        var remaining = Self.maxBytes - Self.byteCount(existing)
        var files: [Attachment] = []
        for item in items {
            try Task.checkCancellation()
            let name: String
            let bytes: Data
            switch item {
            case .file(let url):
                if forEdit, MessageMedia.isImage(url.lastPathComponent) {
                    let data = try Self.file(url, limit: ImageGenService.downloadLimit)
                    name = url.deletingPathExtension().lastPathComponent + ".jpg"
                    bytes = try await ImageGenService.referenceJPEG(data)
                } else {
                    name = url.lastPathComponent
                    bytes = try Self.file(url, limit: remaining)
                }
            case .photo(let photo):
                guard let data = try await photo.loadTransferable(type: Data.self) else { throw Failure.read }
                let base = "照片-\(UUID().uuidString.prefix(8))"
                if forEdit {
                    name = base + ".jpg"
                    bytes = try await ImageGenService.referenceJPEG(data)
                } else if let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let type = CGImageSourceGetType(source).map({ UTType($0 as String) }),
                          let ext = type?.preferredFilenameExtension,
                          ["jpeg","jpg","png","webp","gif"].contains(ext.lowercased()), data.count <= remaining {
                    name = base + "." + ext
                    bytes = data
                } else {
                    // Decode HEIC/RAW directly to a bounded thumbnail, preserving the orientation.
                    let image = try ImageGenService.downsample(data, maxDimension: 3072)
                    guard let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.9) else { throw Failure.read }
                    name = base + ".jpg"
                    bytes = jpeg
                }
            case .capture(let image):
                name = "拍照-\(UUID().uuidString.prefix(8)).jpg"
                if forEdit, let thumbnail = image.preparingThumbnail(of: CGSize(width: 2048, height: 2048)),
                   let jpeg = thumbnail.jpegData(compressionQuality: 0.88) {
                    bytes = jpeg
                } else {
                    // Some camera images have no backing image source for UIKit's thumbnail API.
                    guard let data = image.jpegData(compressionQuality: 0.9) else { throw Failure.read }
                    if forEdit { bytes = try await ImageGenService.referenceJPEG(data) }
                    else { bytes = data }
                }
            }
            try Task.checkCancellation()
            guard bytes.count <= remaining else { throw Failure.size }
            remaining -= bytes.count
            files.append(Attachment(name: name, data: bytes.base64EncodedString()))
        }
        return files
    }

    private static func file(_ url: URL, limit: Int) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true else { throw Failure.read }
        guard (info.fileSize ?? 0) <= limit else { throw Failure.size }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(256 * 1024, limit - data.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            guard data.count <= limit else { throw Failure.size }
        }
        return data
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    let complete: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(complete: complete) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let complete: (UIImage?) -> Void
        init(complete: @escaping (UIImage?) -> Void) { self.complete = complete }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { complete(nil) }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            complete(info[.originalImage] as? UIImage)
        }
    }
}

// Pass the composer's anchor up to the screen, outside the safe-area inset.
// The card and backdrop have no effect on text field or transcript layout.
private enum ComposerMenu: Hashable, Sendable { case add, plugins }

private struct ComposerMenuPresentation {
    let kind: ComposerMenu
    let anchor: Anchor<CGRect>
    let dismiss: @MainActor () -> Void
    let card: @MainActor (ComposerMenu, CGSize) -> AnyView
}

private struct ComposerMenuKey: PreferenceKey {
    static var defaultValue: ComposerMenuPresentation? { nil }
    static func reduce(value: inout ComposerMenuPresentation?, nextValue: () -> ComposerMenuPresentation?) {
        value = nextValue() ?? value
    }
}

struct ComposerMenuOverlay: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(ComposerMenuKey.self) { menu in
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    if let menu {
                        let frame = proxy[menu.anchor]
                        let bottom = max(0, frame.minY - 8)
                        let available = CGSize(width: frame.width, height: max(0, bottom - 4))
                        Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                            .onTapGesture { menu.dismiss() }
                            .accessibilityHidden(true)
                        menu.card(menu.kind, available)
                            .id(menu.kind)
                            .transition(reduced ? AnyTransition.opacity : AnyTransition.scale(scale: 0.72, anchor: .bottomLeading).combined(with: .opacity))
                            .frame(width: frame.width, height: available.height, alignment: .bottomLeading)
                            .offset(x: frame.minX, y: 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .animation(reduced ? .easeOut(duration: 0.14) : .snappy(duration: 0.24), value: menu?.kind)
            }
            .allowsHitTesting(menu != nil)
        }
    }
}
