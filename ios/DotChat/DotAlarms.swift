import AlarmKit
import Security
import SwiftUI

private struct DotAlarmMetadata: AlarmMetadata {}

// AlarmKit returns IDs and schedules, but no presentation titles.
private struct AlarmLabel: Codable {
    let title: String
    let isTimer: Bool

    private static var key: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "io.dotchat.mobile") + ".alarms",
            kSecAttrAccount as String: "labels"
        ]
    }

    static func load() -> [UUID: Self] {
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return [:] }
        return (try? JSONDecoder().decode([UUID: Self].self, from: data)) ?? [:]
    }

    // Labels are optional. A failed cache write must never cause a second alarm.
    static func save(_ labels: [UUID: Self]) {
        if labels.isEmpty {
            SecItemDelete(key as CFDictionary)
            return
        }
        guard let data = try? JSONEncoder().encode(labels) else { return }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        if SecItemUpdate(key as CFDictionary, values as CFDictionary) == errSecItemNotFound {
            SecItemAdd(key.merging(values) { _, new in new } as CFDictionary, nil)
        }
    }
}

@MainActor
enum DotAlarms {
    static func schedule(title: String, date: Date) async throws {
        guard date > .now else { throw APIError("请选择将来的响铃时间。") }
        try await authorize()
        guard date > .now else { throw APIError("响铃时间已过，请重新选择。") }
        try await add(title: title, date: date, isTimer: false)
    }

    static func countdown(title: String, seconds: Int) async throws {
        guard (1...86400).contains(seconds) else { throw APIError("倒计时请设在 1 秒至 24 小时之间。") }
        try await authorize()
        try await add(title: title, date: .now.addingTimeInterval(Double(seconds)), isTimer: true)
    }

    private static func authorize() async throws {
        if AlarmManager.shared.authorizationState == .notDetermined {
            do { _ = try await AlarmManager.shared.requestAuthorization() }
            catch { throw APIError("无法请求闹钟权限，请在系统设置中检查 DotChat 的闹钟权限。") }
        }
        guard AlarmManager.shared.authorizationState == .authorized else {
            throw APIError("未获闹钟权限，请在「设置」中允许 DotChat 使用闹钟。")
        }
    }

    private static func add(title: String, date: Date, isTimer: Bool) async throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? (isTimer ? "倒计时" : "闹钟") : trimmed
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = .init(title: "\(name)")
        } else {
            alert = .init(title: "\(name)", stopButton: AlarmButton(
                text: "停止", textColor: .white, systemImageName: "stop.fill"))
        }
        let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                                         metadata: DotAlarmMetadata(), tintColor: .blue)
        let configuration = AlarmManager.AlarmConfiguration.alarm(schedule: .fixed(date), attributes: attributes)
        do {
            let alarm = try await AlarmManager.shared.schedule(id: UUID(), configuration: configuration)
            var labels = AlarmLabel.load()
            if let alarms = try? AlarmManager.shared.alarms {
                let ids = Set(alarms.map(\.id))
                labels = labels.filter { ids.contains($0.key) }
            }
            labels[alarm.id] = AlarmLabel(title: name, isTimer: isTimer)
            AlarmLabel.save(labels)
        } catch AlarmManager.AlarmError.maximumLimitReached {
            throw APIError("闹钟数量已达系统上限，请先取消部分闹钟。")
        } catch {
            throw APIError("未能设置闹钟，请检查闹钟权限和响铃时间。")
        }
    }
}

struct DotAlarmPanel: View {
    let zone: TimeZone

    private struct Entry: Identifiable {
        let id: UUID
        let date: Date
        let label: AlarmLabel
    }

    @Environment(\.scenePhase) private var phase
    @State private var isTimer = false
    @State private var title = ""
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var seconds = "600"
    @State private var pending: [Entry] = []
    @State private var saving = false
    @State private var issue: String?
    private var clock: DotClock { DotClock(zone: zone) }

    var body: some View {
        Section {
            Group {
                Picker("类型", selection: $isTimer) {
                    Text("闹钟").tag(false)
                    Text("倒计时").tag(true)
                }
                .pickerStyle(.segmented)
                TextField("标题（可选）", text: $title)
                if isTimer {
                    LabeledContent("时长（秒）") {
                        TextField("1 至 86400", text: $seconds)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                } else {
                    DatePicker("响铃时间", selection: $date, displayedComponents: [.date, .hourAndMinute])
                        .environment(\.calendar, clock.calendar)
                        .environment(\.timeZone, zone)
                }
                Button(isTimer ? "开始倒计时" : "设置闹钟") { create() }
            }
            .disabled(saving)
            if let issue { Text(issue).foregroundStyle(.red) }
            ForEach(pending) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Label(entry.label.title, systemImage: entry.label.isTimer ? "timer" : "alarm")
                        Text(clock.label(entry.date) + String(format: ":%02d", clock.calendar.component(.second, from: entry.date)))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("取消", role: .destructive) {
                        issue = nil
                        do { try AlarmManager.shared.cancel(id: entry.id) }
                        catch { issue = "未能取消，请检查闹钟权限后重试。" }
                        refresh()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("取消\(entry.label.title)，\(clock.label(entry.date))")
                }
            }
        } header: {
            Text("闹钟与倒计时")
        } footer: {
            Text("时间按 \(zone.identifier) 显示。由这台 iPhone 到时响铃，标题可能显示在锁屏上。")
        }
        .task(id: phase) {
            guard phase == .active else { return }
            refresh()
            for await _ in AlarmManager.shared.alarmUpdates {
                guard !Task.isCancelled else { return }
                refresh()
            }
        }
    }

    private func create() {
        guard !saving else { return }
        saving = true
        issue = nil
        Task {
            defer { saving = false }
            do {
                if isTimer {
                    try await DotAlarms.countdown(title: title, seconds: Int(seconds) ?? 0)
                } else {
                    let start = clock.calendar.dateInterval(of: .minute, for: date)?.start ?? date
                    try await DotAlarms.schedule(title: title, date: start)
                }
                title = ""
                refresh()
            } catch { issue = error.localizedDescription }
        }
    }

    private func refresh() {
        guard AlarmManager.shared.authorizationState == .authorized else {
            pending = []
            return
        }
        do {
            let alarms = try AlarmManager.shared.alarms
            let labels = AlarmLabel.load()
            let ids = Set(alarms.map(\.id))
            if !labels.keys.allSatisfy(ids.contains) {
                AlarmLabel.save(labels.filter { ids.contains($0.key) })
            }
            pending = alarms.compactMap { alarm -> Entry? in
                guard case .fixed(let date)? = alarm.schedule else { return nil }
                let label = labels[alarm.id] ?? AlarmLabel(title: "闹钟", isTimer: false)
                return Entry(id: alarm.id, date: date, label: label)
            }.sorted { $0.date < $1.date }
        } catch { issue = "无法读取已设置的闹钟。" }
    }
}
