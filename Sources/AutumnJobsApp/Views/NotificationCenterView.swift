import SwiftUI

private enum SmartAlertAction {
    case primary
    case completeTodo
    case postponeTodo(days: Int)
    case editTodo
    case followUpDone
    case postponeFollowUp(days: Int)
}

struct NotificationCenterView: View {
    @EnvironmentObject private var store: AppStore
    let onOpenApplication: (UUID) -> Void
    @State private var editingEvent: ProcessEvent?
    @State private var editingTodo: TodoItem?
    @State private var expandedGroups: Set<SmartAlertGroup> = [.urgent, .deadline]
    @State private var feedback: String?

    var body: some View {
        ScrollView {
            TimelineView(.periodic(from: Date(), by: 60)) { context in
                let alerts = SmartAlertService.items(store: store, now: context.date)
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        PageHeading(title: "需要你关注的事项", subtitle: "先处理临近的安排，再从容跟进其他机会。")
                        Spacer()
                        Text("\(alerts.filter(\.needsAttentionSoon).count) 项近期 · 共 \(alerts.count) 项")
                            .font(.headline)
                            .foregroundStyle(alerts.isEmpty ? Color.secondary : Color.orange)
                    }

                    if let feedback {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            Text(feedback)
                            Spacer()
                            Button { self.feedback = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain)
                                .accessibilityLabel("关闭操作提示")
                        }
                        .font(.subheadline)
                        .padding(14)
                        .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }

                    if alerts.isEmpty {
                        EmptyStateView(icon: "bell.and.waves.left.and.right", title: "目前没有提醒", message: "所有流程、日程和待办都处于正常状态。")
                    } else {
                        ForEach(SmartAlertGroup.allCases) { group in
                            let items = alerts.filter { $0.group == group }
                            if !items.isEmpty {
                                alertSection(group, items: items)
                            }
                        }
                    }
                }
                .padding(32)
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
            }
        }
        .background(AppTheme.canvas)
        .navigationTitle("提醒中心")
        .sheet(item: $editingEvent) { event in
            EventEditorView(applicationID: event.applicationID, event: event)
        }
        .sheet(item: $editingTodo) { todo in
            TodoEditorView(todo: todo)
        }
    }

    private func alertSection(_ group: SmartAlertGroup, items: [SmartAlertItem]) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedGroups.contains(group) },
            set: { expanded in
                if expanded { expandedGroups.insert(group) } else { expandedGroups.remove(group) }
            }
        )) {
            LazyVStack(spacing: 10) {
                ForEach(items) { alert in
                    SmartAlertCard(alert: alert) { action in
                        performAction(action, for: alert)
                    }
                }
            }
            .padding(.top, 12)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title).font(.headline)
                    Text(group.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(items.count) 项")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .padding(16)
        .background(AppTheme.inset, in: RoundedRectangle(cornerRadius: 14))
    }

    private func performAction(_ action: SmartAlertAction, for alert: SmartAlertItem) {
        switch action {
        case .completeTodo:
            if let id = alert.todoID {
                store.toggleTodo(id: id)
                Task { await ReminderService.refresh(store: store) }
            }
        case .postponeTodo(let days):
            if let id = alert.todoID {
                store.postponeTodo(id: id, byDays: days)
                Task { await ReminderService.refresh(store: store) }
            }
        case .editTodo:
            editingTodo = store.todos.first { $0.id == alert.todoID }
        case .followUpDone:
            guard let id = alert.applicationID else { return }
            store.touchApplication(id: id)
            showFollowUpFeedback(id: id, prefix: "已记录跟进")
        case .postponeFollowUp(let days):
            guard let id = alert.applicationID else { return }
            store.postponeApplicationFollowUp(id: id, byDays: days)
            showFollowUpFeedback(id: id, prefix: "已延期")
        case .primary:
            performPrimaryAction(alert)
        }
    }

    private func showFollowUpFeedback(id: UUID, prefix: String) {
        guard store.lastSaveError == nil, let application = store.application(id: id) else { return }
        let date = SmartAlertService.followUpDate(for: application, staleDays: store.settings.staleDays)
        let company = store.company(for: application)?.name ?? "该岗位"
        feedback = "\(company) · \(application.position)：\(prefix)，将在 \(AppFormatters.dateTime.string(from: date)) 再次提醒。"
    }

    private func performPrimaryAction(_ alert: SmartAlertItem) {
        switch alert.kind {
        case .overdueTodo:
            break
        case .staleApplication, .projectDeadline:
            guard let id = alert.applicationID, store.application(id: id) != nil else { return }
            onOpenApplication(id)
        case .upcomingEvent, .missingReview:
            editingEvent = store.events.first { $0.id == alert.eventID }
        }
    }
}

private struct SmartAlertCard: View {
    @EnvironmentObject private var store: AppStore
    let alert: SmartAlertItem
    let action: (SmartAlertAction) -> Void

    private var color: Color {
        switch alert.severity {
        case .critical: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }

    private var icon: String {
        switch alert.kind {
        case .overdueTodo: return "exclamationmark.circle.fill"
        case .upcomingEvent: return "calendar.badge.clock"
        case .staleApplication: return "arrow.clockwise.circle.fill"
        case .missingReview: return "square.and.pencil"
        case .projectDeadline: return "hourglass.bottomhalf.filled"
        }
    }

    private var actionTitle: String? {
        switch alert.kind {
        case .overdueTodo: return nil
        case .upcomingEvent: return "查看日程"
        case .staleApplication: return "去处理"
        case .missingReview: return "补充复盘"
        case .projectDeadline: return "查看投递"
        }
    }

    private var projectURL: URL? {
        guard let projectID = alert.projectID,
              let value = store.projects.first(where: { $0.id == projectID })?.url,
              !value.isEmpty else { return nil }
        return URL(string: value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(color)
                    .frame(width: 42, height: 42)
                    .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 5) {
                    Text(alert.title).font(.headline)
                    Text(alert.message).foregroundStyle(.secondary)
                    if let date = alert.date {
                        Text(AppFormatters.fullDate.string(from: date))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
            }
            HStack {
                Spacer()
                actions
            }
        }
        .padding(20)
        .appSurface(cornerRadius: 14)
    }

    @ViewBuilder
    private var actions: some View {
        if alert.kind == .overdueTodo {
            HStack(spacing: 7) {
                Button("完成") { action(.completeTodo) }
                    .buttonStyle(.borderedProminent)
                Menu("延期") {
                    Button("延期 1 天") { action(.postponeTodo(days: 1)) }
                    Button("延期 3 天") { action(.postponeTodo(days: 3)) }
                    Button("延期 1 周") { action(.postponeTodo(days: 7)) }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button("编辑") { action(.editTodo) }
                    .buttonStyle(.bordered)
            }
        } else if alert.kind == .staleApplication {
            HStack(spacing: 8) {
                Button("查看岗位") { action(.primary) }
                    .buttonStyle(.bordered)
                Menu("稍后提醒") {
                    Button("1 天后提醒") { action(.postponeFollowUp(days: 1)) }
                    Button("3 天后提醒") { action(.postponeFollowUp(days: 3)) }
                    Button("1 周后提醒") { action(.postponeFollowUp(days: 7)) }
                }
                .fixedSize()
                Button("已跟进") { action(.followUpDone) }
                    .buttonStyle(.borderedProminent)
                    .help("记录本次跟进，\(store.settings.staleDays) 天后再次提醒")
            }
        } else {
            HStack(spacing: 7) {
                if let actionTitle {
                    Button(actionTitle) { action(.primary) }
                        .buttonStyle(.bordered)
                }
                if let projectURL {
                    Link("打开招聘页", destination: projectURL)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
