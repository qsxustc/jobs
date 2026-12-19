import SwiftUI

private struct BoardColumn: Identifiable {
    enum Destination: Hashable {
        case builtIn(ApplicationStatus)
        case custom(UUID)
        case priority(Priority)

        var key: String {
            switch self {
            case .builtIn(let status): return status.rawValue
            case .custom(let id): return id.uuidString
            case .priority(let priority): return priority.rawValue
            }
        }
    }

    let id: Destination
    let title: String
    let color: Color
    let terminal: Bool
}

struct KanbanView: View {
    @EnvironmentObject private var store: AppStore
    let now: Date
    @State private var searchText = ""
    @State private var editingApplication: JobApplication?
    @State private var showingNewApplication = false
    @AppStorage("board.hideEmpty") private var hideEmpty = false
    @AppStorage("board.foldEnded") private var foldEnded = false
    @AppStorage("board.compact") private var compact = false
    @AppStorage("board.order") private var order = ""
    @AppStorage("board.byPriority") private var byPriority = false

    private var columns: [BoardColumn] {
        if byPriority {
            return [Priority.high, .medium, .low].map {
                BoardColumn(id: .priority($0), title: "\($0.rawValue)优先级", color: $0.color, terminal: false)
            }
        }
        var items = ApplicationStatus.allCases.map {
            BoardColumn(id: .builtIn($0), title: $0.rawValue, color: $0.color, terminal: !$0.isActive)
        }
        items += store.customStages.sorted { $0.order < $1.order }.map {
            BoardColumn(id: .custom($0.id), title: $0.name, color: .jobColor($0.colorKey), terminal: $0.isTerminal)
        }
        guard !order.isEmpty else { return items }
        let ranks = Dictionary(order.split(separator: "|").enumerated().map { (String($1), $0) },
                               uniquingKeysWith: min)
        return items.sorted { (ranks[$0.id.key] ?? Int.max) < (ranks[$1.id.key] ?? Int.max) }
    }

    private func move(_ id: UUID, to destination: BoardColumn.Destination) {
        guard store.application(id: id) != nil else { return }
        switch destination {
        case .builtIn(let status): store.updateStatus(applicationID: id, to: status)
        case .custom(let stage): store.updateCustomStage(applicationID: id, customStageID: stage)
        case .priority(let priority):
            store.updatePriority(applicationID: id, to: priority)
            return
        }
        Task { await ReminderService.refresh(store: store) }
    }

    private var groupedApplications: [BoardColumn.Destination: [JobApplication]] {
        let search = ApplicationSearch(searchText, store: store)
        let matches = store.applications.filter { !$0.isArchived && search.matches($0) }
        return Dictionary(grouping: matches) { application -> BoardColumn.Destination in
            if byPriority { return .priority(application.priority) }
            return application.customStageID.map(BoardColumn.Destination.custom) ?? .builtIn(application.status)
        }.mapValues { applications in
            applications.sorted {
                if $0.priority != $1.priority { return $0.priority.sortValue > $1.priority.sortValue }
                return $0.updatedAt > $1.updatedAt
            }
        }
    }

    var body: some View {
        let groups = groupedApplications
        let all = columns
        let visible = all.filter { !(foldEnded && $0.terminal) && (!hideEmpty || groups[$0.id] != nil) }
        let endedCount = all.filter(\.terminal).reduce(0) { $0 + (groups[$1.id]?.count ?? 0) }
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(visible) { column in
                        KanbanColumn(
                            title: column.title, color: column.color,
                            applications: groups[column.id] ?? [],
                            now: now, compact: compact, byPriority: byPriority,
                            canMoveLeft: column.id != visible.first?.id,
                            canMoveRight: column.id != visible.last?.id,
                            reorder: { offset in
                                guard let index = visible.firstIndex(where: { $0.id == column.id }),
                                      visible.indices.contains(index + offset) else { return }
                                var keys = all.map(\.id.key)
                                guard let first = keys.firstIndex(of: column.id.key),
                                      let second = keys.firstIndex(of: visible[index + offset].id.key) else { return }
                                keys.swapAt(first, second)
                                order = keys.joined(separator: "|")
                            },
                            onOpen: { editingApplication = $0 },
                            onMove: { move($0, to: column.id) }
                        )
                    }
                    if foldEnded && !byPriority {
                        Button("展开已结束 · \(endedCount)") { foldEnded = false }
                            .buttonStyle(.bordered)
                    } else if visible.isEmpty {
                        Button("显示空列") { hideEmpty = false }
                    }
                }
                .frame(height: max(0, geometry.size.height - 48))
                .padding(24)
            }
        }
        .background(AppTheme.canvas)
        .navigationTitle("流程看板")
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索公司或岗位")
        .toolbar {
            Menu {
                Toggle("按优先级分列", isOn: $byPriority)
                Toggle("隐藏空列", isOn: $hideEmpty)
                Toggle("折叠已结束流程", isOn: $foldEnded).disabled(byPriority)
                Toggle("紧凑卡片", isOn: $compact)
                Divider()
                Button("恢复默认列顺序") { order = "" }.disabled(order.isEmpty || byPriority)
            } label: {
                Label("看板显示", systemImage: "slider.horizontal.3")
            }
            Button {
                showingNewApplication = true
            } label: {
                Label("新建投递", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .sheet(item: $editingApplication) { application in
            ApplicationEditorView(application: application)
        }
        .sheet(isPresented: $showingNewApplication) {
            ApplicationEditorView()
        }
    }
}

private struct KanbanColumn: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let color: Color
    let applications: [JobApplication]
    let now: Date
    let compact: Bool
    let byPriority: Bool
    let canMoveLeft: Bool
    let canMoveRight: Bool
    let reorder: (Int) -> Void
    let onOpen: (JobApplication) -> Void
    let onMove: (UUID) -> Void
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(title).font(.headline)
                Spacer()
                Text("\(applications.count)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
                    .contentTransition(.numericText())
                if !byPriority {
                    Menu {
                        Button("左移一列") { reorder(-1) }.disabled(!canMoveLeft)
                        Button("右移一列") { reorder(1) }.disabled(!canMoveRight)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("调整列顺序")
                }
            }
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if applications.isEmpty {
                        VStack(spacing: 7) {
                            Image(systemName: "tray").font(.title2)
                            Text(byPriority ? "拖到这里调整优先级" : "拖到这里更新状态").font(.caption)
                        }
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 100)
                    } else {
                        ForEach(applications) { application in
                            KanbanCard(application: application, now: now, compact: compact, byPriority: byPriority, onOpen: { onOpen(application) })
                                .draggable(application.id.uuidString)
                        }
                    }
                }
                // Leave room for the cards' hover treatment inside the scroll view.
                .padding(4)
            }
        }
        .padding(12)
        .frame(width: compact ? 236 : 270)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            isTargeted ? color.opacity(0.12) : AppTheme.inset,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isTargeted ? color : .clear, lineWidth: 2)
        }
        .animation(reduceMotion ? nil : AppMotion.quick, value: isTargeted)
        .dropDestination(for: String.self) { items, _ in
            guard let rawID = items.first, let id = UUID(uuidString: rawID) else { return false }
            withAnimation(reduceMotion ? nil : AppMotion.emphasized) {
                onMove(id)
            }
            return true
        } isTargeted: { targeted in
            isTargeted = targeted
        }
    }
}

struct KanbanCard: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let application: JobApplication
    let now: Date
    let compact: Bool
    let byPriority: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    CompanyAvatar(name: store.company(for: application)?.name ?? "?", size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.company(for: application)?.name ?? "未知公司")
                            .fontWeight(.semibold)
                        Text(application.position)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "flag.fill")
                        .font(.caption)
                        .foregroundStyle(application.priority.color)
                }
                if byPriority { EffectiveStatusPill(application: application) }
                ForEach(store.deadlines(for: application).filter { $0.date >= now }) { deadline in
                    DeadlineLabel(deadline: deadline, now: now)
                }
                if !application.offerSalary.isEmpty {
                    Label(application.offerSalary, systemImage: "banknote")
                        .font(.caption).foregroundStyle(.green).lineLimit(1)
                }
                if let next = store.nextEvent(for: application.id, now: now) {
                    Label("\(next.title) · \(AppFormatters.dateTime.string(from: next.startsAt))", systemImage: "calendar")
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .lineLimit(2)
                } else if !compact, let appliedAt = application.appliedAt {
                    Label("投递于 \(AppFormatters.date.string(from: appliedAt))", systemImage: "paperplane")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !compact, !application.location.isEmpty || !application.category.isEmpty {
                    Text([application.location, application.category].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(compact ? 8 : 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appSurface(cornerRadius: 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(ResponsivePlainButtonStyle())
        .interactiveCard()
        .contextMenu {
            Menu("移动到") {
                ForEach(ApplicationStatus.allCases) { status in
                    Button(status.rawValue) {
                        withAnimation(reduceMotion ? nil : AppMotion.emphasized) {
                            store.updateStatus(applicationID: application.id, to: status)
                            Task { await ReminderService.refresh(store: store) }
                        }
                    }
                }
                if !store.customStages.isEmpty {
                    Divider()
                    ForEach(store.customStages.sorted { $0.order < $1.order }) { stage in
                        Button(stage.name) {
                            withAnimation(reduceMotion ? nil : AppMotion.emphasized) {
                                store.updateCustomStage(applicationID: application.id, customStageID: stage.id)
                                Task { await ReminderService.refresh(store: store) }
                            }
                        }
                    }
                }
            }
            Menu("优先级") {
                ForEach(Priority.allCases) { priority in
                    Button(priority.rawValue) { store.updatePriority(applicationID: application.id, to: priority) }
                }
            }
            Button("编辑", action: onOpen)
        }
    }
}
