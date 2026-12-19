import Combine
import XCTest
@testable import AutumnJobsApp

@MainActor
final class WorkspaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func makeURL() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Workspace-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("jobs.json")
    }

    private func makeForm(_ position: String = "Swift 开发") -> ApplicationFormData {
        var form = ApplicationFormData()
        form.companyName = "Maple"
        form.position = position
        form.projectName = "校招"
        form.projectDeadline = now.addingTimeInterval(2 * 86_400)
        return form
    }

    func testBulkRelationshipLookupsIncludeIndexConstruction() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let companies = (0..<5_000).map { Company(name: "公司\($0)") }
        let apps = companies.map { JobApplication(companyID: $0.id, position: "开发") }
        let events = apps.map { ProcessEvent(applicationID: $0.id, type: .interview, title: "一面", startsAt: now) }
        try store.replace(with: AppSnapshot(companies: companies, projects: [], applications: apps, events: events,
                                            todos: [], statusHistory: [], settings: UserSettings()))
        let start = Date()
        let names = store.events.compactMap { store.application(id: $0.applicationID).flatMap(store.company(for:))?.name }
        let next = store.applications.compactMap { store.nextEvent(for: $0.id, now: now)?.id }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(names, companies.map(\.name))
        XCTAssertEqual(next, events.map(\.id))
        // Broad regression budget for debug builds. Repeated first(where:) and
        // whole-array event filtering take multiple seconds for this fixture.
        XCTAssertLessThan(elapsed, 2)
    }

    func testEditingOncePublishesOnceAndRebuildsEventIndex() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let first = store.saveApplication(data: makeForm())
        let second = store.saveApplication(data: makeForm("产品"))
        let event = try XCTUnwrap(store.saveEvent(applicationID: first, data: EventFormData(startsAt: now)))
        XCTAssertEqual(store.nextEvent(for: first, now: now)?.id, event)
        XCTAssertTrue(store.events(for: second).isEmpty)
        let todo = store.saveTodo(data: TodoFormData(applicationID: first, title: "准备"))
        var appUpdates = 0
        var eventUpdates = 0
        var todoUpdates = 0
        let subscriptions = [
            store.$applications.dropFirst().sink { _ in appUpdates += 1 },
            store.$events.dropFirst().sink { _ in eventUpdates += 1 },
            store.$todos.dropFirst().sink { _ in todoUpdates += 1 }
        ]
        store.saveApplication(id: first, data: makeForm("新岗位"))
        store.saveEvent(id: event, applicationID: second, data: EventFormData(type: .writtenTest, startsAt: now))
        store.saveTodo(id: todo, data: TodoFormData(applicationID: second, title: "笔试准备"))
        withExtendedLifetime(subscriptions) {
            XCTAssertEqual(appUpdates, 1)
            XCTAssertEqual(eventUpdates, 1)
            XCTAssertEqual(todoUpdates, 1)
        }
        XCTAssertEqual(store.application(id: first)?.position, "新岗位")
        XCTAssertTrue(store.events(for: first).isEmpty)
        XCTAssertEqual(store.nextEvent(for: second, now: now)?.id, event)
        store.deleteEvent(id: event)
        XCTAssertNil(store.nextEvent(for: second, now: now))
    }

    func testSearchMatchesSharedNamesAndExcludesArchivedApplications() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        let event = try XCTUnwrap(store.saveEvent(applicationID: id, data: EventFormData(startsAt: now)))
        let todo = store.saveTodo(data: TodoFormData(applicationID: id, title: "准备"))
        let independent = store.saveTodo(data: TodoFormData(title: "读书"))
        for query in ["  sWIFT  ", "  MAPLE\n", " 校招 "] {
            XCTAssertEqual(store.visibleTodos(scope: .open, searchText: query).map(\.id), [todo])
            XCTAssertEqual(store.schedule(scope: .week, searchText: query, now: now).count, 2)
            let matches = SearchResult.results(for: query, in: store)
            XCTAssertEqual(matches.map(\.id), [.application(id), .event(event), .todo(todo)])
        }
        store.archiveApplication(id: id)
        XCTAssertTrue(SearchResult.results(for: "Maple", in: store).isEmpty)
        XCTAssertTrue(store.schedule(scope: .all, now: now).isEmpty)
        XCTAssertEqual(store.visibleTodos(scope: .all, searchText: " ").map(\.id), [independent])
        XCTAssertEqual(SearchResult.results(for: "读书", in: store).first?.id, .todo(independent))
        XCTAssertEqual(SearchResult.results(for: "新建待办", in: store).first?.id, .newTodo)
    }

    func testScheduleKeepsSameDayOverflowAndExcludesNextMonthBoundary() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        let calendar = Calendar.current
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: now))
        for offset in [3, 1, 4, 2, 5] {
            let day = month.start.addingTimeInterval(Double(offset * 600))
            store.saveEvent(applicationID: id, data: EventFormData(title: "笔试 \(offset)", startsAt: day))
        }
        store.saveEvent(applicationID: id, data: EventFormData(title: "笔试 6", startsAt: month.end))
        let entries = store.schedule(scope: .all, searchText: "笔试", now: month.start, month: month.start)
        XCTAssertEqual(entries.map(\.title), (1...5).map { "笔试 \($0)" })
        let history = store.schedule(scope: .past, searchText: "笔试", now: month.end)
        XCTAssertEqual(history.map(\.title), entries.reversed().map(\.title))
        XCTAssertEqual(store.schedule(scope: .upcoming, searchText: "笔试", now: month.end).map(\.title), ["笔试 6"])
    }

    func testReviewWaitsForEndAndTemplatesCanPreserveText() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        var form = EventFormData(startsAt: now.addingTimeInterval(-600), endsAt: now.addingTimeInterval(600))
        store.saveEvent(applicationID: id, data: form)
        XCTAssertFalse(SmartAlertService.items(store: store, now: now).contains { $0.kind == .missingReview })
        XCTAssertTrue(SmartAlertService.items(store: store, now: now.addingTimeInterval(601)).contains { $0.kind == .missingReview })
        let template = try XCTUnwrap(InterviewReviewTemplates.all.first)
        form.questions = "我的问题"
        form.review = "我的回答"
        form.apply(template, append: true)
        XCTAssertEqual(form.questions, "我的问题\n\n" + template.questions)
        XCTAssertEqual(form.review, "我的回答\n\n" + template.review)
        form.apply(template, append: false)
        XCTAssertEqual(form.review, template.review)
        XCTAssertEqual(form.questions, template.questions)
    }

    func testDeadlineFilteringSortingAndSharedProjectDeduplication() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        var offer = makeForm()
        offer.offerDeadline = now.addingTimeInterval(3_600)
        let first = store.saveApplication(data: offer)
        let second = store.saveApplication(data: makeForm("产品"))
        var far = makeForm("设计")
        far.projectName = "春招"
        far.projectDeadline = now.addingTimeInterval(9 * 86_400)
        let third = store.saveApplication(data: far)
        var list = ApplicationListState()
        list.sortOrder = .deadline
        XCTAssertEqual(list.filteredApplications(in: store, now: now).map(\.id), [first, second, third])
        list.dueSoon = true
        XCTAssertEqual(list.filteredApplications(in: store, now: now).map(\.id), [first, second])
        XCTAssertEqual(store.schedule(scope: .week, now: now).map(\.title), ["Offer 回复截止", "网申截止"])
        XCTAssertEqual(store.schedule(scope: .week, searchText: " offer ", now: now).map(\.title), ["Offer 回复截止"])
        XCTAssertEqual(store.schedule(scope: .week, searchText: "产品", now: now).first?.applicationID, second)
        let summary = WorkspaceSummary(store: store, now: now)
        XCTAssertEqual(summary.urgentCount, 2)
        XCTAssertEqual(summary.alerts.filter(\.needsAttentionSoon).map(\.kind), [.offerDeadline, .projectDeadline])
        XCTAssertEqual(WorkspaceSummary(store: store, now: now.addingTimeInterval(3_601)).urgentCount, 1)
        store.updateStatus(applicationID: first, to: .accepted)
        XCTAssertEqual(store.schedule(scope: .week, now: now).map(\.applicationID), [second])
        store.archiveApplication(id: second)
        XCTAssertTrue(store.schedule(scope: .week, now: now).isEmpty)
        XCTAssertEqual(WorkspaceSummary(store: store, now: now).activeCount, 1)
    }

    func testDeadlineRemindersAndDisplayHaveExactLeadTimes() {
        let calendar = Calendar.current
        let deadline = JobDeadline(kind: .offer, date: now, applicationID: UUID(), projectID: nil, name: "研发")
        let reminders = deadline.reminderDates(days: [1, 3, 3, 7, 8], now: now.addingTimeInterval(-5 * 86_400))
        XCTAssertEqual(reminders.map(\.days), [1, 3])
        XCTAssertEqual(reminders.last?.date, calendar.date(byAdding: .day, value: -3, to: now))
        XCTAssertTrue(deadline.reminderDates(days: [], now: .distantPast).isEmpty)
        XCTAssertEqual(deadline.countdown(now: now), "今天截止")
        XCTAssertEqual(AppFormatters.reminderLeadTime(90), "1 小时 30 分钟")
        XCTAssertEqual(AppFormatters.reminderLeadTime(1_500), "1 天 1 小时")
    }

    func testMergeAndCSVKeepDeadlineFieldsAndProjectType() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        var form = makeForm()
        form.projectName = ""
        form.projectType = ""
        form.projectDeadline = nil
        let id = store.saveApplication(data: form)
        var incoming = makeForm()
        incoming.projectType = "暑期实习"
        incoming.offerDeadline = now
        store.mergeApplication(id: id, with: incoming)
        XCTAssertEqual(store.projects.first?.type, "暑期实习")
        let csv = CSVService.export(applications: store.applications, store: store)
        let reloaded = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        _ = try reloaded.importApplications(CSVService.decode(csv))
        XCTAssertEqual(reloaded.projects.first?.deadline, incoming.projectDeadline)
        XCTAssertEqual(reloaded.applications.first?.offerDeadline, now)
    }

    func testTrashSurvivesReloadAndRestoresChildrenWithoutRevertingSharedMetadata() throws {
        let url = makeURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = makeForm()
        let tag = store.addTag(name: "准备中", colorKey: "blue")
        form.tagIDs = [tag]
        form.customStageID = store.addCustomStage(name: "复试", colorKey: "purple", isTerminal: false)
        form.resumeVersionID = store.saveResumeVersion(data: ResumeFormData(name: "定制版"))
        let id = store.saveApplication(data: form)
        let event = try XCTUnwrap(store.saveEvent(applicationID: id, data: EventFormData(startsAt: now)))
        let todo = store.saveTodo(data: TodoFormData(applicationID: id, title: "准备"))
        let history = store.history(for: id).map(\.id)
        store.deleteApplication(id: id)
        XCTAssertNil(store.application(id: id))
        XCTAssertTrue(store.events.isEmpty && store.todos.isEmpty && store.statusHistory.isEmpty)
        XCTAssertTrue(store.companies.isEmpty && store.projects.isEmpty)
        XCTAssertTrue(store.deadlines().isEmpty)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertEqual(reloaded.deletedApplications.map(\.id), [id])
        reloaded.deleteTag(id: tag)
        reloaded.deleteCustomStage(id: try XCTUnwrap(form.customStageID))
        reloaded.deleteResumeVersion(id: try XCTUnwrap(form.resumeVersionID))
        var newer = makeForm("新岗位")
        newer.projectURL = "https://example.com/new"
        newer.companyIndustry = "新行业"
        reloaded.saveApplication(data: newer)
        XCTAssertTrue(reloaded.restoreApplication(id: id))
        XCTAssertFalse(reloaded.restoreApplication(id: id))
        let restored = try XCTUnwrap(reloaded.application(id: id))
        XCTAssertEqual(reloaded.companies.count, 1)
        XCTAssertEqual(reloaded.projects.count, 1)
        XCTAssertEqual(reloaded.project(for: restored)?.url, newer.projectURL)
        XCTAssertEqual(reloaded.company(for: restored)?.industry, newer.companyIndustry)
        XCTAssertNil(restored.customStageID)
        XCTAssertNil(restored.resumeVersionID)
        XCTAssertEqual(restored.tagIDs, [])
        XCTAssertEqual(reloaded.events(for: id).map(\.id), [event])
        XCTAssertEqual(reloaded.todos(for: id).map(\.id), [todo])
        XCTAssertEqual(reloaded.history(for: id).map(\.id), history)
        XCTAssertNoThrow(try BackupService.prepare(reloaded.currentSnapshot()))
        XCTAssertTrue(AppStore(storageURL: url).deletedApplications.isEmpty)
    }

    func testTrashRejectsInvalidBackupsAndRespectsLimits() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        store.saveEvent(applicationID: id, data: EventFormData(startsAt: now))
        let before = store.currentSnapshot()
        store.deleteApplication(id: id)
        var collision = before
        collision.deletedApplications = store.deletedApplications
        XCTAssertThrowsError(try BackupService.prepare(collision))
        let entry = try XCTUnwrap(store.deletedApplications.first)
        var invalid = store.currentSnapshot()
        invalid.deletedApplications = [DeletedApplication(
            deletedAt: now, application: entry.application, company: entry.company, project: entry.project,
            events: [ProcessEvent(applicationID: UUID(), type: .interview, title: "无效关联", startsAt: now)],
            todos: [], history: []
        )]
        XCTAssertThrowsError(try BackupService.prepare(invalid))
        XCTAssertThrowsError(try BackupService.encode(store.currentSnapshot(), limits: .init(maximumRelatedRecords: 0)))
        store.permanentlyDeleteApplication(id: id)
        XCTAssertFalse(store.restoreApplication(id: id))
        XCTAssertTrue(store.deletedApplications.isEmpty)
    }

    func testFailedRestoreRollsBackTrashAndIndexes() throws {
        let url = makeURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        store.deleteApplication(id: id)
        XCTAssertNil(store.application(id: id))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertFalse(store.restoreApplication(id: id))
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertNil(store.application(id: id))
        XCTAssertEqual(store.deletedApplications.map(\.id), [id])
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(store.restoreApplication(id: id))
        XCTAssertNotNil(store.application(id: id))
    }

    func testMenuAndDashboardPreviewsMatchSortedListsIncludingTies() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        let company = Company(name: "测试")
        let job = JobApplication(companyID: company.id, position: "产品", offerDeadline: now.addingTimeInterval(500))
        let archived = JobApplication(companyID: company.id, position: "归档", isArchived: true)
        let seconds: [Double] = [600, 300, 500, 300, 900, 750, 250, 600, 800, 600, 275, 100, 300]
        var events = seconds.map { ProcessEvent(applicationID: job.id, type: .interview, title: "面试",
                                                 startsAt: now.addingTimeInterval($0)) }
        events.append(ProcessEvent(applicationID: archived.id, type: .writtenTest, title: "归档", startsAt: now))
        events.append(ProcessEvent(applicationID: job.id, type: .other, title: "取消", startsAt: now, result: .cancelled))
        var todos = seconds.map { TodoItem(applicationID: job.id, title: "测试", dueAt: now.addingTimeInterval($0)) }
        todos[3].priority = .high
        todos.append(TodoItem(title: "独立待办", reminderMinutes: nil))
        todos.append(TodoItem(applicationID: archived.id, title: "已归档", dueAt: now))
        todos.append(TodoItem(title: "已完成", dueAt: now, isCompleted: true))
        try store.replace(with: AppSnapshot(companies: [company], projects: [], applications: [job, archived],
                                            events: events, todos: todos, statusHistory: [], settings: UserSettings()))
        let week = store.weekPreview(now: now)
        let open = store.todoPreview()
        XCTAssertEqual(week.count, seconds.count + 1)
        XCTAssertEqual(week.items.map(\.id), store.schedule(scope: .week, now: now).prefix(5).map(\.id))
        XCTAssertEqual(open.count, seconds.count + 1)
        XCTAssertEqual(open.items, Array(store.openTodos.prefix(5)))
    }

    func testSystemQueueIncludesUniqueDeadlinesAndRemovesDeletedJobs() throws {
        let store = AppStore(storageURL: makeURL(), loadSampleIfEmpty: false)
        var form = makeForm()
        form.offerDeadline = now.addingTimeInterval(10 * 86_400)
        let first = store.saveApplication(data: form)
        let second = store.saveApplication(data: makeForm("产品"))
        var settings = store.settings
        settings.deadlineReminderDays = [1, 3, 3, 7, -1]
        store.updateSettings(settings)
        let event = EventFormData(startsAt: now.addingTimeInterval(7_200), reminderMinutes: [90])
        store.saveEvent(applicationID: first, data: event)
        let plan = ReminderService.plan(store: store, now: now)
        XCTAssertEqual(plan.deferredCount, 0)
        XCTAssertEqual(plan.candidates.count, 5)
        XCTAssertEqual(Set(plan.candidates.map(\.identifier)).count, 5)
        XCTAssertTrue(try XCTUnwrap(plan.candidates.first).body.contains("1 小时 30 分钟"))
        XCTAssertEqual(plan.candidates.filter { $0.title.contains("网申截止") }.count, 1)
        XCTAssertEqual(plan.candidates.filter { $0.title.contains("Offer 回复截止") }.count, 3)
        store.deleteApplication(id: first)
        XCTAssertEqual(ReminderService.plan(store: store, now: now).candidates.count, 1)
        store.updateStatus(applicationID: second, to: .withdrawn)
        XCTAssertTrue(ReminderService.plan(store: store, now: now).candidates.isEmpty)
        XCTAssertTrue(store.restoreApplication(id: first))
        XCTAssertEqual(ReminderService.plan(store: store, now: now).candidates.count, 5)
    }

    func testBoardPriorityChangePreservesWorkflowAndSurvivesReload() throws {
        let url = makeURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = makeForm()
        form.customStageID = store.addCustomStage(name: "技术复试", colorKey: "blue", isTerminal: false)
        let id = store.saveApplication(data: form)
        let before = try XCTUnwrap(store.application(id: id))
        store.updatePriority(applicationID: id, to: .high)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let changed = try XCTUnwrap(reloaded.application(id: id))
        XCTAssertEqual(changed.priority, .high)
        XCTAssertEqual(changed.customStageID, before.customStageID)
        XCTAssertEqual(changed.status, before.status)
        XCTAssertEqual(reloaded.history(for: id).count, 1)
    }

    func testVersionThreeDataMigratesWithoutDiscardingOriginal() throws {
        let url = makeURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let id = store.saveApplication(data: makeForm())
        var old = store.currentSnapshot()
        old.schemaVersion = 3
        let raw = try BackupService.encode(old)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        var settings = try XCTUnwrap(json["settings"] as? [String: Any])
        settings.removeValue(forKey: "deadlineReminderDays")
        json["settings"] = settings
        let original = try JSONSerialization.data(withJSONObject: json)
        try original.write(to: url)
        let migrated = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let backup = url.deletingLastPathComponent().appendingPathComponent("job-data-v3-backup.json")
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(migrated.applications.first?.id, id)
        XCTAssertNil(migrated.applications.first?.offerDeadline)
        XCTAssertTrue(migrated.deletedApplications.isEmpty)
        XCTAssertEqual(migrated.settings.deadlineReminderDays, [1, 3])
        XCTAssertEqual(try BackupService.decode(Data(contentsOf: url)).schemaVersion, 4)
    }
}
