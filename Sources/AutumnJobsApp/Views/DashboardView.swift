import SwiftUI
import Charts

private struct DashboardStageCount: Identifiable {
    let id: String
    let name: String
    let count: Int
    let color: Color
}

struct DashboardView: View {
    @EnvironmentObject private var store: AppStore
    let summary: WorkspaceSummary
    @Binding var selection: AppSection?
    let onOpenApplications: (ApplicationStageFilter) -> Void
    let onOpenApplication: (UUID) -> Void
    let onOpenSchedule: (ScheduleScope) -> Void
    @State private var editingEvent: ProcessEvent?
    @State private var editingTodo: TodoItem?
    @State private var showingNewTodo = false

    var body: some View {
        let week = store.weekPreview(now: summary.now)
        let stale = summary.alerts.lazy.filter { $0.kind == .staleApplication }.prefix(5)
            .compactMap { store.application(id: $0.applicationID) }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                metrics(weekCount: week.count)
                HStack(alignment: .top, spacing: 18) {
                    scheduleCard(week.items)
                    todosCard(summary.todos.items)
                }
                HStack(alignment: .top, spacing: 18) {
                    funnelCard
                    staleCard(Array(stale))
                }
            }
            .padding(32)
            .frame(maxWidth: AppTheme.contentWidth)
            .frame(maxWidth: .infinity)
        }
        .background(AppTheme.canvas)
        .navigationTitle("概览")
        .toolbar {
            ToolbarItemGroup {
                Button {
                    showingNewTodo = true
                } label: {
                    Label("新建待办", systemImage: "checkmark.circle.badge.plus")
                }
                Button {
                    NotificationCenter.default.post(name: .newApplication, object: nil)
                } label: {
                    Label("新建投递", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .sheet(item: $editingEvent) { event in
            EventEditorView(applicationID: event.applicationID, event: event)
        }
        .sheet(item: $editingTodo) { todo in
            TodoEditorView(todo: todo)
        }
        .sheet(isPresented: $showingNewTodo) {
            TodoEditorView()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text(summary.now, format: .dateTime.month().day().weekday(.wide))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(greeting)
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                Text("把每一次投递都变成看得见的进展。")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                selection = .notifications
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bell")
                        .foregroundStyle(.blue)
                    Text(reminderSummary)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .appSurface(cornerRadius: 12)
                .contentShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(ResponsivePlainButtonStyle())
            .help("查看智能提醒")
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func metrics(weekCount: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 14) {
            metricButton(title: "收集的岗位", value: summary.categoryCounts.values.reduce(0, +), subtitle: "查看全部岗位记录", icon: "paperplane.fill", color: .blue) {
                onOpenApplications(.all)
            }
            metricButton(title: "面试中", value: summary.categoryCounts[.interview, default: 0], subtitle: "查看正在面试的岗位", icon: "person.2.fill", color: .purple) {
                onOpenApplications(.category(.interview))
            }
            metricButton(title: "Offer", value: summary.categoryCounts[.offer, default: 0], subtitle: "查看获得的 Offer", icon: "trophy.fill", color: .green) {
                onOpenApplications(.category(.offer))
            }
            metricButton(title: "未来日程", value: weekCount, subtitle: "查看未来 7 天安排", icon: "calendar.badge.clock", color: .orange) {
                onOpenSchedule(.week)
            }
        }
    }

    private var reminderSummary: String {
        let alerts = summary.alerts
        let urgentCount = summary.urgentCount
        if urgentCount > 0 { return "\(urgentCount) 项近期提醒" }
        return alerts.isEmpty ? "暂无提醒" : "\(alerts.count) 项常规提醒"
    }

    private func metricButton(title: String, value: Int, subtitle: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MetricCard(title: title, value: "\(value)", subtitle: subtitle, icon: icon, color: color)
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(ResponsivePlainButtonStyle())
        .interactiveCard()
        .help(subtitle)
    }

    private func scheduleCard(_ nearbyEvents: [ScheduleEntry]) -> some View {
        SectionCard("近期日程", subtitle: "未来七天的笔试、面试、沟通和截止事项") {
            if nearbyEvents.isEmpty {
                EmptyStateView(icon: "calendar", title: "近期没有安排", message: "在投递详情中添加面试或笔试。")
            } else {
                VStack(spacing: 0) {
                    ForEach(nearbyEvents) { entry in
                        switch entry {
                        case .deadline(let deadline):
                            DeadlineRow(deadline: deadline) { onOpenApplication(deadline.applicationID) }
                        case .event(let event):
                            HStack(spacing: 8) {
                                Button { editingEvent = event } label: {
                                    EventCompactRow(event: event)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(ResponsivePlainButtonStyle())
                                .help("查看或编辑这项日程")
                                if !event.meetingURL.isEmpty, let url = URL(string: event.meetingURL) {
                                    Link(destination: url) { Image(systemName: "video.fill") }
                                        .buttonStyle(.bordered)
                                        .help("加入会议")
                                        .accessibilityLabel("加入会议")
                                }
                            }
                        }
                        if entry.id != nearbyEvents.last?.id { Divider() }
                    }
                }
                Button("查看全部日程") { onOpenSchedule(.upcoming) }
                    .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func todosCard(_ openTodos: [TodoItem]) -> some View {
        SectionCard("待办事项", subtitle: "先完成最重要的准备") {
            if openTodos.isEmpty {
                EmptyStateView(icon: "checkmark.circle", title: "待办已清空", message: "今天的准备工作都完成了。")
            } else {
                VStack(spacing: 4) {
                    ForEach(openTodos) { todo in
                        HStack {
                            TodoCompactRow(todo: todo)
                            Button { editingTodo = todo } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless)
                                .help("编辑待办")
                                .accessibilityLabel("编辑待办")
                        }
                    }
                }
                Button("查看全部待办") { selection = .todos }
                    .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var funnelCard: some View {
        let values = ApplicationAnalysisCategory.allCases.compactMap { category -> DashboardStageCount? in
            let count = summary.categoryCounts[category, default: 0]
            return count > 0 ? DashboardStageCount(
                id: category.id,
                name: category.rawValue,
                count: count,
                color: category.color
            ) : nil
        }
        return SectionCard("当前流程分布", subtitle: "按统一分析分类统计当前机会") {
            if values.isEmpty {
                EmptyStateView(icon: "chart.bar", title: "暂无数据", message: "新增投递后会自动生成分布。")
            } else {
                Chart(values) { item in
                    BarMark(
                        x: .value("数量", item.count),
                        y: .value("状态", item.name)
                    )
                    .foregroundStyle(item.color.opacity(0.8))
                    .cornerRadius(5)
                    .annotation(position: .trailing) {
                        Text("\(item.count)").font(.caption)
                    }
                }
                .chartXAxis(.hidden)
                .frame(height: 180)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func staleCard(_ staleApplications: [JobApplication]) -> some View {
        SectionCard("需要跟进", subtitle: "已到提醒时间的流程，点击查看岗位详情") {
            if staleApplications.isEmpty {
                EmptyStateView(icon: "sparkles", title: "没有积压", message: "所有进行中的流程都在近期更新过。")
            } else {
                VStack(spacing: 0) {
                    ForEach(staleApplications) { application in
                        Button {
                            onOpenApplication(application.id)
                        } label: {
                            HStack(spacing: 10) {
                                CompanyAvatar(name: store.company(for: application)?.name ?? "?", size: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.company(for: application)?.name ?? "未知公司")
                                        .fontWeight(.medium)
                                    Text(application.position)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(AppFormatters.relative.localizedString(for: application.updatedAt, relativeTo: summary.now))
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button("查看全部跟进提醒") { selection = .notifications }
                    .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: summary.now)
        if hour < 6 { return "夜深了，注意休息" }
        if hour < 12 { return "早上好" }
        if hour < 18 { return "下午好" }
        return "晚上好"
    }
}

struct EventCompactRow: View {
    @EnvironmentObject private var store: AppStore
    let event: ProcessEvent

    var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 1) {
                Text(event.startsAt, format: .dateTime.month(.abbreviated))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.blue)
                Text(event.startsAt, format: .dateTime.day())
                    .font(.system(size: 20, weight: .medium))
            }
            .frame(width: 44, height: 48)
            .background(AppTheme.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(event.title).fontWeight(.semibold)
                if let application = store.application(id: event.applicationID) {
                    Text("\(store.company(for: application)?.name ?? "未知公司") · \(application.position)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Text(event.startsAt, format: .dateTime.hour().minute())
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 11)
    }
}

struct TodoCompactRow: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let todo: TodoItem

    var body: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : AppMotion.standard) {
                    store.toggleTodo(id: todo.id)
                }
                Task { await ReminderService.refresh(store: store) }
            } label: {
                Image(systemName: todo.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
            }
            .buttonStyle(ResponsivePlainButtonStyle(pressedScale: 0.9))
            .foregroundStyle(todo.isCompleted ? .green : todo.priority.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(todo.title)
                    .lineLimit(1)
                if let dueAt = todo.dueAt {
                    Text(AppFormatters.dateTime.string(from: dueAt))
                        .font(.caption)
                        .foregroundStyle(dueAt < Date() && !todo.isCompleted ? .red : .secondary)
                }
            }
            Spacer()
            PriorityPill(priority: todo.priority)
        }
        .padding(.vertical, 9)
    }
}
