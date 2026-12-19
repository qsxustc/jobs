import Foundation

enum ApplicationStageFilter: Hashable {
    case all
    case active
    case builtIn(ApplicationStatus)
    case custom(UUID)
    case category(ApplicationAnalysisCategory)
}

enum ApplicationSortOrder: String, CaseIterable, Identifiable {
    case priority = "优先级优先"
    case updated = "最近更新"
    case applied = "最近投递"
    case deadline = "最近截止"
    var id: String { rawValue }
}

/// Owned by the window so changing sidebar destinations keeps the user's context.
struct ApplicationListState {
    var searchText = ""
    var stageFilter: ApplicationStageFilter = .all
    var tagFilter: UUID?
    var includeArchived = false
    var dueSoon = false
    var sortOrder: ApplicationSortOrder = .priority
    var selectedID: UUID?

    var hasFilters: Bool {
        dueSoon || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || stageFilter != .all || tagFilter != nil || includeArchived
    }

    mutating func clearFilters() {
        searchText = ""
        stageFilter = .all
        tagFilter = nil
        includeArchived = false
        dueSoon = false
    }

    mutating func show(_ filter: ApplicationStageFilter) {
        clearFilters()
        stageFilter = filter
        selectedID = nil
    }

    @MainActor
    mutating func validateFilters(in store: AppStore) {
        if case .custom(let id) = stageFilter, !store.customStages.contains(where: { $0.id == id }) {
            stageFilter = .all
        }
        if let tagFilter, !store.tags.contains(where: { $0.id == tagFilter }) {
            self.tagFilter = nil
        }
    }

    @MainActor
    mutating func reveal(_ application: JobApplication, in store: AppStore) {
        let isVisible = store.application(id: application.id).map(filterPredicate(in: store)) ?? false
        if !isVisible {
            clearFilters()
            includeArchived = application.isArchived
        }
        selectedID = application.id
    }

    @MainActor
    func filteredApplications(in store: AppStore, now: Date = Date()) -> [JobApplication] {
        let matches = filterPredicate(in: store, now: now)
        var deadlines: [UUID: Date] = [:]
        let filtered = store.applications.filter(matches)
        if sortOrder == .deadline {
            for application in filtered {
                deadlines[application.id] = store.nextDeadline(for: application, now: now)?.date
            }
        }
        return filtered
            .sorted {
                switch sortOrder {
                case .priority:
                    if $0.priority != $1.priority { return $0.priority.sortValue > $1.priority.sortValue }
                case .updated: break
                case .deadline:
                    let left = deadlines[$0.id] ?? .distantFuture
                    let right = deadlines[$1.id] ?? .distantFuture
                    if left != right { return left < right }
                case .applied:
                    let left = $0.appliedAt ?? .distantPast
                    let right = $1.appliedAt ?? .distantPast
                    if left != right { return left > right }
                }
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    @MainActor
    private func filterPredicate(in store: AppStore, now: Date = Date()) -> (JobApplication) -> Bool {
        let search = ApplicationSearch(searchText, store: store)
        let end = Calendar.current.date(byAdding: .day, value: 7, to: now) ?? now
        return { application in
            guard includeArchived || !application.isArchived else { return false }
            if dueSoon {
                guard let next = store.nextDeadline(for: application, now: now), next.date <= end else { return false }
            }
            switch stageFilter {
            case .all: break
            case .active:
                guard store.isActive(application) else { return false }
            case .builtIn(let status):
                guard application.customStageID == nil && application.status == status else { return false }
            case .custom(let id):
                guard application.customStageID == id else { return false }
            case .category(let category):
                guard store.analysisCategory(for: application) == category else { return false }
            }
            if let tagFilter, application.tagIDs?.contains(tagFilter) != true { return false }
            return search.matches(application)
        }
    }
}

/// Normalize once and match shared names once per query, across all work views.
struct ApplicationSearch {
    let query: String
    private let companies: Set<UUID>
    private let projects: Set<UUID>

    @MainActor
    init(_ text: String, store: AppStore) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query
        companies = query.isEmpty ? [] : Set(store.companies.lazy
            .filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
        projects = query.isEmpty ? [] : Set(store.projects.lazy
            .filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
    }

    func matches(_ application: JobApplication) -> Bool {
        query.isEmpty || companies.contains(application.companyID)
            || application.projectID.map(projects.contains) == true
            || application.position.localizedCaseInsensitiveContains(query)
            || application.location.localizedCaseInsensitiveContains(query)
            || application.category.localizedCaseInsensitiveContains(query)
    }

    func matches(title: String, application: JobApplication?) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) || application.map(matches) == true
    }
}
