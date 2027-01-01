import Contacts
import ContactsUI
import CoreLocation
@preconcurrency import EventKit
import MessageUI
import SwiftUI

private struct MailPage: View {
    @Environment(\.scenePhase) private var phase
    @State private var available = MFMailComposeViewController.canSendMail()
    @State private var writing = false
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                Button("撰写邮件", systemImage: "square.and.pencil") {
                    if MFMailComposeViewController.canSendMail() {
                        writing = true
                    } else if let url = URL(string: "mailto:") {
                        Task {
                            if !(await UIApplication.shared.open(url)) {
                                issue = "请先在 iPhone 上安装邮件应用并配置账户。"
                            }
                        }
                    }
                }
            } footer: {
                Text(available ? "在系统邮件编辑器里确认发送。DotChat 无法读取收件箱。" :
                     "此设备未配置系统邮件编辑器，将尝试打开默认邮件应用。")
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
        }
        .navigationTitle("电子邮箱")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: phase) { _, state in
            if state == .active { available = MFMailComposeViewController.canSendMail() }
        }
        .sheet(isPresented: $writing) {
            MailComposer { result in
                writing = false
                issue = result
            }.ignoresSafeArea()
        }
    }
}

private struct MailComposer: UIViewControllerRepresentable {
    let finish: @MainActor (String?) -> Void
    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let finish: @MainActor (String?) -> Void
        init(_ finish: @escaping @MainActor (String?) -> Void) { self.finish = finish }
        nonisolated func mailComposeController(_ controller: MFMailComposeViewController,
                                             didFinishWith result: MFMailComposeResult, error: (any Error)?) {
            let issue = result == .failed || error != nil ? "邮件发送失败，请检查邮件账户。" : nil
            Task { @MainActor [finish] in finish(issue) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}
}

private struct SelectedPerson: Sendable {
    let name: String
    let phones: [String]
    let emails: [String]
}

private struct PersonPicker: UIViewControllerRepresentable {
    let finish: @MainActor (SelectedPerson?) -> Void
    final class Coordinator: NSObject, CNContactPickerDelegate {
        let finish: @MainActor (SelectedPerson?) -> Void
        init(_ finish: @escaping @MainActor (SelectedPerson?) -> Void) { self.finish = finish }
        nonisolated func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
            Task { @MainActor [finish] in finish(nil) }
        }
        nonisolated func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let person = SelectedPerson(
                name: CNContactFormatter.string(from: contact, style: .fullName) ?? "联系人",
                phones: contact.phoneNumbers.map { $0.value.stringValue },
                emails: contact.emailAddresses.map { $0.value as String }
            )
            Task { @MainActor [finish] in finish(person) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
        return picker
    }
    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}
}

private struct ContactPage: View {
    @State private var picking = false
    @State private var person: SelectedPerson?

    var body: some View {
        Form {
            Section {
                Button("选择联系人", systemImage: "person.crop.circle.badge.plus") { picking = true }
            } footer: {
                Text("仅使用你选中的联系人。退出此页后清除，不会自动上传到服务器。")
            }
            if let person {
                Section(person.name) {
                    if person.phones.isEmpty && person.emails.isEmpty {
                        Text("此联系人没有电话号码或邮箱。").foregroundStyle(.secondary)
                    }
                    ForEach(person.phones.indices, id: \.self) { i in
                        ShareLink(item: person.phones[i]) { Label(person.phones[i], systemImage: "phone") }
                    }
                    ForEach(person.emails.indices, id: \.self) { i in
                        ShareLink(item: person.emails[i]) { Label(person.emails[i], systemImage: "envelope") }
                    }
                    Button("清除选择", role: .destructive) { self.person = nil }
                }
            }
        }
        .privacySensitive()
        .navigationTitle("联系人")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $picking) {
            PersonPicker { result in
                picking = false
                if let result { person = result }
            }.ignoresSafeArea()
        }
    }
}

@MainActor @Observable private final class DeviceLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var status = CLAuthorizationStatus.notDetermined
    private(set) var pending = false
    private(set) var coordinate: String?
    private(set) var issue: String?
    var allowed: Bool { status == .authorizedAlways || status == .authorizedWhenInUse }
    var blocked: Bool { status == .denied || status == .restricted }

    override init() {
        super.init()
        status = manager.authorizationStatus
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.delegate = self
    }

    func request() {
        status = manager.authorizationStatus
        issue = nil
        coordinate = nil
        guard !blocked else { return }
        pending = true
        if allowed { manager.requestLocation() }
        else { manager.requestWhenInUseAuthorization() }
    }

    func clear() {
        pending = false
        manager.stopUpdatingLocation()
        coordinate = nil
        issue = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            status = self.manager.authorizationStatus
            if blocked || status == .notDetermined && !pending { clear() }
            else if allowed && pending { self.manager.requestLocation() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let point = locations.last(where: { $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSinceNow) < 120 })?.coordinate
        let value = point.map { String(format: "%.4f,%.4f", locale: Locale(identifier: "en_US_POSIX"), $0.latitude, $0.longitude) }
        Task { @MainActor [weak self] in
            guard let self, pending, allowed else { return }
            pending = false
            coordinate = value
            if value == nil { issue = "未获取到近期位置，请重试。" }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        Task { @MainActor [weak self] in
            guard let self, pending else { return }
            pending = false
            issue = "无法获取位置，请检查定位服务后重试。"
        }
    }
}

private struct LocationPage: View {
    let location: DeviceLocation
    var body: some View {
        Form {
            Section {
                if location.blocked {
                    Text("请允许在使用 DotChat 时访问位置，并开启系统定位服务。")
                } else if location.pending {
                    ProgressView("正在定位…")
                    Button("取消", role: .cancel) { location.clear() }
                } else {
                    Button("获取当前位置", systemImage: "location") { location.request() }
                }
                if let issue = location.issue { Text(issue).foregroundStyle(.secondary) }
                if let coordinate = location.coordinate, let url = URL(string: "https://maps.apple.com/?ll=" + coordinate) {
                    Text(coordinate).monospacedDigit().textSelection(.enabled)
                    Link("在地图中查看", destination: url)
                    ShareLink(item: url) { Label("分享位置", systemImage: "square.and.arrow.up") }
                }
                if location.status != .notDetermined { DeviceSettingsButton() }
            } footer: { Text("仅在点按时定位一次。位置只在本页显示，退出后清除。") }
        }
        .privacySensitive()
        .navigationTitle("位置")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { location.clear() }
    }
}

struct CustomizePage: View {
    let store: Store
    let menu: () -> Void
    let plugins: () -> Void
    let pair: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var events = EKEventStore.authorizationStatus(for: .event)
    @State private var reminders = EKEventStore.authorizationStatus(for: .reminder)
    @State private var canMail = MFMailComposeViewController.canSendMail()
    @State private var location = DeviceLocation()
    @State private var passwords: Int?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: plugins) {
                        CustomizeLabel("插件", "at", .mint, "已添加 \(PluginCatalog.installedCount) 个", chevron: true)
                    }
                    profile(true)
                    profile(false)
                    if store.api.token.isEmpty {
                        Button(action: pair) {
                            CustomizeLabel("整理标题", "textformat", .blue, "配对服务器", chevron: true)
                        }
                    } else {
                        NavigationLink { TitleSettings(store: store) } label: {
                            CustomizeLabel("整理标题", "textformat", .blue, "对话与生图")
                        }
                    }
                }
                Section {
                    NavigationLink { MailPage() } label: {
                        CustomizeLabel("电子邮箱", "envelope.fill", .gray, canMail ? "写邮件" : "打开", action: true)
                    }
                    NavigationLink { ScheduleItemPage(reminder: false, zone: store.dotTimeZone) } label: {
                        CustomizeLabel("日历", "calendar", .cyan, access(events), action: true)
                    }
                    NavigationLink { ContactPage() } label: {
                        CustomizeLabel("联系人", "person.fill", .indigo, "选择", action: true)
                    }
                    NavigationLink { ScheduleItemPage(reminder: true, zone: store.dotTimeZone) } label: {
                        CustomizeLabel("提醒事项", "clock.fill", .purple, access(reminders), action: true)
                    }
                    NavigationLink { PrivatePasswordsPage() } label: {
                        CustomizeLabel("密码", "lock.fill", .purple, passwords.map { "\($0) 项" } ?? "管理")
                    }
                    NavigationLink { HealthAccessPage() } label: {
                        CustomizeLabel("健康", "heart.fill", .pink, "连接", action: true)
                    }
                }
                Section {
                    NavigationLink { LocationPage(location: location) } label: {
                        CustomizeLabel("位置", "map.fill", .green, location.allowed ? "查看" : "设置", action: true)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemBackground))
            .environment(\.defaultMinListRowHeight, 54)
            .navigationTitle("自定义")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: menu) }
            }
            .onAppear(perform: refresh)
            .onChange(of: phase) { _, state in if state == .active { refresh() } }
        }
    }

    private func refresh() {
        events = EKEventStore.authorizationStatus(for: .event)
        reminders = EKEventStore.authorizationStatus(for: .reminder)
        canMail = MFMailComposeViewController.canSendMail()
        passwords = PrivatePasswordsPage.count()
    }

    private func access(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .fullAccess, .writeOnly: "已授权"
        case .denied, .restricted: "设置"
        default: "连接"
        }
    }

    @ViewBuilder private func profile(_ memory: Bool) -> some View {
        let title = memory ? "记忆" : "个性"
        let icon = memory ? "book.fill" : "face.smiling"
        let color: Color = memory ? .orange : .cyan
        if store.api.token.isEmpty {
            Button(action: pair) { CustomizeLabel(title, icon, color, chevron: true) }
        } else {
            NavigationLink { DotProfilePage(store: store, memory: memory) } label: {
                CustomizeLabel(title, icon, color)
            }
        }
    }
}

private struct CustomizeLabel: View {
    let title: String
    let symbol: String
    let tint: Color
    let detail: String
    let action: Bool
    let chevron: Bool
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric private var iconWidth: CGFloat = 28

    init(_ title: String, _ symbol: String, _ tint: Color, _ detail: String = "",
         action: Bool = false, chevron: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.detail = detail
        self.action = action
        self.chevron = chevron
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(tint)
                .frame(width: iconWidth).accessibilityHidden(true)
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout())
            layout {
                Text(title).foregroundStyle(Color.primary).fixedSize(horizontal: false, vertical: true)
                if !size.isAccessibilitySize { Spacer(minLength: 4) }
                if !detail.isEmpty {
                    Text(detail).foregroundStyle(action ? Color.blue : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if chevron {
                Image(systemName: "chevron.forward").font(.footnote.bold())
                    .foregroundStyle(Color(uiColor: .tertiaryLabel)).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct DeviceSettingsButton: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button("打开系统设置", systemImage: "gear") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}

private struct ScheduleItemPage: View {
    let reminder: Bool
    let zone: TimeZone
    @State private var title = ""
    @State private var start = Date.now.addingTimeInterval(3600)
    @State private var minutes = 60
    @State private var saving = false
    @State private var message: String?
    @State private var blocked = false
    @State private var local = false
    @Environment(\.scenePhase) private var phase
    private var name: String { reminder ? "提醒事项" : "日程" }
    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                TextField("标题", text: $title, axis: .vertical).lineLimit(1...4)
                DatePicker(reminder ? "提醒时间" : "开始时间", selection: $start)
                if !reminder {
                    Picker("时长", selection: $minutes) {
                        ForEach([15, 30, 45, 60, 90, 120], id: \.self) { value in
                            Text("\(value) 分钟").tag(value)
                        }
                    }
                }
            } header: { Text("新建\(name)") } footer: {
                Text(reminder ? "保存到 iPhone 默认提醒列表。系统要求完整权限，DotChat 不读取已有提醒。" :
                     "在默认日历中添加日程。仅申请写入权限，不读取已有日程。")
            }
            Section {
                if blocked {
                    Text("请在系统设置中允许 DotChat 访问\(reminder ? "提醒事项" : "日历")。")
                    DeviceSettingsButton()
                } else if saving {
                    ProgressView("正在保存…")
                } else {
                    Button("添加\(name)", systemImage: "plus") {
                        saving = true
                        Task { await save() }
                    }
                    .disabled(trimmed.isEmpty || (reminder && start <= .now))
                    if reminder && start <= .now { Text("请选择将来的时间。").foregroundStyle(.secondary) }
                }
            }
            if reminder {
                Section {
                    Button("管理 iPhone 本机提醒", systemImage: "bell") { local = true }
                } footer: { Text("本机提醒通过 DotChat 通知，独立于系统提醒事项。") }
            }
        }
        .disabled(saving)
        .privacySensitive()
        .navigationTitle(reminder ? "提醒事项" : "日历")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, state in if state == .active { refresh() } }
        .sheet(isPresented: $local) { DotReminders(zone: zone) }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        }
    }

    private func refresh() {
        let status = EKEventStore.authorizationStatus(for: reminder ? .reminder : .event)
        blocked = status == .denied || status == .restricted
    }

    private func save() async {
        defer { saving = false; refresh() }
        do {
            let database = EKEventStore()
            if reminder {
                guard try await database.requestFullAccessToReminders() else { return }
                guard let calendar = database.defaultCalendarForNewReminders() else {
                    throw APIError("请先在「提醒事项」中创建列表。")
                }
                guard start > .now else { throw APIError("请重新选择提醒时间。") }
                let item = EKReminder(eventStore: database)
                item.calendar = calendar
                item.title = trimmed
                item.dueDateComponents = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: start)
                item.addAlarm(EKAlarm(absoluteDate: start))
                try database.save(item, commit: true)
            } else {
                guard try await database.requestWriteOnlyAccessToEvents() else { return }
                guard let calendar = database.defaultCalendarForNewEvents else {
                    throw APIError("请先在「日历」中设置默认日历。")
                }
                let event = EKEvent(eventStore: database)
                event.calendar = calendar
                event.title = trimmed
                event.startDate = start
                event.endDate = start.addingTimeInterval(TimeInterval(minutes * 60))
                try database.save(event, span: .thisEvent)
            }
            title = ""
            message = "已添加\(name)"
        } catch { message = error.localizedDescription }
    }
}
