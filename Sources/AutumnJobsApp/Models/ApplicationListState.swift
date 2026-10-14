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
        if !filteredApplications(in: store).contains(where: { $0.id == application.id }) {
            clearFilters()
            includeArchived = application.isArchived
        }
        selectedID = application.id
    }

    @MainActor
    func filteredApplications(in store: AppStore) -> [JobApplication] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.applications
            .filter { includeArchived || !$0.isArchived }
            .filter { application in
                switch stageFilter {
                case .all: return true
                case .active: return store.isActive(application)
                case .builtIn(let status): return application.customStageID == nil && application.status == status
                case .custom(let id): return application.customStageID == id
                case .category(let category): return store.analysisCategory(for: application) == category
                }
            }
            .filter { application in
                guard let tagFilter else { return true }
                return application.tagIDs?.contains(tagFilter) == true
            }
            .filter { application in
                guard !query.isEmpty else { return true }
                return [store.company(for: application)?.name ?? "", store.project(for: application)?.name ?? "",
                        application.position, application.location, application.category]
                    .contains { $0.localizedCaseInsensitiveContains(query) }
            }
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
}
