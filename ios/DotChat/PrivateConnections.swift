import CoreMotion
import HealthKit
import LocalAuthentication
import Security
import SwiftUI

struct HealthAccessPage: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var activity: Activity?
    @State private var issue: String?
    @State private var loading = false
    @State private var request = UUID()
    @State private var pedometer = CMPedometer()

    private struct Activity: Sendable {
        let source: String
        let steps: Double?
        let meters: Double?
    }

    var body: some View {
        Form {
            if phase == .active, let activity {
                Section("今天 · \(activity.source)") {
                    if let steps = activity.steps {
                        LabeledContent("步数", value: "\(steps.formatted(.number.precision(.fractionLength(0)))) 步")
                    }
                    if let meters = activity.meters {
                        LabeledContent("步行和跑步距离", value: "\((meters / 1000).formatted(.number.precision(.fractionLength(2)))) 公里")
                    }
                }
            }
            Section {
                Button("连接 Apple 健康", systemImage: "heart.fill") { readHealth() }
                    .disabled(!HKHealthStore.isHealthDataAvailable() || loading)
                Button("读取 iPhone 计步器", systemImage: "figure.walk") { readPhone() }
                    .disabled(!CMPedometer.isStepCountingAvailable() || loading)
                if loading { ProgressView("正在读取…") }
            } footer: {
                Text("只在本机查看今天的步数和距离。计步器只统计本机记录的活动，结果可能与「健康」不同。数据不会发给 Dots 或服务器。")
            }
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.secondary)
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            } else if !HKHealthStore.isHealthDataAvailable() && !CMPedometer.isStepCountingAvailable() {
                Text("此设备不支持读取健康或计步数据。").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("健康")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .onChange(of: phase) { _, value in
            if value != .active { activity = nil }
            if value == .background { reset() }
        }
        .onDisappear { reset() }
    }

    private func reset() {
        request = UUID()
        loading = false
        activity = nil
    }

    private func readHealth() {
        reset()
        let marker = request
        loading = true
        issue = nil
        Task {
            defer { if marker == request { loading = false } }
            let store = HKHealthStore()
            let steps = HKQuantityType(.stepCount)
            let distance = HKQuantityType(.distanceWalkingRunning)
            let read: Set<HKObjectType> = [steps, distance]
            do {
                // Ask HealthKit itself to validate this installation before presenting consent.
                let status = try await store.statusForAuthorizationRequest(toShare: [], read: read)
                guard marker == request else { return }
                guard status != .unknown else { throw APIError("无法检查健康权限。") }
                if status == .shouldRequest {
                    try await store.requestAuthorization(toShare: [], read: read)
                }
                guard marker == request else { return }
                let now = Date()
                let today = HKQuery.predicateForSamples(withStart: Calendar.current.startOfDay(for: now),
                                                        end: now, options: .strictStartDate)
                let count = try await HKStatisticsQueryDescriptor(
                    predicate: .quantitySample(type: steps, predicate: today), options: .cumulativeSum
                ).result(for: store)?.sumQuantity()?.doubleValue(for: .count())
                let meters = try await HKStatisticsQueryDescriptor(
                    predicate: .quantitySample(type: distance, predicate: today), options: .cumulativeSum
                ).result(for: store)?.sumQuantity()?.doubleValue(for: .meter())
                guard marker == request else { return }
                if count != nil || meters != nil {
                    activity = Activity(source: "Apple 健康", steps: count, meters: meters)
                } else {
                    issue = "没有可读取的今日记录。请检查「健康」中的数据和共享权限，或选择 iPhone 计步器。"
                }
            } catch {
                if marker == request {
                    issue = "无法读取 Apple 健康。请检查健康权限和应用签名是否支持 HealthKit，或选择 iPhone 计步器。"
                }
            }
        }
    }

    private func readPhone() {
        reset()
        let marker = request
        loading = true
        issue = nil
        let now = Date()
        pedometer.queryPedometerData(from: Calendar.current.startOfDay(for: now), to: now) { data, _ in
            let result = data.map {
                Activity(source: "iPhone 计步器", steps: $0.numberOfSteps.doubleValue, meters: $0.distance?.doubleValue)
            }
            Task { @MainActor in
                guard marker == request else { return }
                loading = false
                activity = result
                if result == nil { issue = "无法读取步数。请在系统设置中检查「运动与健身」权限。" }
            }
        }
    }
}

private struct PrivatePassword: Codable, Identifiable {
    var id = UUID()
    var title = ""
    var account = ""
    var password = ""
}

private enum PasswordVault {
    // No accounts, labels or secrets in searchable attributes. Only the item count is public.
    private static var key: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "io.dotchat.mobile") + ".private-passwords",
            kSecAttrAccount as String: "local-vault"
        ]
    }

    static func count() -> Int? {
        var query = key
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess, let attrs = result as? [String: Any],
              let bytes = attrs[kSecAttrGeneric as String] as? Data else { return nil }
        return Int(String(decoding: bytes, as: UTF8.self))
    }

    static func read(using context: LAContext) throws -> [PrivatePassword] {
        var query = key
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let bytes = result as? Data,
              let entries = try? JSONDecoder().decode([PrivatePassword].self, from: bytes)
        else { throw APIError("无法打开本机钥匙串。请重新解锁，或检查应用签名。") }
        return entries
    }

    static func save(_ entries: [PrivatePassword], using context: LAContext) throws {
        var query = key
        query[kSecUseAuthenticationContext as String] = context
        let values: [String: Any] = [
            kSecAttrGeneric as String: Data(String(entries.count).utf8),
            kSecValueData as String: try JSONEncoder().encode(entries)
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                               .userPresence, nil)
            else { throw APIError("请先在 iPhone 上设置锁屏密码。") }
            var item = key.merging(values) { _, new in new }
            item[kSecAttrAccessControl as String] = access
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw APIError("无法保存到本机钥匙串，请检查设备密码和应用签名。") }
    }
}

struct PrivatePasswordsPage: View {
    @Environment(\.scenePhase) private var phase
    @State private var context: LAContext?
    @State private var unlocking = false
    @State private var entries: [PrivatePassword] = []
    @State private var editor: PrivatePassword?
    @State private var issue: String?
    @State private var request = UUID()

    static func count() -> Int? { PasswordVault.count() }

    var body: some View {
        Form {
            Section {
                if context == nil {
                    Button("解锁本机密码", systemImage: "lock.open") { unlock() }
                        .disabled(unlocking)
                } else {
                    ForEach(entries) { entry in
                        Button {
                            editor = entry
                        } label: {
                            LabeledContent(entry.title, value: entry.account)
                        }
                        .foregroundStyle(.primary)
                    }
                    Button("添加密码", systemImage: "plus") { editor = PrivatePassword() }
                }
            } footer: {
                Text("仅管理你在 DotChat 手动添加的密码，保存在这部 iPhone 的钥匙串中。不会读取系统密码、同步或发送到聊天。移除设备锁屏密码会清除这些记录。")
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
        }
        .navigationTitle("密码")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if context != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("锁定", systemImage: "lock") { lock() }
                }
            }
        }
        .privacySensitive()
        .sheet(item: $editor) { item in
            PasswordEditor(draft: item, existing: entries.contains { $0.id == item.id }) { updated in
                guard let context else { throw APIError("请重新解锁。") }
                var next = entries
                if let index = next.firstIndex(where: { $0.id == item.id }) {
                    if let updated { next[index] = updated } else { next.remove(at: index) }
                } else if let updated { next.append(updated) }
                try PasswordVault.save(next, using: context)
                entries = next
                editor = nil
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background || (value == .inactive && context != nil) { lock() }
        }
        .onDisappear { if editor == nil { lock() } }
    }

    private func lock() {
        request = UUID()
        context?.invalidate()
        context = nil
        unlocking = false
        entries = []
        editor = nil
    }

    private func unlock() {
        let auth = LAContext()
        issue = nil
        guard auth.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            issue = "请先在 iPhone 上设置锁屏密码。"
            return
        }
        let marker = request
        unlocking = true
        Task {
            defer { if request == marker { unlocking = false } }
            do {
                let success = try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "查看和管理 DotChat 本机密码")
                guard success, request == marker else { return }
                auth.interactionNotAllowed = true
                entries = try PasswordVault.read(using: auth)
                context = auth
            } catch {
                if request == marker { issue = (error as? APIError)?.message ?? "未能解锁，请重试。" }
            }
        }
    }
}

private struct PasswordEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State var draft: PrivatePassword
    let existing: Bool
    let save: (PrivatePassword?) throws -> Void
    @State private var revealed = false
    @State private var deleting = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if phase == .active {
                    Section {
                        TextField("名称", text: $draft.title)
                        TextField("账号（可选）", text: $draft.account)
                        SecureField("密码", text: $draft.password)
                        if revealed { Text(verbatim: draft.password).font(.body.monospaced()) }
                        Toggle("显示密码", isOn: $revealed)
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    if existing {
                        Button("删除密码", role: .destructive) { deleting = true }
                    }
                    if let failure { Text(failure).foregroundStyle(.secondary) }
                }
            }
            .privacySensitive()
            .navigationTitle(existing ? "编辑密码" : "添加密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { commit(draft) }
                        .disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.password.isEmpty)
                }
            }
            .confirmationDialog("从本机删除这条密码？", isPresented: $deleting, titleVisibility: .visible) {
                Button("删除", role: .destructive) { commit(nil) }
            }
        }
    }

    private func commit(_ value: PrivatePassword?) {
        do { try save(value) }
        catch { failure = error.localizedDescription }
    }
}
