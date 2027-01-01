import Foundation
import ImageIO
import Security
import UIKit
import UniformTypeIdentifiers
import os

enum ImageAspect: String, CaseIterable, Codable, Sendable {
    case auto, square = "1:1", landscape = "4:3", portrait = "3:4", wide = "16:9", tall = "9:16", custom

    var title: String {
        switch self {
        case .auto: "自动"
        case .custom: "自定义"
        default: rawValue
        }
    }
}

enum ImageResolution: String, CaseIterable, Codable, Sendable {
    case auto, one = "1K", two = "2K", four = "4K", eight = "8K"

    var title: String { self == .auto ? "自动" : rawValue }
    var menuTitle: String { self == .eight ? "8K · Nano 香蕉 3 预设" : title }
}

enum ImageEffort: String, CaseIterable, Codable, Sendable {
    case auto, low, medium, high
    var title: String { ModelOption.label(rawValue) }
}

struct ImageRatio: Codable, Sendable, Equatable {
    let width: Int
    let height: Int
    private enum CodingKeys: String, CodingKey { case width, height }

    init(width: Int, height: Int) {
        let w = min(100, max(1, width))
        let h = min(100, max(1, height))
        self.width = min(w, h * 4)
        self.height = min(h, w * 4)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(width: values.decode(Int.self, forKey: .width), height: values.decode(Int.self, forKey: .height))
    }

    var title: String { "\(width):\(height)" }
}

// These are the only preferences shared by the composer and settings.
// They can be picked before a provider has been configured.
struct ImageOptions: Codable, Sendable, Equatable {
    var size: ImageAspect = .auto
    var customRatio = ImageRatio(width: 3, height: 2)
    var resolution: ImageResolution = .auto
    var thinkingEffort: ImageEffort = .auto

    var sizeTitle: String { size == .custom ? customRatio.title : size.title }
}

// Keep the credential and its destination together. Changing providers cannot
// silently reuse an old URL from an independently restored defaults domain.
struct ImageGenConfig: Codable, Sendable, Equatable {
    static let standardModels = ["gpt-image-1", "gpt-image-1.5", "dall-e-3", "gpt-image-1-mini", "nano-banana-3"]
    var baseURL = ""
    var apiKey = ""
    var model = "gpt-image-1"
    var options = ImageOptions()
    var fetchedModels: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case baseURL, apiKey, model, fetchedModels, size, customRatio, resolution, thinkingEffort, quality
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        apiKey = try values.decode(String.self, forKey: .apiKey)
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? "gpt-image-1"
        fetchedModels = try values.decodeIfPresent([String].self, forKey: .fetchedModels) ?? []
        options.resolution = (try? values.decode(ImageResolution.self, forKey: .resolution)) ?? .auto
        options.thinkingEffort = (try? values.decode(ImageEffort.self, forKey: .thinkingEffort))
            ?? (try? values.decode(ImageEffort.self, forKey: .quality)) ?? .auto
        if let ratio = try? values.decode(ImageRatio.self, forKey: .customRatio) { options.customRatio = ratio }
        let size = try values.decodeIfPresent(String.self, forKey: .size) ?? "auto"
        switch size {
        case "1024x1024": options.size = .square
        case "1536x1024", "1024x1536":
            options.size = .custom
            options.customRatio = size == "1536x1024" ? ImageRatio(width: 3, height: 2) : ImageRatio(width: 2, height: 3)
        default: options.size = ImageAspect(rawValue: size) ?? .auto
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(baseURL, forKey: .baseURL)
        try values.encode(apiKey, forKey: .apiKey)
        try values.encode(model, forKey: .model)
        try values.encode(fetchedModels, forKey: .fetchedModels)
        try values.encode(options.size, forKey: .size)
        try values.encode(options.customRatio, forKey: .customRatio)
        try values.encode(options.resolution, forKey: .resolution)
        try values.encode(options.thinkingEffort, forKey: .thinkingEffort)
    }

    var configured: Bool { !apiKey.isEmpty && (try? Self.normalized(baseURL)) != nil }
    var models: [String] {
        var seen = Set<String>()
        return (Self.standardModels + fetchedModels + [model]).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func normalized(_ address: String) throws -> URL {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = APIError("请填写有效的 HTTPS 或 HTTP 地址，不含账号、查询参数或片段。")
        guard !raw.contains(where: \.isWhitespace), !raw.contains("\\"),
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              scheme == "https" || scheme == "http",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else { throw invalid }
        var path = parts.path.split(separator: "/").map(String.init)
        guard !path.contains(".."), !path.contains(".") else { throw invalid }
        if path.suffix(2).elementsEqual(["images", "generations"]) ||
           path.suffix(2).elementsEqual(["images", "edits"]) {
            path.removeLast(2)
        } else if path.last == "models" { path.removeLast() }
        if path.last?.range(of: #"^v[0-9]+$"#, options: .regularExpression) == nil {
            path.append("v1")
        }
        parts.scheme = scheme
        parts.path = "/" + path.joined(separator: "/")
        guard let url = parts.url else { throw invalid }
        return url
    }

    func validated() throws -> Self {
        var value = self
        value.baseURL = try Self.normalized(baseURL).absoluteString
        value.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.apiKey.isEmpty, value.apiKey.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw APIError("请输入有效的 API 密钥。") }
        value.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.model.isEmpty { value.model = "gpt-image-1" }
        return value
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "io.dotchat.mobile") + ".imagegen",
         kSecAttrAccount as String: "provider"]
    }

    static func load() -> Self {
        var key = query
        key[kSecReturnData as String] = true
        key[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(key as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save() throws -> Self {
        let value = try validated()
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(value),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = Self.query.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw APIError("无法保存到钥匙串，请解锁设备后重试。") }
        return value
    }

    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw APIError("无法从钥匙串清除密钥。") }
    }
}

private struct ImageFile: Sendable {
    let bytes: Data
    let ext: String
    var mime: String { ext == "png" ? "image/png" : "image/jpeg" }
}

struct ImageDownloadFailure: Error, Sendable {
    // Signed provider URLs are process-local and must never enter a journal.
    let url: URL
    let error: APIError
}

struct GeneratedImage: Sendable {
    let bytes: Data
    let ext: String?
    let preview: ImageCardPreview
}

final class ImageCardPreview: Sendable {
    let display: UIImage
    let cost: Int

    init(display: CGImage) {
        self.display = UIImage(cgImage: display)
        cost = display.bytesPerRow * display.height
    }
}

// One delegate for the pooled ephemeral session. Registration and cancellation
// can race the serial delegate queue. Only the caller removing a transfer may
// resume it, and never while the lock is held.
private final class ImageTransferDelegate: NSObject, URLSessionDataDelegate {
    struct Response: Sendable {
        var status = 0
        var bytes = Data()
        var file: ImageScratch?
        var received = 0
    }

    private struct Transfer: Sendable {
        let continuation: CheckedContinuation<Response, any Error>
        let limit: Int
        var response = Response()
        var success: Bool { (200..<300).contains(response.status) }
        var cap: Int { success ? limit : 64 * 1024 }

        mutating func configure(status: Int, length: Int64) -> Int {
            response.status = status
            if !success { response.file = nil }
            if response.file == nil, length > 0, length <= Int64(cap) {
                response.bytes.reserveCapacity(Int(length))
            }
            return cap
        }

        mutating func append(_ chunk: Data) -> Bool {
            guard chunk.count <= cap - response.received else { return false }
            response.received += chunk.count
            if response.file == nil { response.bytes.append(chunk) }
            return true
        }
    }

    private let transfers = OSAllocatedUnfairLock(initialState: [Int: Transfer]())

    func read(_ task: URLSessionDataTask, limit: Int) async throws -> Response {
        let id = task.taskIdentifier
        let file = limit > 4 * 1024 * 1024 ? try ImageScratch() : nil
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfers.withLock {
                    $0[id] = Transfer(continuation: continuation, limit: limit, response: Response(file: file))
                }
                // The cancellation handler might have run before registration.
                if Task.isCancelled { cancel(task) } else { task.resume() }
            }
        } onCancel: {
            self.cancel(task)
        }
    }

    private func cancel(_ task: URLSessionTask) {
        finish(task, error: CancellationError(), cancel: true)
    }

    private func finish(_ task: URLSessionTask, error: (any Error)? = nil, cancel: Bool = false) {
        let id = task.taskIdentifier
        guard let transfer = transfers.withLock({ $0.removeValue(forKey: id) }) else { return }
        if cancel { task.cancel() }
        if let error { transfer.continuation.resume(throwing: error) }
        else { transfer.continuation.resume(returning: transfer.response) }
    }

    private static func tooLarge(_ limit: Int) -> APIError {
        limit >= ImageGenService.downloadLimit ? ImageGenService.oversizedImage : APIError("图像服务返回的数据过大。")
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(dataTask, error: APIError("图像服务响应无效。"))
            completionHandler(.cancel)
            return
        }
        let id = dataTask.taskIdentifier
        let status = http.statusCode
        let length = http.expectedContentLength
        let cap = transfers.withLock { pending in
            pending[id]?.configure(status: status, length: length)
        }
        guard let cap else { completionHandler(.cancel); return }
        if (200..<300).contains(status) && length > Int64(cap) {
            finish(dataTask, error: Self.tooLarge(cap))
            completionHandler(.cancel)
        } else if ImageGenService.timeoutCodes.contains(status) {
            // A proxy's HTML error page is irrelevant and may itself stall.
            finish(dataTask)
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        // The delegate queue is serial. Keep disk I/O outside the lock so
        // cancellation (including a tap on Stop) never waits on a file write.
        let result = transfers.withLock { pending -> (ImageScratch?, Transfer?) in
            guard let accepted = pending[id]?.append(data) else { return (nil, nil) }
            return accepted ? (pending[id]?.response.file, nil) : (nil, pending[id])
        }
        if let exceeded = result.1 {
            finish(dataTask, error: exceeded.success ? Self.tooLarge(exceeded.limit) : nil, cancel: true)
        } else if let file = result.0 {
            do { try file.append(data) }
            catch { finish(dataTask, error: error, cancel: true) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task, error: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Follow secure CDN redirects only for the unauthenticated download.
        let download = task.originalRequest?.value(forHTTPHeaderField: "Authorization") == nil
        let safe = request.url?.scheme == "https" && request.url?.user == nil && request.url?.password == nil
        completionHandler(download && safe ? request : nil)
    }
}

enum ImageGenService {
    // The paired server stores up to 12 MiB per result. A provider may return
    // more, and JSON needs separate headroom for a base64 envelope.
    static let maxBytes = 12 * 1024 * 1024
    static let downloadLimit = 256 * 1024 * 1024
    static var oversizedImage: APIError { APIError("单张图片最多支持 256 MiB，请降低输出尺寸。") }
    private static let processor = ImageProcessor()

    // Different conversations can receive 8K images at the same time. Keep
    // the expensive ImageIO work serial without blocking network transfers.
    private actor ImageProcessor {
        func prepareResult(_ bytes: Data) throws -> GeneratedImage {
            try autoreleasepool {
                let source = try validatedSource(bytes)
                let type = CGImageSourceGetType(source).map { $0 as String }
                let ext = type == UTType.png.identifier ? "png" : type == UTType.jpeg.identifier ? "jpg" : nil
                let image = try downsample(source, maxDimension: 1440)
                return GeneratedImage(bytes: bytes, ext: ext, preview: ImageCardPreview(display: image))
            }
        }

        func normalizedBytes(_ bytes: Data, forEdit: Bool) throws -> Data {
            try autoreleasepool { try normalizedImage(bytes, forEdit: forEdit).bytes }
        }
    }
    fileprivate static let timeoutCodes: Set<Int> = [408, 502, 504, 524]
    private static let transfers = ImageTransferDelegate()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 420
        return URLSession(configuration: config, delegate: transfers, delegateQueue: nil)
    }()

    private struct Catalog: Decodable {
        struct Entry: Decodable { let id: String }
        let data: [Entry]
    }
    private struct Failure: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }
    private struct Prompt: Encodable {
        let model: String
        let prompt: String
        let n = 1
        let size: String?
        let quality: String?
    }

    // Use only the explicit controls. The prompt is passed through unchanged.
    static func resolveSize(_ options: ImageOptions) -> String? {
        if options.size == .auto && options.resolution == .auto { return nil }
        let square: Int
        let wide: (Int, Int)
        let classic: (Int, Int)
        let longSide: Int
        switch options.resolution {
        case .auto, .one:
            (square, wide, classic, longSide) = (1024, (1344, 768), (1280, 960), 1536)
        case .two:
            (square, wide, classic, longSide) = (2048, (2560, 1440), (2048, 1536), 2304)
        case .four:
            (square, wide, classic, longSide) = (4096, (3840, 2160), (3840, 2880), 3840)
        case .eight:
            (square, wide, classic, longSide) = (8192, (7680, 4320), (7680, 5760), 7680)
        }
        let dimensions: (Int, Int)
        switch options.size {
        case .auto, .square: dimensions = (square, square)
        case .landscape: dimensions = classic
        case .portrait: dimensions = (classic.1, classic.0)
        case .wide: dimensions = wide
        case .tall: dimensions = (wide.1, wide.0)
        case .custom:
            let ratio = options.customRatio
            let longest = max(ratio.width, ratio.height)
            let edge = ratio.width == ratio.height ? square : longSide
            let units = edge / 64
            func pixels(_ part: Int) -> Int { max(1, (units * part + longest / 2) / longest) * 64 }
            dimensions = (pixels(ratio.width), pixels(ratio.height))
        }
        return "\(dimensions.0)x\(dimensions.1)"
    }

    private static func request(_ config: ImageGenConfig, _ path: String) throws -> URLRequest {
        let base = try ImageGenConfig.normalized(config.baseURL)
        var req = URLRequest(url: base.appending(path: path))
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        return req
    }

    @concurrent static func models(_ settings: ImageGenConfig) async throws -> [String] {
        let config = try settings.validated()
        let data = try await fetch(request(config, "models"), key: config.apiKey, limit: 4 * 1024 * 1024)
        guard let list = try? JSONDecoder().decode(Catalog.self, from: data) else { throw APIError("无法识别接口返回的模型列表。") }
        let ids = list.data.map(\.id).filter { !$0.isEmpty && !$0.contains(config.apiKey) }
        return Set(ids).sorted()
    }

    @concurrent static func generate(config: ImageGenConfig, prompt: String, size: String?,
                                     attachments: [Attachment]) async throws -> GeneratedImage {
        let config = try config.validated()
        let effort = config.options.thinkingEffort
        let body = Prompt(model: config.model, prompt: prompt, size: size,
                          quality: effort == .auto ? nil : effort.rawValue)
        var req = try request(config, attachments.isEmpty ? "images/generations" : "images/edits")
        req.httpMethod = "POST"
        if attachments.isEmpty {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        } else {
            let boundary = "DotChat-\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = try multipart(body, files: attachments, boundary: boundary)
        }
        try Task.checkCancellation()
        let payload = try await result(req, key: config.apiKey)
        switch payload {
        case .image(let data):
            return try await processor.prepareResult(data)
        case .location(let raw):
            guard let url = URL(string: raw), url.user == nil, url.password == nil,
                  url.host != nil, url.scheme?.lowercased() == "https" || sameLocalOrigin(url, req.url) else {
                throw APIError("接口没有返回可用的图片或安全下载地址。")
            }
            // Never forward the API credential to a signed storage URL.
            do {
                let data = try await fetch(URLRequest(url: url), key: "", limit: downloadLimit)
                return try await processor.prepareResult(data)
            } catch let error as APIError {
                try Task.checkCancellation()
                throw ImageDownloadFailure(url: url, error: error)
            }
        }
    }

    private static func result(_ request: URLRequest, key: String) async throws -> ImagePayload {
        let data = try await fetch(request, key: key, limit: 2 * downloadLimit)
        return try autoreleasepool { try ImagePayload.parse(data) }
    }

    @concurrent static func retryDownload(_ failure: ImageDownloadFailure) async throws -> GeneratedImage {
        let data = try await fetch(URLRequest(url: failure.url), key: "", limit: downloadLimit)
        return try await processor.prepareResult(data)
    }

    private static func sameLocalOrigin(_ url: URL, _ origin: URL?) -> Bool {
        origin?.scheme == "http" && url.scheme == "http" && url.host == origin?.host && url.port == origin?.port
    }

    private static func multipart(_ body: Prompt, files: [Attachment], boundary: String) throws -> Data {
        var data = Data()
        func append(_ value: String) { data.append(contentsOf: value.utf8) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        field("model", body.model)
        field("prompt", body.prompt)
        field("n", "1")
        if let size = body.size { field("size", size) }
        if let quality = body.quality { field("quality", quality) }
        let name = files.count == 1 ? "image" : "image[]"
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard let base64 = file.data else { throw APIError("请从本机选择参考图片。") }
            // Photos attached before enabling image mode also need a bounded
            // edit upload. An already prepared JPEG passes through unchanged.
            let image = try normalizedImage(decode(base64), forEdit: true)
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"image-\(index).\(image.ext)\"\r\n")
            append("Content-Type: \(image.mime)\r\n\r\n")
            data.append(image.bytes)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return data
    }

    private static func decode(_ raw: String) throws -> Data {
        let value: Substring
        if raw.prefix(5).lowercased() == "data:" {
            guard let comma = raw.firstIndex(of: ","), raw[..<comma].lowercased().hasSuffix(";base64")
            else { throw APIError("图片编码不受支持。") }
            value = raw[raw.index(after: comma)...]
        } else { value = raw[...] }
        let encoded = value.startIndex == raw.startIndex ? raw : String(value)
        guard let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else { throw APIError("图片数据无效。") }
        guard bytes.count <= downloadLimit else { throw oversizedImage }
        return bytes
    }

    @concurrent static func reference(_ bytes: Data) async throws -> Attachment {
        let jpeg = try await referenceJPEG(bytes)
        try Task.checkCancellation()
        return Attachment(name: "参考图-\(UUID().uuidString.prefix(8)).jpg", data: jpeg.base64EncodedString())
    }

    @concurrent static func referenceJPEG(_ bytes: Data) async throws -> Data {
        try await processor.normalizedBytes(bytes, forEdit: true)
    }

    @concurrent static func encodeImage(_ image: GeneratedImage) async throws -> String {
        try Task.checkCancellation()
        let bytes = try await processor.normalizedBytes(image.bytes, forEdit: false)
        try Task.checkCancellation()
        return bytes.base64EncodedString()
    }

    // Limit decoded pixels before rendering. Keep the original encoded image
    // separate for sharing, editing, saving to Photos and synchronization.
    static func makePreview(_ bytes: Data, maxDimension: Int) throws -> ImageCardPreview {
        let image = try downsample(bytes, maxDimension: maxDimension)
        return ImageCardPreview(display: image)
    }

    static func downsample(_ bytes: Data, maxDimension: Int) throws -> CGImage {
        try downsample(validatedSource(bytes), maxDimension: maxDimension)
    }

    private static func downsample(_ source: CGImageSource, maxDimension: Int) throws -> CGImage {
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw APIError("无法读取图片，请检查图片格式。") }
        try Task.checkCancellation()
        return image
    }

    private static func validatedSource(_ bytes: Data) throws -> CGImageSource {
        try Task.checkCancellation()
        guard bytes.count <= downloadLimit else { throw oversizedImage }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, sourceOptions), CGImageSourceGetCount(source) > 0,
              let uti = CGImageSourceGetType(source), let type = UTType(uti as String), type.conforms(to: .image),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw APIError("无法读取图片，请检查图片格式。") }
        guard width <= 32768, height <= 32768, width <= 100_000_000 / height else {
            throw APIError("请选择不超过 1 亿像素、最长边不超过 32768 像素的图片。")
        }
        return source
    }

    private static func normalizedImage(_ bytes: Data, forEdit: Bool = false) throws -> ImageFile {
        let source = try validatedSource(bytes)
        let type = CGImageSourceGetType(source).map { $0 as String }
        if forEdit {
            if type == UTType.jpeg.identifier, bytes.count <= maxBytes,
               let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
               max(width, height) <= 2048 { return ImageFile(bytes: bytes, ext: "jpg") }
            guard let file = try jpeg(source, maxDimension: 2048, qualities: [0.88]) else {
                throw APIError("参考图压缩后仍超过 12 MiB，请选择较小尺寸。")
            }
            return file
        }
        if bytes.count <= maxBytes {
            if type == UTType.png.identifier { return ImageFile(bytes: bytes, ext: "png") }
            if type == UTType.jpeg.identifier { return ImageFile(bytes: bytes, ext: "jpg") }
        }
        // Only the synchronization copy is resized. Bound decoded memory
        // before encoding instead of first expanding an entire 8K raster.
        for edge in [4096, 3072, 2048] {
            if let file = try autoreleasepool(invoking: { try jpeg(source, maxDimension: edge) }) { return file }
        }
        throw APIError("压缩后图片仍超过 12 MiB，请选择较小尺寸。")
    }

    private static func jpeg(_ source: CGImageSource, maxDimension: Int,
                             qualities: [CGFloat] = [0.92, 0.84, 0.72]) throws -> ImageFile? {
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw APIError("无法转换图片格式。") }
        let image = UIImage(cgImage: cg)
        for quality in qualities {
            try Task.checkCancellation()
            if let jpg = autoreleasepool(invoking: { image.jpegData(compressionQuality: quality) }), jpg.count <= maxBytes {
                return ImageFile(bytes: jpg, ext: "jpg")
            }
        }
        return nil
    }

    private static func fetch(_ req: URLRequest, key: String, limit: Int) async throws -> Data {
        do {
            try Task.checkCancellation()
            var request = req
            request.timeoutInterval = 300
            let response = try await transfers.read(session.dataTask(with: request), limit: limit)
            try Task.checkCancellation()
            guard response.status > 0 else { throw APIError("图像服务响应无效。") }
            guard (200..<300).contains(response.status) else {
                throw failure(response.bytes, code: response.status, key: key)
            }
            return try response.file?.mapped() ?? response.bytes
        } catch let error as APIError { throw error }
        catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .timedOut {
                throw APIError("图像服务请求超时，可降低画质或思考强度后重试。")
            }
            throw APIError("无法连接图像服务，请检查网络和 API 地址后重试。")
        }
    }

    private static func failure(_ data: Data, code: Int, key: String) -> APIError {
        if timeoutCodes.contains(code) {
            return APIError("上游接口超时（\(code)），可降低画质或思考强度后重试。", statusCode: code)
        }
        if key.isEmpty { return APIError("图片下载失败（\(code)），请重试或检查图片链接是否已过期。") }
        if code == 401 || code == 403 { return APIError("图像服务拒绝访问，请检查密钥和模型权限。") }
        let detail = (try? JSONDecoder().decode(Failure.self, from: data))?.error.message ?? ""
        let safe = detail.replacingOccurrences(of: key, with: "•••")
            .replacingOccurrences(of: #"(?i)(bearer\s+|sk-)[^\s",'<>]+"#, with: "•••", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let reason = safe.isEmpty ? "请检查接口地址和模型设置。" : String(safe.prefix(180))
        return APIError("图像服务请求失败（\(code)）\(reason)")
    }
}
