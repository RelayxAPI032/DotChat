import Foundation

/// A single writer (the serial URLSession delegate queue or the Base64
/// decoder). The read-only mapping outlives the directory entry on iOS.
final class ImageScratch: Sendable {
    private let url: URL
    private let handle: FileHandle

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("dot-image-" + UUID().uuidString)
        do {
            try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUnlessOpen])
            handle = try FileHandle(forWritingTo: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw Self.storageError
        }
    }

    static var storageError: APIError { APIError("无法暂存图片，请检查设备可用空间或解锁后重试。") }

    func append(_ data: Data) throws {
        do { try handle.write(contentsOf: data) }
        catch { throw Self.storageError }
    }

    func mapped() throws -> Data {
        do {
            try handle.close()
            let bytes = try Data(contentsOf: url, options: .alwaysMapped)
            // Release the filesystem entry immediately, including for files
            // still referenced by a completed transfer's continuation.
            try? FileManager.default.removeItem(at: url)
            return bytes
        } catch { throw Self.storageError }
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }
}

/// Keep large Base64 strings out of JSONDecoder's String allocations. Decode
/// the surrounding envelope with Foundation as usual, including its field
/// names and array order. Only the selected string may supply image bytes.
enum ImagePayload: Sendable {
    case image(Data)
    case location(String)

    private struct ResultBody: Decodable {
        struct Entry: Decodable { let b64_json: String?; let url: String? }
        let data: [Entry]
    }

    private static let metadataLimit = 4 * 1024 * 1024
    private static var invalid: APIError { APIError("接口没有返回可用的图像数据，请检查模型和图片格式。") }

    static func parse(_ data: Data) throws -> Self {
        try Task.checkCancellation()
        let marker = UUID().uuidString
        var envelope = data
        var payload: Range<Int>?
        if data.count > metadataLimit {
            let range = try largeString(in: data)
            guard data.count - range.count <= metadataLimit else { throw invalid }
            payload = range
            envelope = Data(data[..<range.lowerBound])
            envelope.append(contentsOf: marker.utf8)
            envelope.append(data[range.upperBound...])
        }
        guard let first = (try? JSONDecoder().decode(ResultBody.self, from: envelope))?.data.first else {
            throw invalid
        }
        let encoded = first.b64_json.flatMap { $0.isEmpty ? nil : $0 }
        guard let value = encoded ?? first.url, !value.isEmpty else { throw invalid }
        if value == marker, let payload {
            return .image(try decode(data, range: payload, requireDataURL: encoded == nil))
        }
        let dataURL = value.prefix(11).lowercased() == "data:image/"
        if encoded == nil && !dataURL { return .location(value) }
        let raw = dataURL ? value.drop(while: { $0 != "," }).dropFirst() : value[...]
        guard !dataURL || value.prefix(256).lowercased().contains(";base64,"),
              let bytes = Data(base64Encoded: String(raw), options: .ignoreUnknownCharacters),
              !bytes.isEmpty else { throw invalid }
        return .image(bytes)
    }

    // Locate the single large string in an n=1 response. Skip escaped quotes
    // and keep both delimiters so the remaining JSON is still validated.
    private static func largeString(in data: Data) throws -> Range<Int> {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Range<Int> in
            var start: Int?
            var index = 0
            while index < bytes.count {
                if index.isMultiple(of: 262144) { try Task.checkCancellation() }
                if bytes[index] == 34 {
                    if let lower = start {
                        if index - lower > 512 * 1024 {
                            return (data.startIndex + lower)..<(data.startIndex + index)
                        }
                        start = nil
                    } else { start = index + 1 }
                } else if start != nil && bytes[index] == 92 {
                    index += 1
                }
                index += 1
            }
            throw invalid
        }
    }

    private static func decode(_ data: Data, range: Range<Int>, requireDataURL: Bool) throws -> Data {
        let scratch = try ImageScratch()
        var index = range.lowerBound
        var total = 0
        var pending = Data()
        let decoder = JSONDecoder()
        while index < range.upperBound {
            try Task.checkCancellation()
            var end = min(index + 256 * 1024, range.upperBound)
            // A JSON escape is at most six bytes (\uXXXX). Never split one.
            if end < range.upperBound,
               let slash = data[(end - 5)..<end].lastIndex(of: 92),
               slash == end - 1 || data[slash + 1] == 117 {
                end = slash
            }
            var chunk = Data(data[index..<end])
            if chunk.contains(92) {
                chunk.insert(34, at: 0)
                chunk.append(34)
                guard let string = try? decoder.decode(String.self, from: chunk) else { throw invalid }
                chunk = Data(string.utf8)
            }
            if index == range.lowerBound {
                if String(decoding: chunk.prefix(11), as: UTF8.self).lowercased() == "data:image/" {
                    guard let comma = chunk.prefix(256).firstIndex(of: 44),
                          String(decoding: chunk[..<comma], as: UTF8.self).lowercased().hasSuffix(";base64")
                    else { throw invalid }
                    chunk.removeSubrange(...comma)
                } else if requireDataURL { throw invalid }
            }
            if chunk.contains(10) || chunk.contains(13) || chunk.contains(32) || chunk.contains(9) {
                chunk = chunk.filter { $0 != 10 && $0 != 13 && $0 != 32 && $0 != 9 }
            }
            pending.append(chunk)
            let length = pending.count / 4 * 4
            if length > 0 {
                guard let decoded = Data(base64Encoded: pending.prefix(length)) else { throw invalid }
                guard decoded.count <= ImageGenService.downloadLimit - total else {
                    throw ImageGenService.oversizedImage
                }
                try scratch.append(decoded)
                total += decoded.count
                pending = Data(pending.dropFirst(length))
            }
            index = end
        }
        guard total > 0, pending.isEmpty else { throw invalid }
        return try scratch.mapped()
    }
}
