import Foundation

enum SmartAlertSeverity: Int, Comparable {
    case info = 1
    case warning = 2
    case critical = 3

    static func < (lhs: SmartAlertSeverity, rhs: SmartAlertSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum SmartAlertKind: Equatable {
    case overdueTodo
    case upcomingEvent
    case staleApplication
    case missingReview
    case projectDeadline
    case offerDeadline
}

enum SmartAlertGroup: Int, CaseIterable, Identifiable {
    case urgent, deadline, followUp, review
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .urgent: return "优先处理"
        case .deadline: return "即将截止"
        case .followUp: return "长期待跟进"
        case .review: return "待补复盘"
        }
    }

    var subtitle: String {
        switch self {
        case .urgent: return "逾期待办与未来 24 小时的日程"
        case .deadline: return "未来 3 天截止的网申和 Offer 回复"
        case .followUp: return "记录跟进，或选择下次提醒时间"
        case .review: return "整理已经结束的面试经验"
        }
    }
}

struct SmartAlertItem: Identifiable {
    let id: String
    let kind: SmartAlertKind
    let severity: SmartAlertSeverity
    let title: String
    let message: String
    let date: Date?
    var applicationID: UUID?
    var eventID: UUID?
    var todoID: UUID?
    var projectID: UUID?

    var group: SmartAlertGroup {
        switch kind {
        case .overdueTodo, .upcomingEvent: return .urgent
        case .projectDeadline, .offerDeadline: return .deadline
        case .staleApplication: return .followUp
        case .missingReview: return .review
        }
    }

    var needsAttentionSoon: Bool { group == .urgent || group == .deadline }
}

enum SmartAlertService {
    static func followUpDate(for application: JobApplication, staleDays: Int) -> Date {
        let regularDate = Calendar.current.date(byAdding: .day, value: staleDays, to: application.updatedAt)
            ?? application.updatedAt
        return max(regularDate, application.followUpReminderAt ?? .distantPast)
    }

    @MainActor
    static func items(store: AppStore, now: Date = Date()) -> [SmartAlertItem] {
        var result: [SmartAlertItem] = []
        let calendar = Calendar.current
        let nextDay = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        let nextThreeDays = calendar.date(byAdding: .day, value: 3, to: now) ?? now

        for todo in store.todos where store.isOpen(todo) {
            guard let dueAt = todo.dueAt, dueAt < now else { continue }
            result.append(SmartAlertItem(
                id: "todo-\(todo.id)",
                kind: .overdueTodo,
                severity: .critical,
                title: "待办已经逾期",
                message: todo.title,
                date: dueAt,
                applicationID: todo.applicationID,
                todoID: todo.id
            ))
        }

        for event in store.events where event.result != .cancelled {
            guard let application = store.application(id: event.applicationID), !application.isArchived else { continue }
            let upcoming = event.result.isPending && event.startsAt >= now && event.startsAt <= nextDay
            let reviewDue = event.type.isInterview && (event.endsAt ?? event.startsAt) < now &&
                event.review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard upcoming || reviewDue else { continue }
            let company = store.company(for: application)?.name ?? "未知公司"
            if upcoming {
                result.append(SmartAlertItem(
                    id: "upcoming-\(event.id)",
                    kind: .upcomingEvent,
                    severity: .warning,
                    title: "24 小时内有\(event.type.rawValue)",
                    message: "\(company) · \(application.position) · \(event.title)",
                    date: event.startsAt,
                    applicationID: event.applicationID,
                    eventID: event.id
                ))
            }
            if reviewDue {
                result.append(SmartAlertItem(
                    id: "review-\(event.id)",
                    kind: .missingReview,
                    severity: .info,
                    title: "面试后还没有复盘",
                    message: "\(company) · \(event.title)",
                    date: event.startsAt,
                    applicationID: event.applicationID,
                    eventID: event.id
                ))
            }
        }

        for application in store.applications where !application.isArchived && store.isActive(application) {
            let followUpDate = followUpDate(for: application, staleDays: store.settings.staleDays)
            if followUpDate <= now {
                let company = store.company(for: application)?.name ?? "未知公司"
                result.append(SmartAlertItem(
                    id: "stale-\(application.id)",
                    kind: .staleApplication,
                    severity: .info,
                    title: "流程需要跟进",
                    message: "\(company) · \(application.position) · " +
                        (application.followUpReminderAt == followUpDate
                         ? "已到约定的跟进时间"
                         : "已超过 \(store.settings.staleDays) 天未更新"),
                    date: followUpDate,
                    applicationID: application.id
                ))
            }
        }

        for deadline in store.deadlines() where deadline.date >= now && deadline.date <= nextThreeDays {
            guard let application = store.application(id: deadline.applicationID) else { continue }
            let company = store.company(for: application)?.name ?? "未知公司"
            let offer = deadline.kind == .offer
            result.append(SmartAlertItem(
                id: deadline.id, kind: offer ? .offerDeadline : .projectDeadline, severity: .warning,
                title: offer ? "Offer 回复即将截止" : "招聘项目即将截止",
                message: "\(company) · \(deadline.name)", date: deadline.date,
                applicationID: deadline.applicationID, projectID: deadline.projectID
            ))
        }

        return result.sorted {
            if $0.group != $1.group { return $0.group.rawValue < $1.group.rawValue }
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            if $0.date != $1.date { return ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
            return $0.id < $1.id
        }
    }
}
