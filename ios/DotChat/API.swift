import Foundation
import Security

struct APIError: LocalizedError, Sendable {
    let statusCode: Int?
    let message: String
    var errorDescription: String? { message }

    init(_ message: String, statusCode: Int? = nil) {
        self.message = message
        self.statusCode = statusCode
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct API: Codable, Sendable {
    let url: URL
    let token: String

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Paired addresses are HTTPS origins. Each method supplies its own fixed route.
    static func origin(_ address: String) throws -> URL {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              !value.contains("\\"),
              var parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              (1...65535).contains(parts.port ?? 443) else {
            throw APIError("请填写以 https:// 开头的服务器地址，可以包含端口，请勿附加路径。")
        }
        parts.scheme = "https"
        parts.path = ""
        guard let url = parts.url else { throw APIError("服务器地址无效。") }
        return url
    }

    private func request(
        _ path: String, query: [String: String] = [:], socket: Bool = false
    ) throws -> URLRequest {
        let base = try Self.origin(url.absoluteString)
        guard path.hasPrefix("/"), !path.contains("//"), !path.contains(".."),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw APIError("请求地址无效。") }
        if socket { parts.scheme = "wss" }
        parts.path = path
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            // Fastify parses an unescaped plus as a space, including in file names.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let destination = parts.url else { throw APIError("请求地址无效。") }
        var request = URLRequest(url: destination)
        if path != "/pair" {
            guard !token.isEmpty else { throw APIError("请先配对服务器。") }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func socket() throws -> URLSessionWebSocketTask {
        let task = Self.session.webSocketTask(with: try request("/events", socket: true))
        task.maximumMessageSize = 16 * 1024 * 1024
        return task
    }

    func raw(_ path: String, query: [String: String] = [:]) async throws -> Data {
        try await perform(request(path, query: query))
    }

    func libraryImage(_ id: String, thumbnail: Bool) async throws -> Data {
        var req = try request("/library/image", query: ["id": id, "size": thumbnail ? "thumb" : "preview"])
        req.timeoutInterval = thumbnail ? 8 : 14
        return try await perform(req)
    }

    @concurrent func get<T: Decodable & Sendable>(
        _ path: String, query: [String: String] = [:]
    ) async throws -> T {
        try decode(await raw(path, query: query))
    }

    @concurrent func post<B: Encodable & Sendable, T: Decodable & Sendable>(
        _ path: String, _ body: B
    ) async throws -> T {
        var req = try request(path)
        req.httpMethod = "POST"
        // The first frame also waits for a cold Chromium launch and navigation.
        if path == "/dots/browser/login" { req.timeoutInterval = 60 }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        req.httpBody = try encoder.encode(body)
        return try decode(await perform(req))
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw APIError("无法读取服务器的响应，请检查服务器地址和版本。") }
    }

    private struct Failure: Decodable {
        let message: String?
        let error: String?
    }

    private func perform(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await Self.session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError("服务器没有返回有效响应。") }
        let status = http.statusCode
        switch status {
        case 200..<300: return data
        case 300..<400:
            throw APIError("服务器要求重定向，请直接填写最终 HTTPS 地址。", statusCode: status)
        case 401:
            let message = req.url?.path == "/pair" ? "配对码错误或已过期，请重新生成。" : "设备授权已失效，请重新配对。"
            throw APIError(message, statusCode: status)
        case 413: throw APIError("附件过大，请减小文件后重试。", statusCode: status)
        case 429: throw APIError("请求过于频繁，请稍后重试。", statusCode: status)
        default:
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            let detail = failure?.message ?? failure?.error
            throw APIError(detail.map { String($0.prefix(512)) } ?? "服务器请求失败（\(status)）。", statusCode: status)
        }
    }

    private struct Device: Decodable, Sendable { let token: String }

    static func pair(address: String, code: String) async throws -> API {
        let url = try origin(address)
        guard code.count == 12, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw APIError("请输入服务器生成的 12 位数字配对码。")
        }
        let device: Device = try await API(url: url, token: "").post("/pair", ["code": code])
        guard !device.token.isEmpty, device.token.utf8.count <= 1024,
              device.token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw APIError("服务器返回的设备凭证无效。")
        }
        let api = API(url: url, token: device.token)
        do { try api.save() }
        catch {
            // Avoid leaving an orphaned authorization on a device without a working keychain.
            let _: Ack? = try? await api.post("/logout", [String: String]())
            throw error
        }
        return api
    }

    private static var key: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "io.dotchat.mobile") + ".device",
            kSecAttrAccount as String: "paired-server"
        ]
    }

    private func save() throws {
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(self),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(Self.key as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let item = Self.key.merging(values) { _, value in value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw APIError("无法将设备凭证存入钥匙串，请检查应用签名后重新配对（\(status)）。")
        }
    }

    static func load() -> API? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(API.self, from: data)
    }

    static func clear() {
        SecItemDelete(key as CFDictionary)
    }
}
