import XCTest
@testable import AutumnJobsApp

@MainActor
final class InteractionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func fixture() throws -> (AppStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("InteractionTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data.json")
        let company = Company(name: "星海科技")
        let stage = CustomStage(name: "技术复试", analysisCategory: .interview)
        let project = RecruitmentProject(companyID: company.id, name: "校园招聘", deadline: now.addingTimeInterval(172_800))
        let oldDate = now.addingTimeInterval(-30 * 86_400)
        let stale = JobApplication(companyID: company.id, projectID: project.id, position: "客户端工程师", status: .applied,
                                   priority: .high, createdAt: oldDate, updatedAt: oldDate)
        let interview = JobApplication(companyID: company.id, position: "算法工程师", appliedAt: now.addingTimeInterval(-86_400),
                                       status: .interviewing, createdAt: oldDate, updatedAt: now)
        let custom = JobApplication(companyID: company.id, position: "产品经理", status: .applied, customStageID: stage.id,
                                    createdAt: oldDate, updatedAt: now.addingTimeInterval(-60))
        let archived = JobApplication(companyID: company.id, position: "已归档岗位", status: .interviewing,
                                      createdAt: oldDate, updatedAt: now, isArchived: true)
        let event = ProcessEvent(applicationID: stale.id, type: .interview, title: "即将开始的面试", startsAt: now.addingTimeInterval(3_600))
        let review = ProcessEvent(applicationID: interview.id, type: .interview, title: "待复盘面试", startsAt: now.addingTimeInterval(-3_600))
        let snapshot = AppSnapshot(companies: [company], projects: [project], applications: [stale, interview, custom, archived],
                                   events: [event, review], todos: [], statusHistory: [], settings: UserSettings(), customStages: [stage])
        try BackupService.encode(snapshot).write(to: url)
        return (AppStore(storageURL: url, loadSampleIfEmpty: false), url)
    }

    func testUpcomingAndDeadlineAlertsPrecedeOldFollowUps() throws {
        let (store, _) = try fixture()
        let alerts = SmartAlertService.items(store: store, now: now)
        XCTAssertEqual(alerts.map(\.kind), [.upcomingEvent, .projectDeadline, .staleApplication, .missingReview])
        XCTAssertEqual(alerts.filter(\.needsAttentionSoon).count, 2)
    }

    func testPostponingPersistsWithoutChangingProgressOrHidingUrgentEvents() throws {
        let (store, url) = try fixture()
        let application = try XCTUnwrap(store.applications.first)
        store.postponeApplicationFollowUp(id: application.id, byDays: 3, now: now)
        XCTAssertNil(store.lastSaveError)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let saved = try XCTUnwrap(reloaded.application(id: application.id))
        let due = try XCTUnwrap(saved.followUpReminderAt)
        XCTAssertEqual(saved.updatedAt, application.updatedAt)
        XCTAssertEqual(saved.status, application.status)
        XCTAssertEqual(reloaded.events.count, store.events.count)
        XCTAssertFalse(SmartAlertService.items(store: reloaded, now: now).contains { $0.kind == .staleApplication })
        XCTAssertTrue(SmartAlertService.items(store: reloaded, now: now).contains { $0.kind == .upcomingEvent })
        XCTAssertFalse(SmartAlertService.items(store: reloaded, now: due.addingTimeInterval(-1)).contains { $0.applicationID == application.id && $0.kind == .staleApplication })
        XCTAssertTrue(SmartAlertService.items(store: reloaded, now: due).contains { $0.applicationID == application.id && $0.kind == .staleApplication })
    }

    func testFollowingUpClearsPostponementAndRestartsNormalInterval() throws {
        let (store, url) = try fixture()
        let id = try XCTUnwrap(store.applications.first?.id)
        store.postponeApplicationFollowUp(id: id, byDays: 20, now: now)
        store.touchApplication(id: id, now: now)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let application = try XCTUnwrap(reloaded.application(id: id))
        XCTAssertNil(application.followUpReminderAt)
        XCTAssertEqual(application.updatedAt, now)
        let due = SmartAlertService.followUpDate(for: application, staleDays: store.settings.staleDays)
        XCTAssertEqual(due, Calendar.current.date(byAdding: .day, value: 7, to: now))
        XCTAssertFalse(SmartAlertService.items(store: reloaded, now: now).contains { $0.applicationID == id && $0.kind == .staleApplication })
    }

    func testFailedPostponementRollsBackAndReportsError() throws {
        let (store, url) = try fixture()
        let original = try XCTUnwrap(store.applications.first)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        store.postponeApplicationFollowUp(id: original.id, byDays: 3, now: now)
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertEqual(store.application(id: original.id), original)
    }

    func testLegacyApplicationWithoutFollowUpDateStillDecodes() throws {
        let (store, _) = try fixture()
        let encoder = JSONEncoder()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(store.applications[0])) as? [String: Any])
        json.removeValue(forKey: "followUpReminderAt")
        let legacy = try JSONDecoder().decode(JobApplication.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.followUpReminderAt)
        XCTAssertEqual(legacy.id, store.applications[0].id)
    }

    func testDashboardCategoryIncludesCustomStagesAndMatchesMetricCount() throws {
        let (store, _) = try fixture()
        var state = ApplicationListState()
        state.searchText = "不会匹配"
        state.tagFilter = UUID()
        state.includeArchived = true
        state.show(.category(.interview))
        XCTAssertEqual(state.filteredApplications(in: store).count, store.applicationCount(in: .interview))
        XCTAssertEqual(Set(state.filteredApplications(in: store).map(\.position)), ["算法工程师", "产品经理"])
        XCTAssertNil(state.selectedID)
    }

    func testRevealingHiddenApplicationClearsConflictingFilters() throws {
        let (store, _) = try fixture()
        var state = ApplicationListState()
        state.searchText = "算法"
        state.stageFilter = .builtIn(.interviewing)
        state.sortOrder = .updated
        let target = store.applications[0]
        state.reveal(target, in: store)
        XCTAssertEqual(state.selectedID, target.id)
        XCTAssertTrue(state.filteredApplications(in: store).contains { $0.id == target.id })
        XCTAssertEqual(state.sortOrder, .updated)
        XCTAssertFalse(state.hasFilters)
    }

    func testRevealingVisibleApplicationPreservesSearchAndFilter() throws {
        let (store, _) = try fixture()
        var state = ApplicationListState()
        state.searchText = "  算法  "
        state.stageFilter = .category(.interview)
        state.reveal(store.applications[1], in: store)
        XCTAssertEqual(state.searchText, "  算法  ")
        XCTAssertEqual(state.stageFilter, .category(.interview))
        XCTAssertEqual(state.filteredApplications(in: store).map(\.id), [store.applications[1].id])
    }

    func testArchivedDeepLinkAndRecentApplicationSorting() throws {
        let (store, _) = try fixture()
        var state = ApplicationListState()
        state.reveal(store.applications[3], in: store)
        XCTAssertTrue(state.includeArchived)
        XCTAssertEqual(state.selectedID, store.applications[3].id)
        state.show(.all)
        state.sortOrder = .applied
        XCTAssertEqual(state.filteredApplications(in: store).first?.id, store.applications[1].id)
        state.sortOrder = .priority
        XCTAssertEqual(state.filteredApplications(in: store).first?.id, store.applications[0].id)
    }

    func testReturningAfterFilterOptionsWereRemovedKeepsSearchUsable() throws {
        let (store, _) = try fixture()
        var state = ApplicationListState()
        state.stageFilter = .custom(UUID())
        state.tagFilter = UUID()
        state.searchText = "算法"
        state.validateFilters(in: store)
        XCTAssertEqual(state.stageFilter, .all)
        XCTAssertNil(state.tagFilter)
        XCTAssertEqual(state.searchText, "算法")
        XCTAssertEqual(state.filteredApplications(in: store).count, 1)
    }
}
