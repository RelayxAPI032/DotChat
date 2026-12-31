import SwiftUI
import UIKit

struct Transcript: View {
    let store: Store
    @Binding var systemInteraction: Bool
    @State private var speech = ReadAloud()
    var body: some View {
        MessageHistory(store: store, systemInteraction: $systemInteraction)
            .id(store.current.id)
            .environment(speech)
            .onChange(of:store.current.id) { speech.stop() }
            .onDisappear { speech.stop() }
    }
}

private struct MessageHistory: View {
    let store: Store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var systemInteraction: Bool
    @State private var gallery: PhotoSelection?
    @State private var position = ScrollPosition(idType: String.self)
    @State private var browsingHistory = false
    @State private var nearBottom = true
    @State private var contentOverflows = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:store.current.id == "dots" ? 10 : 21) {
                if store.more {
                    Button("载入更早的消息") {
                        browsingHistory = true
                        if let first = store.messages.first { position.scrollTo(id:first.id,anchor:.top) }
                        store.loadOlder()
                    }.font(.subheadline).frame(maxWidth:.infinity,minHeight:44)
                }
                ForEach(store.messages) { message in
                    TranscriptRow(store: store, message: message, isLast: message.id == store.messages.last?.id) { selection in
                        gallery = selection
                        systemInteraction = true
                    }
                        .frame(maxWidth:.infinity,alignment:.topLeading)
                        .padding(.horizontal,17)
                        .id(message.id)
                }
                if let failure = store.deliveryFailure {
                    DeliveryIssue(store:store, reason:failure)
                        .padding(.horizontal,17)
                } else if store.current.busy && store.messages.last?.role != "assistant" {
                    ReplyProgress(dot:store.current.id == "dots")
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .padding(.horizontal,17)
                }
            }
            .scrollTargetLayout()
            .frame(maxWidth:.infinity,alignment:.topLeading)
        }
        .fullScreenCover(item: $gallery, onDismiss: { systemInteraction = false }) { selection in
            ImageLightbox(store: store, selection: selection)
        }
        .contentMargins(.top, store.current.id == "dots" ? 108 : 14, for: .scrollContent)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .contentMargins(.bottom,12,for:.scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize,axes:.vertical)
        .defaultScrollAnchor(.top,for:.initialOffset)
        .defaultScrollAnchor(.top,for:.alignment)
        .defaultScrollAnchor(.top,for:.sizeChanges)
        .scrollPosition($position)
        .onScrollGeometryChange(for:HistoryMetrics.self) { g in
            let height = g.contentSize.height + g.contentInsets.top + g.contentInsets.bottom
            let excess = height - g.containerSize.height
            return HistoryMetrics(height:Int(height.rounded()),overflows:excess > 1,
                near:excess <= 16 || excess - g.contentOffset.y - g.contentInsets.top <= 16)
        } action: { old, latest in
            nearBottom = latest.near
            contentOverflows = latest.overflows
            if !latest.overflows { browsingHistory = false }
            if !browsingHistory && latest.overflows && (abs(latest.height - old.height) > 2 || !old.overflows) {
                position.scrollTo(edge:.bottom)
            }
        }
        .onScrollPhaseChange { old, phase, context in
            if phase == .interacting { browsingHistory = true }
            guard phase == .idle, old == .interacting || old == .decelerating else { return }
            let g = context.geometry
            let gap = g.contentSize.height + g.contentInsets.bottom - g.contentOffset.y - g.containerSize.height
            browsingHistory = gap > 16 && contentOverflows
        }
        .onChange(of:store.messages.last?.id) {
            if store.messages.last?.role == "user" || store.generatingImage {
                browsingHistory = false
                if contentOverflows { goToLatest() }
            }
        }
        .overlay(alignment:.bottom) {
            if browsingHistory && !nearBottom && contentOverflows {
                Button("回到最新消息",systemImage:"arrow.down",action:goToLatest)
                    .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle)
                    .controlSize(.large).padding(.bottom,8)
            }
        }
    }

    private func goToLatest() {
        browsingHistory = false
        withAnimation(reduceMotion ? nil : .smooth(duration:0.25)) { position.scrollTo(edge:.bottom) }
    }
}

private struct HistoryMetrics: Equatable {
    let height: Int
    let overflows: Bool
    let near: Bool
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

private struct TranscriptRow: View {
    let store: Store
    let message: Message
    let isLast: Bool
    let onOpenPhoto: (PhotoSelection) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @State private var replaceDraft = false
    @State private var pendingText = ""
    @State private var sendImmediately = false

    private var dot: Bool { store.current.id == "dots" }
    private var streaming: Bool { isLast && store.presentingReply && store.deliveryFailure == nil }
    private var visibleText: String {
        store.flow.activeID == message.id ? store.flow.visible : message.text
    }
    private var request: Message? {
        guard let i = store.messages.lastIndex(where: { $0.id == message.id }), i > 0,
              store.messages[i-1].role == "user" else { return nil }
        return store.messages[i-1]
    }

    var body: some View {
        Group {
            if message.role == "user" {
                outgoing
            } else {
                reply
            }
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

    private var imagePrompt: Bool {
        if store.activeImage?.user.id == message.id { return true }
        guard let index = store.messages.firstIndex(where: { $0.id == message.id }),
              index + 1 < store.messages.count else { return false }
        let next = store.messages[index + 1]
        return next.role == "assistant" && !PhotoSource.sent(next, chat: store.current.id).isEmpty
    }

    private var outgoing: some View {
        let photos = PhotoSource.sent(message, chat: store.current.id)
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
    }

    private func outgoingText(_ indices: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if imagePrompt {
                Label(message.files.isEmpty ? "创建图像" : "编辑图像", systemImage: "photo.fill")
                    .font(.caption.weight(.semibold))
            }
            ForEach(indices, id: \.self) { index in
                Label {
                    Text(verbatim: message.files[index])
                } icon: {
                    Image(systemName: "doc")
                }
                .font(.subheadline.weight(.medium))
            }
            if !message.text.isEmpty {
                Text(verbatim: message.text)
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
            if !message.text.isEmpty {
                Button("复制", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = message.text
                }
                Button(message.files.isEmpty ? "编辑" : "编辑文字", systemImage: "pencil") {
                    prepare(message, send: false)
                }
                Button(message.files.isEmpty ? "重新发送" : "仅重发文字", systemImage: "arrow.clockwise") {
                    prepare(message, send: true)
                }
                .disabled(store.presentingReply)
            }
        }
        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 44)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var reply: some View {
        let photos = PhotoSource.sent(message, chat: store.current.id)
        if let active = store.activeImage, active.assistant.id == message.id {
            ImageGenProgressCard(started: active.started, size: active.size, complete: false)
        } else if message.role == "assistant" && !photos.isEmpty {
            ForEach(photos) { photo in
                GeneratedImageCard(store: store, source: photo) {
                    onOpenPhoto(PhotoSelection(photos: photos, id: photo.id))
                }
            }
        } else {
            textReply
        }
    }

    private var textReply: some View {
        VStack(alignment:.leading,spacing:5) {
            if !message.tools.isEmpty { ToolDetails(tools:message.tools) }
            if !visibleText.isEmpty {
                if dot {
                    DotBubbles(text:visibleText, streaming:streaming)
                        .contextMenu {
                            Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = visibleText }
                            ShareLink(item:visibleText)
                            if let request, !request.text.isEmpty {
                                Button("重试",systemImage:"arrow.clockwise") { prepare(request,send:true) }
                                    .disabled(!store.readyForInput)
                            }
                        }
                } else {
                    RichText(text:visibleText,streaming:streaming)
                }
            } else if streaming && message.approvals.isEmpty && message.proposal == nil {
                ReplyProgress(dot:dot)
            }
            if !message.diff.isEmpty { DiffButton(diff:message.diff) }
            ForEach(message.approvals) { approval in ApprovalRequest(store:store,approval:approval) }
            if let proposal = message.proposal, !proposal.isEmpty {
                DotsProposal(api:store.api,json:proposal)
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
        if !store.draft.isEmpty || !store.attachments.isEmpty {
            replaceDraft = true
        } else {
            usePendingText()
        }
    }

    private func usePendingText() {
        guard !sendImmediately || !store.current.busy else { return }
        store.draft = pendingText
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

private struct ToolDetails: View {
    let tools: [String]

    var body: some View {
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
        } label: {
            Label("工具记录（\(tools.count)）", systemImage: "terminal")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: 30)
        }
        .tint(.secondary)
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
                .buttonStyle(.bordered)
                Button {
                    store.approve(approval.id, allow: true)
                } label: {
                    Text("允许一次").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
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
        let lines = diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        NavigationStack {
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

struct ImageGenProgressCard: View {
    let started: Date
    let size: String
    let complete: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    private var ratio: CGFloat {
        switch size {
        case "1536x1024": 1.5
        case "1024x1536": 2.0 / 3.0
        default: 1
        }
    }
    private func phase(_ progress: Int) -> String {
        switch progress {
        case ..<25: "正在勾勒草图"
        case ..<50: "正在生成初稿"
        case ..<75: "正在构建场景"
        case ..<92: "完善细节"
        case ..<100: "即将完成"
        default: "已完成"
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: reduced ? 1 : 1.0 / 30, paused: complete)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(started))
            let progress = complete ? 100 : Int((96 - 88 * exp(-elapsed / 32)).rounded())
            VStack(alignment: .leading, spacing: 10) {
                Text(phase(progress)).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .opacity(reduced || complete ? 1 : 0.85 + 0.15 * cos(elapsed * 3))
                surface(elapsed: elapsed, progress: progress)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(phase(progress))
            .accessibilityValue("预计进度 \(progress)%")
        }
    }

    private func surface(elapsed: Double, progress: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let light = scheme == .light
        let highContrast = contrast == .increased
        let calm = reduced
        return Canvas { context, canvasSize in
            Self.draw(&context, size: canvasSize, time: elapsed, calm: calm, highContrast: highContrast, light: light)
        }
        .aspectRatio(ratio, contentMode: .fit)
        .frame(maxWidth: min(320, 420 * ratio))
        .background(Color(uiColor: .secondarySystemBackground), in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(highContrast ? 0.45 : 0.12), lineWidth: 1 / displayScale) }
        .overlay(alignment: .bottomTrailing) {
            GlassEffectContainer {
                Text("\(progress)%").font(.subheadline.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
            }.padding(12)
        }
    }

    nonisolated private static func draw(_ context: inout GraphicsContext, size: CGSize, time: Double,
                                         calm: Bool, highContrast: Bool, light: Bool) {
        let columns = max(1, Int(size.width / 14))
        let rows = max(1, Int(size.height / 14))
        let dx = size.width / CGFloat(columns)
        let dy = size.height / CGFloat(rows)
        let color = light ? Color(red: 0.08, green: 0.39, blue: 0.94) : Color(red: 0.24, green: 0.61, blue: 1)
        for row in 0..<rows {
            for column in 0..<columns {
                let u = Double(column) - Double(columns) * 0.47
                let v = Double(row) - Double(rows) * 0.44
                let radial = sin(hypot(u, v) * 0.68 - time * 2.5)
                let diagonal = cos((u + v) * 0.35 - time * 1.55)
                let wave = calm ? 0.42 : 0.5 + 0.32 * radial + 0.18 * diagonal
                let radius = CGFloat(1.2 + 2.25 * wave)
                let x = (CGFloat(column) + 0.5) * dx - radius
                let y = (CGFloat(row) + 0.5) * dy - radius
                let rect = CGRect(x: x, y: y, width: 2 * radius, height: 2 * radius)
                let opacity = (highContrast ? 0.4 : 0.15) + 0.6 * wave
                context.fill(Path(ellipseIn: rect), with: .color(color.opacity(opacity)))
            }
        }
    }
}

private struct GeneratedImageCard: View {
    let store: Store
    let source: PhotoSource
    let open: () -> Void
    @State private var image: UIImage?
    @State private var revealed = false
    @State private var failed = false
    @State private var retry = 0
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let image {
                completed(image)
            } else if failed {
                Button("重新加载图片", systemImage: "arrow.clockwise") { retry += 1 }
                    .buttonStyle(.glass)
            } else {
                ProgressView().frame(maxWidth: 320, minHeight: 220)
            }
        }
        .task(id: retry) { await load() }
    }

    private func load() async {
        guard image == nil else { return }
        failed = false
        do {
            let photo: UIImage
            if let cached = store.imageCache.localImage(source) {
                photo = cached
            } else {
                photo = try await store.imageCache.load(source, api: store.api, full: true)
            }
            try Task.checkCancellation()
            image = photo
            try await Task.sleep(for: .milliseconds(65))
            withAnimation(.easeOut(duration: reduced ? 0.2 : 0.45)) { revealed = true }
        } catch {
            if image != nil { revealed = true }
            else if !Task.isCancelled { failed = true }
        }
    }

    private func completed(_ original: UIImage) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let photo = Image(uiImage: original)
        let ratio = original.size.width / max(original.size.height, 1)
        let size = ratio < 0.9 ? "1024x1536" : ratio > 1.1 ? "1536x1024" : "auto"
        return Button(action: open) {
            photo.resizable().scaledToFit().frame(maxWidth: min(420, 420 * ratio))
                .blur(radius: reduced || revealed ? 0 : 7)
                .opacity(revealed ? 1 : 0)
                .overlay {
                    if !revealed {
                        ImageGenProgressCard(started: .now, size: size, complete: true)
                            .transition(.opacity).allowsHitTesting(false)
                    }
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.12), lineWidth: 1 / displayScale) }
                .contentShape(shape)
        }
        .buttonStyle(.plain).accessibilityLabel("查看生成图像")
        .overlay(alignment: .bottomTrailing) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    EditImageButton(store: store, source: source) {}
                    ShareLink(item: photo, preview: SharePreview("生成图像", image: photo)) {
                        Label("分享", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                    }.buttonBorderShape(.circle)
                }.buttonStyle(.glass).controlSize(.large)
            }
            .padding(12).opacity(revealed ? 1 : 0)
        }
    }
}
