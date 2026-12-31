import Foundation
import Observation
import CryptoKit

private struct Outgoing: Encodable, Sendable, Equatable {
    var id, requestId, text, model, effort, mode, projectId: String
    var attachments: [Attachment]
}
private struct ServerState: Decodable, Sendable {
    let projects: [Project]
    let chats: [Chat]
    let seq: Int?
}
private struct ApprovalReply: Encodable, Sendable {
    var id, approvalId: String
    var allow: Bool
}
private struct DeleteRequest: Encodable, Sendable {
    let id: String
    var delete = true
}
private struct ChatChange: Encodable, Sendable {
    let id: String
    var title: String?
    var pinned: Bool?
    var archived: Bool?
    var projectId: String?
}
private struct Composition {
    var text: String
    var attachments: [Attachment]
    let projectId: String
}
private struct Recent: Codable, Sendable {
    let state: Snapshot
    let current: Chat
    let messages: [Message]
    let more: Bool
}
private actor LocalHistory {
    private let key: SymmetricKey
    private let url: URL
    private var cleared = false
    init(api: API) {
        let token = api.url.absoluteString + "\n" + api.token
        let hash = SHA256.hash(data: Data(token.utf8))
        key = SymmetricKey(data: SHA256.hash(data: Data(("DotChat cache v1:" + token).utf8)))
        url = URL.cachesDirectory.appendingPathComponent("recent-" + hash.prefix(8).map { String(format: "%02x", $0) }.joined())
    }
    func save(_ recent: Recent) {
        guard !cleared, let bytes = try? JSONEncoder().encode(recent), bytes.count <= 16 * 1024 * 1024,
              let sealed = try? AES.GCM.seal(bytes, using: key).combined else { return }
        try? sealed.write(to: url, options: [.atomic, .completeFileProtection])
    }
    func restore() -> Recent? {
        guard let bytes = try? Data(contentsOf: url), let sealed = try? AES.GCM.SealedBox(combined: bytes),
              let plain = try? AES.GCM.open(sealed, using: key) else { return nil }
        return try? JSONDecoder().decode(Recent.self, from: plain)
    }
    func clear() { cleared = true; try? FileManager.default.removeItem(at: url) }
}

@MainActor @Observable final class Store {
    let api: API
    var current = Chat(id: UUID().uuidString, title: "新对话")
    var chats: [Chat] = []
    var messages: [Message] = []
    var projects: [Project] = []
    var models: [ModelOption] = []
    var fetchingModels = false
    var catalogUnavailable = false
    let flow = ReplyFlow()
    var activeModel: ModelOption? {
        if !current.model.isEmpty { return models.first { $0.id == current.model } }
        return models.first { $0.isDefault == true } ?? (models.count == 1 ? models.first : nil)
    }
    var presentingReply: Bool { current.busy || flow.activeID != nil }
    var requestedInput = 0
    var requestedPhotos = 0
    func changeModel(_ id: String) {
        guard id != current.model else { return }
        current.model = id
        current.effort = ""
    }
    func reloadModels() {
        guard online else { return }
        modelLoad?.cancel()
        fetchingModels = true
        modelLoad = Task {
            do {
                let list: [ModelOption] = try await api.get("/models")
                guard !Task.isCancelled else { return }
                var ids = Set<String>()
                models = list.filter { !$0.id.isEmpty && ids.insert($0.id).inserted }
                catalogUnavailable = models.isEmpty
            } catch {
                guard !Task.isCancelled else { return }
                catalogUnavailable = true
            }
            fetchingModels = false
        }
    }
    var attachments: [Attachment] = []
    var draft = ""
    var online = false
    var more = false
    var error: String?
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var cached = false
    @ObservationIgnored private let cache: LocalHistory
    @ObservationIgnored private var generation = 0
    private var loading = false
    var readyForInput: Bool { online && !loading && !current.busy }
    @ObservationIgnored private var floor = -1
    @ObservationIgnored private var stateFloor = -1
    @ObservationIgnored private var older: Task<Void, Never>?
    @ObservationIgnored private var modelLoad: Task<Void, Never>?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var deltas: [String: String] = [:]
    @ObservationIgnored private var queued: [Frame] = []
    @ObservationIgnored private var retry: [String: Outgoing] = [:]
    @ObservationIgnored private var inflight: [String: Message] = [:]
    @ObservationIgnored private var drafts: [String: Composition] = [:]
    // Keep a bounded set of recent transcripts for instant tab and drawer switches.
    @ObservationIgnored private var recentPages: [String:Page] = [:]
    @ObservationIgnored private var recentOrder: [String] = []
    private func rememberPage() {
        guard !loading, !messages.isEmpty else { return }
        let id = current.id
        let rows = Array(messages.suffix(50))
        recentOrder.removeAll { $0 == id }
        recentPages[id] = nil
        var cost = 0
        for m in rows {
            cost += m.text.utf8.count + m.diff.utf8.count
            cost += m.tools.reduce(0) { $0 + $1.utf8.count }
            if cost > 2_000_000 { return }
        }
        recentPages[id] = Page(messages:rows,more:more || messages.count > rows.count,seq:floor)
        recentOrder.append(id)
        while recentOrder.count > 5 { recentPages[recentOrder.removeFirst()] = nil }
    }

    init(api: API) {
        self.api = api
        cache = LocalHistory(api: api)
    }

    func start() {
        guard worker == nil, !api.token.isEmpty else { return }
        worker = Task {
            if !cached {
                let initial = current.id
                if let recent = await cache.restore(), initial == current.id, draft.isEmpty,
                   attachments.isEmpty, !Task.isCancelled {
                    projects = recent.state.projects
                    chats = recent.state.chats
                    current = recent.current
                    messages = recent.messages
                    more = recent.more
                }
                cached = true
            }
            var backoff = 1
            while !Task.isCancelled {
                do {
                    let ws = try api.socket()
                    socket = ws
                    ws.resume()
                    defer { ws.cancel(with: .goingAway, reason: nil) }
                    let hello = try await Self.receive(ws)
                    guard hello.type == "ready" else { throw APIError("服务端协议不兼容") }
                    let state: ServerState = try await api.get("/state")
                    try Task.checkCancellation()
                    stateFloor = state.seq ?? hello.seq
                    projects = state.projects
                    if let c = state.chats.first(where: { $0.id == current.id }) { updateCurrent(c) }
                    else if current.updated > 0 { newChat() }
                    chats = state.chats
                    floor = -1
                    if chats.contains(where: { $0.id == current.id }) { try await refresh() }
                    try Task.checkCancellation()
                    online = true
                    backoff = 1
                    persist()
                    reloadModels()
                    while !Task.isCancelled {
                        let frame = try await Self.receive(ws)
                        try Task.checkCancellation()
                        consume(frame)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    online = false
                    flushDeltas()
                    if (error as? APIError)?.statusCode == 401 ||
                       (socket?.response as? HTTPURLResponse)?.statusCode == 401 ||
                       socket?.closeCode == .policyViolation {
                        self.error = "设备凭证已撤销，请重新配对。"
                        clearCache()
                        return
                    }
                    try? await Task.sleep(for: .seconds(backoff))
                    backoff = min(15, backoff * 2)
                }
            }
        }
    }

    nonisolated private static func receive(_ ws: URLSessionWebSocketTask) async throws -> Frame {
        let data: Data
        switch try await ws.receive() {
        case .data(let bytes): data = bytes
        case .string(let s): data = Data(s.utf8)
        @unknown default: throw APIError("消息格式不受支持")
        }
        return try JSONDecoder().decode(Frame.self, from: data)
    }

    func disconnect() {
        flushDeltas()
        flow.finish()
        persist()
        modelLoad?.cancel()
        fetchingModels = false
        older?.cancel()
        older = nil
        worker?.cancel()
        worker = nil
        socket?.cancel(with: .goingAway, reason: nil)
        online = false
        generation += 1
        loading = false
        queued = []
    }
    func clearCache() {
        recentPages.removeAll()
        recentOrder.removeAll()
        Task { await cache.clear() }
    }
    private func persist() {
        guard !api.token.isEmpty, cached, !loading, inflight[current.id] == nil else { return }
        let recent = Recent(state: Snapshot(projects: projects, chats: chats), current: current,
                            messages: Array(messages.suffix(50)), more: more || messages.count > 50)
        Task { await cache.save(recent) }
    }
    // Preserve edits made in the composer while a server refresh was in flight.
    private func updateCurrent(_ chat: Chat) {
        var updated = chat
        if chat.projectId != current.projectId {
            attachments.removeAll { $0.path != nil }
        } else if let previous = chats.first(where: { $0.id == current.id }) {
            if current.mode != previous.mode { updated.mode = current.mode }
            if current.model != previous.model || current.effort != previous.effort {
                updated.model = current.model
                updated.effort = current.effort
            }
        }
        current = updated
    }
    private func consume(_ f: Frame) {
        if let c = f.chat {
            guard f.seq > stateFloor else { return }
            stateFloor = f.seq
            if current.id == c.id {
                flushDeltas()
                updateCurrent(c)
                if c.status == "stopped" || c.status == "interrupted" || c.status == "failed" {
                    flow.finish()
                }
            }
            chats.removeAll { $0.id == c.id }
            let index = chats.firstIndex { c.pinned != $0.pinned ? c.pinned : c.updated >= $0.updated }
            chats.insert(c, at: index ?? chats.endIndex)
            if !c.busy { persist() }
            return
        }
        if f.type == "delete" {
            guard f.seq > stateFloor else { return }
            stateFloor = f.seq
            chats.removeAll { $0.id == f.chatId }
            if current.id == f.chatId { newChat() }
            if let id = f.chatId {
                recentPages[id] = nil
                recentOrder.removeAll { $0 == id }
                drafts[id] = nil
                retry[id] = nil
                inflight[id] = nil
            }
            persist()
            return
        }
        if let id = f.chatId, let user = f.message, user.role == "user" { delivered(user.id, in: id) }
        guard f.chatId == current.id, f.seq > floor else { return }
        if loading { queued.append(f); return }
        floor = f.seq
        if let m = f.message {
            deltas[m.id] = nil
            let index = messages.lastIndex(where: { $0.id == m.id })
            if m.role == "assistant", current.busy || flow.activeID == m.id {
                flow.offer(id:m.id, full:m.text, previous:index.map { messages[$0].text } ?? "")
            }
            if let index { messages[index] = m }
            else { messages.append(m) }
            if m.role == "assistant", !current.busy { persist() }
        } else if let text = f.text, let id = f.messageId {
            deltas[id, default: ""] += text
            guard flushTask == nil else { return }
            flushTask = Task {
                do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
                flushDeltas()
            }
        }
    }
    private func flushDeltas() {
        flushTask?.cancel()
        flushTask = nil
        for (id, text) in deltas {
            if let index = messages.lastIndex(where: { $0.id == id }) {
                let before = messages[index].text
                messages[index].text += text
                flow.offer(id:id, full:messages[index].text, previous:before)
            }
        }
        deltas.removeAll(keepingCapacity: true)
    }

    private func refresh() async throws {
        flushDeltas()
        older?.cancel()
        older = nil
        generation += 1
        let g = generation
        queued = []
        loading = true
        defer {
            if g == generation {
                loading = false
                let events = queued
                queued = []
                events.forEach { consume($0) }
            }
        }
        let page: Page = try await api.get("/messages", query: ["id":current.id])
        guard g == generation else { return }
        flow.finish()
        floor = page.seq
        messages = page.messages
        for user in page.messages where user.role == "user" { delivered(user.id, in: current.id) }
        if let local = inflight[current.id] {
            current.status = "running"
            messages.append(local)
        }
        more = page.more
    }
    private func switchTo(_ c: Chat) {
        flushDeltas()
        flow.finish()
        rememberPage()
        older?.cancel()
        older = nil
        if current.id != c.id {
            if current.updated != 0 || inflight[current.id] != nil || c.id == "dots" || current.id == "dots" {
                drafts[current.id] = draft.isEmpty && attachments.isEmpty ? nil :
                    Composition(text: draft, attachments: attachments, projectId: current.projectId)
            }
            let saved = drafts.removeValue(forKey: c.id)
            draft = saved?.text ?? ""
            attachments = saved?.attachments ?? []
            if saved?.projectId != c.projectId { attachments.removeAll { $0.path != nil } }
        }
        generation += 1
        loading = false
        floor = -1
        queued = []
        let cachedPage = recentPages[c.id]
        more = cachedPage?.more ?? false
        current = c
        messages = cachedPage?.messages ?? []
    }
    func newChat(projectId: String = "") {
        if current.updated == 0, !current.busy, current.projectId != projectId, messages.isEmpty {
            current.projectId = projectId
            current.mode = "read-only"
            attachments.removeAll { $0.path != nil }
            return
        }
        let carryModel = current.id != "dots"
        switchTo(Chat(id: UUID().uuidString, title: "新对话", projectId: projectId,
                      model:carryModel ? current.model : "", effort:carryModel ? current.effort : ""))
    }
    func select(_ chat: Chat) {
        switchTo(chats.first(where: { $0.id == chat.id }) ?? chat)
        guard !api.token.isEmpty, chat.updated > 0 || chat.id == "dots" else { return }
        let selected = generation
        loading = true
        Task {
            guard generation == selected else { return }
            do {
                try await refresh()
                if current.id == chat.id { persist() }
            } catch {
                if generation == selected + 1 { self.error = error.localizedDescription }
            }
        }
    }
    func loadOlder() {
        guard more, let first = messages.first, !loading, older == nil else { return }
        let g = generation, id = current.id
        older = Task {
            defer { if generation == g { older = nil } }
            do {
                let page: Page = try await api.get("/messages", query: ["id":id,"before":first.id])
                guard generation == g, messages.first?.id == first.id else { return }
                messages.insert(contentsOf: page.messages, at: 0)
                more = page.more
            } catch { if g == generation { self.error = error.localizedDescription } }
        }
    }
    private func delivered(_ requestID: String, in id: String) {
        if inflight[id]?.id == requestID { inflight[id] = nil }
        guard let old = retry[id], old.requestId == requestID else { return }
        retry[id] = nil
        if current.id == id, draft == old.text, attachments == old.attachments {
            draft = ""
            attachments = []
        } else if let saved = drafts[id], saved.text == old.text, saved.attachments == old.attachments {
            drafts[id] = nil
        }
    }
    func send() {
        guard online, !current.busy, !loading, inflight[current.id] == nil,
              !attachments.isEmpty || draft.contains(where: { !$0.isWhitespace }) else { return }
        flow.finish()
        if let selected = activeModel, !selected.efforts.isEmpty, !current.effort.isEmpty,
           !selected.efforts.contains(current.effort) { current.effort = "" }
        let c = current
        let previous = retry.removeValue(forKey: c.id)
        var body = Outgoing(id: c.id, requestId: previous?.requestId ?? UUID().uuidString,
                            text: draft, model: c.model, effort: c.effort, mode: c.mode,
                            projectId: c.projectId, attachments: attachments)
        if let previous, previous != body { body.requestId = UUID().uuidString }
        let local = Message(id: body.requestId, role: "user", text: draft,
                            created: Int64(Date().timeIntervalSince1970 * 1000), files: attachments.map(\.name))
        inflight[c.id] = local
        current.status = "running"
        messages.append(local)
        draft = ""
        attachments = []
        Task { [body] in
            do {
                let _: Ack = try await api.post("/send", body)
                // A retry may only return an acknowledgement, without another socket event.
                if previous == body, inflight[c.id]?.id == body.requestId {
                    socket?.cancel(with: .goingAway, reason: nil)
                }
            }
            catch {
                guard inflight[c.id]?.id == body.requestId else { return }
                inflight[c.id] = nil
                self.error = error.localizedDescription
                if (error as? APIError)?.statusCode == nil { retry[c.id] = body }
                if current.id == c.id {
                    messages.removeAll { $0.id == body.requestId }
                    current.status = chats.first(where: { $0.id == c.id })?.status ?? c.status
                    draft = draft.isEmpty ? body.text : [body.text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
                    let files = body.attachments.filter { $0.path == nil || current.projectId == body.projectId }
                    attachments.insert(contentsOf: files, at: 0)
                } else if drafts[c.id] == nil {
                    drafts[c.id] = Composition(text: body.text, attachments: body.attachments, projectId: body.projectId)
                }
            }
        }
    }
    var steering = false
    func steer() {
        guard !steering, online, current.status == "running", let message = messages.last,
              message.role == "assistant", !draft.isEmpty, attachments.isEmpty else { return }
        let id = current.id, text = draft
        steering = true
        Task {
            defer { steering = false }
            do {
                let _: Ack = try await api.post("/steer",["id":id,"messageId":message.id,"text":text])
                if current.id == id && draft == text { draft = "" }
            } catch { self.error = error.localizedDescription }
        }
    }
    func stop() {
        flow.finish()
        if current.busy { command("/stop",["id":current.id]) }
    }
    func approve(_ id:String, allow:Bool) { command("/approve",ApprovalReply(id:current.id, approvalId:id, allow:allow)) }
    func edit(_ chat: Chat) {
        guard let old = chats.first(where: { $0.id == chat.id }) else {
            if chat.id == current.id { updateCurrent(chat) }
            return
        }
        guard old != chat else { return }
        command("/chat", ChatChange(id: chat.id, title: old.title == chat.title ? nil : chat.title,
                                    pinned: old.pinned == chat.pinned ? nil : chat.pinned,
                                    archived: old.archived == chat.archived ? nil : chat.archived,
                                    projectId: old.projectId == chat.projectId ? nil : chat.projectId))
    }
    func delete(_ chat:Chat) { command("/chat",DeleteRequest(id:chat.id)) }
    func branch(at message:Message) async {
        let source = current.id
        do {
            let next:Chat = try await api.post("/branch",["id":source,"messageId":message.id])
            guard source == current.id else { return }
            select(next)
            requestedInput += 1
        } catch {
            if (error as? APIError)?.statusCode == 404 {
                self.error = "当前服务器无法创建分支，请更新 DotChat 后端并确认原对话仍存在。"
            } else { self.error = error.localizedDescription }
        }
    }
    func attach(_ project:Project, path:String) {
        if current.projectId != project.id {
            if current.updated > 0 || !messages.isEmpty || current.busy { newChat(projectId: project.id) }
            else { current.projectId = project.id; current.mode = "read-only"; attachments.removeAll { $0.path != nil } }
        }
        guard attachments.count < 12 else { error = "最多添加 12 个附件"; return }
        guard !attachments.contains(where: { $0.path == path }) else { return }
        attachments.append(Attachment(name:(path as NSString).lastPathComponent,path:path))
    }
    func importThread(_ thread:RemoteThread) {
        Task {
            do { let c:Chat = try await api.post("/import",["id":thread.id]); select(c) }
            catch { self.error = error.localizedDescription }
        }
    }
    private func command<B:Encodable & Sendable>(_ path:String,_ body:B) {
        Task {
            do { let _:Ack = try await api.post(path,body) }
            catch { self.error = error.localizedDescription }
        }
    }
}
