import SwiftUI

struct TitleStatus: Decodable, Sendable {
    let enabled: Bool
    let model, instructions: String
    let pending, failed: Int
    let completed: Int
    var issue: String?
    var canTest: Bool?
    var sample: String?

    static func issue(_ error: Error) -> String {
        if let api = error as? APIError, api.statusCode == 404 {
            return "请更新 DotChat 后端，并确认对话仍然存在。"
        }
        return error.localizedDescription
    }
}

struct TitleRequest: Encodable, Sendable {
    let action: String
    var id: String?
    var enabled: Bool?
    var model: String?
    var instructions: String?
}

struct TitleSettings: View {
    let store: Store
    @Environment(\.scenePhase) private var phase
    @State private var status: TitleStatus?
    @State private var enabled = true
    @State private var model = "codex-review"
    @State private var instructions = ""
    @State private var error: String?
    @State private var testResult: String?
    @State private var testError: String?
    @State private var confirm = false
    @State private var submitted = false
    @State private var request: TitleRequest?
    @State private var revision = 0
    private enum Field: Hashable { case model, instructions }
    @FocusState private var focused: Field?

    private var cleanModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanInstructions: String { instructions.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var dirty: Bool {
        guard let status else { return false }
        return enabled != status.enabled || cleanModel != status.model || cleanInstructions != status.instructions
    }
    private var invalid: Bool {
        cleanModel.isEmpty || cleanModel.contains(where: { $0.isWhitespace }) ||
        cleanModel.utf16.count > 180 || cleanInstructions.utf16.count > 1000
    }
    private var preview: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return CommandLine.arguments.contains("-previewTitles")
        #else
        return false
        #endif
    }

    var body: some View {
        Group {
            if let status {
                Form {
                    Section {
                        Toggle("自动整理标题", isOn: $enabled)
                    } footer: {
                        Text("为新对话和生成的图片取简短标题。仅向标题模型发送文字片段，不上传图片或附件。会额外使用模型额度。")
                    }
                    modelSection(status)
                    Section {
                        TextField("例如，突出任务目标或画面主体，控制在 16 字以内。", text: $instructions, axis: .vertical)
                            .lineLimit(3...8).focused($focused, equals: .instructions)
                            .accessibilityLabel("标题提示词")
                        if !instructions.isEmpty {
                            Button("恢复默认提示词") { instructions = "" }
                        }
                    } header: {
                        Text("标题提示词")
                    } footer: {
                        Text("留空使用默认提示词。设置由这台服务器的配对设备共享。")
                    }
                    if invalid {
                        Text("模型 ID 需为 1 至 180 个字符且不含空格，提示词最多 1000 个字符。").foregroundStyle(.red)
                    }
                    history(status)
                    if let error {
                        Section {
                            Text(error).foregroundStyle(.red)
                            Button("刷新状态") { revision += 1 }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .disabled(request != nil)
            } else if let error {
                ContentUnavailableView {
                    Label("无法载入标题设置", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { self.error = nil; revision += 1 }.buttonStyle(.glass)
                }
            } else {
                ProgressView("正在载入标题设置…")
            }
        }
        .navigationTitle("整理标题")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if request != nil {
                    ProgressView()
                } else {
                    Button("保存") {
                        focused = nil
                        request = TitleRequest(action: "settings", enabled: enabled, model: cleanModel, instructions: cleanInstructions)
                        revision += 1
                    }.disabled(!dirty || invalid || preview)
                }
            }
        }
        .confirmationDialog("整理历史标题？", isPresented: $confirm, titleVisibility: .visible) {
            Button("开始整理") {
                request = TitleRequest(action: "organize")
                revision += 1
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将使用 \(cleanModel) 补齐对话与生图标题，每批最多 50 项。跳过已归档、进行中和已整理的记录，保留手动命名。按整理数量额外使用模型额度。")
        }
        .task(id: revision) { await update() }
        .onChange(of: dirty) { _, changed in
            if changed { testResult = nil; testError = nil }
        }
        .onChange(of: phase) { _, value in
            if value == .active && request == nil { revision += 1 }
        }
    }

    private func modelSection(_ status: TitleStatus) -> some View {
        Section {
            HStack {
                TextField("输入模型名称", text: $model)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .focused($focused, equals: .model).accessibilityLabel("标题模型")
                Menu {
                    Button("codex-review") { model = "codex-review" }
                    ForEach(store.models.filter { $0.id != "codex-review" }) { option in
                        Button(option.name) { model = option.id }
                    }
                    Divider()
                    Button("刷新模型列表", systemImage: "arrow.clockwise") { store.reloadModels() }
                        .disabled(store.fetchingModels || preview)
                } label: {
                    Image(systemName: "chevron.up.chevron.down").frame(width: 44, height: 44)
                }.accessibilityLabel("选择标题模型")
            }
            if status.canTest == true {
                Button {
                    focused = nil
                    testResult = nil
                    testError = nil
                    request = TitleRequest(action: "test")
                    revision += 1
                } label: {
                    if request?.action == "test" {
                        HStack { ProgressView(); Text("正在测试…") }
                    } else {
                        Label("测试标题模型", systemImage: "checkmark.circle")
                    }
                }
                .disabled(dirty || invalid || status.pending > 0 || preview)
                if let testResult {
                    Label("测试成功，示例标题为「\(testResult)」", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if let testError {
                    Text(testError).foregroundStyle(.red)
                }
            }
        } header: {
            Text("标题模型")
        } footer: {
            Text(status.canTest == true
                 ? "可手动输入模型 ID 或从列表选择。保存后可用固定示例测试一次，消耗模型额度，不读取或修改历史记录。"
                 : "可输入模型 ID 或从列表选择。更新 DotChat 后端后可测试标题模型。")
        }
    }

    private func history(_ status: TitleStatus) -> some View {
        Section {
            Button("整理历史标题", systemImage: "wand.and.stars") {
                focused = nil
                confirm = true
            }.disabled(dirty || invalid || status.pending > 0 || preview)
            if status.pending > 0 {
                HStack {
                    ProgressView()
                    Text("已完成 \(status.completed) 项，剩余 \(status.pending) 项")
                }
            } else if status.completed > 0 {
                Text("已整理 \(status.completed) 个标题").foregroundStyle(.secondary)
            } else if submitted && status.failed == 0 {
                Text("没有需要整理的标题").foregroundStyle(.secondary)
            }
            if status.failed > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("上次整理有 \(status.failed) 项未完成")
                    Text(status.issue ?? "请检查模型和服务配置，或更新 DotChat 后端获取具体原因。")
                        .font(.subheadline)
                }.foregroundStyle(.red)
            }
        } header: {
            Text("历史记录")
        } footer: {
            Text(dirty ? "请先保存上面的设置。" : "每批最多 50 项，再次整理会重试本地生成的标题。已成功整理和手动命名的对话会保留。")
        }
    }

    // Status polling must not overwrite text while the keyboard is composing.
    private func update() async {
        #if DEBUG && targetEnvironment(simulator)
        if preview {
            let sample = TitleStatus(enabled: true, model: "codex-review",
                                     instructions: "对话标题概括任务目标，生图标题突出主体和场景，控制在 16 字以内。",
                                     pending: 0, failed: 0, completed: 0, canTest: true)
            status = sample
            instructions = sample.instructions
            return
        }
        #endif
        let change = request
        do {
            error = nil
            let latest: TitleStatus
            if let change {
                latest = try await store.api.post("/titles", change)
            } else {
                latest = try await store.api.get("/titles")
            }
            try Task.checkCancellation()
            if status == nil || change?.action == "settings" || (!dirty && focused == nil) {
                enabled = latest.enabled
                model = latest.model
                instructions = latest.instructions
            }
            if let change {
                submitted = change.action == "organize"
                if change.action == "test" {
                    if let sample = latest.sample, !sample.isEmpty { testResult = sample }
                    else { testError = "测试没有返回示例标题，请检查后端版本。" }
                } else {
                    testResult = nil
                    testError = nil
                }
            } else if status?.model != latest.model || status?.instructions != latest.instructions {
                testResult = nil
                testError = nil
            }
            status = latest
            request = nil
            while phase == .active && (status?.pending ?? 0) > 0 {
                try await Task.sleep(for: .seconds(2))
                let next: TitleStatus = try await store.api.get("/titles")
                try Task.checkCancellation()
                status = next
            }
        } catch {
            if !Task.isCancelled {
                request = nil
                if change?.action == "test" { testError = error.localizedDescription }
                else { self.error = TitleStatus.issue(error) }
            }
        }
    }
}
