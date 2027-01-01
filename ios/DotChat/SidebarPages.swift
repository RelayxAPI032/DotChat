import SwiftUI

enum SidebarPage: String, Identifiable, CaseIterable {
    case images = "Images", tasks = "Tasks", library = "Library"
    case customize = "Customize", explore = "Explore", drafts = "Drafts"
    var id: Self { self }
}

struct SidebarMenuButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(Color(uiColor: .label)).frame(width: 18, height: 2)
                Capsule().fill(Color(uiColor: .label)).frame(width: 11, height: 2)
            }
            .frame(width: 24, height: 24)
        }
        .accessibilityLabel("打开侧边栏")
    }
}

struct SavedDraftsView: View {
    let store: Store
    let menu, resume: () -> Void
    @State private var query = ""
    @State private var deleting: Composition?

    private var matches: [Chat] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.savedDrafts.filter { chat in
            if term.isEmpty || chat.title.localizedCaseInsensitiveContains(term) { return true }
            guard let draft = store.savedDraft(chat.id) else { return false }
            return Store.displayPrompt(draft.text).localizedCaseInsensitiveContains(term)
                || draft.attachments.contains { $0.name.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        let chats = matches
        NavigationStack {
            List(chats) { chat in
                if let draft = store.savedDraft(chat.id) {
                    Button {
                        guard let item = store.savedDraft(chat.id) else { return }
                        store.select(item.chat)
                        resume()
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(chat.title).font(.headline).lineLimit(2)
                            if chat.updated > 0 && !draft.text.isEmpty {
                                Text(Store.displayPrompt(draft.text)).lineLimit(2).foregroundStyle(.secondary)
                            }
                            HStack {
                                if !draft.attachments.isEmpty {
                                    Label("\(draft.attachments.count) 个附件", systemImage: "paperclip")
                                }
                                Text(draft.modified, format: .relative(presentation: .numeric))
                            }.font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("删除草稿", systemImage: "trash", role: .destructive) { deleting = draft }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if chats.isEmpty {
                    if query.isEmpty { ContentUnavailableView("暂无草稿", systemImage: "doc.text") }
                    else { ContentUnavailableView.search(text: query) }
                }
            }
            .searchable(text: $query, prompt: "搜索草稿或附件")
            .navigationTitle("本机草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { SidebarMenuButton(action: menu) } }
            .confirmationDialog("删除这份草稿及其本机附件？", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), titleVisibility: .visible, presenting: deleting) { draft in
                Button("删除草稿", role: .destructive) { store.discardSavedDraft(draft) }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("对话和已发送的消息会保留。") }
        }
    }
}
