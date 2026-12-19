import SwiftUI

enum ScheduleDisplayMode: String, CaseIterable, Identifiable {
    case list = "列表"
    case calendar = "月历"
    var id: String { rawValue }
}

struct ScheduleView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var scope: ScheduleScope
    let now: Date
    let onOpenApplication: (UUID) -> Void
    @State private var displayMode: ScheduleDisplayMode = .list
    @State private var displayedMonth = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? Date()
    private struct NewEvent: Identifiable {
        let id: UUID
        let date: Date?
    }
    @State private var newEvent: NewEvent?
    @State private var editingEvent: ProcessEvent?
    @State private var searchText = ""

    private func open(_ entry: ScheduleEntry) {
        switch entry {
        case .event(let event): editingEvent = event
        case .deadline(let deadline): onOpenApplication(deadline.applicationID)
        }
    }

    var body: some View {
        let entries = store.schedule(scope: scope, searchText: searchText, now: now,
                                     month: displayMode == .calendar ? displayedMonth : nil)
        let byDay = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.date) }
        VStack(spacing: 0) {
            HStack {
                Picker("范围", selection: $scope) {
                    ForEach(ScheduleScope.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 440)
                Picker("视图", selection: $displayMode) {
                    ForEach(ScheduleDisplayMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                Spacer()
                Text("\(displayMode == .calendar ? "本月 " : "")\(entries.count) 项日程")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            Divider()
            Group {
                if displayMode == .calendar {
                    ScrollView {
                        MonthCalendarView(month: $displayedMonth, byDay: byDay, onOpen: open) { id, date in
                            newEvent = NewEvent(id: id, date: date)
                        }
                    }
                } else if entries.isEmpty {
                    if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        EmptyStateView(icon: "calendar.badge.plus", title: "当前范围没有日程", message: "从右上角选择一个岗位并添加面试或笔试。")
                    } else {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    let days = byDay.keys.sorted(by: scope == .past ? (>) : (<))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(days, id: \.self) { day in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(day, format: .dateTime.month().day().weekday(.wide))
                                        .font(.headline)
                                        .padding(.horizontal, 4)
                                    ForEach(byDay[day] ?? []) { entry in
                                        switch entry {
                                        case .event(let event):
                                            ScheduleEventCard(event: event) { open(entry) }
                                        case .deadline(let deadline):
                                            DeadlineRow(deadline: deadline) { open(entry) }
                                                .padding(.horizontal, 20)
                                                .appSurface(cornerRadius: 14)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: 820)
                        .frame(maxWidth: .infinity)
                        .animation(reduceMotion ? nil : AppMotion.standard, value: entries.map(\.id))
                    }
                }
            }
            .id(displayMode)
            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 6)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle("日程与面试")
        .animation(reduceMotion ? nil : AppMotion.standard, value: displayMode)
        .animation(reduceMotion ? nil : AppMotion.standard, value: entries.count)
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜索日程")
        .toolbar {
            NewEventMenu { newEvent = NewEvent(id: $0, date: nil) }
        }
        .sheet(item: $editingEvent) { event in
            EventEditorView(applicationID: event.applicationID, event: event)
        }
        .sheet(item: $newEvent) { draft in
            EventEditorView(applicationID: draft.id, initialDay: draft.date)
        }
    }
}

private struct NewEventMenu: View {
    @EnvironmentObject private var store: AppStore
    let add: (UUID) -> Void

    var body: some View {
        Menu {
            let applications = store.activeApplications
            if applications.isEmpty { Text("请先新建投递") }
            ForEach(applications) { application in
                Button("\(store.company(for: application)?.name ?? "未知公司") · \(application.position)") {
                    add(application.id)
                }
            }
        } label: {
            Label("添加日程", systemImage: "plus")
        }
    }
}

struct DeadlineRow: View {
    @EnvironmentObject private var store: AppStore
    let deadline: JobDeadline
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                Image(systemName: "hourglass")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .frame(width: 44, height: 44)
                    .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(deadline.kind.rawValue).fontWeight(.semibold)
                    if let item = store.application(id: deadline.applicationID) {
                        Text("\(store.company(for: item)?.name ?? "") · \(deadline.name)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Text(deadline.date, format: .dateTime.month().day().hour().minute())
                    .font(.caption.monospacedDigit())
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查看关联投递")
    }
}

struct MonthCalendarView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var month: Date
    let byDay: [Date: [ScheduleEntry]]
    let onOpen: (ScheduleEntry) -> Void
    let onAdd: (UUID, Date) -> Void

    private let calendar = Calendar.current
    private let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    private var cells: [(Int, Date?)] {
        guard let range = calendar.range(of: .day, in: .month, for: month),
              let firstDay = calendar.date(from: calendar.dateComponents([.year, .month], from: month)) else { return [] }
        let firstWeekday = calendar.component(.weekday, from: firstDay)
        let leading = (firstWeekday + 5) % 7
        var dates: [Date?] = Array(repeating: nil, count: leading)
        dates.append(contentsOf: range.compactMap { day in
            calendar.date(byAdding: .day, value: day - 1, to: firstDay)
        })
        while dates.count % 7 != 0 { dates.append(nil) }
        return Array(dates.enumerated())
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button { changeMonth(-1) } label: { Image(systemName: "chevron.left") }
                Button("今天") {
                    withAnimation(reduceMotion ? nil : AppMotion.standard) {
                        month = calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
                    }
                }
                Button { changeMonth(1) } label: { Image(systemName: "chevron.right") }
                Spacer()
                Text(month, format: .dateTime.year().month(.wide))
                    .font(.title2.bold())
                Spacer()
                Color.clear.frame(width: 100, height: 1)
            }
            .buttonStyle(.bordered)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                ForEach(weekdays, id: \.self) { weekday in
                    Text(weekday)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                ForEach(cells, id: \.0) { _, date in
                    if let date {
                        CalendarDayCell(date: date, entries: byDay[calendar.startOfDay(for: date)] ?? [],
                                        onOpen: onOpen, onAdd: onAdd)
                    } else {
                        Color.clear.frame(minHeight: 92)
                    }
                }
            }
            .id(month)
            .transition(.opacity)
        }
        .padding(20)
        .frame(maxWidth: 1_100, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
    }

    private func changeMonth(_ offset: Int) {
        withAnimation(reduceMotion ? nil : AppMotion.standard) {
            month = calendar.date(byAdding: .month, value: offset, to: month) ?? month
        }
    }
}

private struct CalendarDayCell: View {
    @EnvironmentObject private var store: AppStore
    let date: Date
    let entries: [ScheduleEntry]
    let onOpen: (ScheduleEntry) -> Void
    let onAdd: (UUID, Date) -> Void
    @State private var showingDay = false

    var body: some View {
        let today = Calendar.current.isDateInToday(date)
        VStack(alignment: .leading, spacing: 3) {
            Button { showingDay = true } label: {
                HStack {
                    Text(date, format: .dateTime.day())
                        .font(.caption.weight(today ? .bold : .regular))
                        .foregroundStyle(today ? .white : .primary)
                        .frame(width: 23, height: 23)
                        .background(today ? Color.blue : .clear, in: Circle())
                    Spacer()
                    Image(systemName: "plus").font(.caption2).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            .help("查看或添加当天日程")
            ForEach(entries.prefix(3)) { entry in
                Button { onOpen(entry) } label: {
                    HStack(spacing: 3) {
                        Circle().fill(color(entry)).frame(width: 5, height: 5)
                        Text(entry.date, format: .dateTime.hour().minute()).fixedSize()
                        Text(entry.title).lineLimit(1)
                    }
                    .font(.caption2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if entries.count > 3 {
                Button("还有 \(entries.count - 3) 项") { showingDay = true }
                    .font(.caption2).foregroundStyle(.blue)
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .padding(7)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 9).fill(.background).onTapGesture { showingDay = true }
        }
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(.quaternary).allowsHitTesting(false) }
        .popover(isPresented: $showingDay) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(date, format: .dateTime.month().day().weekday(.wide)).font(.headline)
                    Spacer()
                    NewEventMenu { id in
                        showingDay = false
                        onAdd(id, date)
                    }.fixedSize()
                }
                if entries.isEmpty {
                    Text("当前筛选下没有日程").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(entries) { entry in
                                Divider()
                                Button {
                                    showingDay = false
                                    onOpen(entry)
                                } label: {
                                    HStack {
                                        Text(entry.date, format: .dateTime.hour().minute()).monospacedDigit()
                                        Circle().fill(color(entry)).frame(width: 6, height: 6)
                                        VStack(alignment: .leading) {
                                            Text(entry.title).fontWeight(.medium)
                                            if let item = store.application(id: entry.applicationID) {
                                                Text("\(store.company(for: item)?.name ?? "") · \(item.position)")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    }
                                    .frame(height: 52)
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(height: min(320, CGFloat(entries.count) * 54))
                }
            }
            .padding(16).frame(width: 360)
        }
    }

    private func color(_ entry: ScheduleEntry) -> Color {
        switch entry {
        case .event(let event): return event.type.isInterview ? .purple : .blue
        case .deadline: return .orange
        }
    }
}

struct ScheduleEventCard: View {
    @EnvironmentObject private var store: AppStore
    let event: ProcessEvent
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            Button(action: onEdit) {
                HStack(spacing: 16) {
                    VStack(spacing: 2) {
                        Text(event.startsAt, format: .dateTime.hour().minute())
                            .font(.headline.monospacedDigit())
                        if let endsAt = event.endsAt {
                            Text(endsAt, format: .dateTime.hour().minute())
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 58)
                    Rectangle()
                        .fill(event.type.isInterview ? Color.purple : Color.blue)
                        .frame(width: 4, height: 54)
                        .clipShape(Capsule())
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(event.title).fontWeight(.semibold)
                            Text(event.result.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let application = store.application(id: event.applicationID) {
                            Text("\(store.company(for: application)?.name ?? "未知公司") · \(application.position)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 10) {
                            Label(event.format.rawValue, systemImage: event.format == .online ? "video" : "mappin")
                            if !event.location.isEmpty { Text(event.location) }
                        }
                        .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ResponsivePlainButtonStyle())
            if let url = URL(string: event.meetingURL), !event.meetingURL.isEmpty {
                Link(destination: url) {
                    Label("加入", systemImage: "video.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .appSurface(cornerRadius: 14)
        .interactiveCard(scale: 1.006, shadowOpacity: 0.08)
    }
}
