import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case dashboard = "概览"
    case applications = "投递记录"
    case board = "流程看板"
    case schedule = "日程与面试"
    case todos = "待办事项"
    case notifications = "提醒中心"
    case mailRecognition = "邮件中心"
    case resumes = "简历版本"
    case analytics = "数据分析"
    case trash = "回收站"
    case settings = "设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .applications: return "tray.full"
        case .board: return "rectangle.3.group"
        case .schedule: return "calendar"
        case .todos: return "checklist"
        case .notifications: return "bell.badge"
        case .mailRecognition: return "envelope.open"
        case .resumes: return "doc.text"
        case .analytics: return "chart.xyaxis.line"
        case .trash: return "trash"
        case .settings: return "gearshape"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var mailInbox: MailInboxStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let summary: WorkspaceSummary
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var selection: AppSection? = .dashboard
    @State private var applicationListState = ApplicationListState()
    @State private var scheduleScope: ScheduleScope = .upcoming
    @EnvironmentObject private var router: WorkspaceRouter
    @State private var showingSearch = false
    @State private var searchSelection: WorkspaceAction?
    @State private var editor: WorkspaceAction?

    private func badgeCount(for section: AppSection) -> Int {
        switch section {
        case .notifications: return summary.urgentCount
        case .mailRecognition: return mailInbox.pendingMessages.count
        default: return 0
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            VStack(spacing: 0) {
                sidebarBrand
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        sidebarGroup("工作台", sections: [.dashboard, .applications, .board])
                        sidebarGroup("日常安排", sections: [.schedule, .todos, .notifications, .mailRecognition])
                        sidebarGroup("资料与洞察", sections: [.resumes, .analytics, .trash])
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }

                sidebarSummary
                sidebarButton(.settings)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 14)
            }
            // Recreate the custom sidebar after the native collapse animation.
            .id(columnVisibility == .detailOnly)
            .navigationTitle("秋招助手")
            .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 280)
        } detail: {
            detailView
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Clip scrolling content at the safe area; only the background
            // should extend behind the transparent window toolbar.
            .clipped()
            .background(AppTheme.canvas)
            // Navigation can replace hundreds of rows and native toolbar items.
            // Animate the sidebar highlight, not the entire destination layout.
            .transaction { $0.animation = nil }
        }
        .tint(.blue)
        // Let the split columns paint through the title bar so its background
        // does not introduce a second, slightly offset sidebar edge.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .sheet(isPresented: $showingSearch, onDismiss: {
            if let action = searchSelection {
                searchSelection = nil
                perform(action)
            }
        }) {
            QuickSearchView { action in
                searchSelection = action
                showingSearch = false
            }
        }
        .sheet(item: $editor) { action in
            switch action {
            case .newApplication: ApplicationEditorView()
            case .newTodo: TodoEditorView()
            case .event(let id):
                if let event = store.events.first(where: { $0.id == id }) {
                    EventEditorView(applicationID: event.applicationID, event: event)
                }
            case .todo(let id):
                if let todo = store.todos.first(where: { $0.id == id }) { TodoEditorView(todo: todo) }
            default: EmptyView()
            }
        }
        .onChange(of: router.pending, initial: true) { _, action in
            guard let action else { return }
            router.pending = nil
            if showingSearch {
                searchSelection = action
                showingSearch = false
            } else {
                perform(action)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newApplication)) { _ in
            editor = .newApplication
        }
        .alert("数据保存异常", isPresented: Binding(
            get: { store.lastSaveError != nil },
            set: { if !$0 { store.lastSaveError = nil } }
        )) {
            Button("好") { store.lastSaveError = nil }
        } message: {
            Text(store.lastSaveError ?? "")
        }
        .alert("通知调度异常", isPresented: Binding(
            get: { store.lastNotificationError != nil },
            set: { if !$0 { store.lastNotificationError = nil } }
        )) {
            Button("好") { store.lastNotificationError = nil }
        } message: {
            Text(store.lastNotificationError ?? "")
        }
    }

    private func perform(_ action: WorkspaceAction) {
        switch action {
        case .search: showingSearch = true
        case .application(let id):
            openApplication(id)
        case .week:
            scheduleScope = .week
            selection = .schedule
        case .section(let section):
            if section == .schedule { scheduleScope = .upcoming }
            selection = section
        case .newApplication, .newTodo, .event, .todo:
            editor = action
        }
    }

    private var sidebarBrand: some View {
        HStack(spacing: 11) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 40, height: 40)
                .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text("秋招助手")
                    .font(.system(size: 16, weight: .semibold))
                Text("让每一步，更从容")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { showingSearch = true } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.plain)
            .help("全局搜索 ⌘K")
            .accessibilityLabel("全局搜索")
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 28)
    }

    private func sidebarGroup(_ title: String, sections: [AppSection]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 2)
            ForEach(sections) { section in
                sidebarButton(section)
            }
        }
    }

    private func sidebarButton(_ section: AppSection) -> some View {
        Button {
            selection = section
        } label: {
            SidebarRow(section: section, isSelected: selection == section, alertCount: badgeCount(for: section))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityValue(selection == section ? "已选择" : "")
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection ?? .dashboard {
        case .dashboard: DashboardView(
            summary: summary,
            selection: $selection,
            onOpenApplications: openApplications,
            onOpenApplication: openApplication,
            onOpenSchedule: { scope in
                scheduleScope = scope
                selection = .schedule
            }
        )
        case .applications: ApplicationsView(state: $applicationListState, now: summary.now)
        case .board: KanbanView(now: summary.now)
        case .schedule: ScheduleView(scope: $scheduleScope, now: summary.now, onOpenApplication: openApplication)
        case .todos: TodosView()
        case .notifications: NotificationCenterView(summary: summary, onOpenApplication: openApplication)
        case .mailRecognition:
            MailCenterView {
                withAnimation(reduceMotion ? nil : AppMotion.standard) {
                    selection = .dashboard
                }
            }
        case .resumes: ResumeVersionsView()
        case .analytics: AnalyticsView(summary: summary)
        case .trash: TrashView(onOpenApplication: openApplication)
        case .settings: SettingsView()
        }
    }

    private func openApplications(_ filter: ApplicationStageFilter) {
        applicationListState.show(filter)
        selection = .applications
    }

    private func openApplication(_ id: UUID) {
        guard let application = store.application(id: id) else { return }
        applicationListState.reveal(application, in: store)
        selection = .applications
    }

    private var sidebarSummary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                openApplications(.active)
            } label: {
                HStack {
                    Label("进行中", systemImage: "circle.lefthalf.filled")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(summary.activeCount)")
                        .fontWeight(.semibold)
                        .contentTransition(.numericText())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看进行中的机会")
            Button {
                selection = .todos
            } label: {
                HStack {
                    Label("未完成待办", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(summary.openTodoCount)")
                        .fontWeight(.semibold)
                        .contentTransition(.numericText())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看未完成待办")
        }
        .font(.caption)
        .padding(14)
        .background(AppTheme.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .animation(reduceMotion ? nil : AppMotion.standard, value: summary.activeCount)
        .animation(reduceMotion ? nil : AppMotion.standard, value: summary.openTodoCount)
    }
}

private struct SidebarRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let section: AppSection
    let isSelected: Bool
    let alertCount: Int
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: section.icon)
                .symbolVariant(isSelected ? .fill : .none)
                .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .frame(width: 20)

            Text(section.rawValue)
                .font(.system(size: 13))
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Color.white : Color.primary)

            Spacer(minLength: 8)

            if alertCount > 0 {
                Text("\(alertCount)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        isSelected ? Color.white.opacity(0.2) : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : AppMotion.standard, value: alertCount)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(rowBackground)
        }
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : AppMotion.quick, value: isHovered)
        .animation(reduceMotion ? nil : AppMotion.standard, value: isSelected)
    }

    private var rowBackground: Color {
        if isSelected { return .blue }
        if isHovered { return Color.primary.opacity(0.055) }
        return .clear
    }
}
