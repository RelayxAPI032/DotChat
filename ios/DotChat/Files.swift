import SwiftUI
import QuickLook
import UniformTypeIdentifiers

private let transferLimit = 12 * 1024 * 1024

private struct RemoteEntry: Identifiable, Decodable, Sendable {
    let name: String
    let path: String
    let size: Int64
    let directory: Bool
    let modified: Int64
    var id: String { path }
    var date: Date { Date(timeIntervalSince1970: Double(modified) / 1000) }

    var symbol: String {
        if directory { return "folder.fill" }
        let ext = (name as NSString).pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) { return "photo" }
            if type.conforms(to: .pdf) { return "doc.richtext" }
            if type.conforms(to: .sourceCode) { return "chevron.left.forwardslash.chevron.right" }
            if type.conforms(to: .archive) { return "archivebox" }
            if type.conforms(to: .text) { return "doc.text" }
        }
        return "doc"
    }
}

private struct FileMutation: Encodable, Sendable {
    let projectId: String
    let path: String
    let action: String
    var destination: String? = nil
    var data: String? = nil
    var overwrite = false
    var expectedModified: Int64? = nil
}

private struct ServerFolder: Hashable {
    let project: Project
    let path: String
    var title: String { path.split(separator: "/").last.map(String.init) ?? project.name }
    func child(_ name: String) -> String { path.isEmpty ? name : path + "/" + name }
}

private struct TransferError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Download: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data
    init(_ bytes: Data) { data = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw TransferError("无法读取文件。")
        }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private func uploadString(_ url: URL) throws -> String {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let resource = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard resource.isRegularFile == true, (resource.fileSize ?? 0) <= transferLimit else {
        throw TransferError("请选择不超过 12 MiB 的普通文件。")
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let bytes = try handle.read(upToCount: transferLimit + 1) ?? Data()
    guard bytes.count <= transferLimit else { throw TransferError("文件超过 12 MiB。") }
    return bytes.base64EncodedString()
}

struct FileBrowser: View {
    let api: API
    let projects: [Project]
    let onAttach: (Project, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let project = projects.first, projects.count == 1 {
                    directory(ServerFolder(project: project, path: ""))
                } else {
                    locations
                }
            }
            .navigationDestination(for: ServerFolder.self) { directory($0) }
        }
    }

    private var locations: some View {
        List(projects) { project in
            NavigationLink(value: ServerFolder(project: project, path: "")) {
                Label {
                    HStack {
                        Text(project.name)
                        Spacer()
                        if !project.writable {
                            Text("只读").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                }
            }
        }
        .navigationTitle("服务器文件")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭", systemImage: "xmark") { dismiss() }
            }
        }
        .overlay {
            if projects.isEmpty {
                ContentUnavailableView("暂无项目", systemImage: "externaldrive",
                                       description: Text("请先在服务器中配置项目目录。"))
            }
        }
    }

    private func directory(_ folder: ServerFolder) -> some View {
        RemoteDirectory(api: api, folder: folder, close: { dismiss() }) { path in
            onAttach(folder.project, path)
            dismiss()
        }
    }
}

private struct NameRequest: Identifiable {
    let id = UUID()
    let action: String
    let entry: RemoteEntry?
    var title: String {
        switch action {
        case "mkdir": "新建文件夹"
        case "write": "新建文件"
        case "copy": "复制文件到"
        default: "重命名或移动"
        }
    }
}

private struct OpenText: Identifiable {
    let id = UUID()
    let entry: RemoteEntry
    let text: String
}

private struct RemoteDirectory: View {
    let api: API
    let folder: ServerFolder
    let close: () -> Void
    let attach: (String) -> Void

    @State private var entries: [RemoteEntry] = []
    @State private var search = ""
    @State private var loaded = false
    @State private var working = false
    @State private var error: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var download: Download?
    @State private var downloadName = ""
    @State private var preview: URL?
    @State private var textFile: OpenText?
    @State private var nameRequest: NameRequest?
    @State private var input = ""
    @State private var deletion: RemoteEntry?
    @State private var newestLoad = UUID()

    private var filtered: [RemoteEntry] {
        search.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(search) }
    }

    var body: some View {
        content
            .alert(nameRequest?.title ?? "", isPresented: presented($nameRequest),
                   presenting: nameRequest) { request in
                TextField(request.entry == nil ? "名称" : "项目内路径", text: $input)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("确定") { apply(request) }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: { request in
                if request.entry != nil { Text("填写相对项目根目录的完整路径，包含文件名。") }
            }
            .confirmationDialog("删除文件", isPresented: presented($deletion), presenting: deletion) { entry in
                Button("删除“\(entry.name)”", role: .destructive) {
                    perform {
                        try await mutate(FileMutation(projectId: folder.project.id, path: entry.path,
                                                      action: "delete", expectedModified: entry.modified))
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { entry in
                Text(entry.directory ? "仅能删除空文件夹，此操作无法撤销。" : "将从服务器删除此文件，此操作无法撤销。")
            }
    }

    private var directoryList: some View {
        List {
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Button("重新载入") { Task { await reload() } }
                }
            }
            ForEach(filtered) { entry in
                row(entry)
                    .contextMenu { actions(entry) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if folder.project.writable {
                            Button("删除", systemImage: "trash", role: .destructive) { deletion = entry }
                        }
                        if !entry.directory {
                            Button("下载", systemImage: "arrow.down.to.line") { fetch(entry, export: true) }
                                .tint(.blue)
                        }
                    }
            }
        }
        .overlay { placeholder }
        .navigationTitle(folder.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索当前文件夹")
        .toolbar { controls }
        .task { await reload() }
        .refreshable { await reload() }
    }

    private var content: some View {
        directoryList
        .quickLookPreview($preview)
        .onChange(of: preview) { oldURL, currentURL in
            if let oldURL, currentURL == nil { Self.cleanPreview(oldURL) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            perform {
                let url = try result.get()
                let encoded = try await Task.detached(priority: .userInitiated) {
                    try uploadString(url)
                }.value
                try await mutate(FileMutation(projectId: folder.project.id,
                                              path: folder.child(url.lastPathComponent),
                                              action: "write", data: encoded))
            }
        }
        .fileExporter(isPresented: $exporting, document: download, contentType: .data,
                      defaultFilename: downloadName) { result in
            download = nil
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .sheet(item: $textFile, onDismiss: { Task { await reload() } }) { opened in
            RemoteTextEditor(api: api, project: folder.project, opened: opened)
        }
    }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if working {
                ProgressView().accessibilityLabel("正在处理文件")
            } else {
                Menu {
                    if folder.project.writable {
                        Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
                        Button("新建文件夹", systemImage: "folder.badge.plus") { request("mkdir") }
                        Button("新建文件", systemImage: "doc.badge.plus") { request("write") }
                    }
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await reload() } }
                } label: {
                    Label("文件操作", systemImage: "ellipsis")
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("关闭", systemImage: "xmark", action: close)
        }
    }

    @ViewBuilder private var placeholder: some View {
        if !loaded {
            ProgressView("载入文件")
        } else if filtered.isEmpty && error == nil {
            if !search.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ContentUnavailableView {
                    Label("空文件夹", systemImage: "folder")
                } actions: {
                    if folder.project.writable {
                        Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
                            .buttonStyle(.glass)
                    }
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: RemoteEntry) -> some View {
        if entry.directory {
            NavigationLink(value: ServerFolder(project: folder.project, path: entry.path)) {
                description(entry)
            }
        } else {
            HStack(spacing: 0) {
                Button { fetch(entry) } label: {
                    description(entry)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { attach(entry.path) } label: {
                    Image(systemName: "plus.circle")
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("将\(entry.name)添加到对话")
            }
        }
    }

    private func description(_ entry: RemoteEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).lineLimit(2).truncationMode(.middle)
                HStack {
                    Text(entry.date, format: .dateTime.year().month().day().hour().minute())
                    if !entry.directory {
                        Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
        } icon: {
            Image(systemName: entry.symbol)
                .foregroundStyle(entry.directory ? Color.blue : Color.secondary)
        }
    }

    @ViewBuilder private func actions(_ entry: RemoteEntry) -> some View {
        if !entry.directory {
            Button("添加到对话", systemImage: "text.bubble") { attach(entry.path) }
            Button("预览", systemImage: "eye") { fetch(entry) }
            Button("下载", systemImage: "arrow.down.to.line") { fetch(entry, export: true) }
        }
        Button("复制路径", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.path }
        if folder.project.writable {
            Divider()
            Button("重命名或移动", systemImage: "pencil") { request("rename", entry) }
            if !entry.directory {
                Button("复制到", systemImage: "doc.on.doc") { request("copy", entry) }
            }
            Button("删除", systemImage: "trash", role: .destructive) { deletion = entry }
        }
    }

    private func presented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func request(_ action: String, _ entry: RemoteEntry? = nil) {
        input = entry?.path ?? ""
        nameRequest = NameRequest(action: action, entry: entry)
    }

    private func apply(_ request: NameRequest) {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let change = FileMutation(projectId: folder.project.id, path: request.entry?.path ?? folder.child(path),
                                  action: request.action, destination: request.entry == nil ? nil : path,
                                  data: request.action == "write" ? "" : nil, expectedModified: request.entry?.modified)
        perform { try await mutate(change) }
    }

    private func mutate(_ change: FileMutation) async throws {
        let _: Ack = try await api.post("/file", change)
        search = ""
        await reload()
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        error = nil
        working = true
        Task {
            defer { working = false }
            do { try await operation() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }

    private func reload() async {
        let token = UUID()
        newestLoad = token
        defer { if newestLoad == token { loaded = true } }
        do {
            let list: [RemoteEntry] = try await api.get("/files", query: ["projectId": folder.project.id, "path": folder.path])
            guard newestLoad == token, !Task.isCancelled else { return }
            entries = list
            error = nil
        } catch {
            if newestLoad == token && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func fetch(_ entry: RemoteEntry, export: Bool = false) {
        perform {
            guard entry.size <= Int64(transferLimit) else { throw TransferError("文件超过 12 MiB。") }
            let bytes = try await api.raw("/file", query: ["projectId": folder.project.id, "path": entry.path])
            if export {
                download = Download(bytes)
                downloadName = entry.name
                exporting = true
            } else if let text = await Self.editableText(bytes) {
                textFile = OpenText(entry: entry, text: text)
            } else {
                preview = try await Task.detached(priority: .userInitiated) {
                    guard !entry.name.isEmpty, entry.name != ".", entry.name != "..", !entry.name.contains("/") else {
                        throw TransferError("文件名无效。")
                    }
                    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let file = directory.appendingPathComponent(entry.name)
                    try bytes.write(to: file, options: [.atomic, .completeFileProtection])
                    return file
                }.value
            }
        }
    }

    nonisolated private static func editableText(_ bytes: Data) async -> String? {
        guard bytes.count <= 1024 * 1024 else { return nil }
        return await Task.detached(priority: .userInitiated) {
            bytes.contains(0) ? nil : String(data: bytes, encoding: .utf8)
        }.value
    }

    private static func cleanPreview(_ url: URL) {
        let directory = url.deletingLastPathComponent()
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct RemoteTextEditor: View {
    let api: API
    let project: Project
    let opened: OpenText
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var editing = false
    @State private var saving = false
    @State private var discard = false
    @State private var error: String?

    init(api: API, project: Project, opened: OpenText) {
        self.api = api
        self.project = project
        self.opened = opened
        _text = State(initialValue: opened.text)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).padding()
                }
                if editing {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal)
                        .disabled(saving)
                } else {
                    ScrollView {
                        Text(verbatim: text)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .overlay {
                        if text.isEmpty {
                            ContentUnavailableView("空文件", systemImage: "doc.text")
                        }
                    }
                }
            }
            .navigationTitle(opened.entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") {
                        if text == opened.text { dismiss() } else { discard = true }
                    }.disabled(saving)
                }
                if project.writable {
                    ToolbarItem(placement: .confirmationAction) {
                        if saving { ProgressView() }
                        else if editing {
                            Button("保存") { Task { await save() } }.disabled(text == opened.text)
                        } else {
                            Button("编辑", systemImage: "pencil") { editing = true }
                        }
                    }
                }
            }
            .interactiveDismissDisabled(saving || opened.text != text)
            .confirmationDialog("放弃未保存的更改？", isPresented: $discard, titleVisibility: .visible) {
                Button("放弃更改", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let value = text
            let encoded = await Task.detached(priority: .userInitiated) {
                Data(value.utf8).base64EncodedString()
            }.value
            let change = FileMutation(projectId: project.id, path: opened.entry.path,
                                      action: "write", data: encoded,
                                      overwrite: true, expectedModified: opened.entry.modified)
            let _: Ack = try await api.post("/file", change)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
