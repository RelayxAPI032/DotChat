import SwiftUI

struct Sidebar: View {
    let store: Store
    let close: () -> Void
    let show: (Panel) -> Void
    @State private var query = ""
    @State private var results: [Chat] = []
    @State private var archived = false
    @State private var renaming: Chat?
    @State private var deleting: Chat?
    @State private var title = ""
    @FocusState private var searching: Bool

    private var rows: [Chat] {
        let source = query.isEmpty ? store.chats : results
        return source.filter { $0.id != "dots" && $0.archived == archived }
            .sorted { $0.updated > $1.updated }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索对话",text:$query).focused($searching).submitLabel(.search)
                if !query.isEmpty { Button("清除",systemImage:"xmark.circle.fill"){ query = "" }.labelStyle(.iconOnly) }
            }
            .padding(.horizontal,14).frame(minHeight:44)
            .background(.quaternary,in:.capsule).padding(14)
            .task(id:query) {
                guard !query.isEmpty else { return }
                results = store.chats.filter { $0.title.localizedCaseInsensitiveContains(query) }
                try? await Task.sleep(for:.milliseconds(250))
                if !Task.isCancelled, store.online, let hits:[Chat] = try? await store.api.get("/search",query:["q":query]), !Task.isCancelled {
                    results = hits
                }
            }
            List {
                if query.isEmpty && !archived {
                    Button("新对话",systemImage:"square.and.pencil"){ store.newChat(); close() }
                    Button {
                        if let dots = store.chats.first(where:{$0.id == "dots"}) { store.select(dots); close() }
                        else { show(.pair) }
                    } label: {
                        HStack {
                            Label("Dots",systemImage:"circle.hexagongrid.fill")
                            Spacer()
                            if let c = store.chats.first(where:{$0.id == "dots"}) { activity(c) }
                        }
                    }
                    Button("服务器文件",systemImage:"folder"){ show(.files) }
                    Button("项目",systemImage:"square.stack.3d.up"){ show(.projects) }
                    Button("导入 Codex 对话",systemImage:"tray.and.arrow.down"){ show(.history) }
                }
                let chats = rows
                if !archived { group("置顶",chats.filter(\.pinned)) }
                let others = chats.filter { archived || !$0.pinned }
                group(archived ? "已归档" : query.isEmpty ? "最近对话" : "搜索结果",others)
                Button(archived ? "返回最近对话" : "已归档",systemImage:archived ? "chevron.backward" : "archivebox") {
                    archived.toggle()
                }.foregroundStyle(.secondary)
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight,48)
            .listRowSeparator(.hidden)
            .scrollDismissesKeyboard(.interactively)
            Divider()
            Button {
                show(.settings)
            } label: {
                HStack(spacing:12) {
                    Image(systemName:"person.crop.circle.fill").font(.title)
                    Text("设置").fontWeight(.medium)
                    Spacer()
                    Image(systemName:"ellipsis")
                }.padding()
            }
        }
        .tint(.primary)
        .background(Color(uiColor:.secondarySystemBackground).ignoresSafeArea())
        .alert("重命名对话",isPresented:Binding(get:{renaming != nil},set:{if !$0 {renaming = nil}})) {
            TextField("标题",text:$title)
            Button("取消",role:.cancel){}
            Button("保存"){
                if var c = renaming, !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    c.title = title; store.edit(c)
                }
            }
        }
        .confirmationDialog("从 DotChat 删除这条对话？", isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting = nil}}), titleVisibility:.visible, presenting:deleting) { c in
            Button("删除对话",role:.destructive) { store.delete(c) }
        }
    }

    @ViewBuilder private func activity(_ c:Chat) -> some View {
        if c.status == "approval" { Image(systemName:"hand.raised.fill").foregroundStyle(.orange) }
        else if c.busy { ProgressView().controlSize(.small) }
        else if c.status == "failed" || c.status == "interrupted" { Image(systemName:"exclamationmark.circle").foregroundStyle(.secondary) }
    }

    @ViewBuilder private func group(_ name:String,_ list:[Chat]) -> some View {
        if !list.isEmpty {
            Section(name) {
                ForEach(list) { c in
                    Button { searching = false; store.select(c); close() } label: {
                        HStack {
                            Text(c.title).lineLimit(1)
                            Spacer()
                            activity(c)
                        }.foregroundStyle(.primary)
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(c.id == store.current.id ? Color.primary.opacity(0.08) : Color.clear)
                    .contextMenu {
                        Button(c.pinned ? "取消置顶" : "置顶",systemImage:"pin") { var v=c;v.pinned.toggle();store.edit(v) }
                        Button("重命名",systemImage:"pencil") { title=c.title;renaming=c }
                        Button(c.archived ? "取消归档" : "归档",systemImage:"archivebox") { var v=c;v.archived.toggle();store.edit(v) }
                        Button("删除",systemImage:"trash",role:.destructive) { deleting=c }
                    }
                    .swipeActions(allowsFullSwipe:false) {
                        Button("删除",systemImage:"trash",role:.destructive) { deleting=c }
                        Button(c.archived ? "取消归档" : "归档",systemImage:"archivebox") { var v=c;v.archived.toggle();store.edit(v) }
                    }
                }
            }
        }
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
                    VStack(alignment:.leading,spacing:4) {
                        Text(item.title).lineLimit(2)
                        Text(store.projects.first(where:{$0.id == item.projectId})?.name ?? item.projectId)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.tint(.primary)
            }
            .overlay {
                if loading { ProgressView() }
                else if items.isEmpty {
                    ContentUnavailableView("暂无可导入的会话",systemImage:"tray",description:Text(failure ?? "仅显示已配置项目根目录中的非活动 Codex 会话。"))
                }
            }
            .navigationTitle("导入 Codex 对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction){ Button("取消"){dismiss()} } }
            .task {
                do { items = try await store.api.get("/history") }
                catch { failure = error.localizedDescription }
                loading = false
            }
        }
    }
}
