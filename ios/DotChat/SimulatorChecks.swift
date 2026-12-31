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
