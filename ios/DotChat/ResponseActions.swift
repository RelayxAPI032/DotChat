import AVFoundation
import SwiftUI
import UIKit

struct PressFeedback: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.82 : 1)
            .opacity(configuration.isPressed ? 0.56 : 1)
            .animation(reduced ? nil : .spring(duration:0.25,bounce:0.38), value:configuration.isPressed)
    }
}

struct TranscriptCopy: View {
    let text: String
    let label: String
    @State private var copied: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = UUID()
        } label: {
            Image(systemName:copied == nil ? "doc.on.doc" : "checkmark")
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value:reduced ? nil : copied)
                .frame(width:38,height:44).contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel(copied == nil ? label : "已复制")
        .sensoryFeedback(.success,trigger:copied) { _, new in new != nil }
        .task(id:copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for:.seconds(1.1)) } catch { return }
            copied = nil
        }
    }
}

@MainActor @Observable final class ReadAloud {
    private(set) var speakingID: String?
    // Transcript can be reconstructed many times as the keyboard moves.
    // Never initialize a speech engine until the user actually starts speech.
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var monitor: Task<Void,Never>?

    func toggle(_ message: Message) {
        let same = speakingID == message.id
        stop()
        guard !same else { return }
        let engine = synthesizer ?? AVSpeechSynthesizer()
        synthesizer = engine
        let utterance = AVSpeechUtterance(string:message.text)
        let chinese = message.text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        utterance.voice = AVSpeechSynthesisVoice(language:chinese ? "zh-CN" : "en-US")
        speakingID = message.id
        engine.speak(utterance)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                guard let self else { return }
                if self.synthesizer?.isSpeaking != true { self.speakingID = nil; return }
            }
        }
    }
    func stop() {
        monitor?.cancel()
        synthesizer?.stopSpeaking(at:.immediate)
        speakingID = nil
    }
}

struct ResponseActions: View {
    let store: Store
    let message: Message
    let request: Message?
    let retry: (Message, Bool) -> Void
    @Environment(ReadAloud.self) private var speech
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var reaction = 0
    @State private var branching = false
    private var playing: Bool { speech.speakingID == message.id }

    var body: some View {
        HStack(spacing:0) {
            TranscriptCopy(text:message.text,label:"复制回复")
            Menu {
                Button(reaction == 1 ? "取消有帮助" : "有帮助",systemImage:"hand.thumbsup") { rate(1) }
                Button(reaction == -1 ? "取消没帮助" : "没帮助",systemImage:"hand.thumbsdown") { rate(-1) }
            } label: {
                if reaction == 0 {
                    ZStack {
                        Image(systemName:"hand.thumbsup").offset(x:-4.5,y:-3.5)
                        Image(systemName:"hand.thumbsdown").offset(x:4.5,y:3.5)
                    }.font(.system(size:11,weight:.medium)).frame(width:38,height:44).contentShape(Rectangle())
                } else {
                    glyph(reaction == 1 ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                        .foregroundStyle(.tint)
                }
            }.accessibilityLabel("评价回复，仅保存在本机")
            Button { speech.toggle(message) } label: {
                glyph(playing ? "stop.fill" : "speaker.wave.2")
            }.accessibilityLabel(playing ? "停止朗读" : "朗读")
            // Give the share sheet a small title without building its preview
            // out of a potentially multi-page answer in the scrolling row.
            ShareLink(item: message.text, preview: SharePreview("完整回复")) {
                glyph("square.and.arrow.up")
            }.accessibilityLabel("分享回复")
            Menu {
                Section {
                    Button("在新聊天中创建分支对话",systemImage:"arrow.triangle.branch") {
                        branching = true
                        Task { await store.branch(at:message); branching = false }
                    }.disabled(branching || store.api.token.isEmpty || store.current.busy)
                } header: {
                    Text(Date(timeIntervalSince1970: Double(message.created) / 1000),format:.dateTime.month().day().hour().minute())
                }
                Section {
                    if let request, !request.text.isEmpty {
                        Button(request.files.isEmpty ? "重试" : "仅重试文字",systemImage:"arrow.triangle.2.circlepath") {
                            retry(request,true)
                        }.disabled(!store.readyForInput)
                        Button("搜索网页",systemImage:"globe") {
                            var web = request
                            web.text = "请搜索网页核实下面的问题，附上可访问的来源链接。如果当前没有联网工具，请明确告知我。\n\n" + request.text
                            retry(web,false)
                        }
                    }
                    Button("选择文本",systemImage:"text.cursor") { selecting = true }
                } header: {
                    if let model = message.model, !model.isEmpty { Text("已使用 \(model)") }
                }
            } label: {
                if branching { ProgressView().controlSize(.small).frame(width:38,height:44) }
                else { glyph("ellipsis") }
            }.accessibilityLabel("更多回复操作")
        }
        .font(.system(size:15,weight:.regular))
        .buttonStyle(PressFeedback())
        .foregroundStyle(.secondary)
        .tint(.secondary)
        .padding(.leading,-10)
        .padding(.vertical,-4)
        .onAppear { reaction = UserDefaults.standard.integer(forKey:"reply-vote-" + message.id) }
        .sensoryFeedback(.selection, trigger:reaction)
        .sheet(isPresented:$selecting) {
            NavigationStack {
                SelectableReply(text:message.text)
                    .padding(.horizontal,14)
                    .navigationTitle("选择文本")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { selecting = false } }
            }
        }
    }
    @State private var selecting = false

    private func glyph(_ name:String) -> some View {
        Image(systemName:name).frame(width:38,height:44).contentShape(Rectangle())
    }
    private func rate(_ value:Int) {
        withAnimation(reduced ? nil : .snappy) { reaction = value == reaction ? 0 : value }
        UserDefaults.standard.set(reaction,forKey:"reply-vote-" + message.id)
    }
}

struct SelectableReply: UIViewRepresentable {
    let text:String
    func makeUIView(context:Context) -> UITextView {
        let view = UITextView()
        view.font = .preferredFont(forTextStyle:.body)
        view.adjustsFontForContentSizeCategory = true
        view.isEditable = false
        view.isSelectable = true
        view.text = text
        return view
    }
    func updateUIView(_ view:UITextView,context:Context) {
        if view.text != text { view.text = text }
    }
}
