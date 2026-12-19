import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var router: WorkspaceRouter
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = Date()
            let week = store.weekPreview(now: now)
            let todos = store.todoPreview()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("秋招助手").font(.headline)
                    Spacer()
                    Text(now, format: .dateTime.month().day().weekday(.wide)).foregroundStyle(.secondary)
                    Button { open(.search) } label: { Image(systemName: "magnifyingglass") }
                        .help("全局搜索")
                }
                Divider()
                Button("未来 7 天 · \(week.count) 项") { open(.week) }
                    .font(.subheadline.weight(.semibold))
                if week.items.isEmpty { Text("未来一周暂无安排").foregroundStyle(.secondary) }
                ForEach(week.items.prefix(3)) { item in
                    HStack {
                        Button {
                            switch item {
                            case .event(let event): open(.event(event.id))
                            case .deadline(let deadline): open(.application(deadline.applicationID))
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                let job = store.application(id: item.applicationID)
                                Text("\(job.flatMap { store.company(for: $0)?.name } ?? "") · \(item.title)")
                                    .lineLimit(1)
                                Text(AppFormatters.dateTime.string(from: item.date))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        if case .event(let event) = item, !event.meetingURL.isEmpty,
                           let url = URL(string: event.meetingURL) {
                            Link("加入会议", destination: url).buttonStyle(.bordered)
                        }
                    }
                }
                Divider()
                Button("未完成待办 · \(todos.count) 项") { open(.section(.todos)) }
                    .font(.subheadline.weight(.semibold))
                if todos.items.isEmpty { Text("暂无待办").foregroundStyle(.secondary) }
                ForEach(todos.items.prefix(4)) { todo in
                    HStack {
                        Button {
                            guard store.todos.contains(where: { $0.id == todo.id && !$0.isCompleted }) else { return }
                            store.toggleTodo(id: todo.id)
                            Task { await ReminderService.refresh(store: store) }
                        } label: {
                            Image(systemName: "circle").foregroundStyle(todo.priority.color)
                        }.accessibilityLabel("完成\(todo.title)")
                        Button(todo.title) { open(.todo(todo.id)) }.lineLimit(1)
                        Spacer()
                        if let due = todo.dueAt {
                            Text(due, format: .dateTime.month().day().hour().minute())
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(due < now ? .red : .secondary)
                        }
                    }
                }
                if let error = store.lastSaveError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
                Divider()
                HStack {
                    Button("新建投递") { open(.newApplication) }
                    Button("新建待办") { open(.newTodo) }
                    Spacer()
                    Button("打开主窗口") { open(nil) }
                }.buttonStyle(.bordered)
                Button("退出秋招助手") { NSApp.terminate(nil) }.foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(18).frame(width: 336)
        }
    }

    private func open(_ action: WorkspaceAction?) {
        router.pending = action
        openWindow(id: AutumnJobs.mainWindowID)
        NSApp.activate()
    }
}
