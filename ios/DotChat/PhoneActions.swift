import SwiftUI
import AppIntents
import MessageUI
import UserNotifications

@MainActor @Observable final class DotRoute {
    enum Destination: Equatable { case chat, phone, browser }
    static let shared = DotRoute()
    var request: Destination?
}

struct OpenDotIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 Dot 对话"
    static var supportedModes: IntentModes { .foreground }
    @MainActor func perform() async throws -> some IntentResult {
        DotRoute.shared.request = .chat
        return .result()
    }
}

struct OpenPhoneIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 iPhone 操作"
    static var supportedModes: IntentModes { .foreground }
    @MainActor func perform() async throws -> some IntentResult {
        DotRoute.shared.request = .phone
        return .result()
    }
}

struct OpenDotBrowserIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 Dot 浏览器"
    static var supportedModes: IntentModes { .foreground }
    @MainActor func perform() async throws -> some IntentResult {
        DotRoute.shared.request = .browser
        return .result()
    }
}

struct DotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenDotIntent(), phrases: ["打开 \(.applicationName) 的对话"],
                    shortTitle: "打开 Dot 对话", systemImageName: "bubble.left")
        AppShortcut(intent: OpenPhoneIntent(), phrases: ["打开 \(.applicationName) 的手机操作"],
                    shortTitle: "iPhone 操作", systemImageName: "iphone")
        AppShortcut(intent: OpenDotBrowserIntent(), phrases: ["打开 \(.applicationName) 的浏览器"],
                    shortTitle: "打开 Dot 浏览器", systemImageName: "safari")
    }
}

struct SMSDraft: Identifiable {
    let id = UUID()
    let number: String
    let body: String
}

struct MessageComposer: UIViewControllerRepresentable {
    let draft: SMSDraft
    let finish: @MainActor (String?) -> Void

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let finish: @MainActor (String?) -> Void
        init(_ finish: @escaping @MainActor (String?) -> Void) { self.finish = finish }
        nonisolated func messageComposeViewController(_ controller: MFMessageComposeViewController,
                                                     didFinishWith result: MessageComposeResult) {
            let issue = result == .failed ? "短信发送失败，请检查号码和蜂窝网络。" : nil
            Task { @MainActor [finish] in finish(issue) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.messageComposeDelegate = context.coordinator
        if !draft.number.isEmpty { controller.recipients = [draft.number] }
        controller.body = draft.body
        return controller
    }
    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}
}

extension Store {
    func composeSMS(number: String, body: String) {
        guard MFMessageComposeViewController.canSendText() else {
            error = "此设备当前无法发送短信。"
            return
        }
        smsDraft = SMSDraft(number: number, body: body)
    }

    func handlePhoneCommand() -> Bool {
        guard current.id == "dots", draftAttachments.isEmpty, !webSearchMode, !deepThinking,
              let command = DotCommand.parse(draft, name: dotName, zone: dotTimeZone) else { return false }
        guard !phoneBusy else { error = "请等上一个手机操作完成。"; return true }
        let zone = dotTimeZone
        let input = draft
        phoneBusy = true
        Task {
            defer { phoneBusy = false }
            do {
                let clock = DotClock(zone: zone)
                switch command {
                case .browser:
                    DotRoute.shared.request = .browser
                case .invalid(let reason): throw APIError(reason)
                case .sms(let number, let body):
                    composeSMS(number: number, body: body)
                    guard smsDraft != nil else { return }
                case .alarm(let title, let date):
                    try await DotAlarms.schedule(title: title, date: date)
                    error = "已设置闹钟，\(clock.label(date))（\(zone.identifier)）。"
                case .countdown(let title, let seconds):
                    try await DotAlarms.countdown(title: title, seconds: seconds)
                    error = "倒计时已开始，\(seconds) 秒后响铃。"
                case .reminder(let text, let date, let daily):
                    try await DotReminders.add(text: text, date: date, daily: daily, zone: zone)
                    error = "已添加提醒，\(clock.label(date, daily: daily))（\(zone.identifier)）。"
                case .shortcut(let name):
                    var url = URLComponents()
                    url.scheme = "shortcuts"
                    url.host = "run-shortcut"
                    url.queryItems = [URLQueryItem(name: "name", value: name)]
                    guard let link = url.url, await UIApplication.shared.open(link) else {
                        throw APIError("无法打开快捷指令，请检查是否已安装。")
                    }
                case .push(let enabled):
                    guard !api.token.isEmpty else { throw APIError("请先配对服务器。") }
                    let push = DotPush.shared
                    guard !push.busy else { throw APIError("正在更新回复推送，请稍后再试。") }
                    push.change(enabled)
                    while push.busy { try await Task.sleep(for: .milliseconds(150)) }
                    if let issue = push.issue { throw APIError(issue) }
                    guard push.enabled == enabled else { throw APIError("未能更新推送设置。") }
                    error = enabled ? "已开启回复推送。" : "已关闭回复推送。"
                }
                if current.id == "dots", draft == input { draft = "" }
            } catch { self.error = error.localizedDescription }
        }
        return true
    }
}

struct PhoneActions: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    private let push = DotPush.shared
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("回复完成时推送", isOn: Binding(get: { push.enabled }, set: { push.change($0) }))
                        .disabled(store.api.token.isEmpty || push.busy)
                    if push.busy { ProgressView("正在更新…") }
                    if let issue = push.issue { Text(issue).foregroundStyle(.secondary) }
                } footer: {
                    Text(store.api.token.isEmpty ? "配对服务器后可开启回复推送。" : "需要配置 APNs。通知不包含聊天正文。")
                }
                DotAlarmPanel(zone: store.dotTimeZone)
                Section("直接对 \(store.dotName) 说") {
                    ForEach(["明天早上七点叫我起床", "倒计时十分钟", "每天上午九点提醒我吃药",
                             "运行快捷指令「回家」", "给手机号发短信说我到家了", "开启回复推送"], id: \.self) {
                        Text(verbatim: $0)
                    }
                }
                Section {
                    Text("请把手机号换成实际号码，在系统短信界面确认发送。快捷指令需先在本机创建。")
                    Text("对 Siri 说“打开 DotChat 的对话”或“打开 DotChat 的手机操作”。")
                }.foregroundStyle(.secondary)
            }
            .navigationTitle("iPhone 操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}
