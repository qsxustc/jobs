import XCTest
@testable import AutumnJobsApp

@MainActor
final class AppStoreTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AutumnJobsTests-\(UUID().uuidString)")
            .appendingPathComponent("data.json")
    }

    func testApplicationEventTodoAndPersistence() throws {
        let url = temporaryURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)

        var applicationForm = ApplicationFormData()
        applicationForm.companyName = "测试科技"
        applicationForm.projectName = "2027 秋招"
        applicationForm.position = "macOS 开发工程师"
        applicationForm.status = .applied
        applicationForm.appliedAt = Date()
        applicationForm.salary = "20-30K"
        applicationForm.offerSalary = "35K × 16"
        let applicationID = store.saveApplication(data: applicationForm)

        XCTAssertEqual(store.companies.count, 1)
        XCTAssertEqual(store.projects.count, 1)
        XCTAssertEqual(store.applications.count, 1)
        XCTAssertEqual(store.history(for: applicationID).count, 1)

        var eventForm = EventFormData()
        eventForm.title = "一面"
        eventForm.round = 1
        store.saveEvent(applicationID: applicationID, data: eventForm)
        XCTAssertEqual(store.events(for: applicationID).count, 1)
        XCTAssertEqual(store.application(id: applicationID)?.status, .interviewing)

        var todoForm = TodoFormData()
        todoForm.applicationID = applicationID
        todoForm.title = "准备项目介绍"
        let todoID = store.saveTodo(data: todoForm)
        store.toggleTodo(id: todoID)
        XCTAssertTrue(store.todos.first?.isCompleted == true)

        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertEqual(reloaded.applications.count, 1)
        XCTAssertEqual(reloaded.events.count, 1)
        XCTAssertEqual(reloaded.todos.count, 1)
        XCTAssertEqual(reloaded.company(for: reloaded.applications[0])?.name, "测试科技")
        XCTAssertEqual(reloaded.applications[0].salary, "20-30K")
        XCTAssertEqual(reloaded.applications[0].offerSalary, "35K × 16")
    }

    func testStatusHistoryOnlyChangesForNewStatus() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "状态测试公司"
        form.position = "产品经理"
        form.status = .applied
        let id = store.saveApplication(data: form)

        store.updateStatus(applicationID: id, to: .applied)
        XCTAssertEqual(store.history(for: id).count, 1)

        store.updateStatus(applicationID: id, to: .screening)
        XCTAssertEqual(store.history(for: id).count, 2)
        XCTAssertEqual(store.history(for: id).first?.fromStatus, .applied)
        XCTAssertEqual(store.history(for: id).first?.toStatus, .screening)
    }

    func testCSVDecodingHandlesQuotedFields() throws {
        let csv = "公司,招聘项目,岗位,当前状态,优先级,备注\r\n测试公司,秋招,研发工程师,已投递,高,\"包含,逗号的备注\""
        let forms = try CSVService.decode(Data(csv.utf8))

        XCTAssertEqual(forms.count, 1)
        guard let first = forms.first else { return }
        XCTAssertEqual(first.companyName, "测试公司")
        XCTAssertEqual(first.status, .applied)
        XCTAssertEqual(first.priority, .high)
        XCTAssertEqual(first.offerSalary, "")
        XCTAssertEqual(first.notes, "包含,逗号的备注")
    }

    func testCSVExportRoundTripsCRLFInsideNotes() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "换行测试公司"
        form.position = "研发工程师"
        form.salary = "25-35K"
        form.offerSalary = "40K × 15 + 签字费"
        form.notes = "第一行\r\n第二行"
        store.saveApplication(data: form)

        let exported = CSVService.export(applications: store.applications, store: store)
        let decoded = try CSVService.decode(exported)

        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.salary, form.salary)
        XCTAssertEqual(decoded.first?.offerSalary, form.offerSalary)
        XCTAssertEqual(decoded.first?.notes, form.notes)
    }

    func testCSVExportImportUsesMatchingSecondPrecisionForDuplicates() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "去重测试公司"
        form.projectName = "秋招"
        form.position = "客户端工程师"
        form.appliedAt = Date(timeIntervalSince1970: 2_000_000_000.75)
        store.saveApplication(data: form)

        let exported = CSVService.export(applications: store.applications, store: store)
        let decoded = try CSVService.decode(exported)
        let result = try store.importApplications(decoded)

        XCTAssertEqual(result.importedCount, 0)
        XCTAssertEqual(result.skippedDuplicateCount, 1)
        XCTAssertEqual(store.applications.count, 1)
    }

    func testMailNoticeParserExtractsChineseInterviewNotice() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 8,
            day: 13,
            hour: 10
        )))
        let mail = """
        主题：【星海科技】2027 届校园招聘一面邀请
        公司名称：星海科技
        应聘岗位：macOS 开发工程师
        您好，邀请您参加第一轮面试，安排如下：
        面试时间：2026年8月18日 下午2:30-3:30
        面试形式：腾讯会议
        会议链接：https://meeting.example.com/abc
        联系人：王老师
        """

        let result = MailNoticeParser.analyze(mail, now: now, calendar: calendar)

        XCTAssertTrue(result.isLikelyNotice)
        XCTAssertEqual(result.type, .interview)
        XCTAssertEqual(result.companyName, "星海科技")
        XCTAssertEqual(result.position, "macOS 开发工程师")
        XCTAssertEqual(result.round, 1)
        XCTAssertEqual(result.format, .online)
        XCTAssertEqual(result.meetingURL, "https://meeting.example.com/abc")
        XCTAssertEqual(result.interviewer, "王老师")
        let startsAt = try XCTUnwrap(result.startsAt)
        XCTAssertEqual(calendar.component(.hour, from: startsAt), 14)
        XCTAssertEqual(calendar.component(.minute, from: startsAt), 30)
        let endsAt = try XCTUnwrap(result.endsAt)
        XCTAssertEqual(calendar.component(.hour, from: endsAt), 15)
        XCTAssertEqual(calendar.component(.minute, from: endsAt), 30)
        XCTAssertGreaterThanOrEqual(result.confidence, 80)
    }

    func testMailNoticeParserExtractsCompanyAndPositionFromInvitationSentence() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 2,
            hour: 10
        )))
        let mail = "您好！欢迎您应聘海信集团，现邀请您就 信动力T计划-算法工程师（大模型）职位进行面试，具体信息如下：面试日期: 2026-09-03"

        let result = MailNoticeParser.analyze(mail, now: now, calendar: calendar)

        XCTAssertTrue(result.isLikelyNotice)
        XCTAssertEqual(result.companyName, "海信集团")
        XCTAssertEqual(result.companyCandidates.first, "海信集团")
        XCTAssertEqual(result.position, "信动力T计划-算法工程师（大模型）")
        XCTAssertEqual(result.title, "面试")
        let startsAt = try XCTUnwrap(result.startsAt)
        XCTAssertEqual(calendar.component(.year, from: startsAt), 2026)
        XCTAssertEqual(calendar.component(.month, from: startsAt), 9)
        XCTAssertEqual(calendar.component(.day, from: startsAt), 3)
    }

    func testMailNoticeMatcherRanksExistingCompanyAndPosition() {
        let hisense = Company(name: "海信")
        let haier = Company(name: "海尔集团")
        let largeModel = JobApplication(companyID: hisense.id, position: "算法工程师（大模型）")
        let vision = JobApplication(companyID: hisense.id, position: "算法工程师（视觉）")
        let other = JobApplication(companyID: haier.id, position: "算法工程师（大模型）")
        var analysis = MailNoticeAnalysis()
        analysis.companyName = "海信集团"
        analysis.companyCandidates = ["海信集团"]
        analysis.position = "信动力T计划-算法工程师（大模型）"
        analysis.sourceText = "欢迎您应聘海信集团，现邀请您参加算法工程师（大模型）职位面试。"

        let matches = MailNoticeMatchingService.rankedApplicationMatches(
            for: analysis,
            applications: [vision, other, largeModel],
            companies: [haier, hisense]
        )

        XCTAssertEqual(matches.first?.applicationID, largeModel.id)
        XCTAssertEqual(MailNoticeMatchingService.automaticApplicationID(from: matches), largeModel.id)
    }

    func testMailNoticeMatcherOffersCandidatesWhenCompanyCouldNotBeParsed() {
        let hisense = Company(name: "海信")
        let haier = Company(name: "海尔集团")
        let first = JobApplication(companyID: hisense.id, position: "算法工程师")
        let second = JobApplication(companyID: hisense.id, position: "产品经理")
        var analysis = MailNoticeAnalysis()
        analysis.sourceText = "海信集团招聘流程更新，请查看后续安排。"

        let matches = MailNoticeMatchingService.rankedApplicationMatches(
            for: analysis,
            applications: [first, second],
            companies: [hisense, haier]
        )
        let suggestions = MailNoticeMatchingService.suggestedCompanyNames(
            for: analysis,
            companies: [haier, hisense],
            query: ""
        )

        XCTAssertEqual(Set(matches.map(\.applicationID)), Set([first.id, second.id]))
        XCTAssertNil(MailNoticeMatchingService.automaticApplicationID(from: matches))
        XCTAssertEqual(suggestions.first, "海信")
    }

    func testMailNoticeParserInfersNextYearAndDefaultsMissingTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 12,
            day: 30,
            hour: 12
        )))

        let result = MailNoticeParser.analyze(
            "主题：在线测评通知\n请于1月2日参加在线测评，作答链接：https://exam.example.com/a",
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(result.type, .assessment)
        XCTAssertEqual(result.format, .online)
        let startsAt = try XCTUnwrap(result.startsAt)
        XCTAssertEqual(calendar.component(.year, from: startsAt), 2027)
        XCTAssertEqual(calendar.component(.hour, from: startsAt), 9)
        XCTAssertTrue(result.warnings.contains { $0.contains("09:00") })
    }

    func testMailNoticeParserDoesNotTreatRejectionAsNewSchedule() {
        let mail = """
        主题：面试结果通知
        感谢您参加本次面试。很遗憾，您未通过本轮面试，招聘流程终止。
        """

        let result = MailNoticeParser.analyze(mail)

        XCTAssertFalse(result.isLikelyNotice)
        XCTAssertTrue(result.warnings.contains { $0.contains("结果通知") })
    }

    func testDuplicateEventDetectionUsesApplicationTypeAndMinuteTolerance() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var applicationForm = ApplicationFormData()
        applicationForm.companyName = "重复检测公司"
        applicationForm.position = "算法工程师"
        let applicationID = store.saveApplication(data: applicationForm)

        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var eventForm = EventFormData()
        eventForm.type = .interview
        eventForm.startsAt = start
        let eventID = store.saveEvent(applicationID: applicationID, data: eventForm)

        XCTAssertEqual(
            store.duplicateEvent(
                applicationID: applicationID,
                type: .interview,
                startsAt: start.addingTimeInterval(45)
            )?.id,
            eventID
        )
        XCTAssertNil(store.duplicateEvent(
            applicationID: applicationID,
            type: .writtenTest,
            startsAt: start
        ))
        XCTAssertNil(store.duplicateEvent(
            applicationID: applicationID,
            type: .interview,
            startsAt: start.addingTimeInterval(61)
        ))

        eventForm.result = .cancelled
        store.saveEvent(id: eventID, applicationID: applicationID, data: eventForm)
        XCTAssertNil(store.duplicateEvent(
            applicationID: applicationID,
            type: .interview,
            startsAt: start
        ))
    }

    func testReminderTriggerPreservesSeconds() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2030,
            month: 5,
            day: 6,
            hour: 7,
            minute: 8,
            second: 37
        )))

        let components = ReminderService.triggerDateComponents(for: date, calendar: calendar)

        XCTAssertEqual(components.second, 37)
    }

    func testBackupRoundTrip() throws {
        let company = Company(name: "备份公司")
        let snapshot = AppSnapshot(
            companies: [company],
            projects: [],
            applications: [JobApplication(
                companyID: company.id,
                position: "备份岗位",
                offerSalary: "36K × 16"
            )],
            events: [],
            todos: [],
            statusHistory: [],
            settings: UserSettings(staleDays: 10)
        )
        let restored = try BackupService.decode(BackupService.encode(snapshot))
        XCTAssertEqual(restored.companies.first?.name, "备份公司")
        XCTAssertEqual(restored.applications.first?.offerSalary, "36K × 16")
        XCTAssertEqual(restored.settings.staleDays, 10)
    }

    func testVersionTwoBackupWithoutOfferSalaryMigratesWithEmptyDefault() throws {
        let companyID = UUID()
        let applicationID = UUID()
        let legacyData = Data("""
        {
          "schemaVersion": 2,
          "companies": [{
            "id": "\(companyID.uuidString)",
            "name": "旧版 Offer 公司",
            "industry": "",
            "nature": "",
            "website": "",
            "recruitmentURL": "",
            "notes": "",
            "createdAt": "2026-08-25T00:00:00Z"
          }],
          "projects": [],
          "applications": [{
            "id": "\(applicationID.uuidString)",
            "companyID": "\(companyID.uuidString)",
            "position": "旧版岗位",
            "category": "",
            "department": "",
            "location": "",
            "jdURL": "",
            "channel": "官网",
            "referrer": "",
            "status": "Offer",
            "priority": "中",
            "salary": "20-30K",
            "notes": "",
            "createdAt": "2026-08-25T00:00:00Z",
            "updatedAt": "2026-08-25T00:00:00Z",
            "isArchived": false
          }],
          "events": [],
          "todos": [],
          "statusHistory": [],
          "settings": {}
        }
        """.utf8)

        let restored = try BackupService.decode(legacyData)

        XCTAssertEqual(restored.schemaVersion, AppSnapshot.currentSchemaVersion)
        XCTAssertEqual(restored.applications.first?.salary, "20-30K")
        XCTAssertEqual(restored.applications.first?.offerSalary, "")
        XCTAssertTrue(String(decoding: try BackupService.encode(restored), as: UTF8.self).contains("\"offerSalary\""))

        let storageURL = temporaryURL()
        try FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try legacyData.write(to: storageURL)
        let store = AppStore(storageURL: storageURL, loadSampleIfEmpty: false)

        XCTAssertEqual(store.applications.first?.offerSalary, "")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: storageURL.deletingLastPathComponent()
                .appendingPathComponent("job-data-v2-backup.json").path
        ))
        let migratedData = try Data(contentsOf: storageURL)
        let migratedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: migratedData) as? [String: Any]
        )
        XCTAssertEqual(migratedJSON["schemaVersion"] as? Int, AppSnapshot.currentSchemaVersion)
        let migratedApplications = try XCTUnwrap(
            migratedJSON["applications"] as? [[String: Any]]
        )
        XCTAssertEqual(migratedApplications.first?["offerSalary"] as? String, "")
    }

    func testOfferSalarySurvivesEditingAndMergeRules() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "Offer 测试公司"
        form.position = "研发工程师"
        form.offerSalary = "35K × 16"
        let applicationID = store.saveApplication(data: form)

        var edited = store.formData(for: try XCTUnwrap(store.application(id: applicationID)))
        XCTAssertEqual(edited.offerSalary, "35K × 16")
        edited.offerSalary = "38K × 16"
        store.saveApplication(id: applicationID, data: edited)

        var incoming = ApplicationFormData()
        incoming.companyName = edited.companyName
        incoming.position = edited.position
        incoming.offerSalary = "不会覆盖已有 Offer"
        store.mergeApplication(id: applicationID, with: incoming)
        XCTAssertEqual(store.application(id: applicationID)?.offerSalary, "38K × 16")

        edited = store.formData(for: try XCTUnwrap(store.application(id: applicationID)))
        edited.offerSalary = ""
        store.saveApplication(id: applicationID, data: edited)
        store.mergeApplication(id: applicationID, with: incoming)
        XCTAssertEqual(store.application(id: applicationID)?.offerSalary, incoming.offerSalary)
    }

    func testBackgroundIdleSettingIsBackwardCompatibleAndSanitized() throws {
        let legacyData = Data(#"{"notificationsEnabled":true,"staleDays":10,"defaultReminderMinutes":120}"#.utf8)
        let decoded = try JSONDecoder().decode(UserSettings.self, from: legacyData)
        XCTAssertEqual(decoded.backgroundIdleMinutes, 15)

        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        store.updateSettings(UserSettings(backgroundIdleMinutes: 999))
        XCTAssertEqual(store.settings.backgroundIdleMinutes, 15)

        store.updateSettings(UserSettings(backgroundIdleMinutes: 0))
        XCTAssertEqual(store.settings.backgroundIdleMinutes, 0)
    }

    func testBackgroundIdleExitRechecksVisibleWindowsAfterDelay() async {
        let recheckedVisibility = expectation(description: "退出前重新检查窗口")
        var visibilityCheckCount = 0
        var didTerminate = false
        let service = BackgroundIdleService(
            hasVisibleWindows: {
                visibilityCheckCount += 1
                if visibilityCheckCount == 2 {
                    recheckedVisibility.fulfill()
                    return true
                }
                return false
            },
            sleep: { _ in },
            terminate: { didTerminate = true }
        )
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        service.attach(store: store)

        service.scheduleIdleExitIfNeeded()
        await fulfillment(of: [recheckedVisibility], timeout: 1)

        XCTAssertEqual(visibilityCheckCount, 2)
        XCTAssertFalse(didTerminate)
    }

    func testBackgroundIdleExitTerminatesWhenWindowsRemainClosed() async {
        let terminated = expectation(description: "后台闲置后退出")
        let service = BackgroundIdleService(
            hasVisibleWindows: { false },
            sleep: { _ in },
            terminate: { terminated.fulfill() }
        )
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        service.attach(store: store)

        service.scheduleIdleExitIfNeeded()
        await fulfillment(of: [terminated], timeout: 1)
    }

    func testReopenRestoresClosedWindowButDoesNotDuplicateVisibleWindow() {
        let service = BackgroundIdleService(
            hasVisibleWindows: { false },
            sleep: { _ in },
            terminate: {}
        )
        var openCount = 0
        service.openMainWindow = { openCount += 1 }

        XCTAssertFalse(service.handleReopen(hasVisibleWindows: false))
        XCTAssertEqual(openCount, 1)
        XCTAssertTrue(service.handleReopen(hasVisibleWindows: true))
        XCTAssertEqual(openCount, 1)
        XCTAssertFalse(service.handleReopen(hasVisibleWindows: false))
        XCTAssertEqual(openCount, 2)
    }

    func testIdleTimerDoesNotRetainReleasedService() async {
        let sleeping = expectation(description: "退出计时器正在等待")
        let cancelled = expectation(description: "对象释放时取消计时器")
        var service: BackgroundIdleService? = BackgroundIdleService(
            hasVisibleWindows: { false },
            sleep: { _ in
                sleeping.fulfill()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    cancelled.fulfill()
                    throw error
                }
            },
            terminate: { XCTFail("已释放的服务不应退出应用") }
        )
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        service?.attach(store: store)
        service?.scheduleIdleExitIfNeeded()
        await fulfillment(of: [sleeping], timeout: 1)

        weak var releasedService = service
        service = nil
        XCTAssertNil(releasedService)
        // Clean up the task too if the lifetime assertion regresses.
        releasedService?.handleReopen(hasVisibleWindows: true)
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testReopenBeforeSceneRegistrationUsesSystemHandling() {
        let service = BackgroundIdleService(
            hasVisibleWindows: { false },
            sleep: { _ in },
            terminate: {}
        )
        XCTAssertTrue(service.handleReopen(hasVisibleWindows: false))
    }

    func testReopenCancelsIdleExitBeforeRestoredWindowBecomesVisible() async {
        let sleeping = expectation(description: "闲置计时开始")
        let resumed = expectation(description: "取消后的计时返回")
        var continuation: CheckedContinuation<Void, Never>?
        var didTerminate = false
        let service = BackgroundIdleService(
            hasVisibleWindows: { false },
            sleep: { _ in
                await withCheckedContinuation {
                    continuation = $0
                    sleeping.fulfill()
                }
                resumed.fulfill()
            },
            terminate: { didTerminate = true }
        )
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        service.attach(store: store)
        service.openMainWindow = {}
        service.scheduleIdleExitIfNeeded()
        await fulfillment(of: [sleeping], timeout: 1)

        service.handleReopen(hasVisibleWindows: false)
        continuation?.resume()
        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertFalse(didTerminate)
    }

    func testVersionOneSnapshotMigratesWithoutLosingApplications() throws {
        let url = temporaryURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let company = Company(name: "旧版数据公司")
        let application = JobApplication(companyID: company.id, position: "旧版岗位", status: .applied)
        let oldSnapshot = AppSnapshot(
            schemaVersion: 1,
            companies: [company],
            projects: [],
            applications: [application],
            events: [],
            todos: [],
            statusHistory: [],
            settings: UserSettings(),
            customStages: nil,
            tags: nil,
            resumeVersions: nil
        )
        try BackupService.encode(oldSnapshot).write(to: url)

        let migrated = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertEqual(migrated.applications.first?.position, "旧版岗位")
        XCTAssertFalse(migrated.tags.isEmpty)
        XCTAssertEqual(migrated.resumeVersions.first?.isDefault, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("job-data-v1-backup.json").path))

        let savedSnapshot = try BackupService.decode(Data(contentsOf: url))
        XCTAssertEqual(savedSnapshot.schemaVersion, AppSnapshot.currentSchemaVersion)
    }

    func testFailedVersionOneMigrationKeepsLoadedDataForRetry() throws {
        let url = temporaryURL()
        let directory = url.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let company = Company(name: "迁移重试公司")
        let application = JobApplication(companyID: company.id, position: "不能丢失的岗位", status: .applied)
        let oldSnapshot = AppSnapshot(
            schemaVersion: 1,
            companies: [company],
            projects: [],
            applications: [application],
            events: [],
            todos: [],
            statusHistory: [],
            settings: UserSettings(),
            customStages: nil,
            tags: nil,
            resumeVersions: nil
        )
        try BackupService.encode(oldSnapshot).write(to: url)
        let backupURL = directory.appendingPathComponent("job-data-v1-backup.json")
        try BackupService.encode(oldSnapshot).write(to: backupURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)

        XCTAssertEqual(store.applications.map(\.position), ["不能丢失的岗位"])
        XCTAssertTrue(store.lastSaveError?.contains("保存失败") == true)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var newForm = ApplicationFormData()
        newForm.companyName = "新公司"
        newForm.position = "新岗位"
        store.saveApplication(data: newForm)

        XCTAssertEqual(Set(store.applications.map(\.position)), ["不能丢失的岗位", "新岗位"])
        XCTAssertNil(store.lastSaveError)
        let savedSnapshot = try BackupService.decode(Data(contentsOf: url))
        XCTAssertEqual(Set(savedSnapshot.applications.map(\.position)), ["不能丢失的岗位", "新岗位"])
    }

    func testDeletingApplicationsRemovesOnlyOrphanedCompaniesAndProjects() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var first = ApplicationFormData()
        first.companyName = "清理测试公司"
        first.companyIndustry = "不应复活的行业"
        first.companyWebsite = "https://stale.example"
        first.projectName = "共同项目"
        first.projectURL = "https://stale.example/project"
        first.position = "岗位一"
        let firstID = store.saveApplication(data: first)

        var second = first
        second.position = "岗位二"
        let secondID = store.saveApplication(data: second)

        store.deleteApplication(id: firstID)
        XCTAssertEqual(store.companies.count, 1)
        XCTAssertEqual(store.projects.count, 1)

        store.deleteApplication(id: secondID)
        XCTAssertTrue(store.companies.isEmpty)
        XCTAssertTrue(store.projects.isEmpty)

        var replacement = ApplicationFormData()
        replacement.companyName = first.companyName.lowercased()
        replacement.projectName = first.projectName.lowercased()
        replacement.position = "新岗位"
        let replacementID = store.saveApplication(data: replacement)
        let savedReplacement = try XCTUnwrap(store.application(id: replacementID))

        XCTAssertEqual(store.company(for: savedReplacement)?.industry, "")
        XCTAssertEqual(store.company(for: savedReplacement)?.website, "")
        XCTAssertEqual(store.project(for: savedReplacement)?.url, "")
    }

    func testCustomStageTagsAndResumeAssociations() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        let stageID = store.addCustomStage(name: "等待 HC", colorKey: "orange", isTerminal: false)
        let tagID = store.addTag(name: "重点", colorKey: "red")
        let resumeID = store.saveResumeVersion(data: ResumeFormData(name: "后端简历 V2", target: "后端"))

        var form = ApplicationFormData()
        form.companyName = "关联测试公司"
        form.position = "后端工程师"
        form.customStageID = stageID
        form.tagIDs = [tagID]
        form.resumeVersionID = resumeID
        let applicationID = store.saveApplication(data: form)
        guard let application = store.application(id: applicationID) else {
            return XCTFail("Expected saved application")
        }

        XCTAssertEqual(store.effectiveStatusName(for: application), "等待 HC")
        XCTAssertEqual(store.tags(for: application).first?.name, "重点")
        XCTAssertEqual(store.resumeVersion(for: application)?.name, "后端简历 V2")

        store.updateStatus(applicationID: applicationID, to: .offer)
        XCTAssertNil(store.application(id: applicationID)?.customStageID)
        XCTAssertEqual(store.history(for: applicationID).first?.fromCustomName, "等待 HC")

        store.deleteTag(id: tagID)
        store.deleteResumeVersion(id: resumeID)
        XCTAssertTrue(store.application(id: applicationID)?.tagIDs?.isEmpty == true)
        XCTAssertNil(store.application(id: applicationID)?.resumeVersionID)
    }

    func testCustomStageAnalysisCategoryDrivesSharedMetricsAndPersists() throws {
        let url = temporaryURL()
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let stageID = store.addCustomStage(
            name: "等待面试安排",
            colorKey: "purple",
            isTerminal: false,
            analysisCategory: .interview
        )
        var form = ApplicationFormData()
        form.companyName = "分析分类测试公司"
        form.position = "研发工程师"
        form.status = .toApply
        form.customStageID = stageID
        let applicationID = store.saveApplication(data: form)
        let application = try XCTUnwrap(store.application(id: applicationID))

        XCTAssertEqual(store.analysisCategory(for: application), .interview)
        XCTAssertEqual(store.applicationCount(in: .interview), 1)
        XCTAssertTrue(store.isSubmitted(application))
        XCTAssertTrue(store.hasResponse(application))

        store.updateCustomStageCategory(id: stageID, to: .offer)
        XCTAssertEqual(store.applicationCount(in: .interview), 0)
        XCTAssertEqual(store.applicationCount(in: .offer), 1)

        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertEqual(reloaded.customStage(id: stageID)?.analysisCategory, .offer)
    }

    func testLegacyCustomStageGetsBackwardCompatibleAnalysisCategory() throws {
        let terminalID = UUID()
        let terminalJSON = Data("""
        {"id":"\(terminalID.uuidString)","name":"旧版结束状态","isTerminal":true}
        """.utf8)
        let openID = UUID()
        let openJSON = Data("""
        {"id":"\(openID.uuidString)","name":"旧版进行中状态","isTerminal":false}
        """.utf8)

        XCTAssertEqual(try JSONDecoder().decode(CustomStage.self, from: terminalJSON).analysisCategory, .ended)
        XCTAssertEqual(try JSONDecoder().decode(CustomStage.self, from: openJSON).analysisCategory, .submitted)
    }

    func testSmartAlertsFindOverdueTodoAndMissingReview() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var applicationForm = ApplicationFormData()
        applicationForm.companyName = "提醒测试公司"
        applicationForm.position = "客户端工程师"
        let applicationID = store.saveApplication(data: applicationForm)

        var todo = TodoFormData()
        todo.applicationID = applicationID
        todo.title = "逾期准备事项"
        todo.dueAt = Date().addingTimeInterval(-3_600)
        store.saveTodo(data: todo)

        var event = EventFormData()
        event.type = .interview
        event.title = "一面"
        event.startsAt = Date().addingTimeInterval(-7_200)
        event.result = .completed
        event.review = ""
        store.saveEvent(applicationID: applicationID, data: event)

        let alerts = SmartAlertService.items(store: store)
        XCTAssertTrue(alerts.contains { $0.kind == .overdueTodo })
        XCTAssertTrue(alerts.contains { $0.kind == .missingReview })
    }

    func testPostponingOverdueTodoReschedulesItAndClearsAlert() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15, hour: 10)))
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var todo = TodoFormData()
        todo.title = "延期测试待办"
        todo.dueAt = calendar.date(byAdding: .hour, value: -2, to: now)
        let todoID = store.saveTodo(data: todo)

        XCTAssertTrue(SmartAlertService.items(store: store, now: now).contains { $0.todoID == todoID })
        store.postponeTodo(id: todoID, byDays: 3, from: now, calendar: calendar)

        XCTAssertEqual(store.todos.first { $0.id == todoID }?.dueAt, calendar.date(byAdding: .day, value: 3, to: now))
        XCTAssertFalse(SmartAlertService.items(store: store, now: now).contains { $0.todoID == todoID })
    }

    func testUpcomingEventsExcludeFinishedCancelledAndArchivedItems() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var applicationForm = ApplicationFormData()
        applicationForm.companyName = "日程测试公司"
        applicationForm.position = "工程师"
        let applicationID = store.saveApplication(data: applicationForm)

        for result in [EventResult.scheduled, .pending, .completed, .passed, .failed, .cancelled] {
            var event = EventFormData()
            event.title = result.rawValue
            event.startsAt = Date().addingTimeInterval(86_400)
            event.result = result
            store.saveEvent(applicationID: applicationID, data: event)
        }

        XCTAssertEqual(Set(store.upcomingEvents.map(\.result)), [.scheduled, .pending])
        store.archiveApplication(id: applicationID)
        XCTAssertTrue(store.upcomingEvents.isEmpty)
    }

    func testEditingEventNormalizesValuesAndMovesAssociation() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var first = ApplicationFormData()
        first.companyName = "甲公司"
        first.position = "甲岗位"
        let firstID = store.saveApplication(data: first)
        var second = ApplicationFormData()
        second.companyName = "乙公司"
        second.position = "乙岗位"
        let secondID = store.saveApplication(data: second)

        var event = EventFormData()
        event.title = "  一面  "
        event.startsAt = Date().addingTimeInterval(7_200)
        event.endsAt = event.startsAt.addingTimeInterval(-3_600)
        event.reminderMinutes = [120, 120, -1, 15]
        let eventID = store.saveEvent(applicationID: firstID, data: event)
        store.saveEvent(id: eventID, applicationID: secondID, data: event)

        let saved = store.events.first { $0.id == eventID }
        XCTAssertEqual(saved?.applicationID, secondID)
        XCTAssertEqual(saved?.title, "一面")
        XCTAssertEqual(saved?.endsAt, event.startsAt)
        XCTAssertEqual(saved?.reminderMinutes, [120, 15])
        XCTAssertTrue(store.events(for: firstID).isEmpty)
    }

    func testScheduledInterviewKeepsCustomStage() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        let stageID = store.addCustomStage(name: "等待安排", colorKey: "orange", isTerminal: false)
        var application = ApplicationFormData()
        application.companyName = "自定义流程公司"
        application.position = "研发"
        application.customStageID = stageID
        let applicationID = store.saveApplication(data: application)

        var event = EventFormData()
        event.startsAt = Date().addingTimeInterval(86_400)
        store.saveEvent(applicationID: applicationID, data: event)

        XCTAssertEqual(store.application(id: applicationID)?.customStageID, stageID)
    }

    func testTodoAndReferenceInputsAreSanitized() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var todo = TodoFormData()
        todo.applicationID = UUID()
        todo.title = "  整理材料  "
        todo.dueAt = nil
        todo.reminderMinutes = 120
        let todoID = store.saveTodo(data: todo)

        let savedTodo = store.todos.first { $0.id == todoID }
        XCTAssertEqual(savedTodo?.title, "整理材料")
        XCTAssertNil(savedTodo?.applicationID)
        XCTAssertNil(savedTodo?.reminderMinutes)

        var application = ApplicationFormData()
        application.companyName = "引用测试公司"
        application.position = "岗位"
        application.customStageID = UUID()
        application.tagIDs = [UUID()]
        application.resumeVersionID = UUID()
        let applicationID = store.saveApplication(data: application)
        XCTAssertNil(store.application(id: applicationID)?.customStageID)
        XCTAssertTrue(store.application(id: applicationID)?.tagIDs?.isEmpty == true)
        XCTAssertNil(store.application(id: applicationID)?.resumeVersionID)
    }

    func testDuplicateLabelsAndDuplicateCSVHeadersAreHandled() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        let firstStageID = store.addCustomStage(name: "等待 HC", colorKey: "orange", isTerminal: false)
        let duplicateStageID = store.addCustomStage(name: "  等待 hc  ", colorKey: "red", isTerminal: true)
        let firstTagID = store.addTag(name: "重点", colorKey: "red")
        let duplicateTagID = store.addTag(name: "  重点  ", colorKey: "blue")
        XCTAssertEqual(firstStageID, duplicateStageID)
        XCTAssertEqual(firstTagID, duplicateTagID)
        XCTAssertEqual(store.customStages.count, 1)
        XCTAssertEqual(store.tags.count, 1)

        let csv = "公司,公司,岗位\n第一列公司,第二列公司,研发"
        let decoded = try CSVService.decode(Data(csv.utf8))
        XCTAssertEqual(decoded.first?.companyName, "第一列公司")
        XCTAssertEqual(decoded.first?.position, "研发")
    }

    func testMalformedCSVAndFutureBackupAreRejected() throws {
        let malformedCSV = "公司,岗位\n测试公司,\"未闭合岗位"
        XCTAssertThrowsError(try CSVService.decode(Data(malformedCSV.utf8))) { error in
            guard let csvError = error as? CSVError else {
                return XCTFail("Unexpected error: \(error)")
            }
            guard case .malformedCSV = csvError else {
                return XCTFail("Unexpected CSV error: \(csvError)")
            }
        }

        let snapshot = AppSnapshot(
            schemaVersion: AppSnapshot.currentSchemaVersion + 1,
            companies: [],
            projects: [],
            applications: [],
            events: [],
            todos: [],
            statusHistory: [],
            settings: UserSettings()
        )
        XCTAssertThrowsError(try BackupService.decode(BackupService.encode(snapshot)))
    }

    func testArchivingApplicationSuppressesOperationalTodosAndAlerts() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var application = ApplicationFormData()
        application.companyName = "归档测试公司"
        application.projectName = "即将截止项目"
        application.projectDeadline = Date().addingTimeInterval(86_400)
        application.position = "研发"
        let applicationID = store.saveApplication(data: application)

        var todo = TodoFormData()
        todo.applicationID = applicationID
        todo.title = "已归档岗位待办"
        todo.dueAt = Date().addingTimeInterval(-3_600)
        store.saveTodo(data: todo)
        XCTAssertEqual(store.openTodos.count, 1)
        XCTAssertFalse(SmartAlertService.items(store: store).isEmpty)

        store.archiveApplication(id: applicationID)
        XCTAssertTrue(store.openTodos.isEmpty)
        XCTAssertTrue(SmartAlertService.items(store: store).isEmpty)
    }

    func testTerminalApplicationDoesNotTriggerProjectDeadlineAlert() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var application = ApplicationFormData()
        application.companyName = "终态测试公司"
        application.projectName = "即将截止项目"
        application.projectDeadline = Date().addingTimeInterval(86_400)
        application.position = "研发"
        application.status = .rejected
        store.saveApplication(data: application)

        XCTAssertFalse(SmartAlertService.items(store: store).contains { $0.kind == .projectDeadline })
    }

    func testProjectDeadlineAlertCarriesNavigationTargets() throws {
        let now = Date()
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var application = ApplicationFormData()
        application.companyName = "截止提醒测试公司"
        application.projectName = "2027 校招"
        application.projectURL = "https://jobs.example/campus"
        application.projectDeadline = now.addingTimeInterval(86_400)
        application.position = "客户端工程师"
        let applicationID = store.saveApplication(data: application)
        let projectID = try XCTUnwrap(store.application(id: applicationID)?.projectID)

        let alert = try XCTUnwrap(SmartAlertService.items(store: store, now: now).first { $0.kind == .projectDeadline })
        XCTAssertEqual(alert.applicationID, applicationID)
        XCTAssertEqual(alert.projectID, projectID)
    }

    func testCSVBatchImportPreservesSharedMetadataAndSkipsDuplicates() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        let deadline = Date().addingTimeInterval(86_400)
        var original = ApplicationFormData()
        original.companyName = "元数据公司"
        original.companyIndustry = "互联网"
        original.companyNature = "民企"
        original.companyWebsite = "https://company.example"
        original.recruitmentURL = "https://jobs.example"
        original.projectName = "2027 秋招"
        original.projectType = "提前批"
        original.projectURL = "https://jobs.example/campus"
        original.projectDeadline = deadline
        original.position = "后端工程师"
        store.saveApplication(data: original)

        var imported = ApplicationFormData()
        imported.companyName = original.companyName
        imported.projectName = original.projectName
        imported.position = "客户端工程师"
        let firstResult = try store.importApplications([imported])
        let secondResult = try store.importApplications([imported])

        XCTAssertEqual(firstResult.importedCount, 1)
        XCTAssertEqual(secondResult.importedCount, 0)
        XCTAssertEqual(secondResult.skippedDuplicateCount, 1)
        XCTAssertEqual(store.applications.count, 2)
        XCTAssertEqual(store.companies.first?.industry, "互联网")
        XCTAssertEqual(store.companies.first?.nature, "民企")
        XCTAssertEqual(store.companies.first?.website, "https://company.example")
        XCTAssertEqual(store.companies.first?.recruitmentURL, "https://jobs.example")
        XCTAssertEqual(store.projects.first?.type, "提前批")
        XCTAssertEqual(store.projects.first?.url, "https://jobs.example/campus")
        XCTAssertEqual(store.projects.first?.deadline, deadline)
    }

    func testNewApplicationCanUpdateExplicitlySelectedCompanyAndProject() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var original = ApplicationFormData()
        original.companyName = "明确选择测试公司"
        original.companyIndustry = "互联网"
        original.projectName = "2027 校招"
        original.projectType = "秋招"
        original.position = "后端工程师"
        let originalID = store.saveApplication(data: original)

        let originalApplication = try XCTUnwrap(store.application(id: originalID))
        var additional = store.formData(for: originalApplication)
        additional.companyIndustry = "软件/信息技术"
        additional.projectType = "提前批"
        additional.position = "客户端工程师"
        store.saveApplication(data: additional)

        XCTAssertEqual(store.applications.count, 2)
        XCTAssertEqual(store.companies.first?.industry, "软件/信息技术")
        XCTAssertEqual(store.projects.first?.type, "提前批")
    }

    func testManuallyEnteredMatchingNamesDoNotOverwriteSharedMetadata() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var original = ApplicationFormData()
        original.companyName = "同名保护测试公司"
        original.companyIndustry = "金融"
        original.projectName = "2027 提前批"
        original.projectType = "提前批"
        original.position = "风控工程师"
        store.saveApplication(data: original)

        var additional = ApplicationFormData()
        additional.companyName = original.companyName
        additional.companyIndustry = ""
        additional.projectName = original.projectName
        additional.projectType = "秋招"
        additional.position = "数据工程师"
        store.saveApplication(data: additional)

        XCTAssertEqual(store.applications.count, 2)
        XCTAssertEqual(store.companies.first?.industry, "金融")
        XCTAssertEqual(store.projects.first?.type, "提前批")
    }

    func testMovingApplicationToExistingCompanyDoesNotOverwriteTargetMetadata() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var source = ApplicationFormData()
        source.companyName = "甲公司"
        source.companyIndustry = "制造业"
        source.companyWebsite = "https://a.example"
        source.position = "甲岗位"
        let sourceID = store.saveApplication(data: source)

        var target = ApplicationFormData()
        target.companyName = "乙公司"
        target.companyIndustry = "互联网"
        target.companyWebsite = "https://b.example"
        target.position = "乙岗位"
        store.saveApplication(data: target)

        guard let sourceApplication = store.application(id: sourceID) else {
            return XCTFail("Expected source application")
        }
        var moved = store.formData(for: sourceApplication)
        moved.companyName = target.companyName
        store.saveApplication(id: sourceID, data: moved)

        let targetCompany = store.companies.first { $0.name == target.companyName }
        XCTAssertEqual(targetCompany?.industry, "互联网")
        XCTAssertEqual(targetCompany?.website, "https://b.example")
        XCTAssertEqual(store.application(id: sourceID)?.companyID, targetCompany?.id)
    }

    func testPersistenceFailureRollsBackInMemoryMutation() throws {
        let url = temporaryURL()
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "回滚测试公司"
        form.position = "工程师"
        form.status = .applied
        let applicationID = store.saveApplication(data: form)
        XCTAssertNil(store.lastSaveError)

        try FileManager.default.removeItem(at: directory)
        try Data("阻止目录创建".utf8).write(to: directory)
        store.updateStatus(applicationID: applicationID, to: .screening)

        XCTAssertEqual(store.application(id: applicationID)?.status, .applied)
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertEqual(store.history(for: applicationID).count, 1)
    }

    func testUnreadableDataFileIsNotOverwrittenByLaterEdits() throws {
        let url = temporaryURL()
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corruptData = Data("这不是有效 JSON".utf8)
        try corruptData.write(to: url)

        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertNotNil(store.lastSaveError)
        var form = ApplicationFormData()
        form.companyName = "不应覆盖"
        form.position = "岗位"
        store.saveApplication(data: form)

        XCTAssertTrue(store.applications.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), corruptData)
        XCTAssertTrue(store.lastSaveError?.contains("避免覆盖") == true)
    }

    func testManualVersionOneRestoreRunsMigration() throws {
        let company = Company(name: "旧备份公司")
        let application = JobApplication(companyID: company.id, position: "旧岗位", status: .applied)
        let oldSnapshot = AppSnapshot(
            schemaVersion: 1,
            companies: [company],
            projects: [],
            applications: [application],
            events: [],
            todos: [],
            statusHistory: [],
            settings: UserSettings(),
            customStages: nil,
            tags: nil,
            resumeVersions: nil
        )

        let migrated = try BackupService.decode(BackupService.encode(oldSnapshot))
        XCTAssertEqual(migrated.schemaVersion, AppSnapshot.currentSchemaVersion)
        XCTAssertFalse(migrated.tags?.isEmpty ?? true)
        XCTAssertEqual(migrated.resumeVersions?.first?.isDefault, true)

        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        try store.replace(with: oldSnapshot)
        XCTAssertFalse(store.tags.isEmpty)
        XCTAssertEqual(store.resumeVersions.first?.isDefault, true)
    }

    func testInvalidBackupReferencesAndReminderRangesAreRejected() throws {
        let company = Company(name: "备份校验公司")
        let application = JobApplication(companyID: company.id, position: "岗位", status: .applied)
        let event = ProcessEvent(
            applicationID: application.id,
            type: .interview,
            title: "异常提醒",
            startsAt: Date().addingTimeInterval(86_400),
            reminderMinutes: [Int.max]
        )
        let invalidReminderSnapshot = AppSnapshot(
            companies: [company],
            projects: [],
            applications: [application],
            events: [event],
            todos: [],
            statusHistory: [],
            settings: UserSettings()
        )
        XCTAssertThrowsError(try BackupService.decode(BackupService.encode(invalidReminderSnapshot)))

        let orphanEvent = ProcessEvent(
            applicationID: UUID(),
            type: .interview,
            title: "孤立事件",
            startsAt: Date()
        )
        let invalidReferenceSnapshot = AppSnapshot(
            companies: [company],
            projects: [],
            applications: [application],
            events: [orphanEvent],
            todos: [],
            statusHistory: [],
            settings: UserSettings()
        )
        XCTAssertThrowsError(try BackupService.decode(BackupService.encode(invalidReferenceSnapshot)))
    }

    func testCustomStageTransitionCountsAsFirstResponse() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "自定义响应公司"
        form.position = "研发"
        form.status = .applied
        form.appliedAt = Date().addingTimeInterval(-3_600)
        let applicationID = store.saveApplication(data: form)
        let stageID = store.addCustomStage(name: "等待业务反馈", colorKey: "orange", isTerminal: false)
        store.updateCustomStage(applicationID: applicationID, customStageID: stageID)

        guard let application = store.application(id: applicationID) else {
            return XCTFail("Expected application")
        }
        XCTAssertNotNil(store.firstResponseDate(for: application))
    }

    func testJDParserExtractsQuickCreateFieldsAndExactDeadline() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15)))
        let jd = """
        公司名称：星海科技有限公司
        岗位名称：macOS 开发工程师
        工作地点：上海市 / 远程
        岗位类别：研发
        岗位要求：
        1. 熟悉 Swift 与 SwiftUI
        2. 有 macOS 客户端经验
        投递截止时间：2026年8月31日 18:30
        """

        let result = JDParsingService.analyze(jd, now: now, calendar: calendar)

        XCTAssertEqual(result.companyName, "星海科技有限公司")
        XCTAssertEqual(result.position, "macOS 开发工程师")
        XCTAssertEqual(result.location, "上海 / 远程")
        XCTAssertEqual(result.category, "研发")
        XCTAssertTrue(result.requirements.contains("SwiftUI"))
        XCTAssertFalse(result.requirements.contains("截止"))
        let deadline = try XCTUnwrap(result.deadline)
        XCTAssertEqual(calendar.component(.hour, from: deadline), 18)
        XCTAssertEqual(calendar.component(.minute, from: deadline), 30)
    }

    func testJDParserExtractsMarkdownPostingWithoutExplicitCompanyOrBaseLabels() {
        let jd = """
        **多模态大模型算法工程师 - 搜索**
        北京、上海、杭州正式
        研发 - 算法
        2027届校园招聘
        职位 ID：A19917B
        **职位描述**
        团队介绍：字节跳动搜索团队主要负责抖音、今日头条、AI搜索等产品的搜索算法创新和架构研发工作。
        **职位要求**
        1、2027届获得本科及以上学历，计算机、电子、数学等相关专业优先；
        2、在搜索广告推荐、NLP、多模态、AIGC、机器学习等领域有较深入研究经验；
        **加分项**
        1、在 CVPR、NeurIPS、ICLR 等顶级会议发表论文者优先。
        """

        let result = JDParsingService.analyze(jd)

        XCTAssertEqual(result.companyName, "字节跳动")
        XCTAssertEqual(result.position, "多模态大模型算法工程师 - 搜索")
        XCTAssertEqual(result.location, "北京 / 上海 / 杭州")
        XCTAssertEqual(result.category, "算法")
        XCTAssertEqual(result.projectName, "2027届校园招聘")
        XCTAssertEqual(result.projectType, "校招")
        XCTAssertTrue(result.requirements.contains("多模态"))
        XCTAssertFalse(result.requirements.contains("加分项"))
        XCTAssertEqual(result.recognizedFieldCount, 7)
    }

    func testJDParserRecognizesBaseLabelAndMarkdownLabels() {
        let jd = """
        **公司名称：星海科技**
        **岗位名称：大模型研究员**
        **Base：深圳、香港**
        """

        let result = JDParsingService.analyze(jd)

        XCTAssertEqual(result.companyName, "星海科技")
        XCTAssertEqual(result.position, "大模型研究员")
        XCTAssertEqual(result.location, "深圳 / 香港")
        XCTAssertEqual(result.category, "算法")
    }

    func testPossibleDuplicateCanMergeJDWithoutResettingProgress() throws {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var existing = ApplicationFormData()
        existing.companyName = "星海科技"
        existing.position = "后端开发工程师"
        existing.status = .interviewing
        let existingID = store.saveApplication(data: existing)

        var incoming = ApplicationFormData()
        incoming.companyName = "星海科技有限公司"
        incoming.position = "后端研发工程师"
        incoming.location = "上海"
        incoming.jdText = "一份新的 JD"
        incoming.requirements = "熟悉 Swift"

        XCTAssertEqual(store.possibleDuplicateApplications(for: incoming).map(\.id), [existingID])
        store.mergeApplication(id: existingID, with: incoming)

        let merged = try XCTUnwrap(store.application(id: existingID))
        XCTAssertEqual(store.applications.count, 1)
        XCTAssertEqual(merged.status, .interviewing)
        XCTAssertEqual(merged.location, "上海")
        XCTAssertEqual(merged.jdText, incoming.jdText)
        XCTAssertEqual(merged.requirements, incoming.requirements)
    }

    func testRollingBackupsRotateAndCanBeDecodedForRestore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutumnJobsRollingBackupTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<4 {
            let snapshot = AppSnapshot(
                companies: [Company(name: "备份公司 \(index)")],
                projects: [], applications: [], events: [], todos: [], statusHistory: [],
                settings: UserSettings()
            )
            try BackupService.createRollingBackup(
                snapshot,
                in: directory,
                now: Date(timeIntervalSince1970: Double(1_000 + index)),
                maximumCount: 3
            )
        }

        let backups = BackupService.localBackups(in: directory)
        XCTAssertEqual(backups.count, 3)
        let newest = try BackupService.decode(Data(contentsOf: try XCTUnwrap(backups.first?.url)))
        XCTAssertEqual(newest.companies.first?.name, "备份公司 3")
    }

    func testSuccessfulPersistencePublishesAutomaticBackupTime() {
        let store = AppStore(storageURL: temporaryURL(), loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "自动备份公司"
        form.position = "客户端工程师"
        form.jdText = "已保存的 JD"
        store.saveApplication(data: form)

        XCTAssertNotNil(store.lastSuccessfulBackupAt)
        XCTAssertEqual(store.localBackups.count, 1)
        XCTAssertNil(store.lastBackupError)
    }
}

extension AppStoreTests {
    func testCSVWithoutProjectCanBeReimportedWithoutDuplicates() throws {
        for csv in ["公司,岗位\n测试公司,后端工程师", "公司,招聘项目,岗位\n测试公司, ,后端工程师"] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
            let forms = try CSVService.decode(Data(csv.utf8))
            _ = try store.importApplications(forms)
            let second = try store.importApplications(forms)
            XCTAssertEqual(second.importedCount, 0)
            XCTAssertEqual(second.skippedDuplicateCount, 1)
            XCTAssertEqual(store.applications.count, 1)
            XCTAssertTrue(store.projects.isEmpty)

            let exported = CSVService.export(applications: store.applications, store: store)
            let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
            let roundTrip = try reloaded.importApplications(CSVService.decode(exported))
            XCTAssertEqual(roundTrip.importedCount, 0)
            XCTAssertEqual(roundTrip.skippedDuplicateCount, 1)
        }
    }

    func testImportDeduplicationUsesResolvedProjectName() throws {
        for projectType in [" 秋招 ", ""] {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
            var form = ApplicationFormData()
            form.companyName = "项目去重公司"
            form.position = "开发工程师"
            form.projectType = projectType
            form.projectURL = "https://jobs.example.com"
            var namedForm = form
            namedForm.projectName = projectType.isEmpty ? "未命名项目" : "秋招"
            let first = try store.importApplications([form, namedForm])
            XCTAssertEqual(first.importedCount, 1)
            XCTAssertEqual(first.skippedDuplicateCount, 1)
            let second = try store.importApplications([form])
            XCTAssertEqual(second.importedCount, 0)
            XCTAssertEqual(store.applications.count, 1)
        }
    }

    func testCachedMailDatesUseReceiptDateWhileClipboardUsesCurrentDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let receivedAt = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 10)))
        let openedAt = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 20, hour: 10)))
        let expected = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 14, minute: 30)))
        for dateText in ["明天下午2:30", "9月18日14:30", "2026年9月18日14:30"] {
            let result = MailNoticeParser.analyze(
                "面试时间：\(dateText)，请准时参加面试。",
                now: openedAt, receivedAt: receivedAt, calendar: calendar
            )
            XCTAssertEqual(result.startsAt, expected, dateText)
        }
        let clipboard = MailNoticeParser.analyze(
            "面试时间：明天下午2:30，请准时参加面试。",
            now: openedAt, receivedAt: nil, calendar: calendar
        )
        XCTAssertEqual(clipboard.startsAt, calendar.date(from: DateComponents(year: 2026, month: 9, day: 21, hour: 14, minute: 30)))
    }
}
