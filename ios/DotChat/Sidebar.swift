import SwiftUI

struct Sidebar: View {
    let store: Store
    let close: () -> Void
    let show: (Panel) -> Void
    let navigate: (SidebarPage) -> Void

    @State private var query = ""
    @State private var results: [Chat] = []
    @State private var archived = false
    @State private var showAll = false
    @State private var searchOpen = false
    @State private var renaming: Chat?
    @State private var deleting: Chat?
    @State private var organizing: Chat?
    @State private var titleRequest: String?
    @State private var title = ""
    @FocusState private var searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var filtered: [Chat] {
        let matches = Set(results.map(\.id))
        return store.chats
            .filter { query.isEmpty || matches.contains($0.id) || $0.title.localizedCaseInsensitiveContains(query) }
            .filter { $0.id != "dots" && $0.archived == archived }
            .sorted { $0.updated > $1.updated }
    }

    var body: some View {
        let items = filtered
        let pinned = items.filter(\.pinned)
        let recent = items.filter { !$0.pinned }
        let hasMore = !searchOpen && !archived && !showAll && recent.count > 6
        VStack(alignment: .leading, spacing: 0) {
            if searchOpen {
                searchField
            } else {
                header
            }

            List {
                if !searchOpen && !archived {
                    quickActions
                    localItems(store.localImageChats, title:"本机图像对话", symbol:"photo")
                    localItems(store.pendingChats, title:"待发送", symbol:"tray.and.arrow.up")
                    if !store.savedDrafts.isEmpty {
                        actionRow("本机草稿（\(store.savedDrafts.count)）", symbol: "doc.text") { navigate(.drafts) }
                            .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 20))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    VStack { Divider() }.frame(maxWidth:.infinity)
                        .listRowInsets(EdgeInsets(top: 10, leading: 32, bottom: 10, trailing: 24))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(pinned) { chatRow($0) }
                ForEach(hasMore ? Array(recent.prefix(6)) : recent) { chatRow($0) }
                if hasMore {
                    Button("查看全部…") {
                        withAnimation(reduced ? nil : .snappy) { showAll = true }
                    }
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 24))
                }
                if items.isEmpty && (archived || !query.isEmpty) {
                    Text(query.isEmpty ? "暂无已归档对话" : "未找到匹配的对话")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 24))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollDismissesKeyboard(.interactively)

            footer
        }
        .tint(.primary)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .accessibilityAction(.escape) {
            if searchOpen { endSearch() }
            else if archived { archived = false }
            else { close() }
        }
        .alert(
            "重命名对话",
            isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )
        ) {
            TextField("标题", text: $title)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if var chat = renaming,
                   !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    chat.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    store.edit(chat)
                }
            }
            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.utf16.count > 180)
        }
        .confirmationDialog("整理这条对话的标题？", isPresented: Binding(
            get: { organizing != nil }, set: { if !$0 { organizing = nil } }
        ), titleVisibility: .visible, presenting: organizing) { chat in
            Button("整理标题") { titleRequest = chat.id }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("用「自定义」中的标题模型整理对话和近期生图，最多 50 项。只发送文字片段，会额外使用模型额度。保留手动命名。")
        }
        .task(id: titleRequest) {
            guard let id = titleRequest else { return }
            defer { if titleRequest == id { titleRequest = nil } }
            do {
                let status: TitleStatus = try await store.api.post("/titles", TitleRequest(action: "organize", id: id))
                guard !Task.isCancelled else { return }
                if status.pending > 0 {
                    store.error = "已提交整理任务，进度可在「自定义 → 整理标题」中查看。"
                } else if status.failed > 0 {
                    store.error = "整理失败，请在「自定义 → 整理标题」检查模型设置。"
                } else if status.completed == 0 {
                    store.error = "这条对话没有需要整理的标题。"
                }
            } catch {
                if !Task.isCancelled { store.error = TitleStatus.issue(error) }
            }
        }
        .confirmationDialog(
            "从 DotChat 删除这条对话？",
            isPresented: Binding(
                get: { deleting != nil },
                set: { if !$0 { deleting = nil } }
            ),
            titleVisibility: .visible,
            presenting: deleting
        ) { chat in
            Button("删除对话", role: .destructive) {
                store.delete(chat)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            if archived {
                Button("返回最近对话", systemImage: "chevron.backward") {
                    withAnimation(reduced ? nil : .snappy) { archived = false }
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
            }
            Text(archived ? "已归档" : "DotChat")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 12)

            if !archived {
                Menu {
                    Button("导入 Codex 对话", systemImage: "tray.and.arrow.down") {
                        show(.history)
                    }
                    if store.current.id != "dots" {
                        Button("项目", systemImage: "square.stack.3d.up") {
                            show(.projects)
                        }
                    }
                    Button(
                        "已归档",
                        systemImage: "archivebox"
                    ) {
                        withAnimation(reduced ? nil : .snappy) {
                            archived.toggle()
                            showAll = false
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("对话与项目管理")
            }
            Button {
                withAnimation(reduced ? nil : .snappy) {
                    searchOpen = true
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.headline.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("搜索对话")
        }
        .padding(.leading, 32)
        .padding(.trailing, 20)
        .padding(.vertical, 8)
    }

    private func endSearch() {
        searching = false
        query = ""
        results = []
        searchOpen = false
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索对话", text: $query)
                .focused($searching)
                .submitLabel(.search)
                .onAppear { searching = true }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button("清除", systemImage: "xmark.circle.fill") {
                    query = ""
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
            }
            Button("关闭", systemImage: "xmark") {
                withAnimation(reduced ? nil : .snappy) {
                    endSearch()
                }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .task(id: query) {
            guard !query.isEmpty else {
                results = []
                return
            }

            results = []
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, !store.api.token.isEmpty else { return }

            if query.utf16.count <= 150,
               let hits: [Chat] = try? await store.api.get("/search", query: ["q": query]),
               !Task.isCancelled {
                results = hits
            }
        }
    }

    @ViewBuilder private func localItems(_ chats:[Chat], title:String, symbol:String) -> some View {
        if !chats.isEmpty {
            Menu {
                ForEach(chats) { chat in
                    Button(chat.title.isEmpty ? "新对话" : chat.title) {
                        endSearch()
                        store.select(chat)
                        close()
                    }
                }
            } label: {
                actionLabel("\(title)（\(chats.count)）",symbol:symbol)
            }
            .listRowInsets(EdgeInsets(top:0,leading:32,bottom:0,trailing:20))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    private var quickActions: some View {
        Group {
            actionRow("图像", symbol: "photo.badge.plus") {
                endSearch()
                navigate(.images)
            }
            actionRow("定时任务", symbol: "clock") {
                navigate(.tasks)
            }
            actionRow("资料库", symbol: "books.vertical") {
                navigate(.library)
            }
            actionRow("自定义", symbol: "slider.horizontal.3") {
                navigate(.customize)
            }
            actionRow("探索", symbol: "square.grid.2x2") { navigate(.explore) }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func actionRow(
        _ title: String,
        symbol: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            actionLabel(title, symbol: symbol)
        }
        .buttonStyle(.plain)
    }

    private func actionLabel(_ title: String, symbol: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title)
                .font(.body)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func chatRow(_ chat: Chat) -> some View {
        Button {
            endSearch()
            store.select(chat)
            close()
        } label: {
            HStack(spacing: 10) {
                Text(chat.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if chat.pinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("已置顶")
                }
                activity(chat)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 32, bottom: 0, trailing: 24))
        .listRowBackground(
            chat.id == store.current.id
                ? Color.primary.opacity(0.08)
                : Color.clear
        )
        .contextMenu {
            Button(chat.pinned ? "取消置顶" : "置顶", systemImage: "pin") {
                var updated = chat
                updated.pinned.toggle()
                store.edit(updated)
            }
            Button("重命名", systemImage: "pencil") {
                title = chat.title
                renaming = chat
            }
            Button("整理标题", systemImage: "wand.and.stars") {
                organizing = chat
            }.disabled(chat.busy || titleRequest != nil || store.api.token.isEmpty)
            Button(chat.archived ? "取消归档" : "归档", systemImage: "archivebox") {
                var updated = chat
                updated.archived.toggle()
                store.edit(updated)
            }
            Button("删除", systemImage: "trash", role: .destructive) {
                deleting = chat
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            Button("删除", systemImage: "trash", role: .destructive) {
                deleting = chat
            }
            Button(chat.archived ? "取消归档" : "归档", systemImage: "archivebox") {
                var updated = chat
                updated.archived.toggle()
                store.edit(updated)
            }
        }
    }

    @ViewBuilder
    private func activity(_ chat: Chat) -> some View {
        if chat.status == "approval" {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
        } else if chat.busy {
            ProgressView()
                .controlSize(.small)
        } else if chat.status == "failed" || chat.status == "interrupted" {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                endSearch()
                archived = false
                store.newChat()
                close()
                store.requestedInput += 1
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "square.and.pencil")
                        .font(.headline.weight(.semibold))
                    Text("聊天")
                        .font(.headline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .tint(.blue)
            .accessibilityLabel("新建聊天")

            Spacer(minLength: 8)

            Button {
                endSearch()
                show(.settings)
            } label: {
                Image(systemName: "person.crop.circle.fill")
                    .font(.title2)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("个人设置")
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }
}

struct ImportList: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var items: [RemoteThread] = []
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List(items) { item in
                Button {
                    store.importThread(item)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).lineLimit(2)
                        Text(store.projects.first(where: { $0.id == item.projectId })?.name ?? item.projectId)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.primary)
            }
            .overlay {
                if loading {
                    ProgressView()
                } else if items.isEmpty {
                    ContentUnavailableView(
                        "暂无可导入的会话",
                        systemImage: "tray",
                        description: Text(failure ?? "仅显示已配置项目根目录中的非活动 Codex 会话。")
                    )
                }
            }
            .navigationTitle("导入 Codex 对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                do {
                    items = try await store.api.get("/history")
                } catch {
                    failure = error.localizedDescription
                }
                loading = false
            }
        }
    }
}
