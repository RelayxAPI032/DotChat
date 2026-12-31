import Foundation
import CryptoKit

struct Outgoing: Codable, Sendable {
    let id, requestId, text, model, effort, mode, projectId: String
    let attachments: [Attachment]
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

// Queue and composer changes are one atomic transition. Unlike history, these
// files cannot be evicted by iOS. The key and namespace are device-specific.
actor DeliveryJournal {
    private let key: SymmetricKey
    private let url: URL
    private var revision = 0
    private var cleared = false

    init(api: API) {
        let identity = api.url.absoluteString + "\n" + api.token
        let digest = SHA256.hash(data: Data(identity.utf8))
        key = SymmetricKey(data: SHA256.hash(data: Data(("DotChat outbox v1:" + identity).utf8)))
        let name = digest.prefix(16).map { String(format:"%02x", $0) }.joined()
        url = URL.applicationSupportDirectory.appendingPathComponent("delivery-" + name)
    }

    func load() throws -> DeliveryState {
        guard FileManager.default.fileExists(atPath:url.path) else { return DeliveryState() }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf:url))
        let data = try AES.GCM.open(box, using:key)
        return try JSONDecoder().decode(DeliveryState.self, from:data)
    }

    func save(_ state: DeliveryState, revision next: Int) throws {
        guard !cleared else { throw CancellationError() }
        guard next > revision else { return }
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let encoded = try JSONEncoder().encode(state)
        guard let data = try AES.GCM.seal(encoded, using:key).combined else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to:url, options:[.atomic, .completeFileProtectionUnlessOpen])
        revision = next
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }

    func clear() {
        cleared = true
        try? FileManager.default.removeItem(at:url)
    }
}
