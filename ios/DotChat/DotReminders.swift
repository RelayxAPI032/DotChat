import SwiftUI
import UIKit
import UserNotifications

final class DotNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let prefix = "dotchat.local."

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        if response.notification.request.content.userInfo["chatId"] as? String == "dots" {
            Task { @MainActor in DotRoute.shared.request = .chat }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        completionHandler(notification.request.identifier.hasPrefix(Self.prefix) ? [.banner, .sound, .list] : [])
    }
}

private struct PendingReminder: Identifiable, Sendable {
    let id: String
    let text: String
    let date: Date
    let daily: Bool
    let zone: TimeZone

    init?(_ request: UNNotificationRequest) {
        guard request.identifier.hasPrefix(DotNotificationDelegate.prefix),
              let trigger = request.trigger as? UNCalendarNotificationTrigger,
              let next = trigger.nextTriggerDate() else { return nil }
        id = request.identifier
        text = request.content.body
        date = next
        daily = trigger.repeats
        zone = trigger.dateComponents.timeZone ?? .current
    }

    static func load() async -> [Self] {
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        return requests.compactMap(Self.init).sorted { $0.date < $1.date }
    }
}

struct DotReminders: View {
    let zone: TimeZone
    @State private var text: String
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var daily = false
    @State private var saving = false
    @State private var denied = false
    @State private var failure: String?
    @State private var savedTime: String?
    @State private var pending: [PendingReminder] = []
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    init(zone: TimeZone, initialText: String = "") {
        self.zone = zone
        _text = State(initialValue: String(initialText.prefix(200)))
    }

    private var bodyText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var clock: DotClock { DotClock(zone: zone) }
    private var trigger: UNCalendarNotificationTrigger {
        let units: Set<Calendar.Component> = daily ? [.hour, .minute] : [.year, .month, .day, .hour, .minute]
        var parts = clock.calendar.dateComponents(units, from: date)
        parts.calendar = clock.calendar
        parts.timeZone = zone
        parts.second = 0
        return UNCalendarNotificationTrigger(dateMatching: parts, repeats: daily)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("提醒我做什么？", text: $text, axis: .vertical)
                        .lineLimit(2...6)
                        .onChange(of: text) { if !text.isEmpty { savedTime = nil } }
                    if bodyText.count > 200 {
                        Text("请将提醒内容缩短到 200 个字以内。").foregroundStyle(.red)
                    }
                    Picker("重复", selection: $daily) {
                        Text("仅一次").tag(false)
                        Text("每天").tag(true)
                    }
                    DatePicker("提醒时间", selection: $date, displayedComponents: daily ? [.hourAndMinute] : [.date, .hourAndMinute])
                        .environment(\.calendar, clock.calendar)
                        .environment(\.timeZone, zone)
                    LabeledContent("时区", value: zone.identifier)
                    if let next = trigger.nextTriggerDate() {
                        LabeledContent("下次提醒", value: clock.label(next))
                    } else {
                        Text("请选择将来的时间。").foregroundStyle(.red)
                    }
                } footer: {
                    Text("提醒仅保存在这台 iPhone 上，内容可能显示在锁屏上。到时由系统发出通知，不会运行服务器任务。")
                }
                Section {
                    if let savedTime {
                        Label("已添加提醒，\(savedTime)", systemImage: "checkmark.circle")
                    }
                    if let failure {
                        Label(failure, systemImage: "exclamationmark.triangle")
                    }
                    if denied {
                        Button("在系统设置中允许通知", systemImage: "gear") {
                            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                        }
                    } else {
                        Button("添加提醒", systemImage: "bell.badge") {
                            saving = true
                            Task { await schedule() }
                        }
                        .disabled(!(1...200).contains(bodyText.count) || trigger.nextTriggerDate() == nil)
                    }
                }
                if !pending.isEmpty {
                    Section("待提醒") {
                        ForEach(pending) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: item.text)
                                let time = DotClock(zone: item.zone).label(item.date, daily: item.daily)
                                Text("\(time) · \(item.zone.identifier)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .swipeActions {
                                Button("取消提醒", systemImage: "bell.slash", role: .destructive) {
                                    savedTime = nil
                                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [item.id])
                                    pending.removeAll { $0.id == item.id }
                                }
                            }
                        }
                    }
                }
            }
            .privacySensitive()
            .disabled(saving)
            .navigationTitle("iPhone 提醒")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
            .task(id: phase) {
                guard phase == .active else { return }
                let items = await PendingReminder.load()
                let blocked = await Self.notificationsDenied()
                guard !Task.isCancelled, !saving else { return }
                pending = items
                denied = blocked
            }
        }
    }

    nonisolated private static func notificationsDenied() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .denied
    }

    static func add(text: String, date: Date, daily: Bool, zone: TimeZone) async throws {
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]) else {
            throw APIError("请在系统设置中允许 DotChat 通知。")
        }
        let calendar = DotClock(zone: zone).calendar
        let units: Set<Calendar.Component> = daily ? [.hour, .minute] : [.year, .month, .day, .hour, .minute, .second]
        var parts = calendar.dateComponents(units, from: date)
        parts.calendar = calendar
        parts.timeZone = zone
        if daily { parts.second = 0 }
        let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: daily)
        guard trigger.nextTriggerDate() != nil else { throw APIError("提醒时间已过，请重新设置。") }
        let content = UNMutableNotificationContent()
        content.title = "Dot 提醒"
        content.body = text
        content.sound = .default
        let id = DotNotificationDelegate.prefix + UUID().uuidString
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    private func schedule() async {
        defer { saving = false }
        failure = nil
        savedTime = nil
        let center = UNUserNotificationCenter.current()
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                denied = true
                return
            }
            let schedule = trigger
            guard let next = schedule.nextTriggerDate(), next > .now else {
                failure = "请选择将来的时间。"
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Dot 提醒"
            content.body = bodyText
            content.sound = .default
            let id = DotNotificationDelegate.prefix + UUID().uuidString
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: schedule))
            pending = await PendingReminder.load()
            guard pending.contains(where: { $0.id == id }) else {
                failure = "未在系统中找到新提醒，请检查通知设置和待提醒列表。"
                return
            }
            text = ""
            savedTime = clock.label(next, daily: daily)
        } catch {
            failure = "无法添加提醒。\(error.localizedDescription)"
        }
    }
}
