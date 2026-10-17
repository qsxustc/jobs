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
    var id: String { rawValue }
}

/// Owned by the window so changing sidebar destinations keeps the user's context.
struct ApplicationListState {
    var searchText = ""
    var stageFilter: ApplicationStageFilter = .all
    var tagFilter: UUID?
    var includeArchived = false
    var sortOrder: ApplicationSortOrder = .priority
    var selectedID: UUID?

    var hasFilters: Bool {
        !searchText.isEmpty || stageFilter != .all || tagFilter != nil || includeArchived
    }

    mutating func clearFilters() {
        searchText = ""
        stageFilter = .all
        tagFilter = nil
        includeArchived = false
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
    func filteredApplications(in store: AppStore) -> [JobApplication] {
        store.applications
            .filter(filterPredicate(in: store))
            .sorted {
                switch sortOrder {
                case .priority:
                    if $0.priority != $1.priority { return $0.priority.sortValue > $1.priority.sortValue }
                case .updated: break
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
    private func filterPredicate(in store: AppStore) -> (JobApplication) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Match shared names once per query instead of scanning the related
        // arrays again for every application. Empty searches need no lookups.
        let companyIDs: Set<UUID> = query.isEmpty ? [] : Set(store.companies.lazy
            .filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
        let projectIDs: Set<UUID> = query.isEmpty ? [] : Set(store.projects.lazy
            .filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
        let customStagesByID: [UUID: CustomStage]
        switch stageFilter {
        case .active, .category:
            customStagesByID = Dictionary(store.customStages.lazy.map { ($0.id, $0) },
                                          uniquingKeysWith: { first, _ in first })
        default:
            customStagesByID = [:]
        }

        return { application in
            guard includeArchived || !application.isArchived else { return false }
            switch stageFilter {
            case .all: break
            case .active:
                let isActive = application.customStageID.flatMap { customStagesByID[$0] }
                    .map { !$0.isTerminal } ?? application.status.isActive
                guard isActive else { return false }
            case .builtIn(let status):
                guard application.customStageID == nil && application.status == status else { return false }
            case .custom(let id):
                guard application.customStageID == id else { return false }
            case .category(let category):
                let effectiveCategory = application.customStageID.flatMap { customStagesByID[$0] }?
                    .analysisCategory ?? application.status.analysisCategory
                guard effectiveCategory == category else { return false }
            }
            if let tagFilter, application.tagIDs?.contains(tagFilter) != true { return false }
            guard !query.isEmpty else { return true }
            return companyIDs.contains(application.companyID)
                || application.projectID.map(projectIDs.contains) == true
                || application.position.localizedCaseInsensitiveContains(query)
                || application.location.localizedCaseInsensitiveContains(query)
                || application.category.localizedCaseInsensitiveContains(query)
        }
    }
}
