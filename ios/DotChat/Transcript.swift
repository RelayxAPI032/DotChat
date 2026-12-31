import SwiftUI
import UIKit

struct Transcript: View {
    let store: Store

    var body: some View {
        if store.messages.isEmpty && !store.current.busy {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MessageHistory(store: store)
                .id(store.current.id)
        }
    }
}

private struct MessageHistory: View {
    let store: Store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition(idType: String.self, edge: .bottom)
    @State private var nearBottom = true
    @State private var browsingHistory = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if store.more {
                    Button("载入更早的消息") {
                        browsingHistory = true
                        // Keep the first visible message in place when the page is prepended.
                        if let first = store.messages.first {
                            position.scrollTo(id: first.id, anchor: .top)
                        }
                        store.loadOlder()
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                ForEach(store.messages) { message in
                    TranscriptRow(
                        store: store, message: message,
                        isLast: message.id == store.messages.last?.id
                    )
                }
                if store.current.busy && store.messages.last?.role != "assistant" {
                    ReplyProgress()
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .alignment)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let end = geometry.contentSize.height + geometry.contentInsets.bottom
            if end + geometry.contentInsets.top <= geometry.containerSize.height + 16 { return true }
            return end - geometry.contentOffset.y - geometry.containerSize.height <= 16
        } action: { _, isNear in
            nearBottom = isNear
        }
        .onScrollPhaseChange { oldPhase, phase, context in
            if phase == .interacting { browsingHistory = true }
            // SwiftUI releases the edge anchor during a drag. Reattach only after
            // the user returns to the end, never in response to individual tokens.
            guard phase == .idle, oldPhase == .interacting || oldPhase == .decelerating else { return }
            let geometry = context.geometry
            let end = geometry.contentSize.height + geometry.contentInsets.bottom
            if end - geometry.contentOffset.y - geometry.containerSize.height <= 16 {
                browsingHistory = false
                position.scrollTo(edge: .bottom)
            }
        }
        .onChange(of: store.messages.last?.id) {
            if store.messages.last?.role == "user" { goToLatest() }
        }
        .overlay(alignment: .bottom) {
            if browsingHistory && !nearBottom {
                Button(action: goToLatest) {
                    Label("回到最新消息", systemImage: "arrow.down")
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.bottom, 8)
            }
        }
    }

    private func goToLatest() {
        browsingHistory = false
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
            position.scrollTo(edge: .bottom)
        }
    }
}

private struct ReplyProgress: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在回复…")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

private struct TranscriptRow: View {
    let store: Store
    let message: Message
    let isLast: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var replaceDraft = false
    @State private var pendingText = ""
    @State private var sendImmediately = false

    private var streaming: Bool { isLast && store.current.busy }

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

    private var outgoing: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.files.indices, id: \.self) { index in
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
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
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
                .disabled(store.current.busy)
            }
        }
        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 44)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var reply: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !message.tools.isEmpty {
                ToolDetails(tools: message.tools)
            }
            if streaming {
                if !message.text.isEmpty {
                    Text(verbatim: message.text)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                } else if message.approvals.isEmpty {
                    ReplyProgress()
                }
            } else if !message.text.isEmpty {
                RichText(text: message.text)
            }
            if !message.diff.isEmpty {
                DiffButton(diff: message.diff)
            }
            ForEach(message.approvals) { approval in
                ApprovalRequest(store: store, approval: approval)
            }
            if let proposal = message.proposal, !proposal.isEmpty {
                DotsProposal(api: store.api, json: proposal)
            }
            if !streaming {
                responseActions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var responseActions: some View {
        HStack(spacing: 0) {
            if !message.text.isEmpty {
                TranscriptCopy(text: message.text, label: "复制回复")
            }
            if isLast, let request = store.messages.dropLast().last,
               request.role == "user", !request.text.isEmpty, request.files.isEmpty {
                Button {
                    prepare(request, send: true)
                } label: {
                    Label("重新发送上一条消息", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            if !message.usage.isEmpty {
                Text(verbatim: message.usage)
                    .font(.caption.monospacedDigit())
                    .accessibilityLabel("用量 \(message.usage)")
                    .padding(.leading, 6)
            }
        }
        .buttonStyle(.plain)
        .font(.subheadline)
        .foregroundStyle(.secondary)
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
        if sendImmediately { store.send() }
    }
}

private struct TranscriptCopy: View {
    let text: String
    let label: String
    @State private var copied: UUID?

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = UUID()
        } label: {
            Image(systemName: copied == nil ? "doc.on.doc" : "checkmark")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(copied == nil ? label : "已复制")
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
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
                .frame(minHeight: 44)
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
