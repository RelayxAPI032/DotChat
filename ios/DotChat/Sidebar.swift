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

    @State private var expanded = false
    @State private var searchOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                if searchOpen {
                    TextField("搜索对话",text:$query)
                        .focused($searching)
                        .submitLabel(.search)
                        .onAppear { searching = true }
                } else {
                    Text(archived ? "已归档" : "DotChat").font(.title2.bold())
                }
                Spacer()
                Button {
                    withAnimation(reduced ? nil : .snappy) {
                        searchOpen.toggle()
                        if !searchOpen { query = "";searching = false }
                    }
                } label: {
                    Image(systemName:searchOpen ? "xmark" : "magnifyingglass")
                        .font(.title3.weight(.medium))
                        .frame(minWidth:28,minHeight:28)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(searchOpen ? "关闭搜索" : "搜索")
            }
            .padding(.leading,30).padding(.trailing,24).frame(minHeight:54)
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
                    Group {
                        link("服务器文件","folder"){ show(.files) }
                        link("定时任务","clock"){ show(.dots) }
                        link("项目","books.vertical"){ show(.projects) }
                        link("导入对话","tray.and.arrow.down"){ show(.history) }
                        link("已归档","archivebox"){ archived = true }
                    }
                    .listRowInsets(EdgeInsets(top:0,leading:32,bottom:0,trailing:26))
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    VStack { Divider() }.frame(maxWidth:.infinity)
                        .listRowInsets(EdgeInsets(top:0,leading:32,bottom:0,trailing:32))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                } else if archived {
                    Button("返回对话",systemImage:"chevron.left"){ archived = false }
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
                let chats = rows
                let sorted = chats.filter(\.pinned) + chats.filter { !$0.pinned }
                group(expanded || !query.isEmpty || archived ? sorted : Array(sorted.prefix(6)))
                if !expanded && query.isEmpty && !archived && sorted.count > 6 {
                    Button("查看全部…"){ withAnimation(reduced ? nil : .smooth){ expanded = true } }
                        .foregroundStyle(.secondary).listRowSeparator(.hidden).listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top:0,leading:32,bottom:0,trailing:24))
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight,48)
            .scrollDismissesKeyboard(.interactively)
            HStack {
                Button { store.newChat(); close() } label: {
                    Label("聊天",systemImage:"square.and.pencil").font(.headline)
                        .padding(.horizontal,8).frame(minHeight:33)
                }.buttonStyle(.glassProminent).tint(.blue)
                Spacer()
                Button { show(.settings) } label: {
                    Image(systemName:"person.crop.circle.fill").font(.title).foregroundStyle(.orange)
                }.buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel("个人设置")
            }.padding(.horizontal,28).padding(.bottom,8)
        }
        .tint(.primary)
        .background(Color(uiColor:.systemBackground).ignoresSafeArea())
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

    private func link(_ title:String,_ symbol:String,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:14) {
                Image(systemName:symbol).font(.title3.weight(.medium)).frame(width:22)
                Text(title).font(.body.weight(.medium))
            }.frame(maxWidth:.infinity,minHeight:48,alignment:.leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func activity(_ c:Chat) -> some View {
        if c.status == "approval" { Image(systemName:"hand.raised.fill").foregroundStyle(.orange) }
        else if c.busy { ProgressView().controlSize(.small) }
        else if c.status == "failed" || c.status == "interrupted" { Image(systemName:"exclamationmark.circle").foregroundStyle(.secondary) }
    }

    @ViewBuilder private func group(_ list:[Chat]) -> some View {
        if !list.isEmpty {
            Group {
                ForEach(list) { c in
                    Button { searching = false; store.select(c); close() } label: {
                        HStack {
                            if c.pinned { Image(systemName:"pin.fill").font(.caption).foregroundStyle(.secondary) }
                            Text(c.title).lineLimit(1)
                            Spacer()
                            activity(c)
                        }.foregroundStyle(.primary)
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top:0,leading:32,bottom:0,trailing:24))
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
