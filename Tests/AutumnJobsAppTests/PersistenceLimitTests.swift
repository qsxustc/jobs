import Foundation
import XCTest
@testable import AutumnJobsApp

@MainActor
final class PersistenceLimitTests: XCTestCase {
    func testOversizedEditRollsBackWithoutChangingPrimaryOrBackups() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let limits = BackupService.StorageLimits(maximumBytes: 8_192)
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false, storageLimits: limits)
        let original = applicationForm()
        let id = store.saveApplication(data: original)
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)
        var oversized = original
        oversized.jdText = String(repeating: "岗位说明", count: 2_000)

        store.saveApplication(id: id, data: oversized)

        XCTAssertNotNil(store.lastSaveError)
        XCTAssertEqual(store.applications.count, 1)
        XCTAssertEqual(store.application(id: id)?.jdText, nil)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
        XCTAssertEqual(try BackupService.encode(store.currentSnapshot()), persisted)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false, storageLimits: limits)
        XCTAssertNil(reloaded.lastSaveError)
        XCTAssertEqual(reloaded.applications.first?.id, id)

        var corrected = original
        corrected.notes = "可保存的小修改"
        store.saveApplication(id: id, data: corrected)
        XCTAssertNil(store.lastSaveError)
        XCTAssertEqual(store.application(id: id)?.notes, corrected.notes)
    }

    func testFirstOversizedSaveDoesNotCreateStorageFiles() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(
            storageURL: url, loadSampleIfEmpty: false,
            storageLimits: .init(maximumBytes: 1_024)
        )
        var form = applicationForm()
        form.notes = String(repeating: "x", count: 2_048)

        store.saveApplication(data: form)

        XCTAssertNotNil(store.lastSaveError)
        XCTAssertTrue(store.applications.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.localBackups.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: BackupService.rollingBackupDirectory(for: url).path))
    }

    func testPrimaryRecordLimitRollsBackNewApplicationAndRelatedChanges() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let limits = BackupService.StorageLimits(maximumPrimaryRecords: 1)
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false, storageLimits: limits)
        let firstID = store.saveApplication(data: applicationForm())
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)
        var second = applicationForm()
        second.position = "第二岗位"

        store.saveApplication(data: second)

        XCTAssertTrue(store.lastSaveError?.contains("投递记录") == true)
        XCTAssertEqual(store.applications.map(\.id), [firstID])
        XCTAssertEqual(store.statusHistory.count, 1)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
    }

    func testHistoryLimitRollsBackStatusChange() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(
            storageURL: url, loadSampleIfEmpty: false,
            storageLimits: .init(maximumRelatedRecords: 1)
        )
        let id = store.saveApplication(data: applicationForm())
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)

        store.updateStatus(applicationID: id, to: .interviewing)

        XCTAssertTrue(store.lastSaveError?.contains("状态历史记录") == true)
        XCTAssertEqual(store.application(id: id)?.status, .applied)
        XCTAssertEqual(store.history(for: id).count, 1)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
    }

    func testOversizedRestoreDoesNotRotateBackupsOrReplaceSavedState() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(
            storageURL: url, loadSampleIfEmpty: false,
            storageLimits: .init(maximumBytes: 8_192)
        )
        let id = store.saveApplication(data: applicationForm())
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)
        var oversized = store.currentSnapshot()
        oversized.applications[0].notes = String(repeating: "x", count: 8_192)

        XCTAssertThrowsError(try store.replace(with: oversized))

        XCTAssertEqual(store.applications.map(\.id), [id])
        XCTAssertEqual(store.applications.first?.notes, "")
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
    }

    func testAllRecordCollectionsUseSameReadAndWriteLimits() throws {
        let limits = BackupService.StorageLimits(maximumPrimaryRecords: 1, maximumRelatedRecords: 1)
        let id = UUID()
        let cases: [(String, (inout AppSnapshot) -> Void)] = [
            ("公司", { $0.companies = [Company(name: "A"), Company(name: "B")] }),
            ("招聘项目", { $0.projects = [RecruitmentProject(companyID: id, name: "A"), RecruitmentProject(companyID: id, name: "B")] }),
            ("投递", { $0.applications = [JobApplication(companyID: id, position: "A"), JobApplication(companyID: id, position: "B")] }),
            ("流程事件", { $0.events = [ProcessEvent(applicationID: id, type: .interview, title: "A", startsAt: Date()), ProcessEvent(applicationID: id, type: .interview, title: "B", startsAt: Date())] }),
            ("待办", { $0.todos = [TodoItem(title: "A"), TodoItem(title: "B")] }),
            ("状态历史", { $0.statusHistory = [StatusHistory(applicationID: id, fromStatus: nil, toStatus: .applied), StatusHistory(applicationID: id, fromStatus: .applied, toStatus: .interviewing)] }),
            ("自定义状态", { $0.customStages = [CustomStage(name: "A"), CustomStage(name: "B")] }),
            ("标签", { $0.tags = [JobTag(name: "A"), JobTag(name: "B")] }),
            ("简历版本", { $0.resumeVersions = [ResumeVersion(name: "A"), ResumeVersion(name: "B")] })
        ]
        for (label, mutate) in cases {
            var snapshot = emptySnapshot()
            mutate(&snapshot)
            let encoded = try BackupService.encode(snapshot)
            XCTAssertThrowsError(try BackupService.encode(snapshot, limits: limits)) {
                XCTAssertTrue($0.localizedDescription.contains("\(label)记录"))
            }
            XCTAssertThrowsError(try BackupService.decode(encoded, limits: limits)) {
                XCTAssertTrue($0.localizedDescription.contains("\(label)记录"))
            }
        }
    }

    func testBackupByteBoundaryMatchesEncodingAndDecoding() throws {
        let snapshot = emptySnapshot()
        let encoded = try BackupService.encode(snapshot)
        let exact = BackupService.StorageLimits(maximumBytes: encoded.count)
        XCTAssertEqual(try BackupService.encode(snapshot, limits: exact), encoded)
        XCTAssertNoThrow(try BackupService.decode(encoded, limits: exact))
        let tooSmall = BackupService.StorageLimits(maximumBytes: encoded.count - 1)
        XCTAssertThrowsError(try BackupService.encode(snapshot, limits: tooSmall))
        XCTAssertThrowsError(try BackupService.decode(encoded, limits: tooSmall))
    }

    func testRejectedRollingBackupDoesNotCreateOrRotateFiles() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let directory = BackupService.rollingBackupDirectory(for: url)
        let snapshot = emptySnapshot()
        let encoded = try BackupService.encode(snapshot)
        let limits = BackupService.StorageLimits(maximumBytes: encoded.count, maximumPrimaryRecords: 1)
        _ = try BackupService.createRollingBackup(snapshot, in: directory, maximumCount: 1, limits: limits)
        let backups = try backupFiles(for: url)
        var oversized = encoded
        oversized.append(0)

        XCTAssertThrowsError(try BackupService.createRollingBackup(encodedSnapshot: oversized, in: directory, maximumCount: 1, limits: limits))
        var tooMany = snapshot
        tooMany.tags = [JobTag(name: "A"), JobTag(name: "B")]
        XCTAssertThrowsError(try BackupService.createRollingBackup(tooMany, in: directory, maximumCount: 1, limits: limits))
        XCTAssertEqual(try backupFiles(for: url), backups)
    }

    func testEventWithMissingApplicationDoesNotChangeStoredData() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let applicationID = store.saveApplication(data: applicationForm())
        var event = EventFormData()
        event.type = .writtenTest
        let eventID = try XCTUnwrap(store.saveEvent(applicationID: applicationID, data: event))
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)
        event.type = .interview
        event.title = "不应写入的修改"
        let missingID = UUID()

        XCTAssertNil(store.saveEvent(applicationID: missingID, data: event))
        XCTAssertNil(store.saveEvent(id: eventID, applicationID: missingID, data: event))

        XCTAssertTrue(store.lastSaveError?.contains("关联的投递记录已不存在") == true)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.application(id: applicationID)?.status, .applied)
        XCTAssertEqual(store.statusHistory.count, 1)
        XCTAssertEqual(try BackupService.encode(store.currentSnapshot()), persisted)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
    }

    func testEditingEventAfterItsApplicationWasDeletedDoesNotRecreateIt() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        let applicationID = store.saveApplication(data: applicationForm())
        let event = EventFormData()
        let eventID = try XCTUnwrap(store.saveEvent(applicationID: applicationID, data: event))
        store.deleteApplication(id: applicationID)
        let persisted = try Data(contentsOf: url)
        let backups = try backupFiles(for: url)

        XCTAssertNil(store.saveEvent(id: eventID, applicationID: applicationID, data: event))

        XCTAssertNotNil(store.lastSaveError)
        XCTAssertTrue(store.applications.isEmpty)
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.statusHistory.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), persisted)
        XCTAssertEqual(try backupFiles(for: url), backups)
        let reloaded = AppStore(storageURL: url, loadSampleIfEmpty: false)
        XCTAssertNil(reloaded.lastSaveError)
        XCTAssertTrue(reloaded.events.isEmpty)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PersistenceLimitTests-\(UUID().uuidString)")
            .appendingPathComponent("data.json")
    }

    private func applicationForm() -> ApplicationFormData {
        var form = ApplicationFormData()
        form.companyName = "测试公司"
        form.position = "工程师"
        form.status = .applied
        return form
    }

    private func emptySnapshot() -> AppSnapshot {
        AppSnapshot(companies: [], projects: [], applications: [], events: [], todos: [], statusHistory: [], settings: UserSettings())
    }

    private func backupFiles(for storageURL: URL) throws -> [URL: Data] {
        let backups = BackupService.localBackups(in: BackupService.rollingBackupDirectory(for: storageURL))
        return try Dictionary(uniqueKeysWithValues: backups.map { ($0.url, try Data(contentsOf: $0.url)) })
    }
}
