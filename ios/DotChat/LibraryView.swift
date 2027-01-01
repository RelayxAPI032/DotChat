import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryItem: Decodable, Identifiable, Sendable {
    let id, name, title: String
    let created: Int64
    let image: Bool
    var favorite: Bool
    let chatId: String?

    // Message attachment IDs are m_<message UUID>_<index>. Standalone uploads
    // and unknown formats deliberately have no conversation cache lookup.
    var photoSource: PhotoSource? {
        let parts = id.split(separator: "_")
        guard image, let chatId, parts.count == 3, parts[0] == "m",
              UUID(uuidString: String(parts[1])) != nil, let index = Int(parts[2]), (0..<12).contains(index)
        else { return nil }
        return PhotoSource(chat: chatId, message: String(parts[1]), media: MessageMedia(index: index, name: name))
    }

    var date: Date { Date(timeIntervalSince1970: Double(created) / 1000) }
    var displayName: String { title.isEmpty ? name : title }
    var removal: String { chatId == nil ? "删除文件" : "从资料库移除" }
    var removalWarning: String {
        chatId == nil ? "“\(displayName)”将从服务器资料库永久删除。" : "移除“\(displayName)”后，原对话及其附件仍会保留。"
    }
}

struct LibraryPage: Decodable, Sendable {
    let items: [LibraryItem]
    let next: String?
}

struct LibraryMutation: Encodable, Sendable {
    let action: String
    var id: String?
    var favorite: Bool?
    var name: String?
    var data: String?
}

private struct LibraryQuery: Hashable {
    let category: Int
    let text: String

    func parameters(cursor: String?) -> [String: String] {
        var result = ["filter": ["recommended", "favorites", "images", "all"][category], "q": text]
        result["cursor"] = cursor
        return result
    }
}

struct LibraryView: View {
    let store: Store
    let menu, pair, files, chat, compose: () -> Void

    @State private var selection = 0
    @State private var search = ""
    @State private var sortByName = false
    @State private var entries: [LibraryItem] = []
    @State private var next: String?
    @State private var loading = true
    @State private var failure: String?
    @State private var requestID = UUID()
    @State private var pending: LibraryItem?
    @State private var importing = false
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var preview: LibraryItem?
    @State private var exit: LibraryExit?
    @State private var loadedQuery: LibraryQuery?
    @State private var sharing: LibraryShare?
    @State private var operation: Task<Void, Never>?
    @State private var alert: String?
    @State private var thumbnails = LibraryThumbnails()
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private var query: LibraryQuery {
        LibraryQuery(category: selection, text: search.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private var unpaired: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if CommandLine.arguments.contains("-previewLibrary") { return false }
        #endif
        return store.api.token.isEmpty
    }
    private var ordered: [LibraryItem] {
        sortByName ? entries.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending } : entries
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categories
                if unpaired {
                    ContentUnavailableView {
                        Label("连接资料库", systemImage: "books.vertical")
                    } description: {
                        Text("配对后可浏览对话附件、生成的图像和上传的文件。")
                    } actions: {
                        Button("配对服务器", action: pair).buttonStyle(.glassProminent)
                    }
                } else {
                    results
                }
            }
            .navigationTitle("资料库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { controls }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !unpaired { searchBar }
            }
            .task(id: query) {
                guard !unpaired else { return }
                if loadedQuery == query { return }
                loadedQuery = nil
                entries = []
                next = nil
                failure = nil
                loading = true
                requestID = UUID()
                if !query.text.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
                }
                await load()
            }
            .onDisappear {
                operation?.cancel()
            }
            .confirmationDialog(pending?.removal ?? "", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), titleVisibility: .visible, presenting: pending) { item in
                Button(item.removal, role: .destructive) { remove(item) }
                Button("取消", role: .cancel) {}
            } message: { item in
                Text(item.removalWarning)
            }
            .alert("资料库", isPresented: Binding(
                get: { alert != nil }, set: { if !$0 { alert = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(alert ?? "") }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): upload(.file(url))
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { alert = "无法打开文件，请重新选择。" }
            }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photo) { _, value in
            if let value { photo = nil; upload(.photo(value)) }
        }
        .fullScreenCover(item: $preview, onDismiss: finishPreview) { item in
            LibraryPreview(item: item, store: store, poster: thumbnails.cached(item, store: store), save: save) { destination in
                exit = destination
                preview = nil
            }
        }
        .sheet(item: $sharing) { document in
            LibraryActivity(url: document.url).ignoresSafeArea()
                .onDisappear { LibraryShare.clean(document.url) }
        }
    }

    private var categories: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(["推荐", "收藏", "图像", "全部"].enumerated()), id: \.offset) { index, title in
                    let active = selection == index
                    Button { selection = index } label: {
                        Text(title).font(.body.weight(.medium))
                            .foregroundStyle(active || contrast == .increased ? Color.primary : Color.secondary)
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .background(Color.primary.opacity(active ? 0.25 : 0), in: .capsule)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: menu) }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if operation != nil {
                ProgressView().accessibilityLabel("正在处理文件")
            } else {
                Menu {
                    Button("添加照片", systemImage: "photo") { choosingPhoto = true }
                    Button("上传文件", systemImage: "doc.badge.plus") { importing = true }
                } label: { Label("添加到资料库", systemImage: "plus") }
                .disabled(unpaired)
            }
            Menu {
                Picker("排序", selection: $sortByName) {
                    Text("最近添加").tag(false)
                    Text("按名称排列已载入项目").tag(true)
                }
                Button("刷新", systemImage: "arrow.clockwise") { Task { await load() } }
                Button("服务器文件", systemImage: "folder", action: files)
            } label: { Label("更多操作", systemImage: "ellipsis") }
            .disabled(unpaired || operation != nil)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.headline).foregroundStyle(.secondary)
            TextField("搜索", text: $search, prompt: Text("搜索").foregroundStyle(.secondary))
                .focused($focused).autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.search).onSubmit { focused = false }
            if !search.isEmpty {
                Button("清除", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary).frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.leading, 18).padding(.trailing, 8).frame(minHeight: 48)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, typeSize.isAccessibilitySize ? 16 : 32)
        .padding(.vertical, 8)
    }

    private var results: some View {
        List {
            ForEach(ordered) { item in
                Button { focused = false; preview = item } label: {
                    row(item)
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16))
                .listRowSeparator(.hidden)
                .contextMenu {
                    Button("在新聊天中使用", systemImage: "square.and.pencil") { fetch(item, action: .compose) }
                    if item.chatId != nil {
                        Button("打开原对话", systemImage: "bubble.left") { openChat(item) }
                    }
                    Button("分享", systemImage: "square.and.arrow.up") { fetch(item, action: .share) }
                    favoriteAction(item)
                    Divider()
                    Button(item.removal, systemImage: "trash", role: .destructive) { pending = item }
                }
                .swipeActions(edge: .leading) {
                    favoriteAction(item).tint(.orange)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(item.removal, systemImage: "trash", role: .destructive) { pending = item }
                    Button("在新聊天中使用", systemImage: "square.and.pencil") { fetch(item, action: .compose) }
                        .tint(.blue)
                }
                .disabled(operation != nil)
            }
            if let failure, !entries.isEmpty {
                VStack(alignment: .leading) {
                    Text(failure).foregroundStyle(.secondary)
                    Button("重试") { Task { await load(cursor: next) } }
                }.listRowSeparator(.hidden)
            } else if let next {
                Button("加载更多") { Task { await load(cursor: next) } }
                    .disabled(loading || operation != nil)
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
            }
            if loading && !entries.isEmpty {
                ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
            }
        }
        .id(query)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await load() }
        .overlay {
            if entries.isEmpty { placeholder }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if loading {
            ProgressView("正在载入资料库…")
        } else if let failure {
            ContentUnavailableView {
                Label("无法载入资料库", systemImage: "exclamationmark.triangle")
            } description: { Text(failure) } actions: {
                Button("重试") { Task { await load() } }
            }
        } else if !query.text.isEmpty {
            ContentUnavailableView.search(text: query.text)
        } else if selection == 1 {
            ContentUnavailableView("还没有收藏", systemImage: "star", description: Text("长按资料库中的文件可加入收藏。"))
        } else {
            ContentUnavailableView {
                Label(selection == 2 ? "还没有图像" : "资料库为空", systemImage: selection == 2 ? "photo" : "books.vertical")
            } description: {
                Text("在对话中发送文件、生成图像，或点按右上角的加号添加。")
            } actions: {
                Button("添加照片") { choosingPhoto = true }.buttonStyle(.glass)
                    .disabled(operation != nil)
            }
        }
    }

    private func row(_ item: LibraryItem) -> some View {
        HStack(spacing: 16) {
            LibraryIcon(item: item, store: store, cache: thumbnails, revision: requestID)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.displayName).font(.body)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                Text(item.date, format: .relative(presentation: .numeric))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if item.favorite {
                Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏")
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("轻点预览，长按查看更多操作")
    }

    private func favoriteAction(_ item: LibraryItem) -> some View {
        Button(item.favorite ? "取消收藏" : "收藏", systemImage: item.favorite ? "star.slash" : "star") {
            perform {
                try await save(LibraryMutation(action: "favorite", id: item.id, favorite: !item.favorite))
                if selection == 1 && item.favorite { entries.removeAll { $0.id == item.id } }
                else if let i = entries.firstIndex(where: { $0.id == item.id }) { entries[i].favorite = !item.favorite }
                if selection == 0 || entries.isEmpty || loading { await load() }
            }
        }
    }

    private func load(cursor: String? = nil) async {
        let key = UUID(), requested = query
        requestID = key
        failure = nil
        loading = true
        defer { if key == requestID { loading = false } }
        guard requested.text.utf16.count <= 150 else { failure = "请缩短搜索内容，最多 150 个字符。"; return }
        #if DEBUG && targetEnvironment(simulator)
        if CommandLine.arguments.contains("-previewLibrary") {
            entries = Self.sample
            loadedQuery = requested
            if CommandLine.arguments.contains("-previewLibraryImage") { preview = entries.first }
            if CommandLine.arguments.contains("-previewLibraryText") { preview = entries.first { !$0.image } }
            return
        }
        #endif
        do {
            let page: LibraryPage = try await store.api.get("/library", query: requested.parameters(cursor: cursor))
            guard requestID == key, requested == query, !Task.isCancelled else { return }
            if cursor == nil { entries = page.items; loadedQuery = requested }
            else {
                var seen = Set(entries.map(\.id))
                entries.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            }
            next = page.next
        } catch {
            guard requestID == key, requested == query, !Task.isCancelled else { return }
            failure = (error as? APIError)?.statusCode == 404 ? "请更新 DotChat 后端以使用资料库。" : error.localizedDescription
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        focused = false
        operation = Task {
            defer { operation = nil }
            do { try await work() }
            catch is CancellationError {}
            catch let error as AttachmentImport.Failure { alert = error.message }
            catch { if !Task.isCancelled { alert = error.localizedDescription } }
        }
    }

    private func save(_ mutation: LibraryMutation) async throws {
        let ack: Ack = try await store.api.post("/library", mutation)
        try Task.checkCancellation()
        guard ack.ok else { throw APIError("服务器未确认操作，请刷新资料库。") }
    }

    private func remove(_ item: LibraryItem) {
        perform {
            try await save(LibraryMutation(action: "remove", id: item.id))
            entries.removeAll { $0.id == item.id }
            if entries.isEmpty || loading { await load() }
        }
    }

    private func upload(_ source: AttachmentImport.Item) {
        perform {
            let job = AttachmentImport(chat: store.current.id, items: [source], existing: [], forEdit: false)
            guard let file = try await job.read().first, let data = file.data else { throw AttachmentImport.Failure.read }
            let name = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != ".", name != "..", name.utf16.count <= 180, name.utf8.count <= 255,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.contains(where: { "\\/:*".contains($0) }) else {
                throw APIError("文件名过长或含有不支持的字符，请重命名后重试。")
            }
            try await save(LibraryMutation(action: "upload", name: name, data: data))
            await showAddedFile()
        }
    }

    private func showAddedFile() async {
        let previous = query
        search = ""
        selection = 0
        sortByName = false
        if previous == query { await load() }
    }

    // UIKit must finish closing the detail before we dismiss the library itself.
    private func finishPreview() {
        let destination = exit
        exit = nil
        switch destination {
        case .sent: chat()
        case .draft: compose()
        case .original(let item): openChat(item)
        case .changed: Task { await load() }
        case .added:
            Task { await showAddedFile() }
        case nil: break
        }
    }

    private enum FileAction { case share, compose }

    private func fetch(_ item: LibraryItem, action: FileAction) {
        perform {
            let bytes = try await store.api.raw("/library/file", query: ["id": item.id])
            try Task.checkCancellation()
            switch action {
            case .compose:
                let file = await LibraryShare.attachment(bytes, name: item.name)
                try Task.checkCancellation()
                try store.useLibraryFiles([file])
                compose()
            case .share:
                let url = try await LibraryShare.write(bytes, name: item.name)
                guard !Task.isCancelled else { LibraryShare.clean(url); return }
                sharing = LibraryShare(url: url)
            }
        }
    }

    private func openChat(_ item: LibraryItem) {
        guard let id = item.chatId else { return }
        perform {
            if store.current.id != id {
                var target = store.chats.first(where: { $0.id == id })
                if target == nil {
                    let state: Snapshot = try await store.api.get("/state")
                    try Task.checkCancellation()
                    target = state.chats.first { $0.id == id }
                }
                guard let target else { throw APIError("原对话已不存在。") }
                store.select(target)
            }
            chat()
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private static var sample: [LibraryItem] {
        let names = ["动漫心动表情", "草坪上的小狗", "周末阅读计划.txt", "重返八十年代", "旅行清单.pdf", "创作笔记.txt",
                     "春日展览海报", "午后的客厅", "工作室徽标", "抱猫的女孩", "职业形象照"]
        return names.enumerated().map { i, name in
            LibraryItem(id: String(format: "ImageStyle%02d", i + 1), name: name, title: name,
                        created: Int64(Date.now.timeIntervalSince1970 * 1000) - Int64(i * 3 + 1) * 86_400_000,
                        image: ![2, 4, 5].contains(i), favorite: i == 2, chatId: nil)
        }
    }
    #endif
}

@MainActor final class LibraryThumbnails {
    private let images = NSCache<NSString, UIImage>()
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init() { images.countLimit = 80 }

    func cached(_ item: LibraryItem, store: Store) -> UIImage? {
        images.object(forKey: item.id as NSString) ?? item.photoSource.flatMap { store.imageCache.placeholder($0) }
    }

    func thumbnail(_ item: LibraryItem, store: Store) async throws -> UIImage {
        if let image = cached(item, store: store) { return image }
        if active < 2 { active += 1 }
        else { await withCheckedContinuation { waiting.append($0) } }
        defer {
            if waiting.isEmpty { active -= 1 }
            else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        if let image = cached(item, store: store) { return image }
        let image: UIImage
        do {
            let bytes = try await store.api.libraryImage(item.id, thumbnail: true)
            let decoded = try await LibraryShare.decode(bytes)
            image = decoded
        } catch let error as APIError where [400, 404, 415].contains(error.statusCode ?? 0) {
            // Older servers and formats the server cannot transcode (e.g. HEIC).
            try Task.checkCancellation()
            let bytes = try await store.api.raw("/library/file", query: ["id": item.id])
            image = try await LibraryShare.decode(bytes)
        }
        try Task.checkCancellation()
        images.setObject(image, forKey: item.id as NSString)
        return image
    }
}

private struct LibraryIcon: View {
    let item: LibraryItem
    let store: Store
    let cache: LibraryThumbnails
    let revision: UUID
    @State private var thumbnail: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            if let thumbnail = thumbnail ?? cache.cached(item, store: store) {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else if item.image && !failed {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: item.image ? "photo" : "doc")
                    .font(.title3).foregroundStyle(item.image ? Color.primary : Color.blue)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(.rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.10), lineWidth: 0.5) }
        .accessibilityHidden(true)
        .task(id: item.id + revision.uuidString) {
            guard item.image else { return }
            #if DEBUG && targetEnvironment(simulator)
            if CommandLine.arguments.contains("-previewLibrary") {
                thumbnail = UIImage(named: item.id) ?? UIImage(named: "DotMascot")
                return
            }
            #endif
            failed = false
            for attempt in 0...1 {
                do {
                    if attempt > 0 { try await Task.sleep(for: .milliseconds(600)) }
                    let image = try await cache.thumbnail(item, store: store)
                    try Task.checkCancellation()
                    thumbnail = image
                    return
                } catch {
                    if Task.isCancelled { return }
                    if let status = (error as? APIError)?.statusCode, (400..<429).contains(status) { break }
                }
            }
            failed = true
        }
    }
}

struct LibraryShare: Identifiable {
    let url: URL
    var id: URL { url }

    @concurrent static func attachment(_ bytes: Data, name: String) async -> Attachment {
        Attachment(name: name, data: bytes.base64EncodedString())
    }

    @concurrent static func decode(_ bytes: Data) async throws -> UIImage {
        UIImage(cgImage: try ImageGenService.downsample(bytes, maxDimension: 160))
    }

    @concurrent static func write(_ bytes: Data, name: String) async throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains("/"), !name.contains("\\"), !name.contains(":") else { throw APIError("文件名无效。") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent(name)
        do { try bytes.write(to: file, options: [.atomic, .completeFileProtection]) }
        catch { clean(file); throw error }
        return file
    }

    static func clean(_ file: URL) {
        let folder = file.deletingLastPathComponent()
        guard UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}

struct LibraryActivity: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
