import Foundation
import ImageIO
import Security
import UIKit
import UniformTypeIdentifiers

// Keep the credential and its destination together. Changing providers cannot
// silently reuse an old URL from an independently restored defaults domain.
struct ImageGenConfig: Codable, Sendable, Equatable {
    static let standardModels = ["gpt-image-1", "gpt-image-1.5", "dall-e-3", "gpt-image-1-mini"]
    var baseURL = ""
    var apiKey = ""
    var model = "gpt-image-1"
    var size = "auto"
    var quality = "auto"
    var fetchedModels: [String] = []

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

struct GeneratedImage: Sendable {
    let bytes: Data
    let ext: String
    var mime: String { ext == "png" ? "image/png" : "image/jpeg" }
}

private final class ImageRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Follow secure CDN redirects only for the unauthenticated download.
        let download = task.originalRequest?.value(forHTTPHeaderField: "Authorization") == nil
        let safe = request.url?.scheme == "https" && request.url?.user == nil && request.url?.password == nil
        completionHandler(download && safe ? request : nil)
    }
}

enum ImageGenService {
    static let maxBytes = 12 * 1024 * 1024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 240
        config.timeoutIntervalForResource = 360
        return URLSession(configuration: config, delegate: ImageRedirectPolicy(), delegateQueue: nil)
    }()

    private struct Catalog: Decodable {
        struct Entry: Decodable { let id: String }
        let data: [Entry]
    }
    private struct ResultBody: Decodable {
        struct Entry: Decodable { let b64_json: String?; let url: String? }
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

    @concurrent static func generate(config: ImageGenConfig, prompt: String, attachments: [Attachment]) async throws -> GeneratedImage {
        let config = try config.validated()
        let body = Prompt(model: config.model, prompt: prompt, size: config.size == "auto" ? nil : config.size,
                          quality: config.quality == "auto" ? nil : config.quality)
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
        let data = try await fetch(req, key: config.apiKey, limit: 2 * maxBytes)
        guard let entry = (try? JSONDecoder().decode(ResultBody.self, from: data))?.data.first else {
            throw APIError("接口没有返回图片，请确认模型支持图像生成。")
        }
        let bytes: Data
        if let encoded = entry.b64_json, !encoded.isEmpty {
            bytes = try decode(encoded)
        } else if let raw = entry.url, raw.prefix(11).lowercased().hasPrefix("data:image/") {
            bytes = try decode(raw)
        } else if let raw = entry.url, let url = URL(string: raw), url.user == nil, url.password == nil,
                  url.host != nil, url.scheme?.lowercased() == "https" || sameLocalOrigin(url, req.url) {
            // Never forward the API credential to a signed storage URL.
            bytes = try await fetch(URLRequest(url: url), key: config.apiKey, limit: maxBytes)
        } else { throw APIError("接口没有返回可用的图片或安全下载地址。") }
        try Task.checkCancellation()
        return try normalizedImage(bytes)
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
            let image = try normalizedImage(decode(base64))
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
        guard let bytes = Data(base64Encoded: String(value), options: .ignoreUnknownCharacters) else { throw APIError("图片数据无效。") }
        return bytes
    }

    @concurrent static func reference(_ bytes: Data) async throws -> Attachment {
        let image = try normalizedImage(bytes)
        return Attachment(name: "参考图-\(UUID().uuidString.prefix(8)).\(image.ext)", data: image.bytes.base64EncodedString())
    }

    @concurrent static func encodeImage(_ bytes: Data) async -> String {
        bytes.base64EncodedString()
    }

    private static func normalizedImage(_ bytes: Data) throws -> GeneratedImage {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(source) > 0,
              let uti = CGImageSourceGetType(source), let type = UTType(uti as String), type.conforms(to: .image),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw APIError("无法读取图片，请检查图片格式。") }
        if bytes.count <= maxBytes && max(width, height) <= 6144 && width * height <= 24_000_000 {
            if type == .png { return GeneratedImage(bytes: bytes, ext: "png") }
            if type == .jpeg { return GeneratedImage(bytes: bytes, ext: "jpg") }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(4096, max(width, height))
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw APIError("无法转换图片格式。") }
        let image = UIImage(cgImage: cg)
        if let png = image.pngData(), png.count <= maxBytes { return GeneratedImage(bytes: png, ext: "png") }
        for quality: CGFloat in [0.94, 0.82, 0.65] {
            if let jpg = image.jpegData(compressionQuality: quality), jpg.count <= maxBytes {
                return GeneratedImage(bytes: jpg, ext: "jpg")
            }
        }
        throw APIError("图片超过 12 MiB，请选择较小尺寸。")
    }

    private static func fetch(_ req: URLRequest, key: String, limit: Int) async throws -> Data {
        do {
            let (stream, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else { throw APIError("图像服务响应无效。") }
            let success = (200..<300).contains(http.statusCode)
            let cap = success ? limit : 64 * 1024
            let tooLarge = APIError(limit == maxBytes ? "下载的图片超过 12 MiB。" : "图像服务返回的数据过大。")
            if success && http.expectedContentLength > Int64(cap) { stream.task.cancel(); throw tooLarge }
            var data = Data()
            data.reserveCapacity(min(cap, max(0, Int(http.expectedContentLength))))
            for try await byte in stream {
                if data.count == cap {
                    stream.task.cancel()
                    if success { throw tooLarge }
                    break
                }
                data.append(byte)
            }
            try Task.checkCancellation()
            if !success { throw failure(data, code: http.statusCode, key: key) }
            return data
        } catch let error as APIError { throw error }
        catch {
            try Task.checkCancellation()
            throw APIError("无法连接图像服务，请检查网络和 API 地址后重试。")
        }
    }

    private static func failure(_ data: Data, code: Int, key: String) -> APIError {
        if code == 401 || code == 403 { return APIError("图像服务拒绝访问，请检查密钥和模型权限。") }
        let detail = (try? JSONDecoder().decode(Failure.self, from: data))?.error.message ?? ""
        let safe = detail.replacingOccurrences(of: key, with: "•••")
            .replacingOccurrences(of: #"(?i)(bearer\s+|sk-)[^\s",'<>]+"#, with: "•••", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let reason = safe.isEmpty ? "请检查接口地址和模型设置。" : String(safe.prefix(180))
        return APIError("图像服务请求失败（\(code)）\(reason)")
    }
}
