import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryQuestion: View {
    @Binding var hasDraft: Bool
    let submit: (String, [Attachment]) -> Void
    @State private var prompt = MediaPrompt()
    @State private var dictation = Dictation()
    @State private var attachments: [DraftAttachment] = []
    @State private var importing = false
    @State private var choosing = false
    @State private var photo: PhotosPickerItem?
    @State private var pending: AttachmentImport?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase

    private var idle: Bool { dictation.phase == .idle }
    private var question: String { prompt.draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool { !question.isEmpty && pending == nil && idle }

    var body: some View {
        VStack(spacing: 4) {
            if !attachments.isEmpty { attachmentList }
            HStack(alignment: .bottom, spacing: 2) {
                add
                TextField("询问 ChatGPT", text: $prompt.draft, axis: .vertical)
                    .lineLimit(1...5).focused($focused).disabled(!idle)
                    .padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("library.question")
                if idle {
                    Button {
                        focused = false
                        dictation.begin(prompt, reduced: reduced)
                    } label: {
                        Image(systemName: "mic").font(.title2).frame(width: 44, height: 44)
                    }.accessibilityLabel("听写问题")
                    Button {
                        guard ready else { return }
                        focused = false
                        submit(question, attachments.map(\.file))
                    } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(width: 32, height: 32).background(Color.primary, in: .circle)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("附上当前文档并发送").disabled(!ready)
                    .accessibilityIdentifier("library.send")
                } else {
                    Button { dictation.cancel(restoring: prompt) } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("取消听写")
                    if dictation.phase == .recording {
                        Button { dictation.finish(prompt) } label: {
                            Image(systemName: "stop.circle.fill").font(.largeTitle).foregroundStyle(.red)
                                .frame(width: 44, height: 44)
                        }.accessibilityLabel("结束听写")
                    } else { ProgressView().frame(width: 44, height: 44) }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .glassEffect(.regular, in: .rect(cornerRadius: 25))
            .padding(.horizontal, focused || typeSize.isAccessibilitySize ? 12 : 32)
        }
        .padding(.bottom, 6)
        .onChange(of: !question.isEmpty || !attachments.isEmpty || !idle) { _, value in hasDraft = value }
        .onChange(of: phase) { _, value in if value == .background { dictation.cancel() } }
        .onDisappear { dictation.cancel() }
        .alert("提问", isPresented: Binding(
            get: { prompt.error != nil }, set: { if !$0 { prompt.error = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(prompt.error ?? "") }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): attach(.file(url))
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { prompt.error = "无法读取文件，请重新选择。" }
            }
        }
        .photosPicker(isPresented: $choosing, selection: $photo, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photo) { _, value in
            if let value { photo = nil; attach(.photo(value)) }
        }
        .task(id: pending?.id) {
            guard let job = pending else { return }
            defer { if pending?.id == job.id { pending = nil } }
            do {
                let files = try await job.read()
                try Task.checkCancellation()
                attachments.append(contentsOf: files.map { DraftAttachment(file: $0) })
            } catch is CancellationError {
            } catch { prompt.error = (error as? AttachmentImport.Failure)?.message ?? "无法读取附件。" }
        }
    }

    private var add: some View {
        Menu {
            Button("添加照片", systemImage: "photo") { choosing = true }
            Button("添加文件", systemImage: "doc") { importing = true }
        } label: {
            Group {
                if pending == nil { Image(systemName: "plus").font(.title2) }
                else { ProgressView() }
            }.frame(width: 44, height: 44)
        }
        .disabled(!idle || pending != nil || attachments.count >= AttachmentImport.maxCount - 1)
        .accessibilityLabel("追加附件")
    }

    private var attachmentList: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(attachments) { file in
                    Button {
                        attachments.removeAll { $0.id == file.id }
                    } label: {
                        HStack {
                            Text(file.file.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 170)
                            Image(systemName: "xmark.circle.fill")
                        }.font(.subheadline).frame(minHeight: 44)
                    }
                    .accessibilityLabel("移除附件 \(file.file.name)")
                    .buttonStyle(.glass)
                }
            }.padding(.horizontal, 16)
        }.scrollIndicators(.hidden)
    }

    private func attach(_ item: AttachmentImport.Item) {
        pending = AttachmentImport(chat: prompt.dictationID, items: [item], existing: attachments.map(\.file), forEdit: false)
    }
}
