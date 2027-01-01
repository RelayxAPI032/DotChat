import SwiftUI
import UIKit
import UserNotifications
import CryptoKit

@MainActor final class DotAppDelegate: NSObject, UIApplicationDelegate {
    private let notifications = DotNotificationDelegate()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = notifications
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        DotPush.shared.registered(token)
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        DotPush.shared.failed()
    }
}

@MainActor @Observable final class DotPush {
    static let shared = DotPush()
    private var api: API?
    private var key = ""
    private var version = UUID()
    private var waiting = false
    private(set) var busy = false
    private(set) var enabled = false
    private(set) var issue: String?

    func bind(_ api: API?, restoring: Bool) {
        version = UUID()
        busy = false
        waiting = false
        issue = nil
        if !restoring, !key.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            if enabled { UIApplication.shared.unregisterForRemoteNotifications() }
        }
        self.api = api
        key = api.map { "dot.push." + SHA256.hash(data: Data($0.token.utf8)).map { String(format: "%02x", $0) }.joined() } ?? ""
        enabled = api != nil && UserDefaults.standard.bool(forKey: key)
        if enabled { change(true) }
    }

    func change(_ value: Bool) {
        guard let api, !busy else { return }
        let marker = UUID()
        version = marker
        busy = true
        issue = nil
        Task {
            do {
                if value {
                    let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                    guard marker == version else { return }
                    guard allowed else { throw APIError("请在系统设置中允许 DotChat 通知。") }
                    waiting = true
                    UIApplication.shared.registerForRemoteNotifications()
                    try await Task.sleep(for: .seconds(25))
                    if marker == version && waiting { failed() }
                } else {
                    let _: Ack = try await api.post("/dots/push", ["enabled": false])
                    guard marker == version else { return }
                    UIApplication.shared.unregisterForRemoteNotifications()
                    enabled = false
                    UserDefaults.standard.removeObject(forKey: key)
                    busy = false
                }
            } catch {
                if marker == version { busy = false; issue = error.localizedDescription }
            }
        }
    }

    func failed() {
        guard waiting else { return }
        waiting = false
        busy = false
        issue = "无法注册推送。请检查网络，以及签名是否带有推送权限。"
    }

    func registered(_ data: Data) {
        guard let api, waiting || (enabled && !busy), let topic = Bundle.main.bundleIdentifier else { return }
        waiting = false
        busy = true
        let marker = version
        struct Registration: Encodable, Sendable { let enabled: Bool; let topic, token: String }
        let body = Registration(enabled: true, topic: topic, token: data.map { String(format: "%02x", $0) }.joined())
        Task {
            defer { if version == marker { busy = false } }
            do {
                let _: Ack = try await api.post("/dots/push", body)
                guard version == marker else { return }
                enabled = true
                issue = nil
                UserDefaults.standard.set(true, forKey: key)
            } catch {
                if version == marker { issue = error.localizedDescription }
            }
        }
    }
}
