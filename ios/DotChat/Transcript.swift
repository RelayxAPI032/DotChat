import SwiftUI
import UIKit

struct Transcript: View {
    let store: Store
    @Binding var systemInteraction: Bool
    @State private var speech = ReadAloud()
    var body: some View {
        MessageHistory(store: store, chatID: store.current.id, systemInteraction: $systemInteraction)
            .id(store.current.id)
            .environment(speech)
            .onChange(of:store.current.id) { speech.stop() }
            .onDisappear { speech.stop() }
    }
}

private struct MessageHistory: View {
    let store: Store
    let chatID: String
    private static let endID = "transcript-end"
    private var dot: Bool { chatID == "dots" }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var systemInteraction: Bool
    @State private var gallery: PhotoSelection?
    @State private var position = ScrollPosition(id: MessageHistory.endID, anchor: .bottom)
    @State private var browsingHistory = false
    @State private var nearBottom = true
    @State private var pastEnd = false
    @State private var scrolling = false
    @State private var emptyViewport = false
    @State private var visibleTail: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:dot ? 10 : 21) {
                if store.more {
                    Button("载入更早的消息") {
                        browsingHistory = true
                        if let first = store.messages.first { position.scrollTo(id:first.id,anchor:.top) }
                        store.loadOlder()
                    }.font(.subheadline).frame(maxWidth:.infinity,minHeight:44)
                }
                messageRows
                if let failure = store.deliveryFailure {
                    DeliveryIssue(store:store, reason:failure)
                        .padding(.horizontal,17)
                } else if store.current.busy && store.lastMessageRole != "assistant" {
                    ReplyProgress(dot:dot)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,17)
                }
                // A warm open has no change of ID on the first layout. Keep a
                // real target even when the last bubble is still being formatted.
                Color.clear.frame(height: 1).id(Self.endID).accessibilityHidden(true)
            }
            .scrollTargetLayout()
            .animation(reduceMotion || !store.generatingImage ? nil : .spring(duration: 0.35, bounce: 0),
                       value: store.activeImage?.assistant.id)
            .frame(maxWidth:.infinity,alignment:.topLeading)
        }
        .fullScreenCover(item: $gallery, onDismiss: { systemInteraction = false }) { selection in
            ImageLightbox(store: store, selection: selection)
        }
        .contentMargins(.top, 14, for: .scrollContent)
        .task { if dot { await store.refreshLegacyDotZone() } }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .contentMargins(.bottom, dot ? 9 : 0, for: .scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize,axes:.vertical)
        .defaultScrollAnchor(.bottom,for:.initialOffset)
        .defaultScrollAnchor(.top,for:.alignment)
        // Preserve the reader's position during resizes. Do not issue a scroll
        // while the keyboard or an interactive drag is changing the viewport.
        .defaultScrollAnchor(browsingHistory ? .top : .bottom, for: .sizeChanges)
        .scrollPosition($position, anchor: .bottom)
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
            guard store.current.id == chatID else { return }
            let empty = !ids.contains { $0 != Self.endID }
            if empty != emptyViewport { emptyViewport = empty }
        }
        .onScrollGeometryChange(for: HistoryEdge.self) { g in
            HistoryEdge(g)
        } action: { _, edge in
            #if DEBUG && targetEnvironment(simulator)
            if store.current.id == chatID { store.simulatorViewport = edge.details }
            #endif
            if nearBottom != edge.near { nearBottom = edge.near }
            if pastEnd != edge.pastEnd { pastEnd = edge.pastEnd }
        }
        .onScrollPhaseChange { old, phase, context in
            scrolling = phase != .idle
            if phase == .interacting { browsingHistory = true }
            guard phase == .idle, old == .interacting || old == .decelerating else { return }
            let g = context.geometry
            let gap = g.contentSize.height + g.contentInsets.bottom - g.contentOffset.y - g.containerSize.height
            browsingHistory = gap > 16
        }
        .task(id: correctionID) {
            guard let id = correctionID else { return }
            // The estimated scroll distance can say "at bottom" even when no
            // row intersects the keyboard-sized viewport. Resolve the actual
            // bubble first, then the edge if its final layout still needs it.
            for delay in [80, 200] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard !Task.isCancelled, correctionID == id, store.current.id == chatID else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if delay == 80 && visibleTail != id { position.scrollTo(id: id, anchor: .bottom) }
                    else { position.scrollTo(edge: .bottom) }
                }
            }
        }
        .onChange(of: Tail(submission: store.submission, id: store.messages.last?.id)) { old, new in
            // A fast response can replace the outgoing row as the last ID in
            // this same frame. Issue at most one position change per layout.
            if old.submission != new.submission || (new.id != nil && !scrolling && !browsingHistory) {
                pinLatest()
            }
        }
        .overlay {
            if !store.hasMessages, store.loading, !store.current.busy {
                ProgressView("正在载入消息").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .overlay(alignment:.bottom) {
            if browsingHistory && !nearBottom {
                Button("回到最新消息",systemImage:"arrow.down",action:goToLatest)
                    .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle)
                    .controlSize(.large).padding(.bottom,8)
            }
        }
    }

    private struct Tail: Equatable {
        let submission: Int
        let id: String?
    }

    private var correctionID: String? {
        guard !scrolling, let id = store.messages.last?.id else { return nil }
        if pastEnd || emptyViewport { return id }
        return !browsingHistory && (!nearBottom || visibleTail != id) ? id : nil
    }

    private struct HistoryEdge: Equatable {
        let near: Bool
        let pastEnd: Bool
        #if DEBUG && targetEnvironment(simulator)
        let details: String
        #endif

        init(_ geometry: ScrollGeometry) {
            let top = -geometry.contentInsets.top
            let end = max(top, geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height)
            let distance = end - geometry.contentOffset.y
            near = distance <= 16
            pastEnd = geometry.containerSize.height > 0 && distance < -8
            #if DEBUG && targetEnvironment(simulator)
            details = "视口 \(geometry.containerSize.height)，内容 \(geometry.contentSize.height)，距底 \(distance)"
            #endif
        }
    }

    private var messageRows: some View {
        // Use one snapshot for lazy row creation, including when older messages
        // are prepended. The message ID stays stable as its offset changes.
        let rows = store.messages
        let streaming = store.presentingReply && store.deliveryFailure == nil
        return ForEach(rows.enumerated(), id: \.element.id) { index, message in
            let previous = index > 0 ? rows[index - 1] : nil
            let next = index + 1 < rows.count ? rows[index + 1] : nil
            let paired = previous?.role == "user" && (message.replyTo == nil || message.replyTo == previous?.id)
            let pairsWithNext = next?.replyTo == nil || next?.replyTo == message.id
            // A completed row stays identical when a follow-up is appended.
            TranscriptRow(store: store, chatID: chatID, message: message, previousTime: previous?.created,
                          request: paired ? previous : nil,
                          followedByImage: message.role == "user" && pairsWithNext && isImageReply(next),
                          streaming: next == nil && message.role == "assistant" && streaming) { selection in
                gallery = selection
                systemInteraction = true
            }
            .equatable()
            .frame(maxWidth:.infinity,alignment:.topLeading)
            .padding(.horizontal,17)
            .id(message.id)
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                guard store.current.id == chatID else { return }
                if store.messages.last?.id == message.id {
                    visibleTail = visible ? message.id : nil
                }
                #if DEBUG && targetEnvironment(simulator)
                if visible { store.simulatorVisibleRows.insert(message.id) }
                else { store.simulatorVisibleRows.remove(message.id) }
                #endif
            }
            .transition(imageInsertion(for: message))
        }
    }

    private func isImageReply(_ message: Message?) -> Bool {
        guard let message, message.role == "assistant" else { return false }
        if let media = message.media { return media.contains { $0.kind == "image" } }
        return message.files.contains(where: MessageMedia.isImage)
    }

    private func imageInsertion(for message: Message) -> AnyTransition {
        guard !reduceMotion, let turn = store.activeImage(in: chatID),
              message.id == turn.user.id || message.id == turn.assistant.id else { return .identity }
        let offset = AnyTransition.offset(x: message.role == "user" ? 10 : 0, y: 12)
        return .asymmetric(insertion: offset.combined(with: .opacity), removal: .identity)
    }

    private func pinLatest() {
        guard store.current.id == chatID else { return }
        browsingHistory = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { scrollToEnd() }
    }

    private func scrollToEnd() {
        position.scrollTo(id: Self.endID, anchor: .bottom)
    }

    private func goToLatest() {
        browsingHistory = false
        withAnimation(reduceMotion ? nil : .smooth(duration:0.25)) { scrollToEnd() }
    }
}

private struct DeliveryIssue: View {
    let store: Store
    let reason: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment:.trailing,spacing:4) {
            Label(reason,systemImage:"exclamationmark.circle")
                .font(.subheadline)
                .foregroundStyle(.red)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal:false,vertical:true)
                .accessibilityLabel("发送失败，\(reason)")
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:16))
            layout {
                Button("取消发送") { store.cancelSend() }
                    .foregroundStyle(.secondary)
                    .frame(minHeight:44)
                Button("重试",systemImage:"arrow.clockwise") { store.retrySend() }
                    .frame(minHeight:44)
            }
            .font(.callout.weight(.medium))
        }
        .frame(maxWidth:.infinity,alignment:.trailing)
    }
}

private struct ReplyProgress: View {
    let dot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var pulse = false
    var body: some View {
        HStack(spacing:5) {
            ForEach(0..<(dot ? 3 : 1),id:\.self) { index in
                Circle().fill(dot ? Color.secondary : Color.blue)
                    .frame(width:dot ? 7 : 15,height:dot ? 7 : 15)
                    .scaleEffect(pulse ? 0.72 : 1)
                    .opacity(pulse ? 0.56 : 1)
                    .animation(reduced ? nil : .easeInOut(duration:0.63)
                        .delay(Double(index)*0.13).repeatForever(autoreverses:true),value:pulse)
            }
        }
        .frame(height:23)
        .padding(.horizontal,dot ? 14 : 0)
        .padding(.vertical,dot ? 9 : 0)
        .background(dot ? Color(uiColor:.secondarySystemBackground) : .clear,in:.capsule)
        .onAppear { pulse = !reduced }
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("正在思考")
    }
}

struct DotClock {
    let calendar: Calendar

    init(zone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.calendar = calendar
    }

    func date(_ time: Int64) -> Date { Date(timeIntervalSince1970: Double(time) / 1000) }

    func startsGroup(_ time: Int64, after previous: Int64?) -> Bool {
        guard let previous else { return true }
        let current = date(time), prior = date(previous)
        return current.timeIntervalSince(prior) >= 300 || !calendar.isDate(current, inSameDayAs: prior)
    }

    func label(_ date: Date, now: Date = .now, daily: Bool = false) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if daily { return "每天 " + time }
        if calendar.isDate(date, inSameDayAs: now) { return "今天 " + time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "昨天 " + time }
        let year = parts.year == calendar.component(.year, from: now) ? "" : "\(parts.year ?? 0)年"
        return "\(year)\(parts.month ?? 0)月\(parts.day ?? 0)日 \(time)"
    }
}

private struct DotTimeLabel: View {
    let time: Int64
    let clock: DotClock
    let role: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        TimelineView(.periodic(from: clock.calendar.startOfDay(for: .now), by: 60)) { context in
            let label = clock.label(clock.date(time), now: context.date)
            Text(verbatim: label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(contrast == .increased ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity)
                .accessibilityLabel((role == "user" ? "发送时间，" : "回复时间，") + label)
        }
    }
}

private struct TranscriptRow: View, Equatable {
    let store: Store
    let chatID: String
    let message: Message
    let previousTime: Int64?
    let request: Message?
    let followedByImage: Bool
    let streaming: Bool
    let onOpenPhoto: (PhotoSelection) -> Void
    // The photo action writes to the same gallery state for this chat's lifetime.
    // Only the changed row and its immediate neighbours need a new body.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.chatID == rhs.chatID && lhs.streaming == rhs.streaming &&
            lhs.previousTime == rhs.previousTime &&
            lhs.followedByImage == rhs.followedByImage && lhs.message == rhs.message && lhs.request == rhs.request
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @State private var replaceDraft = false
    @State private var pendingText = ""
    @State private var sendImmediately = false
    @State private var confirmingDelete = false
    @State private var showingReminder = false
    @State private var selecting = false

    private var dot: Bool { chatID == "dots" }
    private var visibleText: String {
        streaming && store.flow.activeID == message.id ? store.flow.visible : message.text
    }

    private var clock: DotClock { DotClock(zone: store.dotTimeZone) }
    private var reminderText: String {
        message.role == "user" ? Store.displayPrompt(message.text) : message.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if dot, (message.role == "user" || !message.text.isEmpty || !message.files.isEmpty || message.proposal != nil || message.browser != nil),
               clock.startsGroup(message.created, after: previousTime) {
                DotTimeLabel(time: message.created, clock: clock, role: message.role)
                    .padding(.top, previousTime == nil ? 0 : 6)
            }
            if message.role == "user" { outgoing } else { reply }
        }
        .sheet(isPresented: $showingReminder) {
            DotReminders(zone: store.dotTimeZone, initialText: reminderText)
        }
        .sheet(isPresented: $selecting) {
            NavigationStack {
                SelectableReply(text: reminderText)
                    .padding(.horizontal, 14)
                    .navigationTitle("选择文本")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { selecting = false } }
            }
        }
        .confirmationDialog(message.role == "user" ? "删除这条发送的消息？" : "删除这整条回复？",
                            isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("删除消息", role: .destructive) { store.deleteDotMessage(message.id) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会从所有配对设备的 Dot 对话中删除这条消息和随附上传文件。不会清除记忆、模型上下文或已设置的任务与提醒。")
        }
        .alert("替换当前草稿？", isPresented: $replaceDraft) {
            Button("取消", role: .cancel) {}
            Button(sendImmediately ? "替换并重发" : "替换草稿", role: .destructive) {
                usePendingText()
            }
        } message: {
            Text("这会清除输入框中的文字和附件。")
        }
    }

    @ViewBuilder private var dotActions: some View {
        if dot {
            Divider()
            let time = clock.label(clock.date(message.created))
            Text((message.role == "user" ? "发送于 " : "回复于 ") + time)
            if !reminderText.isEmpty {
                Button("选择文本", systemImage: "text.cursor") { selecting = true }
                Button("设置 iPhone 提醒", systemImage: "bell") { showingReminder = true }
                Button("用短信发送", systemImage: "message") { store.composeSMS(number: "", body: reminderText) }
            }
            Button("删除消息", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                .disabled(!store.canDeleteDotMessage(message.id))
        }
    }

    private var imagePrompt: Bool {
        followedByImage || store.activeImage(in: chatID)?.user.id == message.id
    }

    private var outgoing: some View {
        let photos = PhotoSource.sent(message, chat: chatID)
        let indices = Set(photos.map { $0.media.index })
        let other = message.files.indices.filter { !indices.contains($0) }
        return VStack(alignment: .trailing, spacing: 6) {
            if photos.count == 1, let source = photos.first {
                thumbnail(source, photos, size: 220)
            } else if !photos.isEmpty {
                LazyVGrid(columns: [GridItem(.fixed(108), spacing: 5), GridItem(.fixed(108))], spacing: 5) {
                    ForEach(photos) { source in thumbnail(source, photos, size: 108) }
                }.frame(width: 221)
            }
            if !message.text.isEmpty || !other.isEmpty { outgoingText(other) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func thumbnail(_ source: PhotoSource, _ photos: [PhotoSource], size: CGFloat) -> some View {
        PhotoThumbnail(store: store, source: source, size: size) {
            onOpenPhoto(PhotoSelection(photos: photos, id: source.id))
        }
        .contextMenu { dotActions }
    }

    private func outgoingText(_ indices: [Int]) -> some View {
        let text = Store.displayPrompt(message.text)
        return VStack(alignment: .leading, spacing: 8) {
            if imagePrompt {
                Label(message.files.isEmpty ? "创建图像" : "编辑图像", systemImage: "photo.fill")
                    .font(.caption.weight(.semibold))
            } else if text != message.text {
                Label("搜索", systemImage: "globe").font(.caption.weight(.semibold))
            }
            ForEach(indices, id: \.self) { index in
                Label {
                    Text(verbatim: message.files[index])
                } icon: {
                    Image(systemName: "doc")
                }
                .font(.subheadline.weight(.medium))
            }
            if !text.isEmpty {
                LongMessagePreview(text: text)
                    .lineSpacing(2)
            }
        }
        .foregroundStyle(dot ? Color.white : (scheme == .dark ? Color(red:0.72,green:0.83,blue:1) : Color(red:0.13,green:0.27,blue:0.66)))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(dot ? Color(red:0,green:0.61,blue:0.94) : Color.indigo.opacity(scheme == .dark ? 0.31 : 0.09),in:RoundedRectangle(cornerRadius:21,style:.continuous))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: 20).stroke(.secondary)
            }
        }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20))
        .contextMenu {
            if !text.isEmpty {
                Button("复制", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = text
                }
                Button(message.files.isEmpty ? "编辑" : "编辑文字", systemImage: "pencil") {
                    prepare(message, send: false)
                }
                Button(message.files.isEmpty ? "重新发送" : "仅重发文字", systemImage: "arrow.clockwise") {
                    prepare(message, send: true)
                }
                .disabled(store.presentingReply)
            }
            dotActions
        }
        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 44)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var reply: some View {
        let photos = PhotoSource.sent(message, chat: chatID)
        if let active = store.activeImage(in: chatID), active.assistant.id == message.id {
            ImageGenProgressCard(started: active.started, size: active.size, complete: false)
        } else if let failure = store.downloadError(for: message.id, in: chatID) {
            VStack(alignment: .leading, spacing: 10) {
                Label(failure, systemImage: "exclamationmark.triangle").font(.callout)
                ViewThatFits(in: .horizontal) {
                    HStack { downloadActions }
                    VStack(alignment: .leading) { downloadActions }
                }
                .buttonStyle(.glass)
            }
        } else if message.role == "assistant" && !photos.isEmpty {
            ForEach(photos) { photo in
                GeneratedImageCard(store: store, source: photo) {
                    onOpenPhoto(PhotoSelection(photos: photos, id: photo.id))
                }
                .contextMenu { dotActions }
            }
        } else {
            textReply
        }
    }

    @ViewBuilder private var downloadActions: some View {
        Button("重新下载", systemImage: "arrow.clockwise") { store.resumeDownload(message.id, restorePrompt: false) }
            .disabled(store.presentingReply)
        Button("取回提示词") { store.resumeDownload(message.id, restorePrompt: true) }
    }

    private var textReply: some View {
        VStack(alignment:.leading,spacing:5) {
            if !dot && !message.tools.isEmpty { ToolDetails(tools:message.tools).equatable() }
            if !visibleText.isEmpty {
                if dot {
                    DotBubbles(text:visibleText, streaming:streaming)
                        .contextMenu {
                            Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = visibleText }
                            ShareLink(item: visibleText, preview: SharePreview("完整回复"))
                            if let request, !request.text.isEmpty {
                                Button("重试",systemImage:"arrow.clockwise") { prepare(request,send:true) }
                                    .disabled(!store.readyForInput)
                            }
                            dotActions
                        }
                } else {
                    RichText(text:visibleText,streaming:streaming)
                }
            } else if streaming && message.approvals.isEmpty && message.proposal == nil && message.browser == nil {
                ReplyProgress(dot:dot)
            }
            if dot, let reference = message.browser {
                BrowserReplyCard(store: store, messageID: message.id, reference: reference)
                    .padding(.top, visibleText.isEmpty ? 0 : 6)
                    .contextMenu { dotActions }
            }
            if !dot && !message.diff.isEmpty { DiffButton(diff:message.diff) }
            ForEach(message.approvals) { approval in ApprovalRequest(store:store,approval:approval) }
            if let proposal = message.proposal, !proposal.isEmpty {
                DotsProposal(api: store.api, json: proposal) { dotActions }
            }
            if !dot && !streaming && !message.text.isEmpty {
                ResponseActions(store:store,message:message,request:request) { source,send in
                    prepare(source,send:send)
                }.transition(.opacity)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }

    private func prepare(_ source: Message, send: Bool) {
        pendingText = source.text
        sendImmediately = send
        if store.composing || !store.draftStatus.isEmpty || !store.draftAttachments.isEmpty {
            replaceDraft = true
        } else {
            usePendingText()
        }
    }

    private func usePendingText() {
        guard !sendImmediately || !store.current.busy else { return }
        let text = Store.displayPrompt(pendingText)
        if text != pendingText { store.webSearchMode = true }
        store.draft = text
        // History only contains display names. Never attach unrelated draft files.
        store.attachments = []
        store.imageMode = message.role == "user" && imagePrompt
        if store.imageMode {
            if sendImmediately && store.imageConfig.configured { store.generateImage() }
            else { store.requestedInput += 1 }
        } else if sendImmediately { store.send() } else { store.requestedInput += 1 }
    }
}

private struct DotBubbles: View {
    let text:String
    let streaming:Bool
    var body: some View {
        RichText(text: text, streaming: streaming, fillWidth: false, dotCards: true)
    }
}

private struct ToolDetails: View, Equatable {
    let tools: [String]
    @State private var showingAll = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.tools == rhs.tools }

    private var needsList: Bool {
        tools.count > 4 || tools.contains { text in
            text.utf8.count > 1024 || text.split(maxSplits: 12, omittingEmptySubsequences: false,
                                                whereSeparator: \.isNewline).count > 12
        }
    }

    private var label: some View {
        Label("工具记录（\(tools.count)）", systemImage: "terminal")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(minHeight: 30)
    }

    var body: some View {
        if needsList {
            Button { showingAll = true } label: {
                HStack {
                    label
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showingAll) {
                NavigationStack {
                    List(tools.indices, id: \.self) { index in
                        LongMessagePreview(text: tools[index])
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .navigationTitle("工具记录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { showingAll = false } }
                }
            }
        } else {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(tools.indices, id: \.self) { index in
                        if index > 0 { Divider() }
                        Text(verbatim: tools[index])
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 8)
            } label: { label }
            .tint(.secondary)
        }
    }
}

private struct ApprovalRequest: View {
    let store: Store
    let approval: Approval
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("需要你的批准", systemImage: "hand.raised")
                .font(.headline)
            Text(verbatim: approval.text)
                .font(.system(.callout, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Button {
                    store.approve(approval.id, allow: false)
                } label: {
                    Text("拒绝").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                Button {
                    store.approve(approval.id, allow: true)
                } label: {
                    Text("允许一次").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct DiffButton: View {
    let diff: String
    @State private var showingDiff = false

    var body: some View {
        Button("查看文件更改", systemImage: "doc.text.magnifyingglass") {
            showingDiff = true
        }
        .font(.subheadline.weight(.medium))
        .buttonStyle(.bordered)
        .sheet(isPresented: $showingDiff) {
            DiffSheet(diff: diff)
        }
    }
}

private struct DiffSheet: View {
    let diff: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("文件更改")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        TranscriptCopy(text: diff, label: "复制全部更改")
                    }
                }
        }
    }

    @ViewBuilder private var content: some View {
        let lines = diff.utf8.count <= 65536
            ? diff.split(maxSplits: 1200, omittingEmptySubsequences: false, whereSeparator: \.isNewline) : []
        if lines.isEmpty || lines.count > 1200 || lines.contains(where: { $0.utf8.count > 4096 }) {
            SelectableReply(text: diff)
                .padding(.horizontal, 14)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        let line = lines[index]
                        Text(verbatim: line.isEmpty ? " " : String(line))
                            .fontWeight(isHeader(line) ? .bold : .regular)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 2)
                            .background(highlight(line))
                    }
                }
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .padding(.vertical, 10)
            }
        }
    }

    private func isHeader(_ line: Substring) -> Bool {
        line.hasPrefix("diff --git ") || line.hasPrefix("+++ ") || line.hasPrefix("--- ") || line.hasPrefix("@@")
    }

    private func highlight(_ line: Substring) -> Color {
        if isHeader(line) { return Color(uiColor: .secondarySystemBackground) }
        guard contrast != .increased else { return .clear }
        switch line.first {
        case "+": return .green.opacity(0.13)
        case "-": return .red.opacity(0.13)
        default: return .clear
        }
    }
}
