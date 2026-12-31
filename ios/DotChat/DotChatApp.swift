import SwiftUI
import UIKit

@MainActor private final class AppearanceAnimator {
    private var animator: UIViewPropertyAnimator?
    private var overlays: [UIView] = []

    func apply(_ appearance: String, animated: Bool = false, reduced: Bool = false) {
        let style: UIUserInterfaceStyle = switch appearance {
        case "light": .light
        case "dark": .dark
        default: .unspecified
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
            .flatMap(\.windows)
            .filter { !$0.isHidden && $0.rootViewController != nil && $0.overrideUserInterfaceStyle != style }
        guard !windows.isEmpty else { return }

        // Capture the composited presentation, including any partially faded overlay.
        let snapshots = windows.compactMap { window -> (UIWindow, UIView)? in
            guard animated, let snapshot = window.snapshotView(afterScreenUpdates: false) else { return nil }
            snapshot.frame = window.bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            snapshot.isUserInteractionEnabled = false
            snapshot.accessibilityElementsHidden = true
            return (window, snapshot)
        }
        animator?.stopAnimation(true)
        clear()
        for (window, snapshot) in snapshots {
            overlays.append(snapshot)
            window.addSubview(snapshot)
        }
        for window in windows { window.overrideUserInterfaceStyle = style }
        guard !overlays.isEmpty else { return }
        let fade = UIViewPropertyAnimator(duration: reduced ? 0.14 : 0.34, dampingRatio: 1) { [overlays] in
            for snapshot in overlays { snapshot.alpha = 0 }
        }
        animator = fade
        fade.addCompletion { [weak self, weak fade] _ in
            guard let self, self.animator === fade else { return }
            self.clear()
        }
        fade.startAnimation()
    }

    private func clear() {
        overlays.forEach { $0.removeFromSuperview() }
        overlays.removeAll()
        animator = nil
    }
}

@main struct DotChatApp: App {
    @State private var store = Store(api: API(url: URL(string: "https://example.invalid")!, token: ""))
    @State private var restoring = true
    @State private var systemInteraction = false
    @State private var viewingPhoto = false
    @State private var resetOnReturn = false
    @State private var homeGeneration = 0
    @AppStorage("appearance") private var appearance = "auto"
    @State private var appearanceAnimator = AppearanceAnimator()
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Home(store: store, restoring: restoring, systemInteraction: $systemInteraction, viewingPhoto: $viewingPhoto) { api in
                replaceDevice(api, restoringDevice: false)
            }
            .id(homeGeneration)
            .onAppear { appearanceAnimator.apply(appearance) }
            .onChange(of: appearance) { _, value in
                appearanceAnimator.apply(value, animated: true, reduced: reduced)
            }
            .task {
                guard restoring else {
                    if phase != .background { store.start() }
                    return
                }
                #if DEBUG && targetEnvironment(simulator)
                if CommandLine.arguments.contains("-smoke") {
                    Task { await SimulatorChecks.run() }
                    return
                }
                #endif
                #if DEBUG
                if CommandLine.arguments.contains("-previewChat") {
                    store.current.title = "项目检查"
                    store.messages = [
                        Message(id:"a",role:"user",text:"帮我看看今天的项目改动。",created:0),
                        Message(id:"b",role:"assistant",text:"今天主要改进了消息同步。切换网络后，客户端会从上次读到的位置继续显示回复。\n\n**已完成的检查**\n\n- 重连后能继续对话\n- 重复发送只执行一次\n- 已通过文件权限测试",created:1,tools:["读取项目记录","运行测试"],diff:"+ resumeConversation()")
                    ]
                    return
                }
                #endif
                let api = await Task.detached(priority:.userInitiated) { API.load() }.value
                guard !Task.isCancelled, restoring else { return }
                if let api { replaceDevice(api, restoringDevice: true) }
                else if phase != .background { store.start() }
                restoring = false
            }
            .onChange(of: phase) { _, p in
                if p == .background {
                    resetOnReturn = !systemInteraction && !viewingPhoto
                    store.disconnect()
                    return
                }
                // Returning from the background usually passes through inactive.
                // A permission alert or Control Center alone never arms this reset.
                if resetOnReturn {
                    resetOnReturn = false
                    store.openFreshChat()
                    homeGeneration += 1
                }
                if p == .active {
                    appearanceAnimator.apply(appearance)
                    store.start()
                }
            }
        }
    }

    private func replaceDevice(_ api: API?, restoringDevice: Bool) {
        let old = store
        let fresh = Store(api: api ?? API(url: URL(string:"https://example.invalid")!,token:""))
        if api != nil && old.api.token.isEmpty {
            if old.current.id == "dots" {
                fresh.current = Chat(id:"dots",title:"Dot")
            } else {
                fresh.current.id = old.current.id
            }
            fresh.draft = old.draft
            fresh.attachments = old.attachments
        }
        old.disconnect()
        if !restoringDevice {
            restoring = false
            systemInteraction = false
            viewingPhoto = false
            old.clearCache()
            homeGeneration += 1
        }
        // During Keychain restoration keep the existing Home/TextField identity.
        store = fresh
        if phase != .background { fresh.start() }
    }
}

enum Panel: String, Identifiable {
    case pair, settings, files, dots, projects, history, images
    var id: String { rawValue }
}

// Navigation bars and the system tab bar extend past the safe-area layout box.
// The drawer clips the screen's outside corners only, never the tab labels.
private struct ScreenEdge: Shape {
    var radius: CGFloat
    var top: CGFloat
    var bottom: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let full = CGRect(x:rect.minX, y:rect.minY - top, width:rect.width, height:rect.height + top + bottom)
        return Path(roundedRect:full,cornerRadius:radius,style:.continuous)
    }
}

private struct Home: View {
    @Bindable var store: Store
    let restoring: Bool
    @Binding var systemInteraction: Bool
    @Binding var viewingPhoto: Bool
    let connect: (API?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var open = false
    @GestureState private var movement: CGFloat = 0
    @State private var panel: Panel?
    @State private var deferredPanel: Panel?
    private struct SendIntent {
        let chatID: String
        let text: String
        let attachments: [Attachment]
    }
    @State private var deferredSend: SendIntent?
    @State private var loggingOut = false
    @State private var revoking = false
    @State private var revokeFailed = false
    @AppStorage("appearance") private var appearance = "auto"
    private var unpaired: Bool { store.api.token.isEmpty }
    private var dots: Bool { store.current.id == "dots" }
    private func reveal(_ value: Bool) {
        withAnimation(reduced ? nil : .spring(duration:0.32,bounce:0.06)) { open = value }
    }
    private func show(_ target: Panel) {
        reveal(false)
        if target == .settings { chooseTab(.account); return }
        if target == .images { store.requestedPhotos += 1; return }
        if restoring { deferredPanel = target; return }
        panel = unpaired ? .pair : target
    }

    private func requestPairing() {
        if restoring {
            deferredSend = SendIntent(chatID:store.current.id, text:store.draft, attachments:store.attachments)
        } else { show(.pair) }
    }

    private func finishRestoration() {
        defer { deferredPanel = nil; deferredSend = nil }
        if let send = deferredSend, send.chatID == store.current.id,
           send.text == store.draft, send.attachments == store.attachments {
            if unpaired { show(.pair) }
            else { editing = false; store.send() }
        } else if let deferredPanel {
            show(deferredPanel)
        }
    }
    private enum Destination: Int, Hashable { case chats, assistant, account }
    @State private var tab: Destination = .chats
    @State private var previous: Chat?
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var editing: Bool

    private func chooseTab(_ next: Destination) {
        guard tab != next else { return }
        editing = false
        open = false
        if next == .assistant && !dots {
            previous = store.current
            store.select(store.chats.first(where: { $0.id == "dots" }) ?? Chat(id:"dots",title:"Dot"))
        } else if next == .chats && dots {
            if let previous, previous.updated == 0 || store.chats.contains(where:{$0.id == previous.id}) {
                store.select(previous)
            } else { store.newChat() }
        }
        tab = next
    }
    // Keep pointer-rate updates local to the bar, away from the transcript.
    private struct CompactBar: View {
        let tab: Destination
        let dotName: String
        let chooseTab: (Destination) -> Void
        @Environment(\.accessibilityReduceMotion) private var reduced
        @Environment(\.colorSchemeContrast) private var contrast
        @GestureState private var scrub: CGFloat?
        @State private var scrubTarget: Destination?
        private var activeBarTab: Destination { scrubTarget ?? tab }

        var body: some View {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 0) {
                    tabItem(.chats, "TabHome", 22, "聊天")
                    tabItem(.assistant, "TabDot", 24, dotName)
                    tabItem(.account, "TabApps", 21, "我的")
                }
                .background(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.21 : 0.09))
                        .frame(width: 72, height: 40)
                        .offset(x: scrub ?? CGFloat(activeBarTab.rawValue) * 72)
                        .animation(reduced || scrub != nil ? nil : .snappy(duration: 0.24), value: activeBarTab)
                        .animation(reduced || scrub != nil ? nil : .snappy(duration: 0.24), value: scrub == nil)
                        .allowsHitTesting(false)
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)
                .contentShape(Capsule())
                .highPriorityGesture(DragGesture(minimumDistance: 5)
                    .updating($scrub) { value, state, _ in
                        state = min(144, max(0, value.location.x - 40))
                    }
                    .onChanged { value in scrubTarget = slot(at: value.location.x) }
                    .onEnded { value in
                        chooseTab(slot(at: value.location.x))
                        scrubTarget = nil
                    })
                .onChange(of: scrub == nil) { _, ended in
                    if ended { scrubTarget = nil } // Also reset on gesture cancellation.
                }
                .sensoryFeedback(.selection, trigger: activeBarTab)
            }
        }

        private func slot(at x: CGFloat) -> Destination {
            x < 76 ? .chats : x < 148 ? .assistant : .account
        }

        private func tabItem(_ destination: Destination, _ asset: String, _ size: CGFloat, _ label: String) -> some View {
            Button { chooseTab(destination) } label: {
                Image(asset).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: size, height: size)
                    .foregroundStyle(activeBarTab == destination ? Color.primary : Color.secondary)
                    .frame(width: 72, height: 40)
                    .contentShape(Rectangle().inset(by: -2))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(tab == destination ? .isSelected : [])
        }
    }

    private var dotHeader: some View {
        GlassEffectContainer(spacing: 12) {
            ZStack(alignment: .top) {
                HStack {
                    Button { reveal(true) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().frame(width: 18, height: 2.2)
                            Capsule().frame(width: 11, height: 2.2)
                        }.frame(width: 24, height: 24)
                    }
                    .accessibilityLabel("侧边栏")
                    Spacer()
                    Menu {
                        Button("Dot 设置", systemImage: "slider.horizontal.3") { show(.dots) }
                        Divider()
                        modelControls
                    } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                    .menuStyle(.button)
                    .accessibilityLabel("\(store.dotName) 设置与模型")
                }
                .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                .padding(.horizontal, 16)
                Button { show(.dots) } label: {
                    VStack(spacing: 4) {
                        Image("DotMascot").resizable().scaledToFit().frame(width: 54, height: 54).zIndex(1)
                        Text(store.dotName).font(.headline.weight(.semibold)).foregroundStyle(.primary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 22).padding(.vertical, 7).frame(minWidth: 74)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .animation(reduced ? nil : .snappy(duration: 0.25), value: store.dotName)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(store.dotName)，打开设置")
                .padding(.horizontal, 72)
            }
            .foregroundStyle(.primary)
            .padding(.top, 4)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1,min(370,geo.size.width * 0.795))
            let x = max(0,min(width,(open ? width : 0) + movement))
            ZStack(alignment:.leading) {
                Sidebar(store:store, close:{ reveal(false) }, show:show)
                    .frame(width:width)
                    .offset(x:(x-width)*0.22)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
                ZStack {
                    conversation(dots)
                        .opacity(tab == .account ? 0 : 1)
                        .allowsHitTesting(tab != .account)
                        .accessibilityHidden(tab == .account)
                    options(.settings)
                        .opacity(tab == .account ? 1 : 0)
                        .allowsHitTesting(tab == .account)
                        .accessibilityHidden(tab != .account)
                }
                .transaction(value: tab) {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
                .transaction(value: store.current.id) {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                .overlay(alignment: .bottom) {
                    if !editing {
                        CompactBar(tab: tab, dotName: store.dotName, chooseTab: chooseTab)
                            .padding(.top, 2).padding(.bottom, geo.safeAreaInsets.bottom > 20 ? -8 : 4)
                    }
                }
                .overlay {
                    if x > 0 {
                        Color(uiColor:.systemBackground).opacity(0.47 * x / width).ignoresSafeArea()
                            .onTapGesture { reveal(false) }
                    }
                }
                .clipShape(ScreenEdge(radius:52*x/width,top:max(70,geo.safeAreaInsets.top),bottom:max(44,geo.safeAreaInsets.bottom)))
                .shadow(color:.black.opacity(0.13*x/width),radius:22,x:-5,y:0)
                .offset(x:x)
                .accessibilityHidden(open)
            }
            .simultaneousGesture(DragGesture(minimumDistance:12)
                .updating($movement){ v,drag,_ in
                    let canOpen = tab != .account && v.startLocation.x < 34 && v.translation.width > 0
                    let canClose = v.startLocation.x >= width - 22
                    if (open ? canClose : canOpen) && abs(v.translation.width) > abs(v.translation.height)*1.45 {
                        drag = v.translation.width
                    }
                }
                .onEnded { v in
                    guard abs(v.translation.width) > abs(v.translation.height)*1.45 else { return }
                    if open {
                        if v.startLocation.x >= width - 22 { reveal(width + v.predictedEndTranslation.width > width/2) }
                        return
                    }
                    if v.startLocation.x < 34 && v.translation.width > 0 && tab != .account {
                        reveal(v.predictedEndTranslation.width > width/2)
                        return
                    }
                    guard v.startLocation.y < geo.size.height - 125, v.startLocation.y > 55,
                          abs(v.translation.width) > 56, abs(v.predictedEndTranslation.width) > geo.size.width*0.35,
                          !editing, !revoking else { return }
                    let direction = v.translation.width < 0 ? 1 : -1
                    if let next = Destination(rawValue:tab.rawValue+direction) {
                        chooseTab(next)
                    }
                })
        }
        .onAppear { if dots { tab = .assistant } }
        .onChange(of:restoring) { _, active in if !active { finishRestoration() } }
        .onChange(of:store.current.id) { _,id in
            if id == "dots" && tab == .chats { tab = .assistant }
            if id != "dots" && tab == .assistant { tab = .chats }
        }
        .onChange(of:store.requestedInput) { editing = true }
        .onChange(of:open) { _,value in if value { editing = false } }
        .sheet(item:$panel) { target in
            switch target {
            case .pair: PairingView { api in panel = nil; connect(api) }
            case .files: FileBrowser(api:store.api,projects:store.projects) { project,path in
                store.attach(project,path:path); panel = nil
            }
            case .dots: DotsSettings(api:store.api).onDisappear { store.synchronize() }
            case .history: ImportList(store:store)
            case .settings, .projects: options(target)
            case .images: EmptyView()
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if CommandLine.arguments.contains("-previewSidebar") {
                store.chats = [
                    Chat(id:"dots",title:"Dot"),
                    Chat(id:"sample-1",title:"项目改动与测试",pinned:true),
                    Chat(id:"sample-2",title:"整理周末旅行清单"),
                    Chat(id:"sample-3",title:"部署说明检查",status:"running")
                ]
                open = true
            }
            if CommandLine.arguments.contains("-previewPair") { panel = .pair }
            if CommandLine.arguments.contains("-previewDots") {
                chooseTab(.assistant)
                store.messages = [
                    Message(id:"dotUser",role:"user",text:"一起整理一下这周的计划吧。",created:0),
                    Message(id:"dotReply",role:"assistant",text:"好呀，我们把这周最重要的三件事排在前面。\n\n| 时间 | 计划 | 预计用时 |\n| --- | --- | ---: |\n| 周一上午 | 整理项目资料 | 45 分钟 |\n| 周三下午 | 跟进团队反馈 | 30 分钟 |\n| 周五下午 | 回顾本周进展 | 20 分钟 |\n\n周末先留空，给自己一点休息的时间。",created:1)
                ]
            }
            if CommandLine.arguments.contains("-previewWaiting") {
                store.current.status = "running"
                store.messages = [Message(id:"pending",role:"user",text:"你好",created:0)]
            }
            if CommandLine.arguments.contains("-previewFlow") {
                store.models = [ModelOption(id:"gpt-6.3-astra",efforts:["high","persistent"],isDefault:true)]
                store.current.status = "running"
                store.messages = [
                    Message(id:"sent",role:"user",text:"你好",created:0),
                    Message(id:"stream",role:"assistant",text:"",created:1)
                ]
                Task {
                    try? await Task.sleep(for:.seconds(2))
                    let parts = ["你好！👋\n\n","今天想聊点什么？我可以帮你：\n\n","- 检查项目和代码\n", "- 整理资料、撰写文档\n","- 制定计划、拆分任务"]
                    for part in parts {
                        guard store.messages.last?.id == "stream", store.messages.count == 2 else { return }
                        let old = store.messages[1].text
                        store.flow.offer(id:"stream",full:old+part,previous:old)
                        store.messages[1].text += part
                        try? await Task.sleep(for:.milliseconds(540))
                    }
                    store.current.status = "completed"
                }
            }
            if CommandLine.arguments.contains("-previewSettings") { chooseTab(.account) }
        }
        #endif
        .alert("提示", isPresented:Binding(get:{store.error != nil},set:{if !$0 { store.error = nil }})) {
            Button("好",role:.cancel) {}
        } message: { Text(store.error ?? "") }
    }

    private func conversation(_ assistant:Bool) -> some View {
        NavigationStack {
            Transcript(store: store, systemInteraction: $viewingPhoto)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .contentShape(Rectangle())
                .onTapGesture { editing = false }
                .safeAreaInset(edge:.bottom,spacing:0) {
                    VStack(alignment:.leading,spacing:0) {
                        // Reserve space only on an empty page. Fading while typing never moves the composer.
                        if (assistant || store.current.updated == 0) && store.messages.isEmpty &&
                            !store.current.busy && (verticalSize != .compact || !editing) {
                            suggestions(assistant)
                                .opacity(showSuggestions ? 1 : 0)
                                .allowsHitTesting(showSuggestions)
                                .accessibilityHidden(!showSuggestions)
                                .frame(maxHeight:showSuggestions ? nil : 0,alignment:.bottom)
                                .clipped()
                                .animation(reduced ? nil : .spring(duration:0.22,bounce:0),value:showSuggestions)
                        }
                        Composer(store:store, active:tab != .account, showFiles:{show(.files)},showProjects:{show(.projects)},
                                 requestPairing:requestPairing,focus:$editing,systemInteraction:$systemInteraction)
                            .layoutPriority(1)
                    }
                    .padding(.bottom, editing ? 0 : 50)
                    .animation(reduced ? nil : .snappy(duration: 0.22), value: editing)
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { if !assistant { conversationToolbar } }
                .toolbar(assistant ? .hidden : .visible, for: .navigationBar)
                .overlay(alignment: .top) { if assistant { dotHeader } }
        }
    }

    private var showSuggestions: Bool {
        store.draft.isEmpty && store.attachments.isEmpty
    }

    private var hasConversation: Bool {
        !store.messages.isEmpty || store.current.updated > 0 || store.current.busy
    }

    @ToolbarContentBuilder private var conversationToolbar: some ToolbarContent {
        ToolbarItem(placement:.topBarLeading) {
            Button { reveal(true) } label: {
                VStack(alignment:.leading,spacing:5) {
                    Capsule().fill(Color(uiColor:.label)).frame(width:18,height:2.2)
                    Capsule().fill(Color(uiColor:.label)).frame(width:11,height:2.2)
                }.foregroundStyle(Color.primary).frame(width:22,height:22)
            }.accessibilityLabel("侧边栏")
        }
        ToolbarSpacer(.fixed, placement:.topBarLeading)
        ToolbarItem(placement:.topBarLeading) {
            Menu { modelControls } label: {
                HStack(spacing:4) {
                    Text(store.activeModel?.name ?? (store.current.model.isEmpty ? "Codex" : store.current.model))
                        .font(.headline).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth:147).fixedSize(horizontal:false,vertical:true)
                    Image(systemName:"chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                }.foregroundStyle(Color.primary)
            }.accessibilityLabel("选择模型与推理强度")
        }
        ToolbarItemGroup(placement:.topBarTrailing) {
            if hasConversation {
                Button("新对话",systemImage:"square.and.pencil") { composeNew() }.labelStyle(.iconOnly)
                Menu {
                    Button("新对话",systemImage:"square.and.pencil") { composeNew() }
                    Button("选择项目",systemImage:"folder") { show(.projects) }
                    if store.current.updated > 0 {
                        Button(store.current.pinned ? "取消置顶" : "置顶",systemImage:"pin") {
                            var updated = store.current
                            updated.pinned.toggle()
                            store.edit(updated)
                        }.disabled(store.current.busy)
                        Button(store.current.archived ? "取消归档" : "归档",systemImage:"archivebox") {
                            var updated = store.current
                            updated.archived.toggle()
                            store.edit(updated)
                        }.disabled(store.current.busy)
                    }
                } label: { Image(systemName:"ellipsis") }.accessibilityLabel("对话选项")
            } else {
                Button("开始聊天",systemImage:"bubble.left") { editing = true }.labelStyle(.iconOnly)
            }
        }
    }

    private func composeNew() {
        store.newChat()
        reveal(false)
        editing = true
    }

    private func suggestions(_ assistant:Bool) -> some View {
        VStack(alignment:.leading,spacing:3) {
            if assistant {
                shortcut("记住我的偏好","brain"){ store.draft = "记住，我喜欢"; editing = true }
                shortcut("安排定时任务","clock"){ store.draft = "每天上午九点"; editing = true }
                shortcut("管理记忆与任务","slider.horizontal.3"){ show(.dots) }
            } else {
                shortcut("查看服务器文件","folder"){ show(.files) }
                shortcut("撰写或编辑","pencil"){ store.draft = "帮我撰写"; editing = true }
                shortcut("选择项目","square.stack.3d.up"){ show(.projects) }
            }
        }.padding(.horizontal,26).padding(.bottom,8)
    }
    private func shortcut(_ title:String,_ icon:String,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:12) {
                Image(systemName:icon).font(.title3.weight(.medium)).frame(minWidth:22).accessibilityHidden(true)
                Text(title).font(.body).multilineTextAlignment(.leading)
            }.frame(minHeight:44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(contrast == .increased ? Color.primary : Color.secondary)
    }

    @ViewBuilder private var modelControls: some View {
        if unpaired {
            Button("连接服务器",systemImage:"qrcode.viewfinder") { show(.pair) }
        } else {
            Picker("模型",selection:Binding(get:{store.current.model},set:{store.changeModel($0)})) {
                Text("服务器默认").tag("")
                ForEach(store.models) { model in Text(model.name).tag(model.id) }
                if !store.current.model.isEmpty && store.activeModel == nil {
                    Text(store.current.model).tag(store.current.model)
                }
            }
            Menu("推理强度") {
                let model = store.activeModel
                let levels = model?.efforts ?? []
                Picker("推理强度",selection:Binding(get:{store.current.effort},set:{store.changeEffort($0)})) {
                    Text(model?.defaultEffort.map { "默认 · " + ModelOption.label($0) } ?? "默认").tag("")
                    ForEach(levels,id:\.self) { Text(ModelOption.label($0)).tag($0) }
                    if !store.current.effort.isEmpty && !levels.contains(store.current.effort) {
                        Text(ModelOption.label(store.current.effort)).tag(store.current.effort)
                    }
                }
                if levels.isEmpty { Text("服务器未提供此模型的强度列表") }
            }
            if !dots {
                if store.projects.contains(where:{ $0.id == store.current.projectId && $0.writable }) {
                    Picker("项目权限",selection:$store.current.mode) {
                        Text("只读").tag("read-only")
                        Text("项目读写").tag("workspace-write")
                    }
                }
                Button("选择项目",systemImage:"folder") { show(.projects) }
            }
            Button(store.fetchingModels ? "正在获取模型…" : store.catalogUnavailable ? "重新获取模型" : "刷新模型",
                   systemImage:"arrow.clockwise") { store.reloadModels() }
                .disabled(store.fetchingModels)
        }
    }

    private func options(_ target: Panel) -> some View {
        NavigationStack {
            Form {
                if target == .settings {
                    Section("外观") {
                        Picker("主题",selection:$appearance) {
                            Text("跟随系统").tag("auto")
                            Text("浅色").tag("light")
                            Text("深色").tag("dark")
                        }.pickerStyle(.segmented)
                        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: appearance)
                    }
                    Section("服务器") {
                        if unpaired { Button("配对服务器",systemImage:"qrcode.viewfinder") { show(.pair) } }
                        else {
                            LabeledContent("地址",value:store.api.url.host ?? "")
                            if let issue = store.connectionIssue {
                                Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.secondary)
                            } else if store.online { LabeledContent("实时同步",value:"已连接") }
                            if revoking { ProgressView("正在撤销设备授权") }
                            else { Button("解除配对",role:.destructive) { loggingOut = true } }
                        }
                    }
                    Section { LabeledContent("DotChat",value:Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.0") }
                } else {
                    Section {
                        Button("独立工作区") { choose("") }
                        ForEach(store.projects) { p in
                            Button { choose(p.id) } label: {
                                Label(p.name,systemImage:p.id == store.current.projectId ? "checkmark.circle.fill" : "folder")
                            }
                        }
                    } footer: {
                        Text(dots ? "切换目录会让 Dots 使用新的 Codex 上下文。长期记忆保留。" : "选择项目会打开新对话。读写权限可以在顶部模型菜单中开启。")
                    }
                }
            }
                .contentMargins(.bottom, target == .settings ? 56 : 0, for: .scrollContent)
                .navigationTitle(target == .settings ? "我的" : "项目")
                .toolbar { if target == .projects { ToolbarItem(placement:.confirmationAction){ Button("完成"){panel = nil} } } }
                .interactiveDismissDisabled(revoking)
                .alert("无法确认服务器已撤销授权",isPresented:$revokeFailed) {
                    Button("仅清除本机数据",role:.destructive){ resetDevice() }
                    Button("取消",role:.cancel){}
                } message: { Text("请检查网络后重试。若仅清除本机数据，请在服务器上手动撤销此设备。") }
                .confirmationDialog("解除设备配对并清除本机缓存、草稿和待发送消息？",isPresented:$loggingOut,titleVisibility:.visible) {
                    Button("解除配对",role:.destructive){
                        revoking = true
                        Task {
                            defer { revoking = false }
                            do {
                                let result: Ack = try await store.api.post("/logout",[String:String]())
                                if result.ok { resetDevice() } else { revokeFailed = true }
                            } catch {
                                if (error as? APIError)?.statusCode == 401 { resetDevice() }
                                else { revokeFailed = true }
                            }
                        }
                    }
                }
        }
    }
    private func resetDevice() {
        API.clear()
        panel = nil
        connect(nil)
    }
    private func choose(_ id:String) {
        if dots {
            var c = store.current
            c.projectId = id
            c.mode = "read-only"
            store.attachments.removeAll { $0.path != nil }
            store.edit(c)
        } else { store.newChat(projectId:id) }
        panel = nil
    }
}
