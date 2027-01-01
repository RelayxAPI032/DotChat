import CryptoKit
import CoreTransferable
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhotoSource: Identifiable, Sendable {
    let chat: String
    let message: String
    let media: MessageMedia
    var base64: String?
    var draftKey: String?
    var id: String { draftKey ?? "\(chat)/\(message)/\(media.index)" }

    static func sent(_ message: Message, chat: String) -> [PhotoSource] {
        let entries = message.media ?? message.files.enumerated().compactMap { i, name in
            MessageMedia.isImage(name) ? MessageMedia(index: i, name: name) : nil
        }
        return entries.filter { $0.kind == "image" }.map { PhotoSource(chat: chat, message: message.id, media: $0) }
    }
}

struct PhotoSelection: Identifiable {
    let photos: [PhotoSource]
    let id: String
}

// Export the encoded original on demand. Constructing a SwiftUI Image for
// each 8K original in the transcript can force full-resolution decoding.
struct SharedImage: Transferable {
    let store: Store
    let source: PhotoSource

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .image) { item in
            try await item.store.imageCache.original(item.source, api: item.store.api)
        }
    }
}

// Unsynced images have no server fallback. Keep cold originals in protected,
// non-purgeable storage only for this process, opening files on demand.
private actor ImageSpool {
    static let shared = ImageSpool()
    private let key = SymmetricKey(size: .bits256)
    private let directory = URL.applicationSupportDirectory.appendingPathComponent("DotChat-ImageSpool", isDirectory: true)
    private var ready = false

    func cleanUpPreviousSession() {
        if !ready, FileManager.default.fileExists(atPath: directory.path) { try? prepare() }
    }

    private func prepare() throws {
        guard !ready else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        // A previous process's random key is gone. Remove its orphaned files.
        for name in try manager.contentsOfDirectory(atPath: directory.path) where UUID(uuidString: name) != nil {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
        ready = true
    }

    func write(_ bytes: Data) throws -> UUID {
        try prepare()
        let id = UUID()
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(id.uuidString.utf8))
        guard let encrypted = box.combined else { throw CocoaError(.fileWriteUnknown) }
        try encrypted.write(to: directory.appendingPathComponent(id.uuidString),
                            options: [.atomic, .completeFileProtectionUnlessOpen])
        return id
    }

    func read(_ id: UUID) throws -> Data {
        try Task.checkCancellation()
        let data = try Data(contentsOf: directory.appendingPathComponent(id.uuidString))
        let box = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(box, using: key, authenticating: Data(id.uuidString.utf8))
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
    }
}

// Decode only on demand. Serializing access to each original also prevents
// a thumbnail and a lightbox from decoding the same base64 string twice.
private actor ImageOriginal {
    enum Storage: Sendable {
        case encoded(String)
        case bytes(Data)
        case encrypted(UUID)
    }

    private var storage: Storage

    init(_ storage: Storage) { self.storage = storage }

    func read() async throws -> Data {
        try Task.checkCancellation()
        switch storage {
        case .bytes(let bytes): return bytes
        case .encoded(let value):
            guard let bytes = Data(base64Encoded: value) else { throw APIError("图片数据无效") }
            storage = .bytes(bytes)
            return bytes
        case .encrypted(let id):
            return try await ImageSpool.shared.read(id)
        }
    }

    func spill() async {
        if case .encrypted = storage { return }
        do {
            let bytes = try await read()
            let id = try await ImageSpool.shared.write(bytes)
            storage = .encrypted(id)
        } catch {
            // Never discard the only copy if the device is locked or out of space.
        }
    }

    deinit {
        if case .encrypted(let id) = storage {
            Task { await ImageSpool.shared.remove(id) }
        }
    }
}

// A gallery of large imports should not start a dozen ImageIO decoders at once.
private actor ThumbnailDecoder {
    func thumbnail(_ bytes: Data, pixels: Int) throws -> UIImage {
        let image = try ImageGenService.downsample(bytes, maxDimension: pixels)
        return UIImage(cgImage: image)
    }

    func preview(_ bytes: Data, pixels: Int) throws -> ImageCardPreview {
        try ImageGenService.makePreview(bytes, maxDimension: pixels)
    }
}

@MainActor final class MessageImageCache {
    private let originals = NSCache<NSString, ImageOriginal>()
    // The large provider originals are private, unlinked, file-backed mappings.
    // Retain a bounded number after sync so Save still exports the original.
    private let syncedOriginals = NSCache<NSString, ImageOriginal>()
    private var mappedCosts: [String: Int] = [:]
    // Keep a handle for every unsynced file, but only the recent 24 MiB
    // (at most six originals) remain resident after background writes.
    private var localImages: [String: ImageOriginal] = [:]
    private var resident: [(id: String, cost: Int)] = []
    private var generation = UUID()
    private let decoder = ThumbnailDecoder()
    private let thumbnails = NSCache<NSString, UIImage>()
    private let previews = NSCache<NSString, ImageCardPreview>()

    init() {
        originals.countLimit = 24
        originals.totalCostLimit = 32 * 1024 * 1024
        syncedOriginals.countLimit = 8
        syncedOriginals.totalCostLimit = 512 * 1024 * 1024
        thumbnails.countLimit = 64
        thumbnails.totalCostLimit = 16 * 1024 * 1024
        previews.countLimit = 8
        previews.totalCostLimit = 40 * 1024 * 1024
        Task(priority: .utility) { await ImageSpool.shared.cleanUpPreviousSession() }
    }

    func clear() {
        generation = UUID()
        resident.removeAll()
        localImages.removeAll()
        originals.removeAllObjects()
        syncedOriginals.removeAllObjects()
        mappedCosts.removeAll()
        thumbnails.removeAllObjects()
        previews.removeAllObjects()
    }

    func seed(_ body: Outgoing) {
        seed(body.attachments, chat: body.id, message: body.requestId, project: body.projectId)
    }

    func removeDraft(_ id: UUID) {
        let key = id.uuidString as NSString
        originals.removeObject(forKey: key)
        thumbnails.removeObject(forKey: key)
    }

    func forget(_ source: PhotoSource) {
        releaseLocal(source)
        let key = source.id as NSString
        originals.removeObject(forKey: key)
        syncedOriginals.removeObject(forKey: key)
        thumbnails.removeObject(forKey: key)
        previews.removeObject(forKey: key)
    }

    func seed(_ image: GeneratedImage, for source: PhotoSource) {
        let original = ImageOriginal(.bytes(image.bytes))
        if image.bytes.count > ImageGenService.maxBytes {
            localImages[source.id] = original
            mappedCosts[source.id] = image.bytes.count
        } else {
            keepLocal(original, id: source.id, cost: image.bytes.count)
        }
        previews.setObject(image.preview, forKey: source.id as NSString, cost: image.preview.cost)
    }

    private func keepLocal(_ image: ImageOriginal, id: String, cost: Int) {
        localImages[id] = image
        resident.removeAll { $0.id == id }
        resident.append((id, cost))
        while resident.count > 6 || resident.reduce(0, { $0 + $1.cost }) > 24 * 1024 * 1024 {
            let oldest = resident.removeFirst()
            if let original = localImages[oldest.id] {
                Task(priority: .utility) { await original.spill() }
            }
        }
    }

    func releaseLocal(_ source: PhotoSource) {
        guard let original = localImages.removeValue(forKey: source.id) else { return }
        if let cost = mappedCosts.removeValue(forKey: source.id) {
            syncedOriginals.setObject(original, forKey: source.id as NSString, cost: cost)
            return
        }
        if let index = resident.firstIndex(where: { $0.id == source.id }) {
            let entry = resident.remove(at: index)
            originals.setObject(original, forKey: entry.id as NSString, cost: entry.cost)
        }
    }

    func cachedPreview(_ source: PhotoSource) -> ImageCardPreview? {
        previews.object(forKey: source.id as NSString)
    }

    func localImage(_ source: PhotoSource) -> UIImage? { cachedPreview(source)?.display }

    func preview(_ source: PhotoSource, api: API) async throws -> ImageCardPreview {
        if let cached = cachedPreview(source) { return cached }
        let revision = generation
        let bytes = try await original(source, api: api)
        let result = try await decoder.preview(bytes, pixels: 1440)
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        previews.setObject(result, forKey: source.id as NSString, cost: result.cost)
        return result
    }

    func seed(_ files: [Attachment], chat: String, message: String, project: String,
              draft: [DraftAttachment] = [], local: Bool = false) {
        for media in MessageMedia.images(files, project: project) {
            guard let encoded = files[media.index].data else { continue }
            let source = PhotoSource(chat: chat, message: message, media: media)
            // The caller snapshots the same draft before clearing its identities.
            // Reuse decoded bytes, but leave the 68 pt thumbnail behind.
            let cached = draft.indices.contains(media.index)
                ? originals.object(forKey: draft[media.index].id.uuidString as NSString) : nil
            let image = cached ?? ImageOriginal(.encoded(encoded))
            if local { keepLocal(image, id: source.id, cost: encoded.utf8.count) }
            else { originals.setObject(image, forKey: source.id as NSString, cost: encoded.utf8.count) }
        }
    }

    func original(_ source: PhotoSource, api: API) async throws -> Data {
        try Task.checkCancellation()
        let key = source.id as NSString
        let revision = generation
        let data: Data
        if let image = localImages[source.id] ?? syncedOriginals.object(forKey: key) ?? originals.object(forKey: key) {
            data = try await image.read()
        } else if let encoded = source.base64 {
            let image = ImageOriginal(.encoded(encoded))
            originals.setObject(image, forKey: key, cost: encoded.utf8.count)
            data = try await image.read()
        } else {
            if let path = source.media.path, let project = source.media.projectId {
                data = try await api.raw("/file", query: ["projectId": project, "path": path])
            } else {
                data = try await api.raw("/upload", query: ["chatId": source.chat, "messageId": source.message,
                                                           "index": String(source.media.index)])
            }
            guard revision == generation else { throw CancellationError() }
            originals.setObject(ImageOriginal(.bytes(data)), forKey: key, cost: data.count)
        }
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        return data
    }

    func placeholder(_ source: PhotoSource) -> UIImage? {
        thumbnails.object(forKey: source.id as NSString) ?? localImage(source)
    }

    func lightbox(_ source: PhotoSource, api: API) async throws -> ImageCardPreview {
        let revision = generation
        let bytes = try await original(source, api: api)
        let image = try await decoder.preview(bytes, pixels: 3072)
        try Task.checkCancellation()
        guard generation == revision else { throw CancellationError() }
        return image
    }

    func load(_ source: PhotoSource, api: API, full: Bool = false, pixels: Int = 640) async throws -> UIImage {
        if full { return try await lightbox(source, api: api).display }
        let key = source.id as NSString
        if let photo = thumbnails.object(forKey: key) { return photo }
        let revision = generation
        let bytes = try await original(source, api: api)
        let image = try await decoder.thumbnail(bytes, pixels: min(720, max(1, pixels)))
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        if let cg = image.cgImage {
            thumbnails.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }
}

struct PhotoThumbnail: View {
    let store: Store
    let source: PhotoSource
    let size: CGFloat
    let open: () -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size == 68 ? 14 : 16, style: .continuous)
        Group {
            if failed {
                Label(source.media.name, systemImage: "doc").font(.caption).lineLimit(2)
                    .padding(6).frame(maxWidth: size).background(.quaternary, in: shape)
            } else {
                Button(action: open) {
                    Group {
                        if let image {
                            if size > 108 {
                                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: size, maxHeight: 240)
                            } else {
                                Image(uiImage: image).resizable().scaledToFill().frame(width: size, height: size).clipped()
                            }
                        } else {
                            ProgressView().frame(width: size, height: size).background(.quaternary)
                        }
                    }
                    .clipShape(shape).overlay { shape.strokeBorder(Color.primary.opacity(0.1)) }
                    .contentShape(shape)
                }.buttonStyle(.plain).accessibilityLabel("查看图片 \(source.media.name)")
            }
        }
        .task(id: source.id) {
            failed = false
            let pixels = Int(((size > 108 ? 240 : size) * displayScale).rounded(.up))
            do {
                let thumbnail = try await store.imageCache.load(source, api: store.api, pixels: pixels)
                try Task.checkCancellation()
                image = thumbnail
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onDisappear { image = nil }
    }
}

struct ImageLightbox: View {
    private struct SharedPhoto {
        let id: String
        let photo: ImageCardPreview
    }

    let store: Store
    let selection: PhotoSelection
    @State private var current: String
    @State private var shared: SharedPhoto?
    @State private var saving = false
    @State private var savedID: String?
    @State private var saveError: String?
    @State private var focusAfterEdit = false
    @Environment(\.dismiss) private var dismiss

    init(store: Store, selection: PhotoSelection) {
        self.store = store
        self.selection = selection
        _current = State(initialValue: selection.id)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            pages
            controls
        }
        .overlay(alignment: .bottom) { editBar }
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.success, trigger: savedID) { _, id in id != nil }
        .alert("无法保存图片", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(saveError ?? "") }
        .onDisappear { if focusAfterEdit { store.requestedInput += 1 } }
    }

    private var pages: some View {
        TabView(selection: $current) {
            ForEach(selection.photos) { source in
                PhotoPage(store: store, source: source, selected: current == source.id, share: { photo in
                    guard current == source.id else { return }
                    shared = photo.map { SharedPhoto(id: source.id, photo: $0) }
                }, close: { dismiss() })
                .tag(source.id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 12) {
            HStack {
                Button("关闭", systemImage: "xmark") { dismiss() }
                Spacer()
                if selection.photos.count > 1,
                   let index = selection.photos.firstIndex(where: { $0.id == current }) {
                    Text("\(index + 1) / \(selection.photos.count)").monospacedDigit()
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                }
                Spacer()
                if let shared, shared.id == current, let source = selection.photos.first(where: { $0.id == current }) {
                    saveButton
                    let preview = Image(uiImage: shared.photo.display)
                    ShareLink(item: SharedImage(store: store, source: source), preview: SharePreview("图片", image: preview)) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                } else { Color.clear.frame(width: 44, height: 44) }
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
            .padding(.horizontal, 16).padding(.top, 8)
        }
    }

    @ViewBuilder private var editBar: some View {
        if shared?.id == current, let source = selection.photos.first(where: { $0.id == current }) {
            GlassEffectContainer {
                EditImageButton(store: store, source: source) {
                    focusAfterEdit = true
                    dismiss()
                }
                .buttonStyle(.glass).controlSize(.large)
            }.padding(.bottom, 14)
        }
    }

    private var saveButton: some View {
        Button {
            guard let source = selection.photos.first(where: { $0.id == current }) else { return }
            saving = true
            Task {
                defer { saving = false }
                do {
                    let bytes = try await store.imageCache.original(source, api: store.api)
                    try await Self.savePhoto(bytes)
                    savedID = source.id
                    try? await Task.sleep(for: .seconds(1.5))
                    savedID = nil
                } catch {
                    saveError = (error as? APIError)?.message ?? "请检查相册权限与可用存储空间后重试。"
                }
            }
        } label: {
            if saving && savedID == nil { ProgressView().controlSize(.small) }
            else { Image(systemName: savedID == current ? "checkmark" : "arrow.down.to.line") }
        }
        .disabled(saving)
        .accessibilityLabel(savedID == current ? "已保存" : "保存到相册")
    }

    nonisolated private static func savePhoto(_ data: Data) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw APIError("请在系统设置中允许 DotChat 向相册添加照片。") }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }
}

struct EditImageButton: View {
    let store: Store
    let source: PhotoSource
    let finish: () -> Void
    @State private var preparing = false
    @State private var failure: String?

    var body: some View {
        Button {
            preparing = true
            Task {
                defer { preparing = false }
                do {
                    try await store.editImage(source)
                    finish()
                } catch is CancellationError {
                } catch {
                    failure = (error as? APIError)?.message ?? "无法载入参考图，请重试。"
                }
            }
        } label: {
            if preparing { ProgressView() }
            else { Label("编辑", systemImage: "wand.and.stars") }
        }
        .buttonBorderShape(.capsule)
        .disabled(preparing)
        .alert("无法编辑图片", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }
}

private struct PhotoPage: View {
    let store: Store
    let source: PhotoSource
    let selected: Bool
    let share: (ImageCardPreview?) -> Void
    let close: () -> Void
    @State private var photo: ImageCardPreview?
    @State private var failed = false

    var body: some View {
        Group {
            if selected, let photo { ZoomableImageView(image: photo.display, close: close) }
            else if failed { Label(source.media.name, systemImage: "photo") }
            else if let poster = store.imageCache.placeholder(source) {
                Image(uiImage: poster).resizable().scaledToFit()
            } else { ProgressView().tint(.white) }
        }
        .task(id: selected ? source.id : nil) {
            guard selected else { photo = nil; return }
            share(photo)
            guard photo == nil else { return }
            failed = false
            do {
                let result = try await store.imageCache.lightbox(source, api: store.api)
                try Task.checkCancellation()
                photo = result
                share(result)
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onDisappear { photo = nil }
    }
}

private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeUIView(context: Context) -> Viewer {
        let view = Viewer(frame: .zero)
        view.photo.image = image
        return view
    }

    func updateUIView(_ view: Viewer, context: Context) {
        if view.photo.image !== image {
            view.photo.image = image
            view.lastSize = .zero
            view.setNeedsLayout()
        }
        view.close = close
        view.animateZoom = !reduced
    }

    final class Viewer: UIScrollView, UIScrollViewDelegate {
        let photo = UIImageView()
        var close: (() -> Void)?
        var animateZoom = true
        private lazy var down = UIPanGestureRecognizer(target: self, action: #selector(dragDown(_:)))
        var lastSize = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 5
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            photo.contentMode = .scaleAspectFit
            addSubview(photo)
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggle(_:)))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
            down.maximumNumberOfTouches = 1
            addGestureRecognizer(down)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard lastSize != bounds.size, bounds.width > 0, bounds.height > 0, let size = photo.image?.size else { return }
            lastSize = bounds.size
            setZoomScale(1, animated: false)
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            photo.frame = CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale))
            contentSize = photo.frame.size
            centerImage()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }
        private func centerImage() {
            let x = max(0, (bounds.width - photo.frame.width) / 2)
            let y = max(0, (bounds.height - photo.frame.height) / 2)
            contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === down {
                let velocity = down.velocity(in: self)
                return zoomScale <= 1 && velocity.y > abs(velocity.x) * 1.4
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        @objc private func dragDown(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .ended, zoomScale <= 1 else { return }
            if gesture.translation(in: self).y > 85 || gesture.velocity(in: self).y > 700 { close?() }
        }
        @objc private func toggle(_ tap: UITapGestureRecognizer) {
            if zoomScale > 1 { setZoomScale(1, animated: animateZoom); return }
            let point = tap.location(in: photo)
            let w = bounds.width / 2.5, h = bounds.height / 2.5
            zoom(to: CGRect(x: point.x - w/2, y: point.y - h/2, width: w, height: h), animated: animateZoom)
        }
    }
}
