import Foundation

struct Project: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var writable: Bool
}
struct Ack: Codable, Sendable { var ok: Bool }
struct ModelOption: Codable, Identifiable, Sendable {
    var id: String
    var efforts: [String]
    var isDefault: Bool?
    var defaultEffort: String?
    var displayName: String?

    var name: String { displayName.flatMap { $0.isEmpty ? nil : $0 } ?? id }
    static func label(_ id: String) -> String {
        ["none":"关闭", "minimal":"最低", "low":"低", "medium":"中", "high":"高",
         "xhigh":"极高", "max":"最大", "ultra":"超高", "persistent":"持续",
         "continuous":"持续", "sustained":"持续", "auto":"自动"][id.lowercased()] ?? id
    }
}
struct Chat: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var projectId = ""
    var pinned = false
    var archived = false
    var updated: Int64 = 0
    var status = "idle"
    var mode = "read-only"
    var model = ""
    var effort = ""
    var timezone: String?
    var busy: Bool { status == "running" || status == "approval" }
}
struct MessageMedia: Codable, Hashable, Sendable {
    let index: Int
    let name: String
    var kind = "image"
    var projectId: String?
    var path: String?

    static func isImage(_ name: String) -> Bool {
        ["png","jpg","jpeg","gif","webp","heic","heif"].contains((name as NSString).pathExtension.lowercased())
    }

    static func images(_ files: [Attachment], project: String) -> [MessageMedia] {
        files.enumerated().compactMap { index, file in
            guard isImage(file.path ?? file.name) else { return nil }
            return MessageMedia(index: index, name: file.name, projectId: file.path == nil ? nil : project, path: file.path)
        }
    }
}

struct ProjectFileReference: Codable, Equatable, Sendable {
    let index: Int
    let projectId, path: String
}

struct Message: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var role: String
    var text: String
    var created: Int64
    var replyTo: String?
    var tools: [String] = []
    var diff = ""
    var usage = ""
    var proposal: String?
    var approvals: [Approval] = []
    var files: [String] = []
    var media: [MessageMedia]?
    var projectFiles: [ProjectFileReference]?
    var model: String?
    var browser: BrowserReference?
}
struct BrowserReference: Codable, Equatable, Sendable {
    let visitId: String
    let count: Int
}
struct Approval: Codable, Identifiable, Equatable, Sendable { var id: String; var text: String }
struct Attachment: Codable, Hashable, Sendable {
    var name: String
    var path: String?
    var data: String?
}

struct ImageMessageRequest: Encodable, Sendable {
    let id, requestId, assistantId, prompt, model, projectId: String
    let attachments: [Attachment]
    let image: Attachment
    var sentAt: Int64?
    var repliedAt: Int64?
}

struct ImageTurn: Sendable {
    let chat: Chat
    let user: Message
    var assistant: Message
    let size: String
    let started: Date
    var downloadFailure: ImageDownloadFailure?
    var generating: Bool { assistant.files.isEmpty && downloadFailure == nil }
}
struct RemoteThread: Codable, Identifiable, Sendable { var id: String; var title: String; var projectId: String }
struct Snapshot: Codable, Sendable { var projects: [Project]; var chats: [Chat] }
struct Page: Codable, Sendable {
    var messages: [Message]
    var more: Bool
    var seq: Int
    var historyRevision: Int?
}
struct Frame: Codable, Sendable {
    var seq: Int
    var type: String
    var chatId: String?
    var message: Message?
    var messageId: String?
    var text: String?
    var chat: Chat?
    var historyRevision: Int?
}
