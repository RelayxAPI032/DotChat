#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit
import ImageIO

@MainActor enum SimulatorChecks {
    static func run(show: (Store) -> Void) async {
        let checkpoint = URL.documentsDirectory.appendingPathComponent("smoke-stage.txt")
        var stage = "设备配对" {
            didSet { try? stage.write(to: checkpoint, atomically: true, encoding: .utf8) }
        }
        var result = ""
        let marker = URL.documentsDirectory.appendingPathComponent("smoke.txt")
        defer { try? result.write(to:marker, atomically:true, encoding:.utf8) }
        do {
            let env = ProcessInfo.processInfo.environment
            guard let code = env["DOTCHAT_TEST_CODE"], let port = Int(env["DOTCHAT_TEST_PORT"] ?? "") else {
                throw APIError("未收到测试环境")
            }
            let api = try await API.pair(address:"https://127.0.0.1:\(port)",code:code)
            defer { API.clear() }
            stage = "钥匙串"
            guard API.load()?.token == api.token else { throw APIError("配对凭证未保存") }
            let test = Store(api:api)
            show(test)
            defer { test.disconnect(); test.clearCache() }
            stage = "WebSocket 连接"
            test.start()
            try await wait { test.online && test.projects.count == 1 }
            stage = "模型和强度切换"
            try await wait { test.models.count == 2 }
            guard test.activeModel?.id == "local" else { throw APIError("默认模型不匹配") }
            test.current.effort = "high"
            test.changeModel("relay-demo")
            guard test.current.effort.isEmpty, test.activeModel?.efforts == ["high","persistent"],
                  ModelOption.label("persistent") == "持续" else { throw APIError("切换模型时沿用了旧的强度") }
            test.current.effort = "persistent"
            stage = "整段推送的逐字展示"
            test.draft = "整段推送"
            test.send()
            do {
                try await wait { !test.current.busy && test.flow.activeID != nil && !test.flow.visible.isEmpty }
            } catch {
                throw APIError("等待逐字展示超时，状态 \(test.current.status)，消息数 \(test.messages.count)，末条字数 \(test.messages.last?.text.count ?? 0)，实时连接 \(test.online)，发送失败 \(test.deliveryFailure != nil)")
            }
            let full = test.messages.last?.text ?? ""
            guard full.hasSuffix("**检查完成**"), full.contains("👨‍👩‍👦") else { throw APIError("回复不完整") }
            var previous = ""
            var changes = 0
            for _ in 0..<180 {
                guard test.flow.activeID != nil else { break }
                let piece = test.flow.visible
                guard full.hasPrefix(piece),piece.hasPrefix(previous) else { throw APIError("回复文本回退或重复") }
                if previous != piece { changes += 1 }
                previous = piece
                try await Task.sleep(for:.milliseconds(20))
            }
            guard changes >= 3, !test.presentingReply, test.messages.last?.text == full else {
                throw APIError("整段返回未平滑显示")
            }
            stage = "分支对话"
            let originalID = test.current.id
            if let reply = test.messages.last { await test.branch(at:reply) }
            try await wait { test.readyForInput && test.current.id != originalID && test.messages.count == 2 }
            guard test.current.mode == "read-only", test.messages.last?.text == full else { throw APIError("分支不一致") }
            test.newChat()
            test.changeModel("")
            stage = "普通聊天长回复、工具、差异和追问"
            let (ordinaryFollowUp, ordinaryDelay) = try await checkLongReply(test)
            let longChat = test.current
            stage = "流式输出"
            test.newChat(projectId:"demo")
            test.current.mode = "workspace-write"
            test.draft = "查看进度"
            test.send()
            try await wait { test.messages.last?.text == "检查中" }
            stage = "追加指令"
            test.draft = "补充"
            test.steer()
            try await wait { !test.steering && test.draft.isEmpty }
            stage = "断线恢复"
            test.disconnect()
            try await Task.sleep(for:.milliseconds(1400))
            test.start()
            try await wait { test.online && !test.current.busy && test.messages.last?.text == "检查中，检查完成。" }
            stage = "操作审批"
            test.draft = "测试审批"
            test.send()
            try await wait { test.messages.last?.approvals.first?.id == "confirm" }
            test.approve("confirm",allow:true)
            try await wait { test.messages.count == 4 && !test.current.busy && test.messages.last?.text == "已确认" }
            stage = "项目文件"
            let data = try await api.raw("/file",query:["projectId":"demo","path":"demo.txt"])
            guard String(decoding:data,as:UTF8.self) == "sample" else { throw APIError("文件内容异常") }
            stage = "Dot 本机指令识别"
            guard case .countdown(_, 600)? = DotCommand.parse("小云，倒计时十分钟", name: "小云", zone: .gmt),
                  case .alarm("起床", _)? = DotCommand.parse("明天早上七点叫我起床", name: "Dot", zone: .gmt),
                  case .reminder("喝水", _, false)? = DotCommand.parse("十分钟后提醒我喝水", name: "Dot", zone: .gmt),
                  case .shortcut("回家")? = DotCommand.parse("运行快捷指令「回家」", name: "Dot", zone: .gmt),
                  case .sms("12345", "已到")? = DotCommand.parse("给12345发短信说已到", name: "Dot", zone: .gmt),
                  case .push(true)? = DotCommand.parse("打开回复推送", name: "Dot", zone: .gmt),
                  case .browser? = DotCommand.parse("帮我打开浏览器", name: "Dot", zone: .gmt),
                  case nil = DotCommand.parse("打开 https://example.org/ 签到", name: "Dot", zone: .gmt),
                  case nil = DotCommand.parse("不要打开回复推送", name: "Dot", zone: .gmt)
            else { throw APIError("Dot 本机指令识别异常") }
            stage = "Dot 跨日与时间间隔"
            let clock = DotClock(zone: TimeZone(identifier: "Asia/Shanghai")!)
            let midnight: Int64 = 16 * 3_600_000
            guard clock.startsGroup(midnight, after: nil),
                  clock.startsGroup(midnight, after: midnight - 1),
                  !DotClock(zone: .gmt).startsGroup(midnight, after: midnight - 1),
                  !clock.startsGroup(midnight + 299_999, after: midnight),
                  clock.startsGroup(midnight + 300_000, after: midnight),
                  clock.label(clock.date(midnight - 1), now: clock.date(midnight)) == "昨天 23:59"
            else { throw APIError("Dot 消息时间分组错误") }
            stage = "Dot 预取与历史分页"
            guard let dots = test.chats.first(where:{$0.id=="dots"}) else { throw APIError("没有 Dots") }
            let ordinary = test.current
            test.draft = "未发送草稿"
            try await wait("Dot 预取未完成") { (test.simulatorDotPreview?.seq ?? -1) >= 0 }
            test.select(dots)
            guard test.messages.count == 16, test.messages.first?.text == "历史消息8",
                  test.more, !test.loading else { throw APIError("Dot 首屏没有复用预取结果") }
            test.loadOlder()
            try await wait("Dot 历史分页异常") { test.messages.count == 24 && !test.more }
            guard test.messages.map(\.text) == (0..<24).map({ "历史消息" + String($0) }) else {
                throw APIError("历史消息顺序错误")
            }
            stage = "Dots 记忆"
            test.draft = "记住我喜欢蓝色"
            test.send()
            try await wait { test.messages.last?.proposal != nil }
            struct Proposal: Decodable { var id: String }
            struct Decision: Encodable { var id: String; var accept = true }
            let proposal = try JSONDecoder().decode(Proposal.self,from:Data((test.messages.last?.proposal ?? "").utf8))
            let _: Ack = try await api.post("/dots/confirm",Decision(id:proposal.id))
            struct Profile: Decodable { var memory: String }
            let profile: Profile = try await api.get("/dots")
            guard profile.memory.contains("蓝色") else { throw APIError("记忆未更新") }
            stage = "Dot 网页回复、预览与清空记录"
            try await wait { test.readyForInput }
            test.draft = "模拟网页回复"
            test.send()
            let browserPrompt = test.messages.last?.id
            try await wait("未收到网页回复正文和预览") {
                guard let row = test.messages.last, row.replyTo == browserPrompt else { return false }
                return !test.current.busy && row.browser?.count == 1 && !row.text.isEmpty
            }
            guard let browserReply = test.messages.last, browserReply.role == "assistant",
                  test.current.status == "completed" else { throw APIError("网页回复状态异常，\(test.current.status)") }
            guard browserReply.tools.isEmpty, browserReply.diff.isEmpty, browserReply.usage.isEmpty else {
                throw APIError("Dot 回复含工具 \(browserReply.tools.count) 项，差异 \(browserReply.diff.count) 字，用量 \(browserReply.usage.count) 字")
            }
            guard browserReply.text == "已查阅活动页面。" else {
                throw APIError("网页回复正文不匹配，字数 \(browserReply.text.count)")
            }
            let restoredPage: Page = try await api.get("/messages", query: ["id": "dots"])
            guard restoredPage.messages.last == browserReply else { throw APIError("网页回复的实时消息与历史不一致") }
            let history = try await api.browserHistory(messageID: browserReply.id)
            guard let visit = history.items.first, visit.id == browserReply.browser?.visitId,
                  visit.address?.absoluteString == "https://example.org/news",
                  visit.messageId == browserReply.id, !visit.preview else { throw APIError("网页记录与原回复不一致") }
            let _: Ack = try await api.post("/dots/browser/clear", ["confirm": true])
            try await wait { test.messages.last?.id == browserReply.id && test.messages.last?.browser == nil }
            guard test.messages.last?.text == browserReply.text else { throw APIError("清空浏览记录后丢失文字回复") }
            stage = "Dot 长回复期间输入与完成后追问"
            let (dotFollowUp, sendDelay) = try await checkLongReply(test)
            stage = "切换会话时立即还原草稿和消息"
            test.select(ordinary)
            guard test.draft == "未发送草稿", test.messages.last?.text == "已确认" else {
                throw APIError("会话缓存或草稿不匹配")
            }
            try await wait { test.readyForInput }
            stage = "聊天中文组词与多行输入"
            test.newChat()
            let chat = test.current
            try await exerciseEditor(test, prefix: "聊天")
            let chatEditor = editor()
            let saved = test.draft
            stage = "重新打开 Dot 时立即显示追问"
            test.select(dots)
            // Check before yielding to any network refresh.
            guard test.messages.last == dotFollowUp else { throw APIError("重新打开 Dot 时最新回复未命中缓存") }
            let reopened = ContinuousClock.now
            do {
                try await wait {
                    test.readyForInput && test.simulatorVisibleRows.contains(dotFollowUp.id)
                }
            } catch {
                throw APIError("重开未定位到追问，\(test.simulatorViewport)，可见行数 \(test.simulatorVisibleRows.count)，输入可用 \(test.readyForInput)，末条一致 \(test.messages.last?.id == dotFollowUp.id)")
            }
            let reopenDelay = reopened.duration(to: .now)
            stage = "Dot 中文组词与多行输入"
            try await exerciseEditor(test, prefix: "Dot")
            guard let chatEditor, editor() === chatEditor, chatEditor.isFirstResponder else {
                throw APIError("切换到 Dot 时输入框被替换或失去焦点")
            }
            stage = "切换会话与生图指令"
            test.select(chat)
            guard test.draft == saved else { throw APIError("切换 Dot 丢失输入内容") }
            try await wait("切回聊天后原草稿未显示") {
                editor() === chatEditor && chatEditor.isFirstResponder && chatEditor.text == saved
            }
            test.draft = ""
            // Verify the rendered state, including after the keyboard transition.
            // A fixed delay alone can race a frame on a slow simulator.
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(50))
                if chatEditor.text.isEmpty && chatEditor.bounds.height <= 50 { break }
            }
            try await Task.sleep(for: .milliseconds(200))
            guard editor() === chatEditor, chatEditor.isFirstResponder, chatEditor.text.isEmpty,
                  (44...50).contains(chatEditor.bounds.height) else {
                throw APIError("输入框未复原，高度 \(chatEditor.bounds.height)，字数 \(chatEditor.textStorage.length)，焦点 \(chatEditor.isFirstResponder)，原输入框 \(editor() === chatEditor)")
            }
            chatEditor.insertText("/生图 ")
            try await wait { test.imageMode && chatEditor.text.isEmpty }
            stage = "带参考图的中文组词与多行输入"
            guard let sample = UIImage(named: "DotMascot")?.pngData() else { throw APIError("缺少参考图") }
            test.attachments = [try await ImageGenService.reference(sample)]
            try await exerciseEditor(test, prefix: "编辑")
            guard test.draftAttachments.count == 1, test.imageMode else { throw APIError("参考图丢失") }
            stage = "大图下载失败后只重试下载"
            guard let imagePort = Int(env["DOTCHAT_IMAGE_PORT"] ?? "") else { throw APIError("未收到图像服务端口") }
            var config = ImageGenConfig()
            config.baseURL = "https://127.0.0.1:\(imagePort)"
            config.apiKey = UUID().uuidString
            test.imageConfig = config
            test.attachments = []
            test.draft = "下载大图"
            test.generateImage()
            guard let reply = test.messages.last?.id else { throw APIError("没有图片消息") }
            try await wait { test.downloadError(for: reply) != nil || test.error != nil }
            guard test.error == nil, test.messages.last?.id == reply, test.draft.isEmpty, !test.generatingImage else {
                throw APIError("下载失败丢失原会话")
            }
            test.resumeDownload(reply, restorePrompt: false)
            stage = "重试下载 36 MiB PNG 时持续输入"
            try await exerciseEditor(test, prefix: "下载时")
            try await wait { !test.generatingImage }
            guard let message = test.messages.last, message.id == reply,
                  let source = PhotoSource.sent(message, chat: test.current.id).first else {
                throw APIError("未恢复图片消息")
            }
            let original = try await test.imageCache.original(source, api: api)
            guard original.count > 36 * 1024 * 1024, test.draft.hasPrefix("下载时") else {
                throw APIError("大图或新草稿未保留")
            }
            stage = "大图副本同步与原图编辑"
            try await wait { test.chats.contains(where: { $0.id == chat.id }) || test.error != nil }
            let copy = try await api.raw("/upload", query: ["chatId":chat.id, "messageId":reply, "index":"0"])
            guard !copy.isEmpty, copy.count <= ImageGenService.maxBytes, copy.starts(with: [0xff, 0xd8]),
                  test.error == nil else { throw APIError("同步副本异常") }
            stage = "资料库与插件目录"
            try await checkSidebar(api, chatID: chat.id, image: copy)
            stage = "大图编辑"
            try await test.editImage(source)
            guard test.imageMode, test.draftAttachments.count == 1 else { throw APIError("大图无法编辑") }
            stage = "编辑返回内嵌 data URL 大图"
            let edit = try await ImageGenService.generate(config: config, prompt: "编辑", size: nil, attachments: test.attachments)
            stage = "生成返回内嵌 Base64 大图"
            let embedded = try await ImageGenService.generate(config: config, prompt: "内嵌大图", size: nil, attachments: [])
            guard edit.bytes.count == original.count, embedded.bytes.count == original.count,
                  edit.preview.display.size.width == 1440, embedded.preview.display.size.height == 1080,
                  let src = CGImageSourceCreateWithData(original as CFData, nil),
                  let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  info[kCGImagePropertyPixelWidth] as? Int == 4096, info[kCGImagePropertyPixelHeight] as? Int == 3072
            else { throw APIError("原图尺寸或缩略图异常") }
            stage = "资料库文档预览与附带原文提问"
            try await checkLibraryQuestion(test, api: api)
            stage = "Dot 加密缓存恢复与后台删除"
            try await checkDotCache(test, latest: dotFollowUp)
            stage = "重新打开普通聊天的长回复"
            test.select(longChat)
            try await wait("普通聊天历史或最新追问不可见") {
                test.messages.last == ordinaryFollowUp && test.messages.count == 4 &&
                    test.messages[1].text.utf8.count > 100_000 && test.simulatorVisibleRows.contains(ordinaryFollowUp.id)
            }
            stage = "解除配对"
            test.disconnect()
            let _: Ack = try await api.post("/logout",[String:String]())
            result = "PASS\nChat send to visible question: \(ordinaryDelay)\nDot send to visible question: \(sendDelay)\nDot cache to visible reply: \(reopenDelay)\n"
        } catch {
            result = "FAIL \(stage) \(error.localizedDescription)"
        }
    }

    private static func checkDotCache(_ store: Store, latest: Message) async throws {
        // A new store with no network worker must recover Dot even though an
        // ordinary chat was the last active tab. Its cursor must remain stale.
        let cold = Store(api: store.api)
        await cold.restoreHistory()
        guard let page = cold.simulatorDotPreview, page.seq == -1, page.messages.last == latest,
              page.messages.count == 16, page.more else { throw APIError("Dot 本机缓存不完整") }
        let other = Store(api: API(url: store.api.url, token: UUID().uuidString))
        await other.restoreHistory()
        guard other.simulatorDotPreview == nil else { throw APIError("不同配对设备共享了缓存") }
        let _: Ack = try await store.api.post("/dots/message/delete", ["messageId": latest.id])
        try await wait("后台删除丢失缓存或保留了已删除的回复") {
            store.simulatorDotPreview?.messages.last?.id == latest.replyTo
        }
        guard let dots = store.chats.first(where: { $0.id == "dots" }) else { throw APIError("没有 Dot") }
        store.select(dots)
        guard store.messages.last?.id == latest.replyTo else { throw APIError("删除后再打开时缓存为空") }
        try await wait("删除后历史恢复错误") {
            !store.loading && store.messages.count == 16 && store.messages.last?.id == latest.replyTo &&
                !store.messages.contains(where: { $0.id == latest.id })
        }
    }

    private static func checkLongReply(_ store: Store) async throws -> (Message, Duration) {
        let dot = store.current.id == "dots"
        try await wait { store.readyForInput }
        store.draft = "模拟长回复"
        store.send()
        guard let prompt = store.messages.last, prompt.role == "user" else { throw APIError("未发送长回复请求") }
        let section = "**实时进度** 👨‍👩‍👦 持续更新中文内容\n\n|项目|结果|\n|---|---|\n|键盘输入|正常|\n\n"
        let partial = String(repeating: section, count: dot ? 96 : 1280)
        try await wait("长回复未开始") {
            guard let reply = store.messages.last else { return false }
            return store.current.busy && reply.role == "assistant" && !reply.text.isEmpty &&
                (!dot || reply.replyTo == prompt.id)
        }
        store.requestedInput += 1
        try await wait("长回复期间无法使用输入框") { editor()?.isFirstResponder == true && editor()?.text == "" }
        guard let field = editor() else { throw APIError("找不到输入框") }
        field.insertText("继续输出")
        try await wait("长回复期间无法输入") { store.draft == "继续输出" }
        try await wait("长回复分段内容有缺失或重复") {
            store.current.busy && store.messages.last?.text == partial
        }
        guard store.draft == "继续输出", field.text == store.draft else { throw APIError("长回复期间输入丢失") }
        if !dot {
            guard let row = store.messages.last, row.tools.count == 16, row.usage == "16 tokens",
                  row.diff.hasSuffix("+ 16"), store.flow.activeID == nil else {
                throw APIError("普通聊天长回复与工具状态不一致")
            }
        }
        store.steer()
        let full = partial + "**长回复结束**"
        try await wait("长回复未完整结束或输入框未恢复") {
            !store.steering && !store.presentingReply && store.readyForInput &&
                store.messages.last?.text == full && field.text.isEmpty && field.isFirstResponder
        }
        guard let longReply = store.messages.last else { throw APIError("长回复丢失") }
        field.insertText("长回复后追问")
        try await wait("追问未写入草稿") { store.draft == "长回复后追问" }
        field.resignFirstResponder()
        let sent = ContinuousClock.now
        store.send()
        guard let question = store.messages.last, question.role == "user", question.text == "长回复后追问",
              store.messages.dropLast().last == longReply else { throw APIError("追问时消息列表异常") }
        try await wait("追问没有出现在屏幕中") { store.simulatorVisibleRows.contains(question.id) }
        let delay = sent.duration(to: .now)
        guard delay < .seconds(3) else { throw APIError("长回复后发送消息长时间无响应") }
        try await wait("追问回复未显示") {
            guard let reply = store.messages.last, reply.role == "assistant",
                  !dot || reply.replyTo == question.id else { return false }
            return !store.presentingReply && reply.text == "已收到追问。" && store.simulatorVisibleRows.contains(reply.id)
        }
        guard let reply = store.messages.last, store.messages.contains(longReply),
              store.messages.dropLast().last?.id == question.id else { throw APIError("追问后历史消息丢失或错序") }
        return (reply, delay)
    }

    private static func checkSidebar(_ api: API, chatID: String, image: Data) async throws {
        let apps: [AppConnector] = try await api.get("/plugins")
        guard apps.first?.available == true else { throw APIError("未读到可用的测试插件") }
        try await checkSchedule(api)
        let images: LibraryPage = try await api.get("/library", query: ["filter": "images"])
        guard let item = images.items.first(where: { $0.chatId == chatID && $0.image }) else {
            throw APIError("未找到生成的图像")
        }
        let bytes = try await api.raw("/library/file", query: ["id": item.id])
        guard image == bytes else { throw APIError("资料库副本与源文件不一致") }
        let cold = Store(api: api)
        let icon = try await LibraryThumbnails().thumbnail(item, store: cold)
        let preview = try await api.libraryImage(item.id, thumbnail: false)
        let small = try await LibraryContent.read(preview, item: item)
        guard item.photoSource?.chat == chatID, icon.size.width == 160, small.image?.size.width == 1600,
              preview.count < image.count else { throw APIError("资料库实际缩略图或预览尺寸错误") }
        let status: TitleStatus = try await api.get("/titles")
        guard status.model == "codex-review" else { throw APIError("标题模型没有独立配置") }
        for _ in 0..<40 {
            let progress: TitleStatus = try await api.get("/titles")
            if progress.pending == 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let organized: LibraryPage = try await api.get("/library", query: ["q": "资料库联调"])
        guard organized.items.contains(where: { $0.id == item.id && $0.title == "资料库联调" }) else {
            throw APIError("生图标题未更新")
        }
        let custom: TitleStatus = try await api.post("/titles", TitleRequest(action: "settings", enabled: true,
            model: "relay-demo", instructions: "整理成简短标题"))
        guard custom.model == "relay-demo" else { throw APIError("无法独立更换标题模型") }
        let check: TitleStatus = try await api.post("/titles", TitleRequest(action: "test"))
        guard check.canTest == true, check.sample == "资料库联调", check.model == custom.model,
              check.pending == 0, check.completed == custom.completed, check.failed == custom.failed else {
            throw APIError("标题模型测试没有返回示例或修改了批次进度")
        }
        let picture = try await LibraryContent.read(bytes, item: item)
        guard let display = picture.image, picture.bytes == bytes else { throw APIError("无法预览图像") }
        let stroke = LibraryStroke(points: [.zero, CGPoint(x: 1, y: 1)], ink: .red, width: 0.05)
        let resized = try await LibraryStroke.render(display, size: CGSize(width: 128, height: 96), strokes: [stroke])
        guard UIImage(data: resized)?.size == CGSize(width: 128, height: 96) else { throw APIError("图像副本尺寸错误") }
        let data = Data("文件内容".utf8)
        let added: Ack = try await api.post("/library", LibraryMutation(action: "upload", name: "待办.txt", data: data.base64EncodedString()))
        let page: LibraryPage = try await api.get("/library", query: ["filter": "all", "q": "待办"])
        guard added.ok, let file = page.items.first, file.name == "待办.txt" else { throw APIError("资料库搜索失败") }
        let starred: Ack = try await api.post("/library", LibraryMutation(action: "favorite", id: file.id, favorite: true))
        let saved: LibraryPage = try await api.get("/library", query: ["filter": "favorites"])
        let removed: Ack = try await api.post("/library", LibraryMutation(action: "remove", id: file.id))
        guard starred.ok, saved.items.first?.id == file.id, saved.items.first?.favorite == true, removed.ok else {
            throw APIError("资料库收藏或移除失败")
        }
    }

    private static func checkLibraryQuestion(_ store: Store, api: API) async throws {
        let original = Data("周六去图书馆\n周日读书会".utf8)
        let _: Ack = try await api.post("/library", LibraryMutation(action: "upload", name: "计划.txt", data: original.base64EncodedString()))
        let page: LibraryPage = try await api.get("/library", query: ["q": "计划.txt"])
        guard let item = page.items.first, !item.image else { throw APIError("未找到新上传的文档") }
        let data = try await api.raw("/library/file", query: ["id": item.id])
        let document = try await LibraryContent.read(data, item: item)
        guard document.text == String(decoding: original, as: UTF8.self), !document.truncated else {
            throw APIError("资料库文档预览不一致")
        }
        let previous = store.current
        let draft = store.draft
        let file = await LibraryShare.attachment(document.bytes, name: item.name)
        try store.useLibraryFiles([file], question: "周日的安排是什么？")
        try await wait("文档提问未返回") { !store.current.busy && store.messages.last?.text == "周日读书会" }
        guard store.current.id != previous.id, store.messages.first?.files == [item.name] else {
            throw APIError("文档提问未携带附件")
        }
        store.select(previous)
        guard store.draft == draft else { throw APIError("文档提问覆盖了原草稿") }
    }

    private static func checkSchedule(_ api: API) async throws {
        guard let template = ScheduleTemplate.suggestions.first else { throw APIError("缺少任务模板") }
        let profile: DotsConfiguration = try await api.get("/dots")
        // Keep this fixture away from a real firing time on the test runner.
        let schedule = "0 \((Calendar.current.component(.hour, from: .now) + 2) % 24) * * *"
        let create = TaskChange(action: .create, id: nil, revision: nil, title: template.title,
                                prompt: template.prompt, cron: schedule, timezone: TimeZone.current.identifier)
        let _: Ack = try await api.post("/dots/task", create)
        let after: DotsConfiguration = try await api.get("/dots")
        guard let task = after.tasks.first(where: { $0.title == template.title && $0.enabled }),
              after.tasks.count == profile.tasks.count + 1 else { throw APIError("任务创建失败") }
        let _: Ack = try await api.post("/dots/task", TaskChange(action: .pause, id: task.id, revision: task.revision))
        let paused: DotsConfiguration = try await api.get("/dots")
        guard let updated = paused.tasks.first(where: { $0.id == task.id && !$0.enabled }) else { throw APIError("暂停任务失败") }
        let _: Ack = try await api.post("/dots/task", TaskChange(action: .delete, id: updated.id, revision: updated.revision))
        let final: DotsConfiguration = try await api.get("/dots")
        guard final.tasks.count == profile.tasks.count else { throw APIError("任务删除失败") }
    }

    private static func editor() -> UITextView? {
        func find(_ view: UIView) -> UITextView? {
            if let field = view as? UITextView, field.accessibilityIdentifier == "composer.input" { return field }
            for child in view.subviews {
                if let result = find(child) { return result }
            }
            return nil
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                if let field = find(window) { return field }
            }
        }
        return nil
    }

    private static func exerciseEditor(_ store: Store, prefix: String) async throws {
        store.draft = prefix
        store.requestedInput += 1
        try await wait("\(prefix)输入框未获得焦点或未更新草稿") {
            editor()?.text == prefix && editor()?.isFirstResponder == true
        }
        guard let field = editor() else { throw APIError("找不到输入框") }
        let revision = store.draftRevision
        // Simulate the user placing the caret after the restored text.
        field.selectedRange = NSRange(location: prefix.utf16.count, length: 0)
        field.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0))
        store.deepThinking.toggle()
        try await Task.sleep(for: .milliseconds(100))
        guard field.markedTextRange != nil, store.composing, store.draft == prefix else {
            throw APIError("拼音被页面刷新打断")
        }
        field.insertText("拼")
        do {
            try await wait { store.draft == prefix + "拼" && field.text == store.draft && !store.composing }
        } catch {
            throw APIError("\(prefix)未提交候选词，输入长度 \(field.textStorage.length)，草稿长度 \(store.draft.utf16.count)，光标 \(field.selectedRange.location)，组词 \(field.markedTextRange != nil)，焦点 \(field.isFirstResponder)，原输入框 \(editor() === field)")
        }
        var expected = prefix + "拼"
        var last = ContinuousClock.now
        for index in 0..<96 {
            let part = index.isMultiple(of: 12) ? "\n" : "中文👨‍👩‍👦"
            field.insertText(part)
            expected += part
            if index.isMultiple(of: 4) {
                try await Task.sleep(for: .milliseconds(16))
                guard last.duration(to: .now) < .seconds(2) else { throw APIError("\(prefix)连续输入期间主线程长时间未响应") }
                last = .now
            }
        }
        let pasted = String(repeating: "连续输入测试", count: 1000)
        field.insertText(pasted)
        field.deleteBackward()
        expected += String(pasted.dropLast())
        try await Task.sleep(for: .milliseconds(150))
        guard store.draft == expected, field.text == expected, field.isFirstResponder,
              store.draftRevision == revision, field.bounds.height > 44, field.bounds.height < 260 else {
            throw APIError("\(prefix)输入、光标或多行布局异常，输入框高度 \(field.bounds.height)")
        }
        store.deepThinking.toggle()
    }
    private static func wait(_ reason: String = "等待超时", _ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for:.milliseconds(80))
        }
        throw APIError(reason)
    }
}
#endif
