import Foundation

struct JobDeadline: Identifiable {
    enum Kind: String { case project = "网申截止", offer = "Offer 回复截止" }

    let kind: Kind
    let date: Date
    let applicationID: UUID
    let projectID: UUID?
    let name: String

    var id: String {
        if let projectID { return "project-\(projectID)" }
        return "offer-\(applicationID)"
    }

    func countdown(now: Date, calendar: Calendar = .current) -> String {
        guard date >= now else { return "已截止" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: date)).day ?? 0
        return days == 0 ? "今天截止" : "还剩 \(days) 天"
    }

    func reminderDates(days: [Int], now: Date, calendar: Calendar = .current) -> [(days: Int, date: Date)] {
        [1, 3, 7].compactMap { day in
            guard days.contains(day),
                  let fire = calendar.date(byAdding: .day, value: -day, to: date),
                  fire > now else { return nil }
            return (day, fire)
        }
    }
}

extension AppStore {
    func deadlines(for application: JobApplication) -> [JobDeadline] {
        guard !application.isArchived, isActive(application) else { return [] }
        var result: [JobDeadline] = []
        if let project = project(for: application), project.status == .open, let date = project.deadline {
            result.append(JobDeadline(kind: .project, date: date, applicationID: application.id,
                                      projectID: project.id, name: project.name))
        }
        if let date = application.offerDeadline {
            result.append(JobDeadline(kind: .offer, date: date, applicationID: application.id,
                                      projectID: nil, name: application.position))
        }
        return result
    }

    func nextDeadline(for application: JobApplication, now: Date) -> JobDeadline? {
        deadlines(for: application).filter { $0.date >= now }.min { $0.date < $1.date }
    }

    /// Shared projects appear once. Match the query before choosing a
    /// representative so a search for a second position still finds its deadline.
    func deadlines(matching search: ApplicationSearch? = nil) -> [JobDeadline] {
        var projects = Set<UUID>()
        var result: [JobDeadline] = []
        for application in applications where application.projectID != nil || application.offerDeadline != nil {
            for deadline in deadlines(for: application) {
                guard search?.matches(title: deadline.kind.rawValue, application: application) != false else { continue }
                if let id = deadline.projectID, !projects.insert(id).inserted { continue }
                result.append(deadline)
            }
        }
        return result
    }
}
