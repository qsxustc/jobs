import Foundation

enum ScheduleScope: String, CaseIterable, Identifiable {
    case upcoming = "即将到来"
    case week = "未来 7 天"
    case past = "历史记录"
    case all = "全部"
    var id: String { rawValue }
}

enum ScheduleEntry: Identifiable {
    case event(ProcessEvent)
    case deadline(JobDeadline)

    var id: String {
        switch self {
        case .event(let event): return event.id.uuidString
        case .deadline(let deadline): return deadline.id
        }
    }

    var date: Date {
        switch self {
        case .event(let event): return event.startsAt
        case .deadline(let deadline): return deadline.date
        }
    }

    var applicationID: UUID {
        switch self {
        case .event(let event): return event.applicationID
        case .deadline(let deadline): return deadline.applicationID
        }
    }

    var title: String {
        switch self {
        case .event(let event): return event.title
        case .deadline(let deadline): return deadline.kind.rawValue
        }
    }
}

extension AppStore {
    func schedule(scope: ScheduleScope, searchText: String = "", now: Date = Date(),
                  month: Date? = nil, calendar: Calendar = .current) -> [ScheduleEntry] {
        var entries: [ScheduleEntry] = []
        forEachScheduleEntry(scope: scope, searchText: searchText, now: now, month: month, calendar: calendar) {
            entries.append($0)
        }
        // The calendar always reads top to bottom in time order, even in history.
        let descending = scope == .past && month == nil
        return entries.sorted { descending ? $0.date > $1.date : $0.date < $1.date }
    }

    func weekPreview(now: Date) -> AgendaPreview<ScheduleEntry> {
        var preview = AgendaPreview<ScheduleEntry>()
        forEachScheduleEntry(scope: .week, searchText: "", now: now, month: nil, calendar: .current) { entry in
            preview.include(entry) { $0.date < $1.date }
        }
        return preview
    }

    func todoPreview() -> AgendaPreview<TodoItem> {
        var preview = AgendaPreview<TodoItem>()
        for todo in todos where isOpen(todo) { preview.include(todo, by: TodoItem.dueSooner) }
        return preview
    }

    private func forEachScheduleEntry(scope: ScheduleScope, searchText: String, now: Date,
                                      month: Date?, calendar: Calendar, visit: (ScheduleEntry) -> Void) {
        let search = ApplicationSearch(searchText, store: self)
        let end = calendar.date(byAdding: .day, value: 7, to: now) ?? now
        let interval = month.flatMap { calendar.dateInterval(of: .month, for: $0) }
        func visible(date: Date, pending: Bool) -> Bool {
            if let interval, date < interval.start || date >= interval.end { return false }
            switch scope {
            case .upcoming: return pending && date >= now
            case .week: return pending && date >= now && date <= end
            case .past: return !pending || date < now
            case .all: return true
            }
        }
        for event in events where visible(date: event.startsAt, pending: event.result.isPending) {
            guard let item = application(id: event.applicationID), !item.isArchived,
                  search.matches(title: event.title, application: item) else { continue }
            visit(.event(event))
        }
        for deadline in deadlines(matching: search) where visible(date: deadline.date, pending: true) {
            visit(.deadline(deadline))
        }
    }

    func visibleTodos(scope: TodoScope, searchText: String) -> [TodoItem] {
        let search = ApplicationSearch(searchText, store: self)
        return todos.filter { todo in
            guard scope == .all || (scope == .completed) == todo.isCompleted else { return false }
            let item = application(id: todo.applicationID)
            return item?.isArchived != true && search.matches(title: todo.title, application: item)
        }.sorted {
            if $0.isCompleted != $1.isCompleted { return !$0.isCompleted }
            if $0.priority != $1.priority { return $0.priority.sortValue > $1.priority.sortValue }
            return ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture)
        }
    }
}

enum TodoScope: String, CaseIterable, Identifiable {
    case open = "未完成"
    case completed = "已完成"
    case all = "全部"
    var id: String { rawValue }
}

/// The overview displays at most five items. Keep ties in input order, as in
/// the full sorted list, without sorting or retaining the rest of the records.
struct AgendaPreview<Element> {
    private(set) var count = 0
    private(set) var items: [Element] = []

    fileprivate mutating func include(_ item: Element, by precedes: (Element, Element) -> Bool) {
        count += 1
        if items.count == 5, let last = items.last, !precedes(item, last) { return }
        let offset = items.firstIndex { precedes(item, $0) } ?? items.endIndex
        items.insert(item, at: offset)
        if items.count > 5 { items.removeLast() }
    }
}

/// One time reference for the sidebar, overview and notification center.
struct WorkspaceSummary {
    let now: Date
    let alerts: [SmartAlertItem]
    let urgentCount: Int
    let todos: AgendaPreview<TodoItem>
    var openTodoCount: Int { todos.count }
    var activeCount = 0
    var categoryCounts: [ApplicationAnalysisCategory: Int] = [:]

    @MainActor
    init(store: AppStore, now: Date) {
        self.now = now
        alerts = SmartAlertService.items(store: store, now: now)
        urgentCount = alerts.lazy.filter(\.needsAttentionSoon).count
        todos = store.todoPreview()
        for application in store.applications where !application.isArchived {
            categoryCounts[store.analysisCategory(for: application), default: 0] += 1
            if store.isActive(application) { activeCount += 1 }
        }
    }
}
