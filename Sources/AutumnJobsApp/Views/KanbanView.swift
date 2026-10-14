import SwiftUI

struct KanbanView: View {
    @EnvironmentObject private var store: AppStore
    @State private var searchText = ""
    @State private var editingApplication: JobApplication?
    @State private var showingNewApplication = false

    private enum ColumnID: Hashable {
        case builtIn(ApplicationStatus)
        case custom(UUID)
    }

    private var groupedApplications: [ColumnID: [JobApplication]] {
        let matches = store.activeApplications.filter { application in
            searchText.isEmpty
                || (store.company(for: application)?.name ?? "").localizedCaseInsensitiveContains(searchText)
                || application.position.localizedCaseInsensitiveContains(searchText)
        }
        return Dictionary(grouping: matches) { application in
            application.customStageID.map(ColumnID.custom) ?? .builtIn(application.status)
        }.mapValues { applications in
            applications.sorted {
                if $0.customStageID == nil, $0.priority != $1.priority {
                    return $0.priority.sortValue > $1.priority.sortValue
                }
                return $0.updatedAt > $1.updatedAt
            }
        }
    }

    var body: some View {
        let columns = groupedApplications
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(ApplicationStatus.allCases) { status in
                        KanbanColumn(
                            title: status.rawValue,
                            color: status.color,
                            applications: columns[.builtIn(status)] ?? [],
                            onOpen: { editingApplication = $0 },
                            onMove: { store.updateStatus(applicationID: $0, to: status) }
                        )
                    }
                    ForEach(store.customStages.sorted { $0.order < $1.order }) { stage in
                        KanbanColumn(
                            title: stage.name,
                            color: Color.jobColor(stage.colorKey),
                            applications: columns[.custom(stage.id)] ?? [],
                            onOpen: { editingApplication = $0 },
                            onMove: { store.updateCustomStage(applicationID: $0, customStageID: stage.id) }
                        )
                    }
                }
                // Bound each column's vertical viewport so its lazy stack only
                // builds visible cards. Headers stay visible while cards scroll.
                .frame(height: max(0, geometry.size.height - 48))
                .padding(24)
            }
        }
        .background(AppTheme.canvas)
        .navigationTitle("流程看板")
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索公司或岗位")
        .toolbar {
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
            }
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if applications.isEmpty {
                        VStack(spacing: 7) {
                            Image(systemName: "tray").font(.title2)
                            Text("拖到这里更新状态").font(.caption)
                        }
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 100)
                    } else {
                        ForEach(applications) { application in
                            KanbanCard(application: application, onOpen: { onOpen(application) })
                                .draggable(application.id.uuidString)
                        }
                    }
                }
                // Leave room for the cards' hover treatment inside the scroll view.
                .padding(4)
            }
        }
        .padding(12)
        .frame(width: 270)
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
                if let next = store.nextEvent(for: application.id) {
                    Label("\(next.title) · \(AppFormatters.dateTime.string(from: next.startsAt))", systemImage: "calendar")
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .lineLimit(2)
                } else if let appliedAt = application.appliedAt {
                    Label("投递于 \(AppFormatters.date.string(from: appliedAt))", systemImage: "paperplane")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !application.location.isEmpty || !application.category.isEmpty {
                    Text([application.location, application.category].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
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
                        }
                    }
                }
                if !store.customStages.isEmpty {
                    Divider()
                    ForEach(store.customStages.sorted { $0.order < $1.order }) { stage in
                        Button(stage.name) {
                            withAnimation(reduceMotion ? nil : AppMotion.emphasized) {
                                store.updateCustomStage(applicationID: application.id, customStageID: stage.id)
                            }
                        }
                    }
                }
            }
            Button("编辑", action: onOpen)
        }
    }
}
