import Foundation
import CryptoKit

struct Outgoing: Codable, Sendable {
    let id, requestId, text, model, effort, mode, projectId: String
    let attachments: [Attachment]
    var sentAt: Int64?
}

struct PendingSend: Codable, Sendable {
    let body: Outgoing
    let chat: Chat
    let created: Int64
    var failure: String?
    var automatic = true
    var local: Message {
        Message(id: body.requestId, role: "user", text: body.text, created: created,
                files: body.attachments.map(\.name),
                media: MessageMedia.images(body.attachments, project: body.projectId))
    }
}

struct Composition: Codable, Sendable {
    var chat: Chat
    var text: String
    var attachments: [Attachment]
    var modified = Date()
}

struct DeliveryState: Codable, Sendable {
    var pending: [String: PendingSend] = [:]
    var drafts: [String: Composition] = [:]
    var cancellations: [String: String] = [:] // requestID -> chatID
    var model = ""
    var effort = ""
}

private extension DeliveryState {
    // Keep journal references out of the live composer and the HTTP request.
    func mappingAttachments(_ transform: (Attachment) throws -> Attachment?) rethrows -> Self {
        var result = self
        for (id, draft) in drafts where !draft.attachments.isEmpty {
            result.drafts[id]?.attachments = try draft.attachments.compactMap(transform)
        }
        for (id, item) in pending where !item.body.attachments.isEmpty {
            let body = item.body
            let files = try body.attachments.compactMap(transform)
            let copy = Outgoing(id: body.id, requestId: body.requestId, text: body.text, model: body.model,
                                effort: body.effort, mode: body.mode, projectId: body.projectId, attachments: files,
                                sentAt: body.sentAt)
            // A missing attachment must never turn a queued request into an automatic partial send.
            let incomplete = files.count != body.attachments.count
            result.pending[id] = PendingSend(
                body: copy, chat: item.chat, created: item.created,
                failure: incomplete ? "部分附件无法恢复，已暂停发送。请取消发送后重新添加附件。" : item.failure,
                automatic: !incomplete && item.automatic
            )
        }
        return result
    }
}

// Queue and composer changes are one atomic transition. Unlike history, these
// files cannot be evicted by iOS. The key and namespace are device-specific.
actor DeliveryJournal {
    private static let blobPrefix = "$dotchat-blob:"
    private static let inlineLimit = 16 * 1024

    // Hash only a bounded sample for lookup. String equality recognizes shared
    // storage and still distinguishes different files with matching ends.
    private struct BlobKey: Hashable, Sendable {
        let byteCount: Int
        let value: String

        init(_ value: String) {
            byteCount = value.utf8.count
            self.value = value
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(byteCount)
            hasher.combine(value.prefix(24))
            hasher.combine(value.suffix(24))
        }
    }

    private let key: SymmetricKey
    private let url: URL
    private let blobDirectory: URL
    private var persistedBlobs = Set<String>()
    private var references: [BlobKey: String] = [:]
    private var blobDirectoryReady = false
    private var revision = 0
    private var cleared = false

    init(api: API) {
        let identity = api.url.absoluteString + "\n" + api.token
        let digest = SHA256.hash(data: Data(identity.utf8))
        key = SymmetricKey(data: SHA256.hash(data: Data(("DotChat outbox v1:" + identity).utf8)))
        let name = digest.prefix(16).map { String(format:"%02x", $0) }.joined()
        url = URL.applicationSupportDirectory.appendingPathComponent("delivery-" + name)
        blobDirectory = URL.applicationSupportDirectory.appendingPathComponent("delivery-blobs-" + name, isDirectory: true)
    }

    func load() throws -> DeliveryState {
        blobDirectoryReady = false
        guard !cleared, let encrypted = try contentsIfPresent(at: url) else {
            references.removeAll()
            persistedBlobs.removeAll()
            return DeliveryState()
        }
        let box = try AES.GCM.SealedBox(combined: encrypted)
        let data = try AES.GCM.open(box, using: key)
        let state = try JSONDecoder().decode(DeliveryState.self, from: data)
        var restored: [String: String] = [:]
        let result = try state.mappingAttachments { file in
            // Inline v1 attachments (and small new ones) pass through unchanged.
            guard let ref = file.data, ref.hasPrefix(Self.blobPrefix) else { return file }
            let name = String(ref.dropFirst(Self.blobPrefix.count))
            guard Self.isBlobName(name) else { return nil }
            if restored[name] == nil {
                let path = blobDirectory.appendingPathComponent(name)
                guard let bytes = try contentsIfPresent(at: path),
                      let box = try? AES.GCM.SealedBox(combined: bytes),
                      let plain = try? AES.GCM.open(box, using: key, authenticating: Data(ref.utf8)),
                      let value = String(data: plain, encoding: .utf8) else { return nil }
                restored[name] = value
            }
            var copy = file
            copy.data = restored[name]
            return copy
        }
        persistedBlobs = Set(restored.keys)
        references.removeAll()
        for (name, value) in restored { references[BlobKey(value)] = name }
        return result
    }

    func save(_ state: DeliveryState, revision next: Int) throws {
        guard !cleared else { throw CancellationError() }
        guard next > revision else { return }
        try Task.checkCancellation()
        let firstSave = revision == 0
        if firstSave {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var live: [BlobKey: String] = [:]
        let compact = try state.mappingAttachments { file in
            guard let value = file.data else { return file }
            let lookup = BlobKey(value)
            guard lookup.byteCount > Self.inlineLimit else { return file }
            let name: String
            if let known = references[lookup] ?? live[lookup] {
                name = known
            } else {
                name = try persistBlob(value)
            }
            live[lookup] = name
            var copy = file
            copy.data = Self.blobPrefix + name
            return copy
        }

        // Keep the new digests for a retry even if the journal write fails.
        // Only a successful atomic replacement may retire the previous blobs.
        references = live
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        try writeEncrypted(encoder.encode(compact), to: url)
        revision = next
        collectBlobs(keeping: Set(live.values), scan: firstSave || next.isMultiple(of: 64))
    }

    private func persistBlob(_ value: String) throws -> String {
        let bytes = Data(value.utf8)
        let name = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard !persistedBlobs.contains(name) else { return name }
        if !blobDirectoryReady {
            try FileManager.default.createDirectory(at: blobDirectory, withIntermediateDirectories: true)
            try excludeFromBackup(blobDirectory)
            blobDirectoryReady = true
        }
        // Authenticate the reference as well as the contents to bind each file to its name.
        try writeEncrypted(bytes, to: blobDirectory.appendingPathComponent(name), authenticating: Self.blobPrefix + name)
        persistedBlobs.insert(name)
        return name
    }

    private func writeEncrypted(_ bytes: Data, to file: URL, authenticating reference: String = "") throws {
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(reference.utf8))
        guard let data = box.combined else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
        try? excludeFromBackup(file)
    }

    private func excludeFromBackup(_ url: URL) throws {
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    private func contentsIfPresent(at file: URL) throws -> Data? {
        // Propagate protection and I/O errors so a locked device cannot overwrite
        // a valid journal with a partially restored one.
        do { return try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func isBlobName(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func collectBlobs(keeping live: Set<String>, scan: Bool) {
        let manager = FileManager.default
        var unused = persistedBlobs.subtracting(live)
        // Also reclaim files left by a crash between blob and journal writes.
        if scan, let names = try? manager.contentsOfDirectory(atPath: blobDirectory.path) {
            for name in names where Self.isBlobName(name) && !live.contains(name) { unused.insert(name) }
        }
        for name in unused { try? manager.removeItem(at: blobDirectory.appendingPathComponent(name)) }
        persistedBlobs = live
    }

    func clear() {
        cleared = true
        references.removeAll()
        persistedBlobs.removeAll()
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: blobDirectory)
    }
}
