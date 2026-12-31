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
    var requestPairing: (() -> Void)? = nil
    var focus: FocusState<Bool>.Binding
    @Binding var systemInteraction: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    @State private var requestingCamera = false
    @State private var openingSettings = false
    @State private var cameraDenied = false
    @State private var pending: AttachmentImport?
    @State private var gallery: PhotoSelection?
    @State private var draftIdentity = DraftIdentity()
    @State private var dictation = Dictation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var interactingWithSystem: Bool {
        gallery != nil || pickingPhotos || pickingFiles || takingPhoto || requestingCamera || openingSettings ||
        dictation.phase == .permission || pending != nil
    }

    private var showingVoice: Bool {
        dictation.phase != .idle || (store.deliveryFailure == nil && !store.presentingReply && store.draft.isEmpty && store.attachments.isEmpty)
    }

    private var available: Int { AttachmentImport.maxCount - store.attachments.count }
    private var canSend: Bool {
        pending == nil && (store.readyForInput || (store.api.token.isEmpty && requestPairing != nil))
            && (!store.attachments.isEmpty || store.draft.contains { !$0.isWhitespace })
    }

    var body: some View {
        inputBarWithPresentations
            .onChange(of: store.current.id) { pending = nil; dictation.cancel() }
            .onChange(of: ObjectIdentifier(store)) { dictation.cancel() }
            .onChange(of: active) { _, visible in if !visible { dictation.cancel() } }
            .onChange(of: reduced) { _, value in dictation.reduced = value }
            .onChange(of: scenePhase) { _, p in
                if p == .background { dictation.cancel() }
                if p == .active { openingSettings = false }
            }
            .onDisappear {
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
        inputBar
        .fullScreenCover(item: $gallery) { ImageLightbox(store: store, selection: $0) }
        .onChange(of: store.attachments.isEmpty) { _, empty in
            if empty { draftIdentity.clear() }
        }
        .onChange(of:interactingWithSystem) { _, value in systemInteraction = value }
        .onChange(of:store.requestedPhotos) {
            if available > 0 && pending == nil { pickingPhotos = true }
            else { store.error = "请先完成当前附件导入，或移除部分附件。" }
        }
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
            store.attachments.append(contentsOf: files)
        } catch {
            guard !Task.isCancelled, job.id == pending?.id else { return }
            store.error = (error as? AttachmentImport.Failure)?.message ?? "无法读取附件，请重新选择。"
        }
        pending = nil
    }

    private var inputBar: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 0) {
                if !store.attachments.isEmpty || pending != nil {
                    attachments
                }
                HStack(alignment: .bottom, spacing: 2) {
                    if dictation.phase == .recording || dictation.phase == .transcribing {
                        Image(systemName: "waveform")
                            .font(.title2).foregroundStyle(.tint)
                            .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating,
                                          isActive: !reduced && dictation.phase == .recording)
                            .frame(width: 44, height: 44)
                            .accessibilityHidden(true)
                    } else {
                        addMenu.disabled(dictation.phase != .idle)
                    }
                    TextField(store.current.id == "dots" ? "给 \(store.dotName) 发消息" : "询问 Codex", text: $store.draft, axis: .vertical)
                        .focused(focus)
                        .multilineTextAlignment(store.current.id == "dots" && store.draft.isEmpty && !focus.wrappedValue ? .center : .leading)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .lineLimit(1...((verticalSize == .compact || typeSize.isAccessibilitySize) ? 2 : 6))
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.leading, 1)
                        .disabled(dictation.phase != .idle)
                        .animation(reduced || dictation.phase == .idle ? nil : .snappy(duration: 0.18), value: store.draft)
                    if dictation.phase == .idle && store.current.status == "running" && store.messages.last?.role == "assistant" &&
                        store.deliveryFailure == nil && store.draft.contains(where: { !$0.isWhitespace }) && store.attachments.isEmpty {
                        Button("追加指令",systemImage:"arrow.turn.down.right") { store.steer() }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                            .frame(minWidth:44,minHeight:44)
                            .disabled(store.steering || pending != nil)
                    }
                    HStack(spacing:0) {
                        if showingVoice { voiceControls }
                        else {
                            if !store.presentingReply && store.deliveryFailure == nil {
                                voiceControls
                            }
                            action.transition(.opacity)
                        }
                    }
                    .animation(reduced ? nil : .spring(duration:0.2,bounce:0),value:showingVoice)
                }
            }
            .padding(3)
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
        }
        .padding(.horizontal, typeSize.isAccessibilitySize ? 10 : 18)
        .padding(.vertical, 5)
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

    private struct ImportKey: Equatable {
        let job: UUID?
        let owner: ObjectIdentifier
    }

    private var addMenu: some View {
        Menu {
            Section {
                Button("照片", systemImage: "photo.on.rectangle") { pickingPhotos = true }
                Button("拍照", systemImage: "camera") { Task { await openCamera() } }
                Button("选择文件", systemImage: "doc") { pickingFiles = true }
                if store.current.id != "dots" {
                    Button("服务器文件", systemImage: "server.rack", action: showFiles)
                }
            }
            .disabled(available <= 0 || pending != nil)
            if store.current.id != "dots" {
                Button("选择项目", systemImage: "folder", action: showProjects)
            }
        } label: {
            Label("添加附件或选择项目", systemImage: "plus")
                .labelStyle(.iconOnly)
                .font(.title2.weight(.medium))
                .frame(width:44,height:44)
                .contentShape(Circle())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .tint(.primary)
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
            }.buttonStyle(PressFeedback()).accessibilityLabel("开始听写")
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

    private var action: some View {
        let busy = store.presentingReply
        return Button {
            if store.deliveryFailure != nil {
                store.cancelSend()
            } else if busy {
                store.stop()
            } else if store.api.token.isEmpty {
                requestPairing?()
            } else {
                focus.wrappedValue = false
                store.send()
            }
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

    // A file picker can supply different photos with the same name and length.
    // Compare only matching candidates and keep identities for the current strip.
    private final class DraftIdentity {
        private var previous: [DraftItem] = []

        func items(_ files: [Attachment], chat: String, project: String) -> [DraftItem] {
            var remaining = previous
            let images = MessageMedia.images(files, project: project)
            previous = files.enumerated().map { index, file in
                let key = "\(chat)/draft/\(project)/\(file.path ?? file.name)/\(file.data?.utf8.count ?? 0)"
                let id: String
                if let match = remaining.firstIndex(where: { $0.key == key && $0.file == file }) {
                    id = remaining.remove(at: match).id
                } else {
                    id = "\(key)/\(UUID().uuidString)"
                }
                let photo = images.first(where: { $0.index == index }).map { media in
                    PhotoSource(chat: chat, message: "draft", media: media, base64: file.data, draftKey: id)
                }
                return DraftItem(id: id, key: key, index: index, file: file, photo: photo)
            }
            return previous
        }

        func clear() { previous.removeAll() }
    }

    private struct DraftItem: Identifiable {
        let id: String
        let key: String
        let index: Int
        let file: Attachment
        let photo: PhotoSource?
    }

    private var attachments: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if pending != nil {
                    Button { pending = nil } label: {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("取消导入")
                        }
                    }
                    .buttonStyle(.bordered)
                }
                let items = draftIdentity.items(store.attachments, chat: store.current.id, project: store.current.projectId)
                let photos = items.compactMap(\.photo)
                ForEach(items) { item in
                    let index = item.index
                    let attachment = item.file
                    if let source = item.photo {
                        PhotoThumbnail(store: store, source: source, size: 68) {
                            focus.wrappedValue = false
                            gallery = PhotoSelection(photos: photos, id: source.id)
                        }
                        .id(source.id)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                if store.attachments.indices.contains(index) { store.attachments.remove(at: index) }
                            } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.7)).font(.title3)
                                    .frame(width: 36, height: 36).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("移除附件 \(attachment.name)")
                        }
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: attachment.path == nil ? "paperclip" : "server.rack")
                            Text(verbatim: attachment.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 140)
                            Button {
                                if store.attachments.indices.contains(index) {
                                    store.attachments.remove(at: index)
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除附件 \(attachment.name)")
                        }
                        .font(.subheadline)
                        .padding(.leading, 12)
                        .background(.quaternary, in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .scrollIndicators(.hidden)
        .padding(.top, 6)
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
        pending = AttachmentImport(chat: store.current.id, items: items, existing: store.attachments)
    }
}

private struct AttachmentImport: Sendable {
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
                name = url.lastPathComponent
                bytes = try Self.file(url, limit: remaining)
            case .photo(let photo):
                guard let data = try await photo.loadTransferable(type: Data.self),
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let type = CGImageSourceGetType(source).map({ UTType($0 as String) }),
                      let ext = type?.preferredFilenameExtension else { throw Failure.read }
                let base = "照片-\(UUID().uuidString.prefix(8))"
                if ["jpeg","jpg","png","webp","gif"].contains(ext.lowercased()) && data.count <= remaining {
                    name = base + "." + ext
                    bytes = data
                } else {
                    // Decode HEIC/RAW directly to a bounded thumbnail, preserving the orientation.
                    let options: [CFString:Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 3072
                    ]
                    guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary),
                          let jpeg = UIImage(cgImage:image).jpegData(compressionQuality:0.9) else { throw Failure.read }
                    name = base + ".jpg"
                    bytes = jpeg
                }
            case .capture(let image):
                guard let data = image.jpegData(compressionQuality: 0.9) else { throw Failure.read }
                name = "拍照-\(UUID().uuidString.prefix(8)).jpg"
                bytes = data
            }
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
