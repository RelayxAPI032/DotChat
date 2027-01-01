import CoreFoundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum LibraryExit {
    case sent, draft, original(LibraryItem), changed, added
}

// Keep original bytes for export and conversation attachments. Limit only the
// decoded display surface and the amount of text handed to TextKit.
struct LibraryContent: Sendable {
    let bytes: Data
    let image: UIImage?
    let text: String?
    let truncated: Bool

    @concurrent static func read(_ bytes: Data, item: LibraryItem) async throws -> Self {
        let ext = (item.name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if item.image || type?.conforms(to: .image) == true {
            let display = try ImageGenService.downsample(bytes, maxDimension: 3072)
            return Self(bytes: bytes, image: UIImage(cgImage: display), text: nil, truncated: false)
        }
        let plain = type?.conforms(to: .plainText) == true ||
            ["txt", "md", "markdown", "log", "json", "jsonl", "csv", "tsv", "yaml", "yml", "xml", "html", "ini"].contains(ext)
        let limit = 512 * 1024
        let truncated = bytes.count > limit
        var sample = Data(bytes.prefix(limit))
        var text: String?
        if sample.starts(with: [0xff, 0xfe]) || sample.starts(with: [0xfe, 0xff]) {
            text = String(data: sample, encoding: .utf16)
            if truncated && text == nil { text = String(data: sample.dropLast(2), encoding: .utf16) }
        } else if !sample.prefix(4096).contains(0) {
            if sample.starts(with: [0xef, 0xbb, 0xbf]) { sample.removeFirst(3) }
            text = String(data: sample, encoding: .utf8)
            if truncated && text == nil {
                for count in 1...3 {
                    text = String(data: sample.dropLast(count), encoding: .utf8)
                    if text != nil { break }
                }
            }
            if text == nil && plain {
                let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
                text = String(data: sample, encoding: String.Encoding(rawValue: gb))
            }
        }
        if let value = text, !plain, value.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) {
            text = nil
        }
        return Self(bytes: bytes, image: nil, text: text, truncated: truncated)
    }
}

extension Store {
    func useLibraryFiles(_ files: [Attachment], question: String = "", edit: Bool = false) throws {
        try AttachmentImport.validate(files)
        guard !api.token.isEmpty else { throw APIError("请重新配对服务器。") }
        guard question.utf16.count <= 150_000 else { throw APIError("问题过长，请缩短后再发送。") }
        openFreshChat()
        imageMode = edit
        draft = question
        attachments = files
        if !edit && !question.isEmpty { send() }
    }
}

struct LibraryPreview: View {
    let item: LibraryItem
    let store: Store
    let poster: UIImage?
    let save: @MainActor (LibraryMutation) async throws -> Void
    let finish: (LibraryExit?) -> Void

    @State private var content: LibraryContent?
    @State private var showingPreview = false
    @State private var fullData: Data?
    @State private var requestOriginal = false
    @State private var failure: String?
    @State private var retry = 0
    @State private var favorite: Bool?
    @State private var confirming = false
    @State private var removing = false
    @State private var sharing: LibraryShare?
    @State private var quickLook: URL?
    @State private var operation: Task<Void, Never>?
    @State private var saved = false
    @State private var tool: LibraryImageTool?
    @State private var message: String?
    @State private var confirmClose = false
    @State private var hasDraft = false

    private var busy: Bool { operation != nil }
    private var starred: Bool { favorite ?? item.favorite }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if let content {
                if let image = content.image {
                    imageViewer(image, content)
                } else {
                    document(content)
                }
            } else {
                VStack {
                    documentHeader
                    if let poster {
                        Image(uiImage: poster).resizable().scaledToFit().frame(maxHeight: 320)
                    }
                    if let failure {
                        ContentUnavailableView {
                            Label("无法打开资料", systemImage: "exclamationmark.triangle")
                        } description: { Text(failure) } actions: {
                            Button("重试") { retry += 1 }.buttonStyle(.glass)
                            if item.image && !requestOriginal {
                                Button("打开原图") { requestOriginal = true; retry += 1 }.buttonStyle(.glass)
                            }
                        }
                    } else {
                        Spacer()
                        ProgressView("正在打开…")
                        Spacer()
                    }
                }
            }
            if busy { ProgressView().padding(18).glassEffect() }
        }
        .disabled(busy)
        .task(id: retry) {
            guard content == nil else { return }
            failure = nil
            do {
                if item.image && !requestOriginal && !store.api.token.isEmpty {
                    do {
                        let bytes = try await store.api.libraryImage(item.id, thumbnail: false)
                        let result = try await LibraryContent.read(bytes, item: item)
                        try Task.checkCancellation()
                        showingPreview = true
                        content = result
                        return
                    } catch let error as APIError where [400, 404, 415].contains(error.statusCode ?? 0) {
                        try Task.checkCancellation()
                    }
                }
                let bytes = try await download()
                let result = try await LibraryContent.read(bytes, item: item)
                try Task.checkCancellation()
                content = result
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .sheet(item: $sharing) { document in
            LibraryActivity(url: document.url).ignoresSafeArea()
                .onDisappear { LibraryShare.clean(document.url) }
        }
        .quickLookPreview($quickLook)
        .onChange(of: quickLook) { old, current in
            if let old, old != current { LibraryShare.clean(old) }
        }
        .alert("资料库", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(message ?? "") }
        .confirmationDialog(item.removal, isPresented: $confirming, titleVisibility: .visible) {
            Button(item.removal, role: .destructive) {
                perform {
                    try await save(LibraryMutation(action: "remove", id: item.id))
                    finish(.changed)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { Text(item.removalWarning) }
        .confirmationDialog("放弃未发送的问题和附加文件？", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("放弃", role: .destructive) { close() }
            Button("继续编辑", role: .cancel) {}
        }
        .onDisappear { operation?.cancel() }
    }

    private func original(_ content: LibraryContent) async throws -> Data {
        guard showingPreview else { return content.bytes }
        if let fullData { return fullData }
        let bytes = try await download()
        try Task.checkCancellation()
        fullData = bytes
        return bytes
    }

    private func download() async throws -> Data {
        #if DEBUG && targetEnvironment(simulator)
        if CommandLine.arguments.contains("-previewLibrary") {
            if item.image, let bytes = UIImage(named: item.id)?.pngData() { return bytes }
            return Data("""
            周末阅读计划

            周六 · 上午
            09:00  去图书馆取预约的书
            09:30  阅读《山居笔记》第一章，摘录两段喜欢的文字。
            11:00  整理书签和读书卡片。

            周六 · 下午
            沿河边散步，拍下沿途的植物和光影。回家后对照自然笔记，写下观察到的细节。

            周日 · 上午
            继续读完第二章。先合上书，试着用自己的话复述作者的观点，再回到原文核对。

            读书会讨论
            1. 哪个场景最容易让人想起自己的经历？
            2. 作者如何用声音表现季节的变化？
            3. 如果换一个观察角度，故事会有什么不同？

            周日 · 晚上
            整理摘录，给每张卡片补上页码。选出一个问题带到下周的读书会。
            """.utf8)
        }
        #endif
        return try await store.api.raw("/library/file", query: ["id": item.id])
    }

    private func close() { finish(favorite == nil ? nil : .changed) }

    private var closeButton: some View {
        Button("关闭", systemImage: "xmark") {
            if hasDraft { confirmClose = true } else { close() }
        }
        .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
    }

    private var more: some View {
        Menu {
            Button(starred ? "取消收藏" : "收藏", systemImage: starred ? "star.slash" : "star") {
                let next = !starred
                perform {
                    try await save(LibraryMutation(action: "favorite", id: item.id, favorite: next))
                    favorite = next
                }
            }
            if let content {
                if showingPreview {
                    Button("查看原图", systemImage: "photo") {
                        perform {
                            let bytes = try await original(content)
                            let result = try await LibraryContent.read(bytes, item: item)
                            try Task.checkCancellation()
                            self.content = result
                            showingPreview = false
                        }
                    }
                }
                if content.image == nil {
                    Button("分享", systemImage: "square.and.arrow.up") { export(content) }
                    Button("系统预览", systemImage: "doc.text.magnifyingglass") { export(content, preview: true) }
                }
                Button("在新聊天中使用", systemImage: "square.and.pencil") {
                    use(content)
                }.disabled(hasDraft)
            }
            if item.chatId != nil {
                Button("打开原对话", systemImage: "bubble.left") { finish(.original(item)) }.disabled(hasDraft)
            }
            Divider()
            Button(item.removal, systemImage: "trash", role: .destructive) { confirming = true }.disabled(hasDraft)
        } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
        .menuStyle(.button).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
        .accessibilityLabel("更多操作")
    }

    private var documentHeader: some View {
        HStack(spacing: 10) {
            closeButton
            Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
            more
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private func document(_ content: LibraryContent) -> some View {
        VStack(spacing: 0) {
            documentHeader
            if let text = content.text {
                if text.isEmpty {
                    ContentUnavailableView("文档为空", systemImage: "doc")
                } else {
                    LibraryTextView(text: text)
                    if content.truncated {
                        Text("仅预览前 512 KiB，提问会附上完整文件。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(item.name, systemImage: "doc")
                } actions: {
                    Button("系统预览") { export(content, preview: true) }.buttonStyle(.glass)
                }
            }
            LibraryQuestion(hasDraft: $hasDraft) { question, files in
                use(content, question: question, extras: files)
            }
        }
    }

    @ViewBuilder private func imageViewer(_ image: UIImage, _ content: LibraryContent) -> some View {
        if let tool {
            LibraryImageEditor(image: image, tool: tool, cancel: { self.tool = nil }) { output in
                perform {
                    if tool == .erase {
                        let bytes = try await self.original(content)
                        let original = try await ImageGenService.reference(bytes)
                        let mask = try await ImageGenService.reference(output)
                        try Task.checkCancellation()
                        try store.useLibraryFiles([original, mask], question: "以第一张原图为准，移除第二张图中粉色涂抹区域内的物体，自然补全背景，保留其他区域，不要保留涂抹标记。", edit: true)
                        finish(.draft)
                    } else {
                        let name = "\(tool.rawValue)-\(UUID().uuidString.prefix(8)).png"
                        let file = await LibraryShare.attachment(output, name: name)
                        try AttachmentImport.validate([file])
                        try await save(LibraryMutation(action: "upload", name: name, data: file.data))
                        finish(.added)
                    }
                }
            }
        } else {
            ZStack {
                Color.black.ignoresSafeArea()
                ZoomableImageView(image: image) { if !busy { close() } }.ignoresSafeArea()
                    .accessibilityLabel(item.displayName)
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        closeButton
                        Spacer()
                        more
                        Button {
                            perform {
                                let bytes = try await original(content)
                                try await ImageLightbox.savePhoto(bytes)
                                saved = true
                            }
                        } label: { Image(systemName: saved ? "checkmark" : "arrow.down.to.line") }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                        .accessibilityLabel(saved ? "已保存到相册" : "保存到相册")
                        Button("分享") { export(content) }
                            .font(.headline).buttonStyle(.glassProminent).tint(.white)
                            .foregroundStyle(.black).controlSize(.large)
                    }
                    .padding(.horizontal, 14).padding(.top, 8)
                    Spacer()
                    HStack(alignment: .top, spacing: 0) {
                        action("编辑", "plus.bubble") { use(content, edit: true) }
                        action("调整大小", "arrow.up.left.and.arrow.down.right") { startTool(.resize, content) }
                        action("标注", "scribble") { startTool(.markup, content) }
                        action("移除", "eraser") { removing = true }
                    }
                    .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 28)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea())
                }
            }
            .environment(\.colorScheme, .dark)
            .sensoryFeedback(.success, trigger: saved)
            .confirmationDialog("移除", isPresented: $removing, titleVisibility: .visible) {
                Button("涂选要移除的物体") { self.tool = .erase }
                Button(item.removal, role: .destructive) { confirming = true }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func startTool(_ next: LibraryImageTool, _ content: LibraryContent) {
        guard showingPreview else { tool = next; return }
        perform {
            let bytes = try await original(content)
            let result = try await LibraryContent.read(bytes, item: item)
            try Task.checkCancellation()
            self.content = result
            showingPreview = false
            tool = next
        }
    }

    private func action(_ title: String, _ symbol: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title2).frame(width: 52, height: 52)
                    .glassEffect(.regular.interactive(), in: .circle)
                Text(title).font(.caption).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity)
        }.buttonStyle(.plain)
    }

    private func use(_ content: LibraryContent, question: String = "", extras: [Attachment] = [], edit: Bool = false) {
        perform {
            let file: Attachment
            let bytes = try await original(content)
            if edit { file = try await ImageGenService.reference(bytes) }
            else { file = await LibraryShare.attachment(bytes, name: item.name) }
            try Task.checkCancellation()
            try store.useLibraryFiles([file] + extras, question: question, edit: edit)
            finish(question.isEmpty ? .draft : .sent)
        }
    }

    private func export(_ content: LibraryContent, preview: Bool = false) {
        perform {
            let bytes = try await original(content)
            let url = try await LibraryShare.write(bytes, name: item.name)
            guard !Task.isCancelled else { LibraryShare.clean(url); return }
            if preview {
                guard QLPreviewController.canPreview(url as NSURL) else {
                    LibraryShare.clean(url)
                    throw APIError("系统不支持预览此格式，可通过分享存储到“文件”。")
                }
                quickLook = url
            } else { sharing = LibraryShare(url: url) }
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        operation = Task {
            defer { operation = nil }
            do { try await work() }
            catch is CancellationError {}
            catch let error as AttachmentImport.Failure { message = error.message }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}

private struct LibraryTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.adjustsFontForContentSizeCategory = true
        view.font = .preferredFont(forTextStyle: .subheadline)
        view.backgroundColor = .clear
        view.keyboardDismissMode = .interactive
        view.textContainerInset = UIEdgeInsets(top: 32, left: 0, bottom: 18, right: 0)
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
