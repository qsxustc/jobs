import SwiftUI

struct ApplicationsView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var state: ApplicationListState
    let now: Date
    @State private var showingNewApplication = false
    @State private var pendingDelete: JobApplication?

    private var filteredApplications: [JobApplication] {
        state.filteredApplications(in: store, now: now)
    }

    var body: some View {
        let applications = filteredApplications
        let visibleIDs = applications.map(\.id)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                filterBar(count: applications.count)
                Divider()
                if applications.isEmpty {
                    VStack(spacing: 0) {
                        EmptyStateView(icon: "tray", title: "没有匹配的投递", message: "调整筛选条件，或新建第一条投递记录。")
                        if state.hasFilters {
                            Button("清除筛选") { state.clearFilters() }
                        } else {
                            Button("新建投递") { showingNewApplication = true }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    ScrollViewReader { proxy in
                        List(applications, selection: $state.selectedID) { application in
                            ApplicationListRow(application: application, now: now)
                                .tag(application.id)
                                .id(application.id)
                                .contextMenu {
                                    Button(application.isArchived ? "取消归档" : "归档") {
                                        store.archiveApplication(id: application.id)
                                        if store.lastSaveError == nil {
                                            Task { await ReminderService.refresh(store: store) }
                                        }
                                    }
                                    Divider()
                                    Button("移到回收站", role: .destructive) {
                                        pendingDelete = application
                                    }
                                }
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                        .onChange(of: state.selectedID, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }
            }
            .frame(minWidth: 330, idealWidth: 370, maxWidth: 390)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(AppTheme.surface)

            Divider()

            ZStack {
                if let application = applications.first(where: { $0.id == state.selectedID }) ?? applications.first {
                    ApplicationDetailView(application: application)
                        .id(application.id)
                        .transition(
                            reduceMotion
                                ? .identity
                                : .opacity.combined(with: .offset(x: 6))
                        )
                } else {
                    ContentUnavailableView(
                        "选择一条投递记录",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("在左侧选择岗位，查看流程、面试和待办详情。")
                    )
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(reduceMotion ? nil : AppMotion.standard, value: state.selectedID)
        }
        .navigationTitle("投递记录")
        .searchable(text: $state.searchText, placement: .toolbar, prompt: "搜索公司、项目或岗位")
        .toolbar {
            Button {
                showingNewApplication = true
            } label: {
                Label("新建投递", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .sheet(isPresented: $showingNewApplication) {
            ApplicationEditorView()
        }
        .alert("将投递移到回收站？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { application in
            Button("移到回收站", role: .destructive) {
                store.deleteApplication(id: application.id)
                Task { await ReminderService.refresh(store: store) }
                if store.lastSaveError == nil, state.selectedID == application.id { state.selectedID = nil }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("关联日程、待办和状态历史会一起移入回收站，恢复前不再发送提醒。")
        }
        .onAppear {
            state.validateFilters(in: store)
            syncSelection(with: filteredApplications.map(\.id))
        }
        .onChange(of: visibleIDs) { _, visibleIDs in
            syncSelection(with: visibleIDs)
        }
    }

    private func syncSelection(with visibleIDs: [UUID]) {
        if let selectedID = state.selectedID, visibleIDs.contains(selectedID) { return }
        state.selectedID = visibleIDs.first
    }

    private func filterBar(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("我的投递")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                Text("\(count) 条")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            HStack(spacing: 8) {
                Picker("状态", selection: $state.stageFilter) {
                    Text("全部状态").tag(ApplicationStageFilter.all)
                    Text("进行中的机会").tag(ApplicationStageFilter.active)
                    if case .category(let category) = state.stageFilter {
                        Text("\(category.rawValue)相关岗位").tag(ApplicationStageFilter.category(category))
                    }
                    Divider()
                    ForEach(ApplicationStatus.allCases) { status in
                        Text(status.rawValue).tag(ApplicationStageFilter.builtIn(status))
                    }
                    if !store.customStages.isEmpty {
                        Divider()
                        ForEach(store.customStages.sorted { $0.order < $1.order }) { stage in
                            Text(stage.name).tag(ApplicationStageFilter.custom(stage.id))
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 150)

                if !store.tags.isEmpty {
                    Picker("标签", selection: $state.tagFilter) {
                        Text("全部标签").tag(nil as UUID?)
                        ForEach(store.tags) { tag in
                            Text(tag.name).tag(tag.id as UUID?)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 130)
                }

                Toggle("含归档", isOn: $state.includeArchived)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }
            .controlSize(.small)
            HStack {
                Picker("排序", selection: $state.sortOrder) {
                    ForEach(ApplicationSortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 108)
                Toggle("7 天内截止", isOn: $state.dueSoon)
                    .toggleStyle(.checkbox)
                    .help("仅显示未来 7 天内有网申或 Offer 回复截止时间的进行中岗位")
                Spacer()
                if state.hasFilters {
                    Button("清除筛选") { state.clearFilters() }
                        .buttonStyle(.link)
                }
            }
            .controlSize(.small)
        }
        .padding(18)
        .animation(reduceMotion ? nil : AppMotion.standard, value: count)
    }
}

struct ApplicationListRow: View {
    @EnvironmentObject private var store: AppStore
    let application: JobApplication
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            CompanyAvatar(name: store.company(for: application)?.name ?? "?", size: 42)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(store.company(for: application)?.name ?? "未知公司")
                        .fontWeight(.semibold)
                    if application.isArchived {
                        Image(systemName: "archivebox.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(application.position)
                    .font(.subheadline)
                    .lineLimit(1)
                HStack(spacing: 7) {
                    EffectiveStatusPill(application: application)
                    if !application.location.isEmpty {
                        Label(application.location, systemImage: "mappin.and.ellipse")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if let deadline = store.nextDeadline(for: application, now: now) {
                    DeadlineLabel(deadline: deadline, now: now)
                }
                let applicationTags = store.tags(for: application)
                if !applicationTags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(applicationTags.prefix(2)) { tag in TagPill(tag: tag) }
                        if applicationTags.count > 2 {
                            Text("+\(applicationTags.count - 2)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 6) {
                PriorityPill(priority: application.priority)
                Text(AppFormatters.relative.localizedString(for: application.updatedAt, relativeTo: now))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

struct DeadlineLabel: View {
    let deadline: JobDeadline
    let now: Date

    var body: some View {
        Label("\(deadline.kind == .offer ? "Offer" : "网申") · \(AppFormatters.date.string(from: deadline.date)) · \(deadline.countdown(now: now))",
              systemImage: "hourglass")
            .font(.caption2.weight(.medium))
            .foregroundStyle(deadline.date.timeIntervalSince(now) <= 86_400 ? Color.red : Color.orange)
            .lineLimit(1)
            .help("\(deadline.kind.rawValue) · \(AppFormatters.fullDate.string(from: deadline.date))")
    }
}
