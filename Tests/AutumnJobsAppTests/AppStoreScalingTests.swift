import Combine
import Foundation
import XCTest
@testable import AutumnJobsApp

@MainActor
final class AppStoreScalingTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AutumnJobsScalingTests-\(UUID().uuidString)")
            .appendingPathComponent("data.json")
    }

    func testImportReusesCaseInsensitiveEntitiesWithoutOverwritingSharedMetadata() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let company = Company(name: "Straße", industry: "原行业", nature: "原性质", website: "https://original.example")
        let project = RecruitmentProject(companyID: company.id, name: "ＳＵＭＭＥＲ", type: "暑期实习", url: "https://original.example/jobs")
        let stage = CustomStage(name: "Final", colorKey: "green", isTerminal: true, analysisCategory: .offer)
        let tag = JobTag(name: "Café", colorKey: "orange")
        let resume = ResumeVersion(name: "Σ", isDefault: true)
        let original = JobApplication(companyID: company.id, projectID: project.id, position: "原岗位")
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        try store.replace(with: AppSnapshot(
            companies: [company], projects: [project], applications: [original], events: [], todos: [], statusHistory: [],
            settings: UserSettings(), customStages: [stage], tags: [tag], resumeVersions: [resume]
        ))

        var form = ApplicationFormData()
        form.companyName = "  STRASSE  "
        form.companyIndustry = "不应覆盖"
        form.companyNature = "不应覆盖"
        form.companyWebsite = "https://replacement.example"
        form.projectName = "ｓｕｍｍｅｒ"
        form.projectType = "不应覆盖"
        form.projectURL = "https://replacement.example/jobs"
        form.position = " 新岗位 "
        form.importedCustomStageName = "FINAL"
        form.importedTagNames = ["CAFE\u{301}"]
        form.importedResumeName = "ς"
        let result = try store.importApplications([form])

        XCTAssertEqual(result.importedCount, 1)
        XCTAssertEqual(store.companies, [company])
        XCTAssertEqual(store.projects, [project])
        XCTAssertEqual(store.customStages, [stage])
        XCTAssertEqual(store.tags, [tag])
        XCTAssertEqual(store.resumeVersions, [resume])
        let imported = try XCTUnwrap(store.applications.last)
        XCTAssertEqual(imported.companyID, company.id)
        XCTAssertEqual(imported.projectID, project.id)
        XCTAssertEqual(imported.position, "新岗位")
        XCTAssertEqual(imported.customStageID, stage.id)
        XCTAssertEqual(imported.tagIDs, [tag.id])
        XCTAssertEqual(imported.resumeVersionID, resume.id)
        XCTAssertEqual(store.history(for: imported.id).first?.toCustomName, stage.name)
        XCTAssertEqual(AppStore(storageURL: url, loadSampleIfEmpty: false).applications.count, 2)
    }

    func testImportKeepsProjectsScopedToCompanyAndDeduplicatesWithinBatch() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var first = ApplicationFormData()
        first.companyName = "A公司"
        first.projectName = "校招"
        first.position = "工程师"
        first.appliedAt = Date(timeIntervalSince1970: 2_000_000_000.75)
        var duplicate = first
        duplicate.companyName = " a公司 "
        duplicate.appliedAt = Date(timeIntervalSince1970: 2_000_000_000.1)
        var otherCompany = first
        otherCompany.companyName = "B公司"
        var otherPosition = first
        otherPosition.position = "产品经理"

        let result = try store.importApplications([first, duplicate, otherCompany, otherPosition])

        XCTAssertEqual(result.importedCount, 3)
        XCTAssertEqual(result.skippedDuplicateCount, 1)
        XCTAssertEqual(store.companies.count, 2)
        XCTAssertEqual(store.projects.count, 2)
        XCTAssertEqual(store.statusHistory.count, 3)
        XCTAssertEqual(store.applications[0].projectID, store.applications[2].projectID)
        XCTAssertNotEqual(store.applications[0].projectID, store.applications[1].projectID)
        let secondResult = try store.importApplications([first, duplicate, otherCompany, otherPosition])
        XCTAssertEqual(secondResult.importedCount, 0)
        XCTAssertEqual(secondResult.skippedDuplicateCount, 4)
        XCTAssertEqual(store.applications.count, 3)
    }

    func testImportNormalizesRelationshipsAndPreservesAllApplicationFields() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let firstTag = store.addTag(name: "第一", colorKey: "blue")
        let secondTag = store.addTag(name: "第二", colorKey: "orange")
        var form = ApplicationFormData()
        form.companyName = "字段测试"
        form.projectType = ""
        form.position = " 岗位 "
        form.category = "研发"
        form.department = "技术部"
        form.location = "上海"
        form.jdURL = "https://example.com/job"
        form.jdText = "完整 JD"
        form.requirements = "岗位要求"
        form.channel = "邮件"
        form.referrer = "联系人"
        form.appliedAt = Date(timeIntervalSince1970: 2_000_000_000)
        form.status = .waiting
        form.customStageID = UUID()
        form.tagIDs = [firstTag, UUID()]
        form.resumeVersionID = UUID()
        form.priority = .high
        form.salary = "20-30K"
        form.offerSalary = "35K"
        form.notes = "备注"
        form.importedTagNames = ["第二", "第一", "第三"]
        form.importedCustomStageName = "新状态"
        form.importedResumeName = "定制简历"
        _ = try store.importApplications([form])

        let imported = try XCTUnwrap(store.applications.last)
        XCTAssertNil(imported.projectID)
        XCTAssertEqual(imported.position, "岗位")
        XCTAssertEqual(imported.category, form.category)
        XCTAssertEqual(imported.department, form.department)
        XCTAssertEqual(imported.location, form.location)
        XCTAssertEqual(imported.jdURL, form.jdURL)
        XCTAssertEqual(imported.jdText, form.jdText)
        XCTAssertEqual(imported.requirements, form.requirements)
        XCTAssertEqual(imported.channel, form.channel)
        XCTAssertEqual(imported.referrer, form.referrer)
        XCTAssertEqual(imported.appliedAt, form.appliedAt)
        XCTAssertEqual(imported.status, form.status)
        XCTAssertEqual(imported.priority, form.priority)
        XCTAssertEqual(imported.salary, form.salary)
        XCTAssertEqual(imported.offerSalary, form.offerSalary)
        XCTAssertEqual(imported.notes, form.notes)
        XCTAssertEqual(imported.tagIDs, [firstTag, secondTag, try XCTUnwrap(store.tags.last?.id)])
        XCTAssertEqual(store.customStage(id: imported.customStageID)?.name, "新状态")
        XCTAssertEqual(store.resumeVersion(for: imported)?.name, "定制简历")
        XCTAssertNoThrow(try BackupService.prepare(store.currentSnapshot()))

        var invalid = ApplicationFormData()
        invalid.companyName = "字段测试"
        invalid.position = "无效关系"
        invalid.customStageID = UUID()
        invalid.tagIDs = [UUID()]
        invalid.resumeVersionID = UUID()
        _ = try store.importApplications([invalid])
        let normalized = try XCTUnwrap(store.applications.last)
        XCTAssertNil(normalized.customStageID)
        XCTAssertEqual(normalized.tagIDs, [])
        XCTAssertNil(normalized.resumeVersionID)
    }

    func testFailedBatchRollsBackEveryCollectionAndLeavesFilesUnchanged() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false, storageLimits: .init(maximumBytes: 4_096))
        var initial = ApplicationFormData()
        initial.companyName = "原公司"
        initial.position = "原岗位"
        store.saveApplication(data: initial)
        let persisted = try Data(contentsOf: url)
        let backupURLs = store.localBackups.map(\.url)
        var form = ApplicationFormData()
        form.companyName = "新公司"
        form.projectName = "新项目"
        form.position = "新岗位"
        form.importedCustomStageName = "新状态"
        form.importedTagNames = ["新标签"]
        form.importedResumeName = "新简历"
        form.notes = String(repeating: "x", count: 8_192)

        XCTAssertThrowsError(try store.importApplications([form]))

        XCTAssertNotNil(store.lastSaveError)
        XCTAssertEqual(try BackupService.encode(store.currentSnapshot()), persisted)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(store.localBackups.map(\.url), backupURLs)
    }

    func testLargeImportPublishesEachGrowingCollectionOnlyOnce() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var companyPublications = 0
        var projectPublications = 0
        var applicationPublications = 0
        var historyPublications = 0
        let subscriptions = [
            store.$companies.dropFirst().sink { _ in companyPublications += 1 },
            store.$projects.dropFirst().sink { _ in projectPublications += 1 },
            store.$applications.dropFirst().sink { _ in applicationPublications += 1 },
            store.$statusHistory.dropFirst().sink { _ in historyPublications += 1 }
        ]
        let forms = (0..<3_000).map { index in
            var form = ApplicationFormData()
            form.companyName = "公司 \(index)"
            form.projectName = "校招"
            form.position = "工程师"
            return form
        }

        let result = try store.importApplications(forms)

        withExtendedLifetime(subscriptions) {
            XCTAssertEqual(result.importedCount, forms.count)
            XCTAssertEqual(store.applications.count, forms.count)
            XCTAssertEqual(companyPublications, 1)
            XCTAssertEqual(projectPublications, 1)
            XCTAssertEqual(applicationPublications, 1)
            XCTAssertEqual(historyPublications, 1)
        }
    }

    func testResponseAverageMatchesExistingRulesAcrossStatusesAndHistoryOrdering() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let company = Company(name: "分析测试")
        let appliedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let stages = ApplicationAnalysisCategory.allCases.map { CustomStage(name: $0.rawValue, analysisCategory: $0) }
        var applications = ApplicationStatus.allCases.map { JobApplication(companyID: company.id, position: $0.rawValue, appliedAt: appliedAt, status: $0) }
        applications += stages.map { JobApplication(companyID: company.id, position: $0.name, appliedAt: appliedAt, status: .applied, customStageID: $0.id) }
        applications.append(JobApplication(companyID: company.id, position: "无投递日期", status: .interviewing))
        applications.append(JobApplication(companyID: company.id, position: "已归档", appliedAt: appliedAt, status: .interviewing, isArchived: true))
        applications.append(JobApplication(companyID: company.id, position: "无历史", appliedAt: appliedAt, status: .interviewing))
        var history: [StatusHistory] = []
        for (index, application) in applications.dropLast().enumerated() {
            let customName = application.customStageID == nil ? nil : "自定义历史"
            // Deliberately unsorted; ignore responses before application time and
            // ordinary application status, but retain legacy custom-stage rules.
            history.append(StatusHistory(applicationID: application.id, fromStatus: .applied, toStatus: .interviewing, changedAt: appliedAt.addingTimeInterval(Double(index + 5) * 86_400)))
            history.append(StatusHistory(applicationID: application.id, fromStatus: .applied, toStatus: .screening, changedAt: appliedAt.addingTimeInterval(-86_400)))
            history.append(StatusHistory(applicationID: application.id, fromStatus: nil, toStatus: .applied, toCustomName: customName, changedAt: appliedAt.addingTimeInterval(Double(index + 1) * 86_400)))
        }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        try store.replace(with: AppSnapshot(companies: [company], projects: [], applications: applications, events: [], todos: [],
                                           statusHistory: history, settings: UserSettings(), customStages: stages))
        let reference = store.activeApplications.filter(store.isSubmitted).filter(store.hasResponse).compactMap { application -> Double? in
            guard let appliedAt = application.appliedAt, let response = store.firstResponseDate(for: application) else { return nil }
            return max(0, response.timeIntervalSince(appliedAt) / 86_400)
        }

        XCTAssertFalse(reference.isEmpty)
        XCTAssertEqual(try XCTUnwrap(store.averageFirstResponseDays), reference.reduce(0, +) / Double(reference.count), accuracy: 0.000_001)
    }

    func testResponseAverageWithoutEligibleHistoryIsNil() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let company = Company(name: "空分析")
        let application = JobApplication(companyID: company.id, position: "工程师", appliedAt: Date(), status: .screening)
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        try store.replace(with: AppSnapshot(companies: [company], projects: [], applications: [application], events: [], todos: [],
                                           statusHistory: [], settings: UserSettings()))

        XCTAssertNil(store.averageFirstResponseDays)
    }

    func testLargeResponseAverageRemainsResponsive() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let company = Company(name: "大规模分析")
        let appliedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let applications = (0..<25_000).map { JobApplication(companyID: company.id, position: "岗位 \($0)", appliedAt: appliedAt, status: .screening) }
        let history = applications.flatMap { application in
            (1...4).map { StatusHistory(applicationID: application.id, fromStatus: .applied, toStatus: .screening,
                                       changedAt: appliedAt.addingTimeInterval(Double($0) * 86_400)) }
        }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        try store.replace(with: AppSnapshot(companies: [company], projects: [], applications: applications, events: [], todos: [],
                                           statusHistory: history, settings: UserSettings()))

        let start = Date()
        let average = store.averageFirstResponseDays
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(try XCTUnwrap(average), 1, accuracy: 0.000_001)
        // A broad budget catches the previous multi-second quadratic scan while
        // leaving ample headroom for debug builds and busy test machines.
        XCTAssertLessThan(elapsed, 2)
    }
}
