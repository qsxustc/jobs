import SwiftUI

enum WorkspaceAction: Hashable, Identifiable {
    case search, newApplication, newTodo, week
    case section(AppSection)
    case application(UUID), event(UUID), todo(UUID)
    var id: Self { self }
}

/// An action can be requested from the menu bar before the main scene exists.
@MainActor
final class WorkspaceRouter: ObservableObject {
    @Published var pending: WorkspaceAction?
}

struct SearchResult: Identifiable {
    let id: WorkspaceAction
    let title: String
    let detail: String
    let icon: String

    @MainActor
    static func results(for text: String, in store: AppStore) -> [SearchResult] {
        let search = ApplicationSearch(text, store: store)
        var results: [SearchResult] = []
        func name(_ item: JobApplication) -> String {
            "\(store.company(for: item)?.name ?? "未知公司") · \(item.position)"
        }
        if !search.query.isEmpty {
            for item in store.applications where !item.isArchived && search.matches(item) {
                results.append(SearchResult(id: .application(item.id), title: name(item),
                                            detail: store.effectiveStatusName(for: item), icon: "briefcase"))
                if results.count == 12 { break }
            }
            let eventLimit = results.count + 10
            for event in store.events {
                guard let item = store.application(id: event.applicationID), !item.isArchived,
                      search.matches(title: event.title, application: item) else { continue }
                results.append(SearchResult(id: .event(event.id), title: "\(event.title) · \(name(item))",
                                            detail: AppFormatters.dateTime.string(from: event.startsAt), icon: "calendar"))
                if results.count == eventLimit { break }
            }
            let todoLimit = results.count + 10
            for todo in store.todos {
                let item = store.application(id: todo.applicationID)
                guard item?.isArchived != true, search.matches(title: todo.title, application: item) else { continue }
                results.append(SearchResult(id: .todo(todo.id), title: todo.title,
                                            detail: item.map(name) ?? "待办事项",
                                            icon: todo.isCompleted ? "checkmark.circle" : "circle"))
                if results.count == todoLimit { break }
            }
        }
        let commands = [
            SearchResult(id: .newApplication, title: "新建投递", detail: "⌘ N", icon: "plus.square"),
            SearchResult(id: .newTodo, title: "新建待办", detail: "快捷操作", icon: "checkmark.circle.badge.plus")
        ] + AppSection.allCases.map {
            SearchResult(id: .section($0), title: $0.rawValue, detail: "前往", icon: $0.icon)
        }
        results += commands.filter { search.query.isEmpty || $0.title.localizedCaseInsensitiveContains(search.query) }
        return results
    }
}

struct QuickSearchView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var selection = 0
    @FocusState private var focused: Bool
    let choose: (WorkspaceAction) -> Void

    var body: some View {
        let results = SearchResult.results(for: text, in: store)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索公司、岗位、日程、待办或操作", text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit {
                        if results.indices.contains(selection) { choose(results[selection].id) }
                    }
                    .onKeyPress(.downArrow) {
                        selection = min(selection + 1, max(0, results.count - 1))
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        selection = max(0, selection - 1)
                        return .handled
                    }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain).font(.body).foregroundStyle(.secondary)
            }
            .font(.title3)
            .padding(20)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    if results.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "没有找到匹配项", message: "试试公司、岗位或其他关键词。")
                    }
                    VStack(spacing: 3) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            Button { choose(item.id) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: item.icon).frame(width: 22)
                                    Text(item.title).lineLimit(1)
                                    Spacer()
                                    Text(item.detail).font(.caption).lineLimit(1).opacity(0.8)
                                }
                                .padding(11)
                                .foregroundStyle(index == selection ? Color.white : Color.primary)
                                .background(index == selection ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }.padding(10)
                }
                .onChange(of: text) { _, _ in
                    selection = 0
                    if let first = results.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .onChange(of: selection) { _, index in
                    if results.indices.contains(index) { proxy.scrollTo(results[index].id) }
                }
            }
            Divider()
            Text("↑ ↓ 选择     ↩ 打开     esc 关闭")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(12)
        }
        .frame(width: 580, height: 440)
        .onAppear { focused = true }
    }
}
