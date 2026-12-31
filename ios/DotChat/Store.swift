import Foundation
import Observation
import CryptoKit
import Network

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
private struct Recent: Codable, Sendable {
    let models: [ModelOption]?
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
    var dotName: String {
        let title = current.id == "dots" ? current.title : chats.first { $0.id == "dots" }?.title
        let value = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "Dot" : value
    }
    let imageCache = MessageImageCache()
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
    var presentingReply: Bool { current.busy || flow.activeID != nil || generatingImage }
    var requestedInput = 0
    var requestedImageSettings = 0
    var imageMode = false { didSet { if imageMode != oldValue { saveSoon() } } }
    var imageConfig = ImageGenConfig.load()
    private var imageTurns: [String: [ImageTurn]] = [:]
    @ObservationIgnored private var imageTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var imageUploads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var imageDrafts = Set<String>()
    var activeImage: ImageTurn? {
        guard let last = imageTurns[current.id]?.last, last.generating else { return nil }
        return last
    }
    var generatingImage: Bool { activeImage != nil }
    var localImageChats: [Chat] {
        imageTurns.compactMap { id, turns -> Chat? in
            guard id != "dots", !chats.contains(where: { $0.id == id }), let last = turns.last else { return nil }
            var chat = last.chat
            if chat.updated == 0 { chat.title = String(last.user.text.prefix(32)) }
            return chat
        }.sorted { $0.title < $1.title }
    }
    func changeModel(_ id: String) {
        guard id != current.model else { return }
        current.model = id
        current.effort = ""
        rememberModel()
    }
    func changeEffort(_ id: String) {
        current.effort = id
        rememberModel()
    }
    private func rememberModel() {
        guard current.id != "dots" else { return }
        pickedModel = true
        delivery.model = current.model
        delivery.effort = current.effort
        saveSoon(immediate:true)
    }
    func reloadModels() {
        guard !api.token.isEmpty, !revoked else { return }
        modelLoad?.cancel()
        fetchingModels = true
        modelLoad = Task {
            do {
                let list: [ModelOption] = try await api.get("/models")
                guard !Task.isCancelled else { return }
                var ids = Set<String>()
                models = list.filter { !$0.id.isEmpty && ids.insert($0.id).inserted }
                catalogUnavailable = models.isEmpty
                persist()
            } catch {
                guard !Task.isCancelled else { return }
                if isUnauthorized(error) { invalidateAuthorization() }
                catalogUnavailable = true
            }
            fetchingModels = false
        }
    }
    var attachments: [Attachment] = [] { didSet { saveSoon() } }
    var draft = "" { didSet { saveSoon() } }
    private var delivery = DeliveryState()
    private let journal: DeliveryJournal
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var restoring: Task<Void, Never>?
    @ObservationIgnored private var pickedModel = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var attempts: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var stops: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var lastPath: String?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var stateRevision = 0
    @ObservationIgnored private var running = false
    @ObservationIgnored private var discarded = false
    private var revoked = false
    var connectionIssue: String?
    var deliveryFailure: String? { delivery.pending[current.id]?.failure }
    var savedDrafts: [Chat] {
        delivery.drafts.values.sorted { $0.modified > $1.modified }.map { item in
            var c = item.chat
            if c.updated == 0 {
                c.title = item.text.isEmpty ? (item.attachments.first?.name ?? "草稿") : String(item.text.prefix(32))
            }
            return c
        }
    }
    var pendingChats: [Chat] {
        delivery.pending.values.sorted { $0.created > $1.created }.map { item in
            var c = item.chat
            if c.updated == 0 {
                c.title = item.body.text.isEmpty ? (item.body.attachments.first?.name ?? "附件") : String(item.body.text.prefix(32))
            }
            return c
        }
    }
    var online = false
    var more = false
    var error: String?
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var cached = false
    @ObservationIgnored private let cache: LocalHistory
    @ObservationIgnored private var generation = 0
    private var loading = false
    var readyForInput: Bool { !api.token.isEmpty && !current.busy && !generatingImage && delivery.pending[current.id] == nil }
    @ObservationIgnored private var floor = -1
    @ObservationIgnored private var hasLivePage = false
    @ObservationIgnored private var streamRevision = 0
    @ObservationIgnored private var stateFloor = -1
    @ObservationIgnored private var older: Task<Void, Never>?
    @ObservationIgnored private var modelLoad: Task<Void, Never>?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var deltas: [String: String] = [:]
    @ObservationIgnored private var queued: [Frame] = []
    // Keep a bounded set of recent transcripts for instant tab and drawer switches.
    @ObservationIgnored private var recentPages: [String:Page] = [:]
    @ObservationIgnored private var recentOrder: [String] = []
    private func invalidatePageSequences() {
        // A reconnect or missed frame breaks continuity. Keep previews until refreshed.
        streamRevision += 1
        hasLivePage = false
        for id in recentOrder { recentPages[id]?.seq = -1 }
    }
    private func rememberPage() {
        guard !loading, hasLivePage || !messages.isEmpty else { return }
        let id = current.id
        let rows = messages.count <= 50 ? messages : Array(messages.suffix(50))
        recentOrder.removeAll { $0 == id }
        recentPages[id] = nil
        var cost = 0
        for m in rows {
            cost += m.text.utf8.count + m.diff.utf8.count
            cost += m.tools.reduce(0) { $0 + $1.utf8.count }
            if cost > 2_000_000 { return }
        }
        let live = online && hasLivePage && !current.busy && delivery.pending[id] == nil
        recentPages[id] = Page(messages:rows,more:more || messages.count > rows.count,seq:live ? floor : -1)
        recentOrder.append(id)
        while recentOrder.count > 5 { recentPages[recentOrder.removeFirst()] = nil }
    }

    init(api: API) {
        self.api = api
        cache = LocalHistory(api: api)
        journal = DeliveryJournal(api: api)
    }

    private func composition() -> Composition? {
        guard !draft.isEmpty || !attachments.isEmpty else { return nil }
        var c = current
        c.mode = "read-only"
        if c.updated == 0 { c.status = "idle" }
        return Composition(chat:c, text:imageMode ? "/生图 " + draft : draft, attachments:attachments)
    }

    private func saveSoon(immediate: Bool = false) {
        guard restored, !discarded, !api.token.isEmpty else { return }
        saveTask?.cancel()
        saveTask = Task {
            do {
                if !immediate { try await Task.sleep(for:.milliseconds(300)) }
                try Task.checkCancellation()
                try await writeJournal()
            } catch is CancellationError {
            } catch {
                if !discarded { self.error = "本机保存失败，请检查可用空间和设备锁定状态。" }
            }
        }
    }
    private func writeJournal() async throws {
        guard restored, !discarded else { throw CancellationError() }
        revision += 1
        var next = delivery
        next.drafts[current.id] = composition()
        try await journal.save(next, revision:revision)
    }
    private func restoreLocal() {
        guard !restored, restoring == nil else { return }
        restoring = Task {
            defer { restoring = nil }
            do {
                let saved = try await journal.load()
                guard !discarded else { return }
                delivery.drafts.merge(saved.drafts) { local,_ in local }
                delivery.cancellations.merge(saved.cancellations) { local,_ in local }
                for (id,item) in saved.pending where delivery.cancellations[item.body.requestId] == nil {
                    if let local = delivery.pending[id] {
                        // A tap raced a cold-start restore on the fixed Dot chat.
                        // Keep the existing request and preserve the new input separately.
                        if current.id == id {
                            messages.removeAll { $0.id == local.body.requestId }
                            restoreInput(local)
                        } else { keepCopy(local) }
                    }
                    imageCache.seed(item.body)
                    delivery.pending[id] = item
                }
                if !pickedModel {
                    delivery.model = saved.model
                    delivery.effort = saved.effort
                    if current.id != "dots", current.updated == 0 {
                        current.model = saved.model
                        current.effort = saved.effort
                        if var early = delivery.pending[current.id] {
                            let b = early.body
                            let body = Outgoing(id:b.id, requestId:b.requestId, text:b.text, model:saved.model,
                                                effort:saved.effort, mode:b.mode, projectId:b.projectId, attachments:b.attachments)
                            early = PendingSend(body:body, chat:current, created:early.created)
                            delivery.pending[b.id] = early
                        }
                    }
                }
                if delivery.drafts[current.id] != nil, draft.isEmpty, attachments.isEmpty {
                    takeDraft(for:current)
                }
                restored = true
                overlayPending()
                if running { resumeDelivery() }
                saveSoon(immediate:true)
            } catch {
                guard !discarded else { return }
                self.error = "暂时无法读取本机草稿与发送队列。请解锁设备后重试。"
                for id in Array(delivery.pending.keys) { delivery.pending[id]?.failure = "本机队列暂不可用" }
            }
        }
    }

    func start() {
        guard !running, !discarded, !api.token.isEmpty, !revoked else { return }
        running = true
        restoreLocal()
        if !cached {
            cached = true
            Task {
                if let recent = await cache.restore(), !discarded {
                    if stateFloor < 0 && chats.isEmpty {
                        projects = recent.state.projects
                        chats = recent.state.chats
                    }
                    if models.isEmpty { models = recent.models ?? [] }
                    let id = recent.current.id
                    if !recent.messages.isEmpty, recentPages[id] == nil, chats.contains(where: { $0.id == id }) {
                        recentPages[id] = Page(messages:recent.messages,more:recent.more,seq:-1)
                        recentOrder.append(id)
                    }
                }
            }
        }
        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let signature = available ? path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { $0.name }.sorted().joined(separator:",") : "offline"
            Task { @MainActor [weak self] in
                guard let self, self.running else { return }
                let previous = self.lastPath
                self.lastPath = signature
                guard previous != nil, previous != signature else { return }
                if available {
                    self.connectStream()
                    self.resumeDelivery(wake:true)
                    self.synchronize()
                    self.reloadModels()
                } else {
                    self.online = false
                    self.socket?.cancel(with:.goingAway,reason:nil)
                }
            }
        }
        monitor = watcher
        watcher.start(queue:DispatchQueue(label:"DotChat.path"))
        resumeDelivery()
        reloadModels()
        synchronize()
        connectStream()
        polling = Task {
            while !Task.isCancelled {
                let busy = current.busy || chats.contains(where:{ $0.busy }) || !delivery.pending.isEmpty
                do { try await Task.sleep(for:.seconds(busy ? 2 : 6)) } catch { return }
                if !online, syncTask == nil { synchronize() }
            }
        }
    }

    private func isUnauthorized(_ failure: Error) -> Bool {
        (failure as? APIError)?.statusCode == 401
    }
    private func invalidateAuthorization() {
        guard !revoked, !discarded else { return }
        revoked = true
        connectionIssue = "设备授权已失效，请重新配对。"
        error = connectionIssue
        for id in Array(delivery.pending.keys) { delivery.pending[id]?.failure = connectionIssue }
        disconnect()
    }

    private func connectStream() {
        worker?.cancel()
        socket?.cancel(with:.goingAway,reason:nil)
        online = false
        worker = Task {
            var backoff = 1
            while !Task.isCancelled {
                do {
                    let ws = try api.socket()
                    socket = ws
                    ws.resume()
                    defer { ws.cancel(with:.goingAway,reason:nil) }
                    let hello = try await Self.receive(ws)
                    try Task.checkCancellation()
                    guard hello.type == "ready" else { throw APIError("服务端协议不兼容") }
                    var cursor = hello.seq
                    // The server counter is process-local. Establish a fresh baseline on every ready.
                    stateFloor = -1
                    floor = -1
                    invalidatePageSequences()
                    online = true
                    connectionIssue = nil
                    synchronize()
                    resumeDelivery()
                    if catalogUnavailable { reloadModels() }
                    backoff = 1
                    while !Task.isCancelled {
                        let frame = try await Self.receive(ws)
                        try Task.checkCancellation()
                        guard frame.seq > cursor else { continue }
                        if frame.seq != cursor + 1 {
                            invalidatePageSequences()
                            synchronize()
                        }
                        cursor = frame.seq
                        consume(frame)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    online = false
                    flushDeltas()
                    if isUnauthorized(error) || (socket?.response as? HTTPURLResponse)?.statusCode == 401 ||
                        socket?.closeCode == .policyViolation {
                        invalidateAuthorization()
                        return
                    }
                    if backoff >= 2 { connectionIssue = "实时连接失败，正在通过 HTTPS 同步。" }
                    synchronize()
                    do { try await Task.sleep(for:.seconds(backoff)) } catch { return }
                    backoff = min(15,backoff * 2)
                }
            }
        }
    }

    func synchronize() {
        guard running else { return }
        stateRevision += 1
        let sync = stateRevision
        syncTask?.cancel()
        syncTask = Task {
            defer { if stateRevision == sync { syncTask = nil } }
            do {
                let state: ServerState = try await api.get("/state")
                guard !Task.isCancelled, sync == stateRevision else { return }
                let seq = state.seq ?? stateFloor
                if !online || seq >= stateFloor {
                    stateFloor = seq
                    projects = state.projects
                    if let c = state.chats.first(where:{ $0.id == current.id }) { updateCurrent(c) }
                    else if (current.updated > 0 || current.busy), delivery.pending[current.id] == nil,
                            current.id != "dots", imageTurns[current.id] == nil { openFreshChat() }
                    chats = state.chats
                }
                if chats.contains(where:{ $0.id == current.id }) || current.busy {
                    try await refresh()
                }
                if !Task.isCancelled { persist() }
            } catch {
                guard !Task.isCancelled else { return }
                if isUnauthorized(error) { invalidateAuthorization(); return }
                connectionIssue = "无法同步服务器数据，请检查网络。"
                if online { socket?.cancel(with:.goingAway,reason:nil) }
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
        running = false
        saveSoon(immediate:true)
        monitor?.cancel()
        monitor = nil
        lastPath = nil
        polling?.cancel()
        polling = nil
        stateRevision += 1
        syncTask?.cancel()
        syncTask = nil
        for task in attempts.values { task.cancel() }
        attempts.removeAll()
        for task in stops.values { task.cancel() }
        stops.removeAll()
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
        for task in imageTasks.values { task.cancel() }
        for task in imageUploads.values { task.cancel() }
        imageTasks.removeAll()
        imageUploads.removeAll()
        imageTurns.removeAll()
        imageCache.clear()
        discarded = true
        saveTask?.cancel()
        restoring?.cancel()
        Task { await journal.clear() }
        recentPages.removeAll()
        recentOrder.removeAll()
        Task { await cache.clear() }
    }
    private func persist() {
        guard !api.token.isEmpty, cached, !loading, !discarded, delivery.pending[current.id] == nil,
              imageTurns[current.id] == nil else { return }
        let recent = Recent(models:models, state: Snapshot(projects: projects, chats: chats), current: current,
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
        if delivery.pending[chat.id] != nil { updated.status = "running" }
        current = updated
    }
    private func consume(_ f: Frame) {
        if let id = f.chat?.id ?? f.chatId, id != current.id { recentPages[id] = nil }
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
                if let item = delivery.pending.removeValue(forKey:id) {
                    attempts.removeValue(forKey:id)?.cancel()
                    keepCopy(item)
                }
                if let saved = delivery.drafts.removeValue(forKey:id) {
                    storeSeparately(saved)
                }
                saveSoon(immediate:true)
            }
            persist()
            return
        }
        if let id = f.chatId, id != current.id {
            if let user = f.message, user.role == "user" { delivered(user.id, in:id) }
            return
        }
        guard f.chatId == current.id, f.seq > floor else { return }
        if loading { queued.append(f); return }
        floor = f.seq
        if let m = f.message {
            if m.role == "user" { delivered(m.id, in:current.id) }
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
        guard !generatingImage else { loading = false; return }
        let stream = streamRevision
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
        guard g == generation, stream == streamRevision, !Task.isCancelled, !generatingImage else { return }
        let last = messages.last
        floor = page.seq
        hasLivePage = online && page.seq >= 0
        if let row = page.messages.last, row.role == "assistant", last?.id == row.id,
           current.busy || flow.activeID == row.id {
            flow.offer(id:row.id, full:row.text, previous:last?.text ?? "")
        } else { flow.finish() }
        // Maintain already paged-in history when an overlapping snapshot arrives.
        if let first = page.messages.first, page.more,
           let index = messages.firstIndex(where:{ $0.id == first.id }) {
            messages = Array(messages.prefix(index)) + page.messages
        } else { messages = page.messages }
        for user in page.messages where user.role == "user" { delivered(user.id, in: current.id) }
        mergeImageTurns(serverPage: page)
        overlayPending()
        more = page.more
    }
    private func overlayPending() {
        guard let item = delivery.pending[current.id] else { return }
        current.status = "running"
        if !messages.contains(where:{ $0.id == item.body.requestId }) { messages.append(item.local) }
    }

    private func storeSeparately(_ value: Composition) {
        var copy = value
        copy.chat = Chat(id:UUID().uuidString,title:"草稿",projectId:value.chat.projectId,
                         model:value.chat.model,effort:value.chat.effort)
        delivery.drafts[copy.chat.id] = copy
    }
    private func takeDraft(for chat: Chat) {
        let item = delivery.drafts.removeValue(forKey:chat.id)
        if let item, item.chat.projectId != chat.projectId, item.attachments.contains(where:{ $0.path != nil }) {
            storeSeparately(item)
            draft = ""
            attachments = []
            error = "项目已变更，原文字与附件已单独保存到本机草稿。"
            return
        }
        let text = item?.text ?? ""
        if text.hasPrefix("/生图 ") {
            imageMode = true
            draft = String(text.dropFirst(4))
        } else { draft = text }
        attachments = item?.attachments ?? []
    }
    private func switchTo(_ c: Chat) {
        flushDeltas()
        flow.finish()
        rememberPage()
        older?.cancel()
        older = nil
        var draftsChanged = false
        if current.id != c.id {
            let outgoing = composition()
            if imageMode { imageDrafts.insert(current.id) } else { imageDrafts.remove(current.id) }
            imageMode = imageDrafts.remove(c.id) != nil
            let saved = delivery.drafts[current.id]
            if outgoing?.text != saved?.text || outgoing?.attachments != saved?.attachments || outgoing?.chat != saved?.chat {
                delivery.drafts[current.id] = outgoing
                draftsChanged = true
            }
            // Skip both assignments for empty drafts. Even assigning "" fires didSet.
            if delivery.drafts[c.id] != nil { draftsChanged = true }
            if outgoing != nil || delivery.drafts[c.id] != nil { takeDraft(for:c) }
        }
        generation += 1
        loading = false
        queued = []
        let cachedPage = recentPages.removeValue(forKey:c.id)
        recentOrder.removeAll { $0 == c.id }
        let sequence = cachedPage?.seq ?? -1
        hasLivePage = online && sequence >= 0 && !c.busy && delivery.pending[c.id] == nil
        floor = hasLivePage ? sequence : -1
        more = cachedPage?.more ?? false
        current = c
        messages = cachedPage?.messages ?? []
        mergeImageTurns()
        overlayPending()
        if draftsChanged { saveSoon(immediate:true) }
    }
    func openFreshChat() {
        switchTo(Chat(id:UUID().uuidString, title:"新对话", model:delivery.model, effort:delivery.effort))
    }
    func newChat(projectId: String = "") {
        if current.id != "dots", current.updated == 0, !current.busy, current.projectId != projectId,
           messages.isEmpty, !attachments.contains(where:{ $0.path != nil }) {
            current.projectId = projectId
            current.mode = "read-only"
            saveSoon()
            return
        }
        switchTo(Chat(id:UUID().uuidString,title:"新对话",projectId:projectId,
                      model:delivery.model,effort:delivery.effort))
    }
    func select(_ chat: Chat) {
        let selectedChat = chats.first(where:{ $0.id == chat.id }) ?? delivery.pending[chat.id]?.chat
            ?? delivery.drafts[chat.id]?.chat ?? chat
        switchTo(selectedChat)
        guard !generatingImage, !hasLivePage, !api.token.isEmpty, selectedChat.updated > 0 || chat.id == "dots" else { return }
        let selected = generation
        loading = true
        Task {
            guard generation == selected else { return }
            do {
                try await refresh()
                if current.id == chat.id { persist() }
            } catch {
                if generation == selected + 1 {
                    if isUnauthorized(error) { invalidateAuthorization() }
                    else { self.error = error.localizedDescription }
                }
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

    private func delivered(_ requestID:String, in id:String) {
        guard delivery.pending[id]?.body.requestId == requestID else { return }
        delivery.pending[id] = nil
        attempts.removeValue(forKey:id)?.cancel()
        if current.id == id, let c = chats.first(where:{ $0.id == id }) {
            current.status = c.status
        }
        saveSoon(immediate:true)
    }

    // A page can be older than the local result. Keep each pair until that
    // exact assistant UUID and its media are present in a server snapshot.
    private func mergeImageTurns(serverPage: Page? = nil) {
        let id = current.id
        guard let turns = imageTurns[id] else { return }
        var pending: [ImageTurn] = []
        for turn in turns {
            let reply = turn.assistant
            if !turn.generating, let serverPage,
               serverPage.messages.contains(where: { $0.id == reply.id && !$0.files.isEmpty }) {
                for source in PhotoSource.sent(reply, chat: id) { imageCache.releaseLocal(source) }
                continue
            }
            pending.append(turn)
            if let index = messages.firstIndex(where: { $0.id == reply.id }) {
                messages[index] = reply
                if !messages.contains(where: { $0.id == turn.user.id }) { messages.insert(turn.user, at: index) }
            } else if let index = messages.firstIndex(where: { $0.id == turn.user.id }) {
                messages.insert(reply, at: index + 1)
            } else {
                let index = messages.firstIndex(where: { $0.created > turn.user.created }) ?? messages.endIndex
                messages.insert(contentsOf: [turn.user, reply], at: index)
            }
        }
        imageTurns[id] = pending.isEmpty ? nil : pending
    }

    func editImage(_ source: PhotoSource) async throws {
        guard current.id == source.chat else { throw CancellationError() }
        let bytes = try await imageCache.original(source, api: api)
        let file = try await ImageGenService.reference(bytes)
        try Task.checkCancellation()
        guard !discarded, current.id == source.chat else { throw CancellationError() }
        let existing = attachments.contains(where: { $0.data == file.data })
        if !existing {
            let count = attachments.reduce(0) { $0 + ($1.data?.utf8.count ?? 0) }
            guard attachments.count < 12, count + (file.data?.utf8.count ?? 0) <= ImageGenService.maxBytes / 3 * 4 else {
                throw APIError("附件最多 12 个，总大小不能超过 12 MiB。请移除部分附件。")
            }
            attachments.append(file)
        }
        imageMode = true
        requestedInput += 1
    }

    func generateImage() {
        guard !discarded, !presentingReply, delivery.pending[current.id] == nil else { return }
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { requestedInput += 1; return }
        let config = imageConfig
        guard config.configured else { error = "请先在「我的 → 图像生成」中填写 API 地址和密钥"; return }
        let files = attachments
        guard files.allSatisfy({ $0.data != nil && $0.path == nil && MessageMedia.isImage($0.name) }) else {
            error = "生图只支持本机图片，请移除其他附件，或从相机和照片添加参考图。"
            return
        }
        let chat = current
        let now = Date()
        let timestamp = Int64(now.timeIntervalSince1970 * 1000)
        let user = Message(id: UUID().uuidString, role: "user", text: prompt, created: timestamp,
                           files: files.map(\.name), media: MessageMedia.images(files, project: chat.projectId))
        let reply = Message(id: UUID().uuidString, role: "assistant", text: "", created: timestamp + 1, model: config.model)
        let turn = ImageTurn(chat: chat, user: user, assistant: reply, size: config.size, started: now)
        imageCache.seed(files, chat: chat.id, message: user.id, project: chat.projectId)
        imageTurns[chat.id, default: []].append(turn)
        messages.append(contentsOf: [user, reply])
        delivery.drafts[chat.id] = nil
        draft = ""
        attachments = []
        imageMode = false
        saveSoon(immediate: true)
        imageTasks[chat.id] = Task { [weak self] in
            do {
                let image = try await ImageGenService.generate(config: config, prompt: prompt, attachments: files)
                try Task.checkCancellation()
                self?.completeImage(turn, image: image, files: files)
            } catch {
                let reason = Task.isCancelled ? nil : (error as? APIError)?.message ?? "图像生成失败，请稍后重试。"
                self?.abandonImage(turn, files: files, reason: reason)
            }
        }
    }

    private func completeImage(_ turn: ImageTurn, image: GeneratedImage, files: [Attachment]) {
        let id = turn.chat.id
        let replyID = turn.assistant.id
        guard !discarded, let index = imageTurns[id]?.firstIndex(where: { $0.assistant.id == replyID }) else { return }
        imageTasks[id] = nil
        let name = "生成图像-\(replyID.prefix(8)).\(image.ext)"
        let media = MessageMedia(index: 0, name: name, kind: "image")
        let source = PhotoSource(chat: id, message: replyID, media: media)
        imageCache.seed(image.bytes, for: source)
        var reply = turn.assistant
        reply.text = ""
        reply.files = [name]
        reply.media = [media]
        imageTurns[id]?[index].assistant = reply
        if current.id == id, let row = messages.firstIndex(where: { $0.id == replyID }) {
            messages[row] = reply
        } else if let row = recentPages[id]?.messages.firstIndex(where: { $0.id == replyID }) {
            recentPages[id]?.messages[row] = reply
        }
        guard !api.token.isEmpty else { return }
        imageUploads[replyID] = Task { [weak self, api] in
            defer { self?.imageUploads[replyID] = nil }
            let encoded = await ImageGenService.encodeImage(image.bytes)
            guard !Task.isCancelled else { return }
            let payload = ImageMessageRequest(id: id, requestId: turn.user.id, assistantId: replyID,
                prompt: turn.user.text, model: turn.assistant.model ?? "gpt-image-1", projectId: turn.chat.projectId,
                attachments: files, image: Attachment(name: name, data: encoded))
            // A failed best-effort upload never changes the locally rendered turn.
            let ack: Ack? = try? await api.post("/image-message", payload)
            guard ack?.ok == true, !Task.isCancelled else { return }
            self?.synchronize()
        }
    }

    private func abandonImage(_ turn: ImageTurn, files: [Attachment], reason: String?) {
        let id = turn.chat.id
        guard !discarded, imageTurns[id]?.last?.assistant.id == turn.assistant.id else { return }
        imageTasks[id] = nil
        imageTurns[id]?.removeLast()
        if imageTurns[id]?.isEmpty == true { imageTurns[id] = nil }
        let ids = [turn.user.id, turn.assistant.id]
        recentPages[id]?.messages.removeAll { ids.contains($0.id) }
        if current.id == id { messages.removeAll { ids.contains($0.id) } }
        if current.id == id && draft.isEmpty && attachments.isEmpty {
            draft = turn.user.text
            attachments = files
            imageMode = true
        } else if current.id != id && delivery.drafts[id] == nil {
            delivery.drafts[id] = Composition(chat: turn.chat, text: "/生图 " + turn.user.text, attachments: files)
            imageDrafts.insert(id)
        } else {
            storeSeparately(Composition(chat: turn.chat, text: "/生图 " + turn.user.text, attachments: files))
        }
        saveSoon(immediate: true)
        if let reason { error = reason }
    }

    func send() {
        if imageMode { generateImage(); return }
        guard readyForInput, !discarded, !attachments.isEmpty || draft.contains(where:{ !$0.isWhitespace }) else { return }
        if revoked { error = connectionIssue; return }
        flow.finish()
        if let selected = activeModel, !selected.efforts.isEmpty, !current.effort.isEmpty,
           !selected.efforts.contains(current.effort) { current.effort = "" }
        if restored || pickedModel || current.updated > 0 { rememberModel() }
        let c = current
        let body = Outgoing(id:c.id, requestId:UUID().uuidString, text:draft, model:c.model, effort:c.effort,
                            mode:c.mode, projectId:c.projectId, attachments:attachments)
        let item = PendingSend(body:body, chat:c, created:Int64(Date().timeIntervalSince1970 * 1000))
        imageCache.seed(body)
        delivery.pending[c.id] = item
        delivery.drafts[c.id] = nil
        current.status = "running"
        messages.append(item.local)
        draft = ""
        attachments = []
        if restored { submit(c.id) } else { restoreLocal() }
    }

    private func resumeDelivery(wake:Bool = false) {
        guard running, restored, !revoked else { return }
        for request in delivery.cancellations.keys { submitStop(request) }
        for (id,item) in delivery.pending where item.automatic {
            if wake && item.failure != nil { attempts.removeValue(forKey:id)?.cancel() }
            submit(id)
        }
    }
    private func submit(_ id:String) {
        guard attempts[id] == nil, let item = delivery.pending[id], running, restored, !revoked else { return }
        let body = item.body
        attempts[id] = Task {
            var delay = 2
            while !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId {
                do {
                    // Never transmit an unjournaled request, even when HTTPS is already up.
                    try await writeJournal()
                } catch {
                    guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                    delivery.pending[id]?.failure = "本机保存失败，请检查可用空间后重试。"
                    attempts[id] = nil
                    return
                }
                guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                do {
                    let ack: Ack = try await api.post("/send",body)
                    guard ack.ok else { throw APIError("未收到发送确认") }
                    guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                    // An idempotent replay may have no new socket events.
                    attempts[id] = nil
                    delivered(body.requestId,in:id)
                    if current.id == id { current.status = "running" }
                    if !chats.contains(where:{ $0.id == id }) {
                        var header = item.chat
                        header.title = body.text.isEmpty ? (body.attachments.first?.name ?? "附件") : String(body.text.prefix(36))
                        header.updated = item.created
                        header.status = "running"
                        chats.insert(header,at:0)
                    }
                    synchronize()
                    return
                } catch {
                    guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                    if isUnauthorized(error) { invalidateAuthorization(); return }
                    let code = (error as? APIError)?.statusCode
                    let retry = code == nil || code == 408 || code == 409 || code == 429 || (code ?? 0) >= 500
                    delivery.pending[id]?.automatic = retry
                    delivery.pending[id]?.failure = error.localizedDescription + (retry ? " · 将自动重试" : "")
                    saveSoon(immediate:true)
                    if !retry { attempts[id] = nil; return }
                    do { try await Task.sleep(for:.seconds(delay)) } catch { return }
                    delay = min(60,delay * 2)
                }
            }
        }
    }
    func retrySend() {
        let id = current.id
        guard delivery.pending[id] != nil else { return }
        if revoked { error = connectionIssue; return }
        attempts.removeValue(forKey:id)?.cancel()
        delivery.pending[id]?.failure = nil
        delivery.pending[id]?.automatic = true
        if restored { submit(id) } else { restoreLocal() }
    }

    private func keepCopy(_ item:PendingSend) {
        storeSeparately(Composition(chat:item.chat, text:item.body.text, attachments:item.body.attachments))
    }
    private func restoreInput(_ item:PendingSend) {
        if draft.isEmpty && attachments.isEmpty && item.body.projectId == current.projectId {
            draft = item.body.text
            attachments = item.body.attachments
        } else { keepCopy(item) }
    }
    func cancelSend() {
        let id = current.id
        guard let item = delivery.pending.removeValue(forKey:id) else { return }
        attempts.removeValue(forKey:id)?.cancel()
        let request = item.body.requestId
        delivery.cancellations[request] = id
        messages.removeAll { $0.id == request }
        current.status = chats.first(where:{ $0.id == id })?.status ?? item.chat.status
        if current.updated == 0 { current.status = "idle" }
        restoreInput(item)
        saveSoon(immediate:true)
        submitStop(request)
    }

    private func submitStop(_ request:String) {
        guard running, restored, stops[request] == nil, let id = delivery.cancellations[request] else { return }
        stops[request] = Task {
            var delay = 2
            while !Task.isCancelled {
                do {
                    try await writeJournal()
                    try Task.checkCancellation()
                    let _:Ack = try await api.post("/stop",["id":id,"requestId":request])
                    guard !Task.isCancelled else { return }
                    delivery.cancellations[request] = nil
                    stops[request] = nil
                    saveSoon(immediate:true)
                    synchronize()
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if isUnauthorized(error) { invalidateAuthorization(); return }
                    if let code = (error as? APIError)?.statusCode, code < 500, ![408,409,429].contains(code) {
                        delivery.cancellations[request] = nil
                        stops[request] = nil
                        saveSoon(immediate:true)
                        self.error = "未能确认停止，请检查原会话。" + error.localizedDescription
                        return
                    }
                    connectionIssue = "尚未确认服务器停止，网络恢复后将重试。"
                    do { try await Task.sleep(for:.seconds(delay)) } catch { return }
                    delay = min(60,delay * 2)
                }
            }
        }
    }

    var steering = false
    func steer() {
        guard !steering, !revoked, current.status == "running", let message = messages.last,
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
        if let task = imageTasks[current.id] { task.cancel(); return }
        flow.finish()
        if delivery.pending[current.id] != nil { cancelSend(); return }
        if current.busy {
            if let user = messages.last(where:{ $0.role == "user" }), UUID(uuidString:user.id) != nil {
                command("/stop",["id":current.id,"requestId":user.id])
            } else { command("/stop",["id":current.id]) }
        }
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
        let source = current.id
        Task {
            do {
                let c:Chat = try await api.post("/import",["id":thread.id])
                guard current.id == source else { return }
                select(c)
            }
            catch { self.error = error.localizedDescription }
        }
    }
    private func command<B:Encodable & Sendable>(_ path:String,_ body:B) {
        Task {
            do { let _:Ack = try await api.post(path,body); if !online { synchronize() } }
            catch { self.error = error.localizedDescription }
        }
    }
}
