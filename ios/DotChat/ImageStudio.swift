import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct StudioStyle: Identifiable, Sendable {
    let id: Int
    let title: String
    let prompt: String
    var asset: String { String(format: "ImageStyle%02d", id) }

    static let styles: [Self] = [
        Self(id: 1, title: "动漫心动表情", prompt: "画一张心动瞬间的动漫表情特写。人物双手握拳，眼睛变成粉色爱心，周围点缀星光和小爱心。用明亮的赛璐璐色块和干净的手绘线条。"),
        Self(id: 2, title: "航拍视角", prompt: "从正上方垂直俯拍，让主体抬头望向镜头，四周铺满阳光下的绿草，树影穿过画面。保留真实的光影、细节和轻松的抓拍感。"),
        Self(id: 3, title: "收藏版铁盒", prompt: "设计一个打开的迷你收藏铁盒，把主题变成一组精致微缩物件，配上小照片、贴纸和纪念票根。浅绿色背景，柔和棚拍光，俯视构图。"),
        Self(id: 4, title: "重返 80 年代", prompt: "制作一张 20 世纪 80 年代风格的胶片人像。保留人物五官，搭配复古卷发、墨镜和宽松牛仔外套，用直闪、温暖色偏和轻微颗粒营造旧相册的质感。"),
        Self(id: 5, title: "夸张漫画", prompt: "把主角画成活泼的冒险家，夸大头身比例与表情，保留辨识特征。搭配飞行护目镜和探险背包，背景是蓝天白云，使用细腻上色与明亮的轮廓光。"),
        Self(id: 6, title: "素描", prompt: "用随手勾勒的黑色线条画一幅花朵与蜜蜂的简笔画，花心点缀明黄，茎叶浅绿。纸面干净，保留自然笔触与大片留白。"),
        Self(id: 7, title: "海报", prompt: "设计一张竖版复古植物海报。米白纸上放一朵鲜艳的红色虞美人，顶部用高挑的衬线体排出“BLOOM”，让花瓣与字形自然交叠，呈现丝网印刷质感。"),
        Self(id: 8, title: "室内设计", prompt: "设计一间等距视角的微缩客厅，两面墙切开展示。搭配原木家具、米白沙发、绿色单椅与盆栽，午后日光从落地窗照进来，淡粉色背景。"),
        Self(id: 9, title: "徽标", prompt: "设计一枚简洁的圆形徽标，以一条跃动的小鱼为核心，用白色等宽线条和深蓝底色表现。图形居中，轮廓清晰，适合小尺寸印刷，不加文字。"),
        Self(id: 10, title: "插画", prompt: "画一幅温柔的绘本插画。身穿姜黄色毛衣的主角闭眼抱着一只黑白猫，姿态自然，淡紫背景，用彩铅和水粉叠出柔软的纹理。"),
        Self(id: 11, title: "职业形象照", prompt: "制作一张自然的职业半身形象照。保留人物五官与真实皮肤纹理，穿简洁得体的商务休闲装，正视镜头，柔和微笑，使用浅灰纯色背景和柔光。"),
        Self(id: 12, title: "图标", prompt: "设计一套四枚风格统一的小图标，分别表现胜利手势、流星、笑脸和行星。圆润的浅色线条，深青色背景，按两行两列均匀排列，不加文字。")
    ]
}

@MainActor @Observable private final class StudioPrompt: DictationDraft {
    let dictationID = UUID().uuidString
    var draft = ""
    var error: String?
}

struct ImageStudio: View {
    let store: Store
    let menu: () -> Void
    let finish: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var templates = false
    @State private var prompt = StudioPrompt()
    @State private var dictation = Dictation()
    @State private var search = true
    @State private var selected: StudioStyle?
    @State private var replacement: StudioStyle?
    @State private var references: [DraftAttachment] = []
    @State private var preview: PhotoSource?
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var pending: AttachmentImport?
    @State private var settings = false
    @State private var expanded = true
    @State private var confirmExit = false
    @State private var confirmGeneration = false
    @State private var submitted = false
    @FocusState private var focused: Bool

    private var text: String { prompt.draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var idle: Bool { dictation.phase == .idle }
    private var available: Int { AttachmentImport.maxCount - references.count }
    private var matches: [StudioStyle] {
        let query = search ? text : ""
        return StudioStyle.styles.filter { style in
            if query.isEmpty { return (style.id > 6) == templates }
            return style.title.localizedCaseInsensitiveContains(query) || style.prompt.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            studio
                .sheet(isPresented: $settings) { imageSettings }
                .sheet(item: $preview) { source in StudioPreview(store: store, source: source) }
                .alert("提示", isPresented: Binding(
                    get: { prompt.error != nil }, set: { if !$0 { prompt.error = nil } }
                )) { Button("好", role: .cancel) {} } message: { Text(prompt.error ?? "") }
                .confirmationDialog("替换当前描述？", isPresented: Binding(
                    get: { replacement != nil }, set: { if !$0 { replacement = nil } }
                ), titleVisibility: .visible, presenting: replacement) { style in
                    Button("使用“\(style.title)”") { apply(style) }
                    Button("取消", role: .cancel) {}
                }
                .confirmationDialog("离开图像页？", isPresented: $confirmExit, titleVisibility: .visible) {
                    Button("保留到新对话草稿") { transfer(generate: false) }.disabled(pending != nil)
                    Button("放弃编辑", role: .destructive) { menu() }
                    Button("继续编辑", role: .cancel) {}
                }
                .confirmationDialog("用搜索词生成图像？", isPresented: $confirmGeneration, titleVisibility: .visible) {
                    Button("生成图像") { submit() }
                    Button("编辑描述") { search = false; focused = true }
                    Button("继续搜索", role: .cancel) {}
                } message: {
                    Text("生成时会将描述和参考图发送给已配置的图像服务，可能产生费用。")
                }
        }
        .interactiveDismissDisabled(!text.isEmpty || !references.isEmpty || pending != nil || !idle)
        .onChange(of: scenePhase) { _, phase in if phase == .background { dictation.cancel() } }
        .onChange(of: reduced) { _, value in dictation.reduced = value }
        .onDisappear {
            dictation.cancel()
            for reference in references { store.imageCache.removeDraft(reference.id) }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear { if CommandLine.arguments.contains("-previewTemplates") { templates = true } }
        #endif
    }

    private var studio: some View {
        gallery
            .navigationTitle("图像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: leave) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { input }
            .photosPicker(isPresented: $pickingPhotos, selection: $photos,
                          maxSelectionCount: max(1, available), selectionBehavior: .ordered,
                          matching: .images, preferredItemEncoding: .compatible)
            .onChange(of: photos) { _, selection in
                guard !selection.isEmpty else { return }
                photos = []
                prepare(selection.map { .photo($0) })
            }
            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): prepare(urls.map { .file($0) })
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { prompt.error = "无法读取所选图片。" }
                }
            }
            .task(id: pending?.id) { await readReferences() }
    }

    private var gallery: some View {
        let items = matches
        let columns = Array(repeating: GridItem(.flexible(), spacing: 16), count: typeSize.isAccessibilitySize ? 1 : 2)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if search && !text.isEmpty {
                    HStack {
                        Text("搜索结果").font(.headline)
                        Spacer()
                        Button("清除") { prompt.draft = "" }.disabled(!idle)
                    }.frame(minHeight: 44)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            category("热门", templates: false)
                            category("Templates", templates: true)
                        }
                    }.scrollIndicators(.hidden)
                }
                if items.isEmpty {
                    ContentUnavailableView("没有匹配的模板", systemImage: "photo.on.rectangle",
                                           description: Text("可以换个关键词，或轻点向上箭头，用这段描述创作图像。"))
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(items) { style in card(style) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func category(_ title: String, templates value: Bool) -> some View {
        let active = templates == value
        return Button { templates = value } label: {
            Text(verbatim: title).font(.body.weight(.medium))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 16).frame(minHeight: 44)
                .background(Color.primary.opacity(active ? 0.2 : 0), in: .capsule)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func card(_ style: StudioStyle) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        return Button {
            if !search && !text.isEmpty && prompt.draft != selected?.prompt { replacement = style }
            else { apply(style) }
        } label: {
            Color.clear.aspectRatio(4.0 / 5, contentMode: .fit)
                .overlay { Image(style.asset).resizable().scaledToFill() }
                .overlay(alignment: .bottomLeading) {
                    Text(style.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.bottom, 16).padding(.top, 40)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(contrast == .increased ? 0.9 : 0.54)],
                                                   startPoint: .top, endPoint: .bottom))
                }
                .clipShape(shape)
                .overlay { if selected?.id == style.id { shape.strokeBorder(.blue, lineWidth: 3) } }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!idle)
        .accessibilityLabel(style.title)
        .accessibilityHint("使用并编辑模板描述")
        .accessibilityAddTraits(selected?.id == style.id ? .isSelected : [])
    }

    private var input: some View {
        let compact = verticalSize == .compact || typeSize.isAccessibilitySize
        return VStack(spacing: 0) {
            if !references.isEmpty || pending != nil { referenceStrip }
            HStack(alignment: .bottom, spacing: 0) {
                attachmentMenu
                Button {
                    search.toggle()
                    focused = true
                } label: {
                    Image(systemName: search ? "globe" : "wand.and.stars")
                        .font(.body.weight(.medium)).foregroundStyle(.cyan)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(!idle)
                .accessibilityLabel(search ? "切换到图像创作" : "搜索模板")
                TextField(search ? "搜索" : "描述画面", text: $prompt.draft,
                          prompt: Text(search ? "搜索" : "描述画面").foregroundStyle(.secondary), axis: .vertical)
                    .lineLimit(1...(compact ? 2 : 5))
                    .focused($focused)
                    .disabled(!idle)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                if idle {
                    Button {
                        focused = false
                        dictation.begin(prompt, reduced: reduced)
                    } label: {
                        Image(systemName: "mic").font(.title2).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("听写图像描述")
                    Button {
                        if search && !text.isEmpty { confirmGeneration = true }
                        else { submit() }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.largeTitle)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                            .frame(width: 44, height: 44)
                    }
                    .disabled(pending != nil || submitted)
                    .accessibilityLabel(text.isEmpty ? "输入图像描述" : "在新对话生成图像")
                } else {
                    Button { dictation.cancel(restoring: prompt) } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("取消听写")
                    if dictation.phase == .recording {
                        Button { dictation.finish(prompt) } label: {
                            Image(systemName: "stop.circle.fill").font(.largeTitle)
                                .foregroundStyle(.red).frame(width: 44, height: 44)
                        }.accessibilityLabel("结束听写")
                    } else {
                        ProgressView().frame(width: 44, height: 44)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .glassEffect(.regular, in: .rect(cornerRadius: 25))
        .padding(.horizontal, focused || compact ? 12 : 32)
        .padding(.bottom, focused ? 6 : 8)
    }

    private var attachmentMenu: some View {
        Menu {
            Button("从照片选择", systemImage: "photo") { focused = false; pickingPhotos = true }
                .disabled(available == 0 || pending != nil)
            Button("从文件选择", systemImage: "folder") { focused = false; pickingFiles = true }
                .disabled(available == 0 || pending != nil)
            Divider()
            Button("图像生成设置", systemImage: "slider.horizontal.3") { showSettings() }
        } label: {
            Image(systemName: "paperclip").font(.title3.weight(.medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .tint(.primary).disabled(!idle)
        .accessibilityLabel("添加参考图或设置图像服务")
    }

    private var referenceStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if pending != nil {
                    Button { pending = nil } label: {
                        HStack { ProgressView(); Text("取消导入") }
                    }.buttonStyle(.bordered)
                }
                ForEach(references) { item in
                    let source = PhotoSource(chat: prompt.dictationID, message: "draft",
                        media: MessageMedia(index: 0, name: item.file.name),
                        base64: item.file.data, draftKey: item.id.uuidString)
                    PhotoThumbnail(store: store, source: source, size: 68) { focused = false; preview = source }
                        .overlay(alignment: .topTrailing) {
                            Button {
                                references.removeAll { $0.id == item.id }
                                store.imageCache.removeDraft(item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill").font(.title3)
                                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                                    .frame(width: 36, height: 36).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("移除参考图 \(item.file.name)")
                        }
                }
            }.padding(6)
        }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
    }

    private var imageSettings: some View {
        NavigationStack {
            ScrollView {
                ImageSettingsCard(store: store, active: true, expanded: $expanded).padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("图像生成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { settings = false } } }
        }
    }

    private func apply(_ style: StudioStyle) {
        search = false
        templates = style.id > 6
        selected = style
        prompt.draft = style.prompt
        focused = true
    }

    private func prepare(_ items: [AttachmentImport.Item]) {
        guard !items.isEmpty else { return }
        guard items.count <= available else { prompt.error = AttachmentImport.Failure.count.message; return }
        pending = AttachmentImport(chat: prompt.dictationID, items: items, existing: references.map(\.file), forEdit: true)
    }

    private func readReferences() async {
        guard let job = pending else { return }
        defer { if pending?.id == job.id { pending = nil } }
        do {
            let files = try await job.read()
            guard !Task.isCancelled, pending?.id == job.id else { return }
            guard files.allSatisfy({ MessageMedia.isImage($0.name) }) else {
                prompt.error = "请选择 PNG、JPEG、WebP、GIF 或 HEIC 图片。"
                return
            }
            try AttachmentImport.validate(references.map(\.file) + files)
            references.append(contentsOf: files.map { DraftAttachment(file: $0) })
            search = false
        } catch {
            guard !Task.isCancelled, pending?.id == job.id else { return }
            prompt.error = (error as? AttachmentImport.Failure)?.message ?? "无法读取图片，请重新选择。"
        }
    }

    private func showSettings() {
        focused = false
        expanded = true
        settings = true
    }

    private func leave() {
        focused = false
        dictation.cancel()
        if !text.isEmpty || !references.isEmpty || pending != nil { confirmExit = true }
        else { menu() }
    }

    private func submit() {
        guard idle, pending == nil, !submitted else { return }
        search = false
        guard !text.isEmpty else { focused = true; return }
        guard text.utf16.count <= 150_000 else { prompt.error = "描述过长，请缩短后再生成。"; return }
        guard store.imageConfig.configured else { showSettings(); return }
        transfer(generate: true)
    }

    private func transfer(generate: Bool) {
        guard !submitted, pending == nil else { return }
        submitted = true
        focused = false
        // Start a separate conversation only on an explicit send/save. switchTo
        // preserves any text, files and mode that were in the chat composer.
        store.openFreshChat()
        store.imageMode = true
        store.draft = prompt.draft
        store.draftAttachments = references
        if generate { store.generateImage() }
        finish()
    }
}

private struct StudioPreview: View {
    let store: Store
    let source: PhotoSource
    @State private var image: UIImage?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let image { Image(uiImage: image).resizable().scaledToFit() }
                else if failed { ContentUnavailableView("无法打开图片", systemImage: "photo") }
                else { ProgressView() }
            }
            .navigationTitle("参考图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task {
                do { image = try await store.imageCache.lightbox(source, api: store.api).display }
                catch { if !Task.isCancelled { failed = true } }
            }
        }
    }
}
