#if DEBUG && targetEnvironment(simulator)
import Foundation

@MainActor enum SimulatorChecks {
    static func run() async {
        var stage = "设备配对"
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
            try await wait { !test.current.busy && test.flow.activeID != nil && !test.flow.visible.isEmpty }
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
            stage = "Dots 记忆"
            guard let dots = test.chats.first(where:{$0.id=="dots"}) else { throw APIError("没有 Dots") }
            let ordinary = test.current
            test.draft = "未发送草稿"
            test.select(dots)
            try await wait { test.readyForInput }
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
            stage = "切换会话时立即还原草稿和消息"
            test.select(ordinary)
            guard test.draft == "未发送草稿", test.messages.last?.text == "已确认" else {
                throw APIError("会话缓存或草稿不匹配")
            }
            try await wait { test.readyForInput }
            stage = "解除配对"
            test.disconnect()
            let _: Ack = try await api.post("/logout",[String:String]())
            result = "PASS"
        } catch {
            result = "FAIL \(stage) \(error.localizedDescription)"
        }
    }
    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for:.milliseconds(80))
        }
        throw APIError("等待超时")
    }
}
#endif
