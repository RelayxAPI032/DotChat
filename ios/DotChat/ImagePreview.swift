import ImageIO
import SwiftUI
import UIKit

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

@MainActor final class MessageImageCache {
    private let originals = NSCache<NSString, NSData>()
    private var seeds: [String: Task<Data?, Never>] = [:]
    private var generation = UUID()
    private let thumbnails = NSCache<NSString, UIImage>()

    init() {
        originals.totalCostLimit = 48 * 1024 * 1024
        thumbnails.totalCostLimit = 32 * 1024 * 1024
    }

    func clear() {
        generation = UUID()
        for task in seeds.values { task.cancel() }
        seeds.removeAll()
        originals.removeAllObjects()
        thumbnails.removeAllObjects()
    }

    func seed(_ body: Outgoing) {
        for media in MessageMedia.images(body.attachments, project: body.projectId) {
            guard let data = body.attachments[media.index].data else { continue }
            let source = PhotoSource(chat: body.id, message: body.requestId, media: media)
            let key = source.id
            let task = Task.detached(priority: .userInitiated) { Data(base64Encoded: data) }
            seeds[key] = task
            Task { [weak self] in
                let bytes = await task.value
                guard let self, !task.isCancelled else { return }
                seeds[key] = nil
                if let bytes { originals.setObject(bytes as NSData, forKey: key as NSString, cost: bytes.count) }
            }
        }
    }

    private func original(_ source: PhotoSource, api: API) async throws -> Data {
        let key = source.id as NSString
        if let bytes = originals.object(forKey: key) { return bytes as Data }
        let revision = generation
        let data: Data
        if let seed = seeds[source.id], let bytes = await seed.value {
            data = bytes
        } else if let encoded = source.base64 {
            let decoded = await Task.detached(priority: .userInitiated) { Data(base64Encoded: encoded) }.value
            guard let decoded else { throw APIError("图片数据无效") }
            data = decoded
        } else if let path = source.media.path, let project = source.media.projectId {
            data = try await api.raw("/file", query: ["projectId": project, "path": path])
        } else {
            data = try await api.raw("/upload", query: ["chatId": source.chat, "messageId": source.message,
                                                       "index": String(source.media.index)])
        }
        guard revision == generation else { throw CancellationError() }
        originals.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    func load(_ source: PhotoSource, api: API, full: Bool = false) async throws -> UIImage {
        let key = source.id as NSString
        if !full, let photo = thumbnails.object(forKey: key) { return photo }
        let revision = generation
        let bytes = try await original(source, api: api)
        try Task.checkCancellation()
        let image = try await Task.detached(priority: .userInitiated) { () throws -> UIImage in
            if full, let original = UIImage(data: bytes) { return original }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 640
            ]
            guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
            else { throw APIError("无法读取图片") }
            return UIImage(cgImage: thumb)
        }.value
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        if !full {
            thumbnails.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height) * 4)
        }
        return image
    }
}

struct PhotoThumbnail: View {
    let store: Store
    let source: PhotoSource
    let size: CGFloat
    let open: () -> Void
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
            do { image = try await store.imageCache.load(source, api: store.api) }
            catch { if !Task.isCancelled { failed = true } }
        }
    }
}

struct ImageLightbox: View {
    let store: Store
    let selection: PhotoSelection
    @State private var current: String
    @State private var shared: UIImage?
    @Environment(\.dismiss) private var dismiss

    init(store: Store, selection: PhotoSelection) {
        self.store = store
        self.selection = selection
        _current = State(initialValue: selection.id)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            TabView(selection: $current) {
                ForEach(selection.photos) { source in
                    PhotoPage(store: store, source: source, selected: current == source.id,
                              share: { if current == source.id { shared = $0 } }, close: { dismiss() })
                        .tag(source.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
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
                    if let shared {
                        let image = Image(uiImage: shared)
                        ShareLink(item: image, preview: SharePreview("图片", image: image)) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                    } else { Color.clear.frame(width: 44, height: 44) }
                }
                .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                .padding(.horizontal, 16).padding(.top, 8)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct PhotoPage: View {
    let store: Store
    let source: PhotoSource
    let selected: Bool
    let share: (UIImage?) -> Void
    let close: () -> Void
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image { ZoomableImageView(image: image, close: close) }
            else if failed { Label(source.media.name, systemImage: "photo") }
            else { ProgressView().tint(.white) }
        }
        .onChange(of: selected, initial: true) { _, active in
            if active { share(image) }
        }
        .task(id: source.id) {
            guard image == nil else { return }
            failed = false
            do {
                let result = try await store.imageCache.load(source, api: store.api, full: true)
                try Task.checkCancellation()
                image = result
                share(result)
            } catch { if !Task.isCancelled { failed = true } }
        }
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
