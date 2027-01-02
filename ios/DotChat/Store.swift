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
    private var dotURL: URL { url.appendingPathExtension("dots") }
    private var lastDotPage: Page?
    private var dotRevision = 0
    private var cleared = false
    init(api: API) {
        let token = api.url.absoluteString + "\n" + api.token
        let hash = SHA256.hash(data: Data(token.utf8))
        key = SymmetricKey(data: SHA256.hash(data: Data(("DotChat cache v1:" + token).utf8)))
        url = URL.cachesDirectory.appendingPathComponent("recent-" + hash.prefix(8).map { String(format: "%02x", $0) }.joined())
    }
    private func write<T: Encodable>(_ value: T, to target: URL) -> Bool {
        guard !cleared, let bytes = try? JSONEncoder().encode(value), bytes.count <= 16 * 1024 * 1024,
              let sealed = try? AES.GCM.seal(bytes, using: key).combined else { return false }
        do {
            try sealed.write(to: target, options: [.atomic, .completeFileProtection])
            return true
        } catch { return false }
    }
    private func read<T: Decodable>(_ source: URL) -> T? {
        guard !cleared, let bytes = try? Data(contentsOf: source), let sealed = try? AES.GCM.SealedBox(combined: bytes),
              let plain = try? AES.GCM.open(sealed, using: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: plain)
    }
    func save(_ recent: Recent) { _ = write(recent, to: url) }
    func restore() -> Recent? { read(url) }

    // A launch into a blank ordinary chat must never overwrite Dot's last page.
    // Compare and encode here, outside the main actor, only when the rows change.
    func saveDot(_ page: Page?, revision: Int) {
        guard !cleared, revision > dotRevision else { return }
        dotRevision = revision
        if let page {
            if let old = lastDotPage, old.historyRevision == page.historyRevision,
               old.more == page.more, old.messages == page.messages { return }
            if write(page, to: dotURL) { lastDotPage = page; return }
        }
        lastDotPage = nil
        try? FileManager.default.removeItem(at: dotURL)
    }
    func restoreDot() -> Page? {
        if lastDotPage == nil { lastDotPage = read(dotURL) }
        return lastDotPage
    }
    func clear() {
        cleared = true
        lastDotPage = nil
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: dotURL)
    }
}

private extension DeliveryJournal {
    // Mutating the shared drafts dictionary can copy every entry. Assemble
    // the snapshot here, alongside the encrypted journal write.
    func saveSnapshot(_ state: DeliveryState, chatID: String, draft: Composition?, revision: Int) throws {
        try Task.checkCancellation()
        var snapshot = state
        if draft != nil || state.drafts[chatID] != nil { snapshot.drafts[chatID] = draft }
        try save(snapshot, revision: revision)
    }
}

// These IDs belong to the current draft only. They never enter a request or
// the journal, and survive appending/removing other files, even duplicate names.
struct DraftAttachment: Identifiable, Sendable {
    let id = UUID()
    let file: Attachment
    var editSource: String?

    // A restored draft may no longer know the originating message. Compare
    // equal-sized candidates off the main actor, returning only a stable ID.
    @concurrent static func match(_ file: Attachment, in items: [Self]) async -> UUID? {
        guard let payload = file.data else { return nil }
        return items.first { item in
            guard !Task.isCancelled, let other = item.file.data, other.utf8.count == payload.utf8.count else { return false }
            return other == payload
        }?.id
    }
}

// Views outside the text field only need to know when a control changes state.
struct DraftStatus: Equatable, Sendable {
    let isEmpty, hasText, isImageCommand, hasImagePrefix: Bool

    init(_ text: String) {
        isEmpty = text.isEmpty
        hasText = text.contains { !$0.isWhitespace }
        isImageCommand = text == "/生图"
        hasImagePrefix = text.hasPrefix("/生图")
    }
}

@MainActor @Observable final class Store {
    let api: API
    var current = Chat(id: UUID().uuidString, title: "新对话")
    var chats: [Chat] = []
    private var legacyDotZone: TimeZone?
    var dotTimeZone: TimeZone {
        let id = chats.first { $0.id == "dots" }?.timezone ?? (current.id == "dots" ? current.timezone : nil)
        return id.flatMap { TimeZone(identifier: $0) } ?? legacyDotZone ?? .autoupdatingCurrent
    }

    func refreshLegacyDotZone() async {
        struct Zone: Decodable, Sendable { let timezone: String }
        guard legacyDotZone == nil, !api.token.isEmpty, current.timezone == nil,
              chats.first(where: { $0.id == "dots" })?.timezone == nil,
              let profile: Zone = try? await api.get("/dots"), !Task.isCancelled else { return }
        legacyDotZone = TimeZone(identifier: profile.timezone)
    }
    var dotName: String {
        let title = current.id == "dots" ? current.title : chats.first { $0.id == "dots" }?.title
        let value = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "Dot" : value
    }
    let imageCache = MessageImageCache()
    // The editor and the navigation hierarchy need the last role, never the
    // changing text of a streamed answer.
    private(set) var lastMessageRole: String?
    private(set) var hasMessages = false
    private(set) var submission = 0
    var messages: [Message] = [] {
        didSet {
            let role = messages.last?.role
            if role != lastMessageRole { lastMessageRole = role }
            if hasMessages != (role != nil) { hasMessages = role != nil }
        }
    }
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored var simulatorVisibleRows = Set<String>()
    @ObservationIgnored var simulatorViewport = ""
    var simulatorDotPreview: Page? { recentPages["dots"] }
    #endif
    var projects: [Project] = []
    var models: [ModelOption] = []
    var fetchingModels = false
    var catalogUnavailable = false
    let flow = ReplyFlow()
    // A completed header can precede the first text via HTTPS or buffered WSS.
    // Track the local turn independently of the server's running status.
    @ObservationIgnored private var livePromptID: String?
    var activeModel: ModelOption? {
        if !current.model.isEmpty { return models.first { $0.id == current.model } }
        return models.first { $0.isDefault == true } ?? (models.count == 1 ? models.first : nil)
    }
    var presentingReply: Bool { current.busy || flow.activeID != nil || generatingImage }
    var requestedInput = 0
    var requestedImageSettings = 0
    var imageMode = false { didSet { if imageMode != oldValue { saveSoon() } } }
    var deepThinking = false
    var webSearchMode = false { didSet { if webSearchMode != oldValue { saveSoon() } } }
    @ObservationIgnored private var chatPlugins: [String: (thinking: Bool, search: Bool)] = [:]
    @ObservationIgnored private var effortOverrides: [String: (model: String, normal: String, forced: String)] = [:]
    var imageConfig: ImageGenConfig
    private static let optionsKey = "imageGeneration.options"
    var imageOptions: ImageOptions {
        get { imageConfig.options }
        set {
            guard newValue != imageConfig.options else { return }
            imageConfig.options = newValue
            // This record never contains a URL, a credential, a model ID or a prompt.
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: Self.optionsKey)
            }
        }
    }
    private var imageTurns: [String: [ImageTurn]] = [:]
    @ObservationIgnored private var imageTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var downloadReferences: [String: [Attachment]] = [:]
    @ObservationIgnored private var imageUploads: [String: (chatID: String, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var imageDrafts = Set<String>()
    func activeImage(in chatID: String) -> ImageTurn? { imageTurns[chatID]?.last(where: \.generating) }
    var activeImage: ImageTurn? { activeImage(in: current.id) }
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
        effortOverrides[current.id] = nil
        current.model = id
        current.effort = ""
        rememberModel()
    }
    func changeEffort(_ id: String) {
        current.effort = id
        effortOverrides[current.id]?.normal = id
        rememberModel()
    }
    private func rememberModel(flush: Bool = true) {
        if current.id != "dots" {
            pickedModel = true
            delivery.model = current.model
            delivery.effort = current.effort
        }
        if flush { saveSoon(immediate: true) }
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
    var draftAttachments: [DraftAttachment] = [] {
        didSet {
            for item in oldValue where !draftAttachments.contains(where: { $0.id == item.id }) {
                imageCache.removeDraft(item.id)
            }
            saveSoon()
        }
    }
    var attachments: [Attachment] {
        get { draftAttachments.map(\.file) }
        set {
            guard !newValue.isEmpty || !draftAttachments.isEmpty else { return }
            draftAttachments = newValue.map { DraftAttachment(file: $0) }
        }
    }
    private(set) var draftStatus = DraftStatus("")
    // The native editor owns the live text, selection and marked range. Only
    // replacements from outside the editor should ask it to set its text.
    @ObservationIgnored private var draftText = ""
    private(set) var draftRevision = 0
    var composing = false
    var draft: String {
        get { draftText }
        set {
            draftRevision &+= 1
            composing = false
            acceptKeyboardText(newValue)
        }
    }

    func acceptKeyboardText(_ text: String) {
        guard draftText != text else { return }
        draftText = text
        let status = DraftStatus(text)
        if status != draftStatus { draftStatus = status }
        saveSoon()
    }
    private var delivery = DeliveryState()
    private let journal: DeliveryJournal
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var restoring: Task<Void, Never>?
    @ObservationIgnored private var pickedModel = false
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var attempts: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var awaitingEcho: [String: Task<Void, Never>] = [:]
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
    var savedDraftCount: Int { delivery.drafts.count }
    var savedDrafts: [Chat] {
        delivery.drafts.values.sorted { $0.modified > $1.modified }.map { item in
            var c = item.chat
            if c.updated == 0 {
                let text = Self.displayPrompt(item.text)
                c.title = text.isEmpty ? (item.attachments.first?.name ?? "草稿") : String(text.prefix(32))
            }
            return c
        }
    }
    func savedDraft(_ id: String) -> Composition? { delivery.drafts[id] }

    func discardSavedDraft(_ draft: Composition) {
        let id = draft.chat.id
        guard delivery.drafts[id]?.modified == draft.modified, id != current.id else { return }
        delivery.drafts.removeValue(forKey: id)
        imageDrafts.remove(id)
        chatPlugins.removeValue(forKey: id)
        saveSoon(immediate: true)
    }

    var pendingChats: [Chat] {
        delivery.pending.values.sorted { $0.created > $1.created }.map { item in
            var c = item.chat
            if c.updated == 0 {
                let text = Self.displayPrompt(item.body.text)
                c.title = text.isEmpty ? (item.body.attachments.first?.name ?? "附件") : String(text.prefix(32))
            }
            return c
        }
    }
    var online = false
    var more = false
    var error: String?
    var smsDraft: SMSDraft?
    var phoneBusy = false
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var cached = false
    @ObservationIgnored private let cache: LocalHistory
    @ObservationIgnored private var generation = 0
    private(set) var loading = false
    var readyForInput: Bool { !api.token.isEmpty && !current.busy && !generatingImage && delivery.pending[current.id] == nil }
    @ObservationIgnored private var floor = -1
    @ObservationIgnored private var dotPageRevision = 0
    @ObservationIgnored private var deletingDotMessages = Set<String>()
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
    private static let firstPageSize = 16
    @ObservationIgnored private var dotWriteRevision = 0
    @ObservationIgnored private var dotRead: Task<Page, Error>?

    private func cancelDotRead() {
        dotRead?.cancel()
        dotRead = nil
    }

    private func finishPageRead() {
        loading = false
        let events = queued
        queued = []
        for frame in events { consume(frame) }
    }

    // A tab switch or an HTTP acceptance may overtake an older history fetch.
    // Deliver the buffered socket changes before saving the preview. Never let
    // the superseded snapshot undo a new send, deletion or cleared card.
    private func supersedeDotRead() {
        cancelDotRead()
        guard current.id == "dots", loading else { return }
        generation += 1
        hasLivePage = false
        finishPageRead()
    }

    private func invalidatePageSequences() {
        // A reconnect or missed frame breaks continuity. Keep previews until refreshed.
        cancelDotRead()
        streamRevision += 1
        hasLivePage = false
        queued = []
        recentPages["dots"]?.seq = -1
        for id in recentOrder { recentPages[id]?.seq = -1 }
    }

    private func recentPage(id: String, rows: [Message], more: Bool, seq: Int) -> Page {
        let limit = Self.firstPageSize
        var keep = 0, cost = 0
        // Keep the newest rows even if an older message exhausts the budget.
        for m in rows.suffix(limit).reversed() {
            cost += m.text.utf8.count + m.diff.utf8.count + (m.proposal?.utf8.count ?? 0)
            cost += m.tools.reduce(0) { $0 + $1.utf8.count }
            if cost > 2_000_000 && keep > 0 { break }
            keep += 1
        }
        return Page(messages: keep == rows.count ? rows : Array(rows.suffix(keep)),
                    more: more || keep < rows.count, seq: seq,
                    historyRevision: id == "dots" ? dotPageRevision : nil)
    }

    private func keepPage(_ page: Page, for id: String) {
        recentPages[id] = page
        // The fixed tab has its own slot. Visiting ordinary chats cannot evict it.
        guard id != "dots" else { return }
        recentOrder.removeAll { $0 == id }
        recentOrder.append(id)
        while recentOrder.count > 5 { recentPages[recentOrder.removeFirst()] = nil }
    }

    private func rememberPage() {
        guard hasLivePage || !messages.isEmpty else { return }
        let id = current.id
        let live = online && !loading && hasLivePage && !current.busy && delivery.pending[id] == nil
        let page = recentPage(id: id, rows: messages, more: more, seq: live ? floor : -1)
        keepPage(page, for: id)
        if id == "dots", !loading { persistDot(page) }
    }

    private func persistDot(_ snapshot: Page?) {
        guard cached, !discarded, !api.token.isEmpty else { return }
        var page = snapshot
        if page != nil {
            guard delivery.pending["dots"] == nil, imageTurns["dots"] == nil else { return }
            // A saved cursor is never valid across processes or connections.
            page?.seq = -1
        }
        dotWriteRevision += 1
        let revision = dotWriteRevision
        Task { [cache, page] in await cache.saveDot(page, revision: revision) }
    }

    private func readDotPage() -> Task<Page, Error> {
        if let dotRead { return dotRead }
        let query = ["id": "dots", "limit": String(Self.firstPageSize)]
        let read = Task<Page, Error> { [api] in try await api.get("/messages", query: query) }
        dotRead = read
        return read
    }

    // Start a small, read-only fetch after the socket handshake. A tap while
    // it is in flight joins the same request and takes over applying the page.
    private func warmDotPage() {
        guard current.id != "dots", online, running, dotRead == nil,
              (recentPages["dots"]?.seq ?? -1) < 0,
              chats.contains(where: { $0.id == "dots" }) else { return }
        let read = readDotPage()
        Task { [weak self] in
            let result = try? await read.value
            guard let self, self.dotRead == read else { return }
            self.dotRead = nil
            guard let result, self.online, self.current.id != "dots", !self.discarded else { return }
            self.dotPageRevision = result.historyRevision ?? 0
            let page = self.recentPage(id: "dots", rows: result.messages, more: result.more, seq: result.seq)
            self.keepPage(page, for: "dots")
            self.persistDot(page)
        }
    }

    init(api: API) {
        self.api = api
        var config = ImageGenConfig.load()
        if let data = UserDefaults.standard.data(forKey: Self.optionsKey),
           let defaults = try? JSONDecoder().decode(ImageOptions.self, from: data) {
            config.options = defaults
        }
        imageConfig = config
        cache = LocalHistory(api: api)
        journal = DeliveryJournal(api: api)
    }

    private func composition() -> Composition? {
        guard !draft.isEmpty || !draftAttachments.isEmpty else { return nil }
        var c = current
        c.mode = "read-only"
        if c.updated == 0 { c.status = "idle" }
        return Composition(chat:c, text:imageMode ? "/生图 " + draft : chatPrompt, attachments:attachments)
    }

    private func saveSoon(immediate: Bool = false) {
        guard restored, !discarded, !api.token.isEmpty else { return }
        // One sleeper per burst of input. Keystrokes move its deadline and
        // cannot postpone an immediate save already enqueued on the main actor.
        if saveTask != nil && saveDeadline == nil { return }
        if immediate {
            saveTask?.cancel()
            saveDeadline = nil
        } else {
            saveDeadline = ContinuousClock.now.advanced(by: .milliseconds(900))
            guard saveTask == nil else { return }
        }
        saveTask = Task { [weak self] in
            do {
                while let deadline = self?.saveDeadline, deadline > ContinuousClock.now {
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
                try Task.checkCancellation()
                guard let self else { return }
                self.saveTask = nil
                try await self.writeJournal()
            } catch is CancellationError {
            } catch {
                if let self, !self.discarded { self.error = "本机保存失败，请检查可用空间和设备锁定状态。" }
            }
        }
    }
    private func writeJournal() async throws {
        try Task.checkCancellation()
        guard restored, !discarded else { throw CancellationError() }
        // A direct send/stop flush includes any edits waiting for the timer.
        saveTask?.cancel()
        saveTask = nil
        saveDeadline = nil
        revision += 1
        try await journal.saveSnapshot(delivery, chatID: current.id, draft: composition(), revision: revision)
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
                            let effort = b.effort != early.chat.effort ? b.effort : saved.effort
                            if effort != saved.effort { effortOverrides[b.id] = (saved.model, saved.effort, effort) }
                            let body = Outgoing(id:b.id, requestId:b.requestId, text:b.text, model:saved.model,
                                                effort:effort, mode:b.mode, projectId:b.projectId, attachments:b.attachments,
                                                sentAt:b.sentAt)
                            early = PendingSend(body:body, chat:current, created:early.created,
                                                failure:early.failure, automatic:early.automatic)
                            delivery.pending[b.id] = early
                        }
                    }
                }
                if delivery.drafts[current.id] != nil, draft.isEmpty, draftAttachments.isEmpty, !composing {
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

    private func restoreDotPreview(_ page: Page) {
        guard !discarded, dotWriteRevision == 0, recentPages["dots"] == nil,
              dotPageRevision == 0, !page.messages.isEmpty else { return }
        // The user may already be looking at the tab. Never replace the first
        // network result, an optimistic send or a newer local deletion.
        if current.id == "dots", hasLivePage || !messages.isEmpty { return }
        dotPageRevision = page.historyRevision ?? 0
        let preview = recentPage(id: "dots", rows: page.messages, more: page.more, seq: -1)
        if current.id == "dots" {
            messages = preview.messages
            more = preview.more
        } else {
            keepPage(preview, for: "dots")
        }
    }

    func restoreHistory() async {
        let dot = await cache.restoreDot()
        if let dot { restoreDotPreview(dot) }
        guard let recent = await cache.restore(), !discarded else { return }
        if stateFloor < 0 && chats.isEmpty {
            projects = recent.state.projects
            chats = recent.state.chats
        }
        if models.isEmpty { models = recent.models ?? [] }
        let id = recent.current.id
        if id == "dots", dot == nil {
            // Upgrade a v1.8.0 cache stored before Dot had its own file.
            restoreDotPreview(Page(messages: recent.messages, more: recent.more, seq: -1))
        } else if id != "dots", id != current.id, !recent.messages.isEmpty,
                  recentPages[id] == nil, chats.contains(where: { $0.id == id }) {
            keepPage(Page(messages:recent.messages,more:recent.more,seq:-1), for: id)
        }
    }

    func start() {
        guard !running, !discarded, !api.token.isEmpty, !revoked else { return }
        running = true
        restoreLocal()
        if !cached {
            cached = true
            Task { await restoreHistory() }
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
                    if projects != state.projects { projects = state.projects }
                    if let c = state.chats.first(where:{ $0.id == current.id }) { updateCurrent(c) }
                    else if (current.updated > 0 || current.busy), delivery.pending[current.id] == nil,
                            current.id != "dots", imageTurns[current.id] == nil { openFreshChat() }
                    if chats != state.chats { chats = state.chats }
                }
                if current.id == "dots" || chats.contains(where:{ $0.id == current.id }) || current.busy {
                    try await refresh()
                }
                if !Task.isCancelled {
                    persist()
                    warmDotPage()
                }
            } catch {
                guard !Task.isCancelled else { return }
                if isUnauthorized(error) { invalidateAuthorization(); return }
                connectionIssue = "无法同步服务器数据，请检查网络。"
                if online { socket?.cancel(with:.goingAway,reason:nil) }
            }
        }
    }
    @concurrent private static func receive(_ ws: URLSessionWebSocketTask) async throws -> Frame {
        let data: Data
        switch try await ws.receive() {
        case .data(let bytes): data = bytes
        case .string(let s): data = Data(s.utf8)
        @unknown default: throw APIError("消息格式不受支持")
        }
        return try JSONDecoder().decode(Frame.self, from: data)
    }

    func disconnect() {
        livePromptID = nil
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
        for task in awaitingEcho.values { task.cancel() }
        awaitingEcho.removeAll()
        for task in stops.values { task.cancel() }
        stops.removeAll()
        flushDeltas()
        flow.finish()
        persist()
        cancelDotRead()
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
        for upload in imageUploads.values { upload.task.cancel() }
        imageTasks.removeAll()
        downloadReferences.removeAll()
        imageUploads.removeAll()
        imageTurns.removeAll()
        imageCache.clear()
        discarded = true
        saveTask?.cancel()
        saveTask = nil
        saveDeadline = nil
        restoring?.cancel()
        Task { await journal.clear() }
        recentPages.removeAll()
        recentOrder.removeAll()
        cancelDotRead()
        Task { await cache.clear() }
    }
    private func persist() {
        guard !api.token.isEmpty, cached, !loading, !discarded, delivery.pending[current.id] == nil,
              imageTurns[current.id] == nil else { return }
        let dot = current.id == "dots"
        let page = recentPage(id: current.id, rows: messages, more: more, seq: -1)
        if dot, hasLivePage || !messages.isEmpty { persistDot(page) }
        let recent = Recent(models:models, state: Snapshot(projects: projects, chats: chats), current: current,
                            messages: dot ? [] : page.messages, more: page.more)
        Task { await cache.save(recent) }
    }
    // The server echoes the effort used for a turn. Keep a plugin override
    // separate from the user's regular model picker, even after switching tabs.
    private func applyingPickerEffort(_ chat: Chat) -> Chat {
        guard let preference = effortOverrides[chat.id], preference.model == chat.model,
              preference.forced == chat.effort else { return chat }
        var copy = chat
        copy.effort = preference.normal
        return copy
    }

    // Preserve edits made in the composer while a server refresh was in flight.
    private func updateCurrent(_ chat: Chat) {
        var updated = applyingPickerEffort(chat)
        if chat.projectId != current.projectId {
            draftAttachments.removeAll { $0.file.path != nil }
        } else if let previous = chats.first(where: { $0.id == current.id }) {
            if current.mode != previous.mode { updated.mode = current.mode }
            if current.model != previous.model || current.effort != previous.effort {
                updated.model = current.model
                updated.effort = current.effort
            }
        }
        if delivery.pending[chat.id] != nil { updated.status = "running" }
        if current != updated { current = updated }
    }
    func clearBrowserReferences() {
        if current.id == "dots" {
            for index in messages.indices where messages[index].browser != nil {
                messages[index].browser = nil
            }
            persist()
        } else {
            cancelDotRead()
            if var page = recentPages["dots"] {
                for i in page.messages.indices { page.messages[i].browser = nil }
                page.historyRevision = dotPageRevision
                page.seq = -1
                recentPages["dots"] = page
            }
            persistDot(recentPages["dots"])
        }
    }

    private func updateCachedPage(_ id: String, frame: Frame) {
        if id == "dots", frame.message != nil || frame.type == "delta" { cancelDotRead() }
        guard var page = recentPages[id], frame.seq > page.seq else { return }
        if let message = frame.message {
            if let i = page.messages.lastIndex(where: { $0.id == message.id }) {
                page.messages[i] = message
            } else {
                page.messages.append(message)
            }
            let seq = page.seq < 0 ? -1 : frame.seq
            page = recentPage(id: id, rows: page.messages, more: page.more, seq: seq)
            recentPages[id] = page
            if id == "dots", message.role == "assistant", chats.first(where: { $0.id == id })?.busy == false {
                persistDot(page)
            }
        } else if frame.type == "delta" {
            // Keep the last complete preview. The next full frame replaces it;
            // do not rebuild a long string for every token on an invisible tab.
            recentPages[id]?.seq = -1
        } else if id == "dots", frame.chat?.busy == false {
            persistDot(page)
        }
    }

    private func consume(_ f: Frame) {
        if f.type == "browserCleared", f.chatId == "dots" {
            if current.id == "dots" {
                if loading { queued.append(f); return }
                guard f.seq > floor else { return }
                floor = f.seq
            }
            if let revision = f.historyRevision, revision == dotPageRevision + 1 { dotPageRevision = revision }
            clearBrowserReferences()
            return
        }
        if f.type == "messageDeleted", f.chatId == "dots", let id = f.messageId {
            if current.id == "dots" {
                if loading { queued.append(f); return }
                guard f.seq > floor else { return }
                floor = f.seq
            }
            removeDotMessage(id, revision: f.historyRevision)
            return
        }
        if let id = f.chat?.id ?? f.chatId, id != current.id {
            updateCachedPage(id, frame: f)
        }
        if let c = f.chat {
            guard f.seq > stateFloor else { return }
            stateFloor = f.seq
            if current.id == c.id {
                flushDeltas()
                updateCurrent(c)
                if c.status == "stopped" || c.status == "interrupted" || c.status == "failed" {
                    livePromptID = nil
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
                chatPlugins[id] = nil
                effortOverrides[id] = nil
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
            let previousIndex = (index ?? messages.count) - 1
            let promptID = m.replyTo ?? (previousIndex >= 0 ? messages[previousIndex].id : nil)
            let live = livePromptID != nil && promptID == livePromptID
            if m.role == "assistant", current.busy || flow.activeID == m.id || live {
                flow.offer(id:m.id, full:m.text, previous:index.map { messages[$0].text } ?? "")
                if live && (!m.text.isEmpty || m.proposal != nil) { livePromptID = nil }
            }
            if let index {
                if messages[index] != m { messages[index] = m }
            }
            else { messages.append(m) }
            if m.role == "assistant", !current.busy { persist() }
        } else if let text = f.text, let id = f.messageId {
            deltas[id, default: ""] += text
            guard flushTask == nil else { return }
            let longReply = (messages.last?.text.utf8.count ?? 0) > ReplyFlow.animationLimit
            flushTask = Task {
                do { try await Task.sleep(for: .milliseconds(longReply ? 100 : 32)) } catch { return }
                flushDeltas()
            }
        }
    }
    private func flushDeltas() {
        flushTask?.cancel()
        flushTask = nil
        for (id, text) in deltas {
            if let index = messages.lastIndex(where: { $0.id == id }) {
                // Holding the previous string across append forces a full copy.
                // Keep it only while the short-answer animation needs it.
                if messages[index].text.utf8.count + text.utf8.count > ReplyFlow.animationLimit {
                    if flow.activeID == id { flow.finish() }
                    messages[index].text.append(text)
                } else {
                    let before = messages[index].text
                    messages[index].text.append(text)
                    flow.offer(id:id, full:messages[index].text, previous:before)
                }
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
        if !loading { queued = [] }
        loading = true
        defer { if g == generation { finishPageRead() } }
        let page: Page
        if current.id == "dots" {
            let read = readDotPage()
            defer { if dotRead == read { dotRead = nil } }
            do { page = try await read.value }
            catch {
                guard !read.isCancelled, g == generation, stream == streamRevision else { return }
                throw error
            }
        } else {
            page = try await api.get("/messages", query: ["id":current.id, "limit":String(Self.firstPageSize)])
        }
        guard g == generation, stream == streamRevision, !Task.isCancelled, !generatingImage else { return }
        let last = messages.last
        floor = page.seq
        hasLivePage = online && page.seq >= 0
        let promptID = page.messages.last?.replyTo ?? page.messages.dropLast().last?.id
        let live = livePromptID != nil && promptID == livePromptID
        if let row = page.messages.last, row.role == "assistant",
           live || (last?.id == row.id && (current.busy || flow.activeID == row.id)) {
            let previous = last?.id == row.id ? (last?.text ?? "") : ""
            flow.offer(id:row.id, full:row.text, previous:previous)
            if live && (!row.text.isEmpty || row.proposal != nil) { livePromptID = nil }
        } else { flow.finish() }
        // Maintain already paged-in history when an overlapping snapshot arrives.
        let historyChanged = current.id == "dots" && dotPageRevision != (page.historyRevision ?? 0)
        if current.id == "dots" { dotPageRevision = page.historyRevision ?? 0 }
        if !historyChanged, let first = page.messages.first, page.more,
           let index = messages.firstIndex(where:{ $0.id == first.id }) {
            if !messages[index...].elementsEqual(page.messages) {
                messages.replaceSubrange(index..., with: page.messages)
            }
            // A smaller latest page need not undo a previous load to the start.
            if index == 0 { more = page.more }
        } else {
            if messages != page.messages { messages = page.messages }
            more = page.more
        }
        for user in page.messages where user.role == "user" { delivered(user.id, in: current.id) }
        mergeImageTurns(serverPage: page)
        overlayPending()
        if current.id == "dots", messages.isEmpty { persistDot(nil) }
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
        } else if text.hasPrefix(Self.searchInstruction) {
            webSearchMode = true
            draft = Self.displayPrompt(text)
        } else { draft = text }
        attachments = item?.attachments ?? []
    }
    private func switchTo(_ c: Chat) {
        if current.id == "dots", loading { supersedeDotRead() }
        #if DEBUG && targetEnvironment(simulator)
        simulatorVisibleRows.removeAll()
        simulatorViewport = ""
        #endif
        livePromptID = nil
        flushDeltas()
        flow.finish()
        rememberPage()
        older?.cancel()
        older = nil
        var draftsChanged = false
        if current.id != c.id {
            composing = false
            let outgoing = composition()
            chatPlugins[current.id] = deepThinking || webSearchMode ? (deepThinking, webSearchMode) : nil
            let plugins = chatPlugins.removeValue(forKey: c.id)
            deepThinking = plugins?.thinking ?? false
            webSearchMode = plugins?.search ?? false
            if imageMode { imageDrafts.insert(current.id) } else { imageDrafts.remove(current.id) }
            imageMode = imageDrafts.remove(c.id) != nil
            if outgoing != nil || delivery.drafts[current.id] != nil {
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
        if c.id == "dots" { dotPageRevision = cachedPage?.historyRevision ?? 0 }
        recentOrder.removeAll { $0 == c.id }
        let sequence = cachedPage?.seq ?? -1
        hasLivePage = online && sequence >= 0 && !c.busy && delivery.pending[c.id] == nil
        floor = hasLivePage ? sequence : -1
        more = cachedPage?.more ?? false
        current = applyingPickerEffort(c)
        messages = cachedPage?.messages ?? []
        mergeImageTurns()
        overlayPending()
        if draftsChanged || saveTask != nil { saveSoon(immediate:true) }
    }
    func openFreshChat() {
        switchTo(Chat(id:UUID().uuidString, title:"新对话", model:delivery.model, effort:delivery.effort))
    }
    func newChat(projectId: String = "") {
        if current.id != "dots", current.updated == 0, !current.busy, current.projectId != projectId,
           messages.isEmpty, !draftAttachments.contains(where:{ $0.file.path != nil }) {
            current.projectId = projectId
            current.mode = "read-only"
            saveSoon(immediate: true)
            return
        }
        switchTo(Chat(id:UUID().uuidString,title:"新对话",projectId:projectId,
                      model:delivery.model,effort:delivery.effort))
    }
    func select(_ chat: Chat) {
        if current.id == chat.id, loading || (online && hasLivePage) { return }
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
                guard !Task.isCancelled, generation == g, messages.first?.id == first.id else { return }
                if id == "dots", dotPageRevision != (page.historyRevision ?? 0) {
                    synchronize()
                    return
                }
                messages.insert(contentsOf: page.messages, at: 0)
                more = page.more
            } catch { if !Task.isCancelled, g == generation { self.error = error.localizedDescription } }
        }
    }

    func canDeleteDotMessage(_ id: String) -> Bool {
        let pendingImage = imageTurns["dots"]?.contains { $0.user.id == id || $0.assistant.id == id } ?? false
        return readyForInput && !pendingImage
    }

    func deleteDotMessage(_ id: String) {
        guard current.id == "dots", !discarded, messages.contains(where: { $0.id == id }) else { return }
        guard canDeleteDotMessage(id) else { error = "请等本轮对话和图片同步结束后再删除。"; return }
        guard deletingDotMessages.insert(id).inserted else { return }
        Task {
            defer { deletingDotMessages.remove(id) }
            guard !discarded else { return }
            do {
                let ack: Ack = try await api.post("/dots/message/delete", ["messageId": id])
                guard ack.ok else { throw APIError("服务器未确认删除。") }
                removeDotMessage(id, revision: nil)
                if !online || loading { synchronize() }
            } catch {
                if isUnauthorized(error) { invalidateAuthorization() }
                else { self.error = "无法删除消息。\(error.localizedDescription)" }
            }
        }
    }

    private func removeDotMessage(_ id: String, revision: Int?) {
        guard !discarded else { return }
        if let revision, revision == dotPageRevision + 1 { dotPageRevision = revision }
        if let turns = imageTurns["dots"] {
            imageTurns["dots"] = turns.filter { $0.user.id != id && $0.assistant.id != id }
            if imageTurns["dots"]?.isEmpty == true { imageTurns["dots"] = nil }
        }
        let row = (current.id == "dots" ? messages : recentPages["dots"]?.messages ?? []).first { $0.id == id }
        if let row {
            for source in PhotoSource.sent(row, chat: "dots") { imageCache.forget(source) }
        }
        guard current.id == "dots" else {
            cancelDotRead()
            if var page = recentPages["dots"] {
                Self.removeMessage(id, from: &page.messages)
                page.historyRevision = dotPageRevision
                page.seq = -1
                recentPages["dots"] = page
            }
            persistDot(recentPages["dots"])
            return
        }
        deltas[id] = nil
        if flow.activeID == id { flow.finish() }
        Self.removeMessage(id, from: &messages)
        if messages.isEmpty {
            persistDot(nil)
            if more { synchronize() }
        }
        persist()
    }

    private static func removeMessage(_ id: String, from rows: inout [Message]) {
        if let index = rows.firstIndex(where: { $0.id == id }) {
            if rows[index].role == "user", index + 1 < rows.count,
               rows[index + 1].role == "assistant", rows[index + 1].replyTo == nil {
                rows[index + 1].replyTo = id
            }
            rows.remove(at: index)
        }
    }

    private func delivered(_ requestID:String, in id:String) {
        let echo = awaitingEcho.removeValue(forKey: requestID)
        echo?.cancel()
        if delivery.pending[id]?.body.requestId == requestID {
            delivery.pending[id] = nil
            attempts.removeValue(forKey:id)?.cancel()
            saveSoon(immediate:true)
        } else if echo == nil || delivery.pending[id] != nil { return }
        // An instant Dot command can publish its completed header before the
        // HTTPS acceptance, with no second header after the echoed user row.
        if current.id == id, let c = chats.first(where:{ $0.id == id }), current.status != c.status {
            current.status = c.status
        }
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
                for source in PhotoSource.sent(turn.user, chat: id) { imageCache.releaseLocal(source) }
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
        guard !discarded, current.id == source.chat else { throw CancellationError() }
        if !hasReference(source) { try await addReference(source) }
        try Task.checkCancellation()
        guard !discarded, current.id == source.chat else { throw CancellationError() }
        imageMode = true
        requestedInput += 1
    }

    private func hasReference(_ source: PhotoSource) -> Bool {
        let sourceID = source.id
        return draftAttachments.contains { item in
            item.editSource == sourceID || (item.editSource != nil && item.id.uuidString == source.draftKey)
        }
    }

    private func addReference(_ source: PhotoSource) async throws {
        let bytes = try await imageCache.original(source, api: api)
        try Task.checkCancellation()
        guard !discarded, current.id == source.chat else { throw CancellationError() }
        let file = try await ImageGenService.reference(bytes)
        try Task.checkCancellation()
        guard !discarded, current.id == source.chat else { throw CancellationError() }
        if let key = source.draftKey {
            // Editing a file already in this draft replaces it in place. Never
            // resurrect a removed file or reuse its cached full-size original.
            guard let index = draftAttachments.firstIndex(where: { $0.id.uuidString == key }) else {
                throw CancellationError()
            }
            try installReference(file, source: source, replacing: index)
            return
        }
        var candidates: [DraftAttachment]
        var match: UUID?
        repeat {
            candidates = draftAttachments
            match = await DraftAttachment.match(file, in: candidates)
            try Task.checkCancellation()
            guard !discarded, current.id == source.chat else { throw CancellationError() }
            if hasReference(source) { return }
        } while !candidates.elementsEqual(draftAttachments, by: { $0.id == $1.id })
        if let match, let index = draftAttachments.firstIndex(where: { $0.id == match }) {
            draftAttachments[index].editSource = source.id
            return
        }
        try installReference(file, source: source)
    }

    private func installReference(_ file: Attachment, source: PhotoSource, replacing index: Int? = nil) throws {
        var next = draftAttachments
        let item = DraftAttachment(file: file, editSource: source.id)
        if let index { next[index] = item } else { next.append(item) }
        let count = next.reduce(0) { $0 + ($1.file.data?.utf8.count ?? 0) }
        guard next.count <= 12, count <= ImageGenService.maxBytes / 3 * 4 else {
            throw APIError("附件最多 12 个，总大小不能超过 12 MiB。请移除部分附件。")
        }
        draftAttachments = next
    }

    func generateImage() {
        guard !discarded, !composing, !presentingReply, delivery.pending[current.id] == nil else { return }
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
        let size = ImageGenService.resolveSize(config.options)
        let turn = ImageTurn(chat: chat, user: user, assistant: reply, size: size ?? "auto", started: now)
        imageCache.seed(files, chat: chat.id, message: user.id, project: chat.projectId,
                        draft: draftAttachments, local: true)
        imageTurns[chat.id, default: []].append(turn)
        messages.append(contentsOf: [user, reply])
        submission &+= 1
        delivery.drafts[chat.id] = nil
        draft = ""
        attachments = []
        imageMode = false
        saveSoon(immediate: true)
        imageTasks[chat.id] = Task { [weak self] in
            do {
                let image = try await ImageGenService.generate(config: config, prompt: prompt, size: size, attachments: files)
                try Task.checkCancellation()
                self?.completeImage(turn, image: image, files: files)
            } catch let failure as ImageDownloadFailure where !Task.isCancelled {
                self?.pauseDownload(turn, files: files, failure: failure)
            } catch {
                let reason = Task.isCancelled ? nil : (error as? APIError)?.message ?? "图像生成失败，请稍后重试。"
                self?.abandonImage(turn, files: files, reason: reason)
            }
        }
    }

    private func pauseDownload(_ turn: ImageTurn, files: [Attachment], failure: ImageDownloadFailure) {
        let id = turn.chat.id
        guard !discarded, let index = imageTurns[id]?.firstIndex(where: { $0.assistant.id == turn.assistant.id }) else { return }
        imageTasks[id] = nil
        downloadReferences[turn.assistant.id] = files
        imageTurns[id]?[index].downloadFailure = failure
    }

    func downloadError(for messageID: String, in chatID: String? = nil) -> String? {
        imageTurns[chatID ?? current.id]?.first { $0.assistant.id == messageID }?.downloadFailure?.error.message
    }

    func resumeDownload(_ messageID: String, restorePrompt: Bool) {
        let id = current.id
        guard !discarded, let index = imageTurns[id]?.firstIndex(where: { $0.assistant.id == messageID }),
              let turn = imageTurns[id]?[index], let failure = turn.downloadFailure,
              let files = downloadReferences[messageID] else { return }
        if restorePrompt {
            abandonImage(turn, files: files, reason: nil)
            return
        }
        guard !presentingReply, delivery.pending[id] == nil else { return }
        // A later turn may have completed in the meantime. Only retry the
        // download, never resubmit the billable generation request.
        imageTurns[id]?[index].downloadFailure = nil
        imageTasks[id] = Task { [weak self] in
            do {
                let image = try await ImageGenService.retryDownload(failure)
                try Task.checkCancellation()
                self?.completeImage(turn, image: image, files: files)
            } catch {
                if Task.isCancelled { self?.abandonImage(turn, files: files, reason: nil) }
                else {
                    let reason = (error as? APIError) ?? APIError("图片下载失败，请稍后重试。")
                    self?.pauseDownload(turn, files: files, failure: ImageDownloadFailure(url: failure.url, error: reason))
                }
            }
        }
    }

    private func uploads(in chatID: String) -> [Task<Void, Never>] {
        imageUploads.values.compactMap { $0.chatID == chatID ? $0.task : nil }
    }

    private func completeImage(_ turn: ImageTurn, image: GeneratedImage, files: [Attachment]) {
        let id = turn.chat.id
        let replyID = turn.assistant.id
        guard !discarded, let index = imageTurns[id]?.firstIndex(where: { $0.assistant.id == replyID }) else { return }
        imageTasks[id] = nil
        downloadReferences[replyID] = nil
        let ext = image.bytes.count <= ImageGenService.maxBytes ? (image.ext ?? "jpg") : "jpg"
        let name = "生成图像-\(replyID.prefix(8)).\(ext)"
        let media = MessageMedia(index: 0, name: name, kind: "image")
        let source = PhotoSource(chat: id, message: replyID, media: media)
        imageCache.seed(image, for: source)
        var reply = turn.assistant
        if id == "dots" { reply.created = Int64(Date.now.timeIntervalSince1970 * 1000) }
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
        // Serialize image commits within this chat without delaying local display.
        let timed = id == "dots" && chats.contains { $0.id == "dots" && $0.timezone != nil }
        let replyTime = reply.created
        let priorUploads = uploads(in: id)
        let upload = Task { [weak self, api] in
            defer { self?.imageUploads[replyID] = nil }
            for earlier in priorUploads {
                await earlier.value
                guard !Task.isCancelled else { return }
            }
            guard let encoded = try? await ImageGenService.encodeImage(image) else {
                if !Task.isCancelled { self?.reportSyncFailure(id) }
                return
            }
            guard !Task.isCancelled else { return }
            let payload = ImageMessageRequest(id: id, requestId: turn.user.id, assistantId: replyID,
                prompt: turn.user.text, model: turn.assistant.model ?? "gpt-image-1", projectId: turn.chat.projectId,
                attachments: files, image: Attachment(name: name, data: encoded),
                sentAt: timed ? turn.user.created : nil, repliedAt: timed ? replyTime : nil)
            // A failed best-effort upload never changes the locally rendered turn.
            let ack: Ack? = try? await api.post("/image-message", payload)
            guard !Task.isCancelled else { return }
            guard ack?.ok == true else { self?.reportSyncFailure(id); return }
            self?.synchronize()
        }
        imageUploads[replyID] = (id, upload)
    }

    private func reportSyncFailure(_ id: String) {
        if !discarded && current.id == id {
            error = "图片已在本机生成，但未同步到服务器。请打开图片并保存到相册。"
        }
    }

    private func abandonImage(_ turn: ImageTurn, files: [Attachment], reason: String?) {
        let id = turn.chat.id
        guard !discarded, let index = imageTurns[id]?.firstIndex(where: { $0.assistant.id == turn.assistant.id }) else { return }
        if imageTurns[id]?[index].generating == true { imageTasks[id] = nil }
        downloadReferences[turn.assistant.id] = nil
        for source in PhotoSource.sent(turn.user, chat: id) { imageCache.releaseLocal(source) }
        imageTurns[id]?.remove(at: index)
        if imageTurns[id]?.isEmpty == true { imageTurns[id] = nil }
        let ids = [turn.user.id, turn.assistant.id]
        recentPages[id]?.messages.removeAll { ids.contains($0.id) }
        if current.id == id { messages.removeAll { ids.contains($0.id) } }
        if current.id == id && !composing && draft.isEmpty && draftAttachments.isEmpty {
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

    private static let searchInstruction = "请联网搜索并核实最新信息，附上来源链接。\n\n"

    static func displayPrompt(_ text: String) -> String {
        text.hasPrefix(searchInstruction) ? String(text.dropFirst(searchInstruction.count)) : text
    }

    private var chatPrompt: String {
        webSearchMode && !draft.hasPrefix(Self.searchInstruction) ? Self.searchInstruction + draft : draft
    }

    private var sendEffort: String {
        guard deepThinking else { return current.effort }
        guard let levels = activeModel?.efforts, !levels.isEmpty else { return "high" }
        for name in ["persistent", "continuous", "sustained", "max", "ultra", "xhigh", "high", "medium", "low", "minimal"] {
            if let level = levels.first(where: { $0.lowercased() == name }) { return level }
        }
        return levels.last ?? current.effort
    }

    func send() {
        if imageMode { generateImage(); return }
        guard readyForInput, !discarded, !composing, !draftAttachments.isEmpty || draftStatus.hasText else { return }
        if revoked { error = connectionIssue; return }
        flow.finish()
        if let selected = activeModel, !selected.efforts.isEmpty, !current.effort.isEmpty,
           !selected.efforts.contains(current.effort) { current.effort = "" }
        if restored || pickedModel || current.updated > 0 { rememberModel(flush: false) }
        let c = current
        let sent = Int64(Date.now.timeIntervalSince1970 * 1000)
        let body = Outgoing(id:c.id, requestId:UUID().uuidString, text:chatPrompt, model:c.model, effort:sendEffort,
                            mode:c.mode, projectId:c.projectId, attachments:attachments, sentAt:c.id == "dots" ? sent : nil)
        effortOverrides[c.id] = body.effort == c.effort ? nil : (c.model, c.effort, body.effort)
        let item = PendingSend(body:body, chat:c, created:sent)
        livePromptID = body.requestId
        imageCache.seed(body.attachments, chat: body.id, message: body.requestId, project: body.projectId,
                        draft: draftAttachments)
        delivery.pending[c.id] = item
        delivery.drafts[c.id] = nil
        current.status = "running"
        messages.append(item.local)
        submission &+= 1
        draft = ""
        attachments = []
        if !restored { restoreLocal() }
        else if running { submit(c.id) } // submit writes the queue before transmission.
        else { saveSoon(immediate: true) }
    }

    private func resumeDelivery(wake:Bool = false) {
        guard running, restored, !revoked else { return }
        for request in delivery.cancellations.keys { submitStop(request) }
        for (id,item) in delivery.pending where item.automatic {
            if wake && item.failure != nil { attempts.removeValue(forKey:id)?.cancel() }
            submit(id)
        }
    }

    // On a healthy connection /send often beats the matching WebSocket row
    // by a few milliseconds. Do not download the preceding long reply and
    // its entire patch again while the outgoing bubble is being laid out.
    // A replay has no echo, so keep the HTTPS recovery path independent.
    private func reconcileAcceptance(_ body: Outgoing) {
        if !online || (current.id == body.id && loading) {
            if body.id == "dots" { supersedeDotRead() }
            synchronize()
            return
        }
        let request = body.requestId
        awaitingEcho[request] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.awaitingEcho[request] = nil
            self.synchronize()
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
                    // A follow-up must see this chat's completed images. Snapshot
                    // the tasks before suspending, as each removes itself on exit.
                    for upload in uploads(in: id) {
                        await upload.value
                        guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                    }
                    let ack: Ack = try await api.post("/send",body)
                    guard ack.ok else { throw APIError("未收到发送确认") }
                    guard !Task.isCancelled, delivery.pending[id]?.body.requestId == body.requestId else { return }
                    // An idempotent replay may have no new socket events.
                    attempts[id] = nil
                    delivered(body.requestId,in:id)
                    if current.id == id { current.status = "running" }
                    if !chats.contains(where:{ $0.id == id }) {
                        var header = item.chat
                        let text = Self.displayPrompt(body.text)
                        header.title = text.isEmpty ? (body.attachments.first?.name ?? "附件") : String(text.prefix(36))
                        header.updated = item.created
                        header.status = "running"
                        chats.insert(header,at:0)
                    }
                    reconcileAcceptance(body)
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
        if !composing && draft.isEmpty && draftAttachments.isEmpty && item.body.projectId == current.projectId {
            if item.body.text.hasPrefix(Self.searchInstruction) { webSearchMode = true }
            draft = Self.displayPrompt(item.body.text)
            attachments = item.body.attachments
        } else { keepCopy(item) }
    }
    func cancelSend() {
        livePromptID = nil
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
        guard !steering, !revoked, !composing, current.status == "running", let message = messages.last,
              message.role == "assistant", !draft.isEmpty, draftAttachments.isEmpty else { return }
        let id = current.id, text = draft, prompt = chatPrompt
        steering = true
        Task {
            defer { steering = false }
            do {
                let _: Ack = try await api.post("/steer",["id":id,"messageId":message.id,"text":prompt])
                if current.id == id && !composing && draft == text { draft = "" }
            } catch { self.error = error.localizedDescription }
        }
    }
    func stop() {
        livePromptID = nil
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
            else { current.projectId = project.id; current.mode = "read-only"; draftAttachments.removeAll { $0.file.path != nil } }
        }
        guard draftAttachments.count < 12 else { error = "最多添加 12 个附件"; return }
        guard !draftAttachments.contains(where: { $0.file.path == path }) else { return }
        draftAttachments.append(DraftAttachment(file: Attachment(name: (path as NSString).lastPathComponent, path: path)))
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
