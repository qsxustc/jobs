import Foundation
import XCTest
@testable import AutumnJobsApp

@MainActor
final class PersistenceOptimizationTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AutumnJobsPersistenceTests-\(UUID().uuidString)")
            .appendingPathComponent("data.json")
    }

    func testAutomaticBackupContainsExactPersistedBytes() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "备份一致性公司"
        form.position = "客户端工程师"
        form.jdText = "SwiftUI\n数据存储与备份"
        form.appliedAt = Date(timeIntervalSince1970: 2_000_000_000.75)
        let id = store.saveApplication(data: form)

        let backup = try XCTUnwrap(store.localBackups.first)
        let persisted = try Data(contentsOf: url)
        let backedUp = try Data(contentsOf: backup.url)
        XCTAssertEqual(backedUp, persisted)
        XCTAssertEqual(backup.byteCount, persisted.count)
        XCTAssertEqual(try BackupService.decode(backedUp).applications.first?.id, id)
        XCTAssertNil(store.lastSaveError)
        XCTAssertNil(store.lastBackupError)
    }

    func testBackupFailureDoesNotRollBackSuccessfulPrimarySave() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("阻止创建备份目录".utf8).write(to: BackupService.rollingBackupDirectory(for: url))
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "主文件保存公司"
        form.position = "工程师"
        let id = store.saveApplication(data: form)

        XCTAssertNil(store.lastSaveError)
        XCTAssertNotNil(store.lastBackupError)
        XCTAssertEqual(store.applications.first?.id, id)
        XCTAssertEqual(AppStore(storageURL: url, loadSampleIfEmpty: false).applications.first?.id, id)
    }

    func testRestorePreservesBothPreviousStateAndRestoredBytes() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AppStore(storageURL: url, loadSampleIfEmpty: false)
        var form = ApplicationFormData()
        form.companyName = "恢复前公司"
        form.position = "工程师"
        let previousID = store.saveApplication(data: form)
        try FileManager.default.removeItem(at: BackupService.rollingBackupDirectory(for: url))

        let company = Company(name: "恢复后公司")
        let application = JobApplication(companyID: company.id, position: "新岗位")
        let restored = AppSnapshot(
            companies: [company], projects: [], applications: [application],
            events: [], todos: [], statusHistory: [], settings: UserSettings()
        )
        try store.replace(with: restored)

        let backups = try store.localBackups.map { try Data(contentsOf: $0.url) }
        let backedUpIDs = try backups.compactMap { try BackupService.decode($0).applications.first?.id }
        XCTAssertEqual(Set(backedUpIDs), Set([previousID, application.id]))
        XCTAssertTrue(backups.contains(try Data(contentsOf: url)))
        XCTAssertNil(store.lastBackupError)
    }
}
