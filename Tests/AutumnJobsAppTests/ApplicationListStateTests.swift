import XCTest
@testable import AutumnJobsApp

@MainActor
final class ApplicationListStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func fixture() throws -> AppStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApplicationListStateTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data.json")
        let company = Company(name: "Starlight Labs")
        let otherCompany = Company(name: "远山科技")
        let project = RecruitmentProject(companyID: company.id, name: "Autumn Graduate")
        let interview = CustomStage(name: "技术复试", analysisCategory: .interview)
        let terminal = CustomStage(name: "流程结束", isTerminal: true, analysisCategory: .ended)
        let tag = JobTag(name: "重点关注")
        let applications = [
            JobApplication(companyID: company.id, projectID: project.id, position: "Swift Engineer",
                           category: "Development", location: "Shanghai", appliedAt: now.addingTimeInterval(-300),
                           status: .applied, tagIDs: [tag.id], priority: .high, updatedAt: now.addingTimeInterval(-100)),
            JobApplication(companyID: company.id, projectID: project.id, position: "Platform Engineer",
                           status: .rejected, customStageID: interview.id, updatedAt: now.addingTimeInterval(-200)),
            JobApplication(companyID: otherCompany.id, position: "Product Designer", category: "Design", location: "Beijing",
                           appliedAt: now.addingTimeInterval(-100), status: .interviewing, tagIDs: [], updatedAt: now),
            JobApplication(companyID: otherCompany.id, position: "Data Analyst", status: .applied,
                           customStageID: terminal.id, tagIDs: [tag.id], priority: .high, updatedAt: now.addingTimeInterval(-300)),
            JobApplication(companyID: company.id, projectID: project.id, position: "Archived Engineer",
                           status: .interviewing, tagIDs: [tag.id], priority: .high, updatedAt: now, isArchived: true)
        ]
        let snapshot = AppSnapshot(companies: [company, otherCompany], projects: [project], applications: applications,
                                   events: [], todos: [], statusHistory: [], settings: UserSettings(),
                                   customStages: [interview, terminal], tags: [tag])
        try BackupService.encode(snapshot).write(to: url)
        return AppStore(storageURL: url, loadSampleIfEmpty: false)
    }

    func testSearchMatchesEveryFieldWithWhitespaceAndCaseFolding() throws {
        let store = try fixture()
        var state = ApplicationListState()
        let cases: [(String, Set<String>)] = [
            ("  sTaRlIgHt\n", ["Swift Engineer", "Platform Engineer"]),
            ("AUTUMN", ["Swift Engineer", "Platform Engineer"]),
            ("sWiFt", ["Swift Engineer"]),
            ("sHaNgHaI", ["Swift Engineer"]),
            ("DeVeLoPmEnT", ["Swift Engineer"]),
            ("Product", ["Product Designer"]),
            ("远山", ["Product Designer", "Data Analyst"]),
            ("不存在", [])
        ]
        for (query, expected) in cases {
            state.searchText = query
            XCTAssertEqual(Set(state.filteredApplications(in: store).map(\.position)), expected, query)
        }
        state.searchText = " \n\t "
        XCTAssertEqual(state.filteredApplications(in: store).count, 4)
    }

    func testArchiveTagStageAndSearchFiltersIntersect() throws {
        let store = try fixture()
        var state = ApplicationListState()
        state.searchText = "starlight"
        state.stageFilter = .active
        state.tagFilter = try XCTUnwrap(store.tags.first?.id)
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position), ["Swift Engineer"])

        state.includeArchived = true
        XCTAssertEqual(Set(state.filteredApplications(in: store).map(\.position)), ["Swift Engineer", "Archived Engineer"])
        state.stageFilter = .category(.interview)
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position), ["Archived Engineer"])
        state.includeArchived = false
        XCTAssertTrue(state.filteredApplications(in: store).isEmpty)
    }

    func testCustomStagesOverrideBuiltInActivityAndAnalysisCategory() throws {
        let store = try fixture()
        var state = ApplicationListState()
        state.stageFilter = .active
        XCTAssertEqual(Set(state.filteredApplications(in: store).map(\.position)),
                       ["Swift Engineer", "Platform Engineer", "Product Designer"])
        state.stageFilter = .category(.interview)
        XCTAssertEqual(Set(state.filteredApplications(in: store).map(\.position)), ["Platform Engineer", "Product Designer"])
        state.stageFilter = .builtIn(.rejected)
        XCTAssertTrue(state.filteredApplications(in: store).isEmpty)
        let interviewID = try XCTUnwrap(store.customStages.first?.id)
        state.stageFilter = .custom(interviewID)
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position), ["Platform Engineer"])

        store.updateCustomStageCategory(id: interviewID, to: .offer)
        XCTAssertNil(store.lastSaveError)
        state.stageFilter = .category(.interview)
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position), ["Product Designer"])
        state.stageFilter = .category(.offer)
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position), ["Platform Engineer"])
    }

    func testAllSortOrdersKeepTheirSecondaryOrdering() throws {
        let store = try fixture()
        var state = ApplicationListState()
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position),
                       ["Swift Engineer", "Data Analyst", "Product Designer", "Platform Engineer"])
        state.sortOrder = .updated
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position),
                       ["Product Designer", "Swift Engineer", "Platform Engineer", "Data Analyst"])
        state.sortOrder = .applied
        XCTAssertEqual(state.filteredApplications(in: store).map(\.position),
                       ["Product Designer", "Swift Engineer", "Platform Engineer", "Data Analyst"])
    }

    func testRevealUsesStoredFieldsWhenTheCallerHasAnOlderCopy() throws {
        let store = try fixture()
        var olderCopy = try XCTUnwrap(store.applications.first)
        olderCopy.position = "Old Position"
        olderCopy.isArchived = true
        var state = ApplicationListState()
        state.searchText = "Swift"
        state.stageFilter = .builtIn(.applied)
        state.reveal(olderCopy, in: store)

        XCTAssertEqual(state.selectedID, olderCopy.id)
        XCTAssertEqual(state.searchText, "Swift")
        XCTAssertEqual(state.stageFilter, .builtIn(.applied))
        XCTAssertFalse(state.includeArchived)

        state.searchText = "Old Position"
        state.reveal(olderCopy, in: store)
        XCTAssertEqual(state.searchText, "")
        XCTAssertEqual(state.stageFilter, .all)
        XCTAssertTrue(state.includeArchived)
    }

    func testRevealMissingApplicationStillClearsFiltersAndSelectsRequestedID() throws {
        let store = try fixture()
        let missing = JobApplication(companyID: try XCTUnwrap(store.companies.first?.id), position: "Missing")
        var state = ApplicationListState()
        state.searchText = "Missing"
        state.includeArchived = true
        state.sortOrder = .applied
        state.reveal(missing, in: store)

        XCTAssertEqual(state.selectedID, missing.id)
        XCTAssertFalse(state.hasFilters)
        XCTAssertEqual(state.sortOrder, .applied)
    }
}
