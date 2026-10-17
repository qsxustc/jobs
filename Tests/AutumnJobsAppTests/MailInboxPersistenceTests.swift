import Foundation
import XCTest
@testable import AutumnJobsApp

private final class PersistenceTestCredentials: MailCredentialStoring {
    var password: String?
    var rejectedPassword: String?
    var rejectsDeletion = false
    private(set) var mutationCount = 0

    init(password: String? = nil) { self.password = password }

    func readPassword() throws -> String? { password }

    func savePassword(_ value: String) throws {
        mutationCount += 1
        if value == rejectedPassword {
            throw NSError(domain: "MailInboxPersistenceTests", code: 1)
        }
        password = value
    }

    func deletePassword() throws {
        mutationCount += 1
        if rejectsDeletion {
            throw NSError(domain: "MailInboxPersistenceTests", code: 2)
        }
        password = nil
    }
}

private final class PersistenceTestMailClient: MailReceiving {
    var messages: [MailInboxMessage] = []
    private(set) var fetchCount = 0

    func checkConnection() async throws {}

    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        fetchCount += 1
        return MailFetchResult(messages: messages)
    }
}

@MainActor
final class MailInboxPersistenceTests: XCTestCase {
    func testUnreadableCacheBlocksEditsBeforeChangingCredentials() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("损坏的邮件缓存".utf8)
        try original.write(to: url)
        let credentials = PersistenceTestCredentials(password: "original-password")
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)

        XCTAssertNotNil(store.lastError)
        XCTAssertEqual(store.ingest([sampleMessage()]), 0)
        store.disableAutomaticSync()
        XCTAssertThrowsError(try store.saveSettings(configuredSettings(), passwordUpdate: .replace("new-password")))

        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(credentials.password, "original-password")
        XCTAssertEqual(credentials.mutationCount, 0)
        XCTAssertTrue(store.lastError?.contains("避免覆盖") == true)
        assertFailed(store)
    }

    func testProcessingAndAIMutationsRollBackAfterWriteFailure() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)
        let pending = sampleMessage()
        var processed = sampleMessage()
        processed.processingState = .processed
        processed.linkedApplicationID = UUID()
        processed.processedAt = Date(timeIntervalSince1970: 2_000_000_002)
        processed.aiAnalysis = sampleAnalysis()
        XCTAssertEqual(store.ingest([pending, processed]), 2)

        // Exercise rollback to a loaded snapshot, as well as one just saved.
        let loaded = MailInboxStore(storageURL: url, credentialStore: credentials)
        let expected = loaded.messages
        let backup = try blockWrites(to: url)

        loaded.markProcessed(pending.id, linkedApplicationID: UUID())
        XCTAssertEqual(loaded.messages, expected)
        loaded.ignore(pending.id)
        XCTAssertEqual(loaded.messages, expected)
        loaded.restoreToPending(processed.id)
        XCTAssertEqual(loaded.messages, expected)
        loaded.saveAIAnalysis(sampleAnalysis(), for: pending.id)
        XCTAssertEqual(loaded.messages, expected)
        loaded.clearAIAnalysis(for: processed.id)
        XCTAssertEqual(loaded.messages, expected)
        assertFailed(loaded)

        try unblockWrites(to: url, backup: backup)
        loaded.ignore(pending.id)
        XCTAssertNil(loaded.lastError)
        XCTAssertEqual(loaded.syncState, .idle)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: credentials)
        XCTAssertEqual(reloaded.messages.first(where: { $0.id == pending.id })?.processingState, .ignored)
        XCTAssertEqual(reloaded.messages.first(where: { $0.id == processed.id })?.aiAnalysis, processed.aiAnalysis)
    }

    func testFailedIngestionAndHTMLRefreshKeepSavedMessages() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: PersistenceTestCredentials())
        var saved = sampleMessage()
        saved.bodyFormat = "HTML"
        XCTAssertEqual(store.ingest([saved]), 1)
        let backup = try blockWrites(to: url)
        var refreshed = saved
        refreshed.body += " https://meeting.example.com"
        let incoming = sampleMessage()

        XCTAssertEqual(store.ingest([refreshed, incoming]), 0)
        XCTAssertEqual(store.messages, [saved])
        assertFailed(store)

        try unblockWrites(to: url, backup: backup)
        XCTAssertEqual(store.ingest([refreshed, incoming]), 1)
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.messages.first(where: { $0.id == saved.id })?.body, refreshed.body)
        XCTAssertNil(store.lastError)
    }

    func testFirstIngestionFailureLeavesNoUnsavedMessages() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: PersistenceTestCredentials())
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        XCTAssertEqual(store.ingest([sampleMessage()]), 0)
        XCTAssertTrue(store.messages.isEmpty)
        assertFailed(store)
    }

    func testSyncWriteFailureDoesNotAdvanceLastSyncedAtAndCanRetry() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials, clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("password"))
        await store.synchronizeLatest()
        let syncedAt = try XCTUnwrap(store.lastSyncedAt)
        let backup = try blockWrites(to: url)
        client.messages = [sampleMessage()]

        await store.synchronizeLatest()

        XCTAssertEqual(store.lastSyncedAt, syncedAt)
        XCTAssertTrue(store.messages.isEmpty)
        assertFailed(store)

        try unblockWrites(to: url, backup: backup)
        await store.synchronizeLatest()
        XCTAssertEqual(store.messages, client.messages)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.syncState, .idle)
    }

    func testSyncRetriesPreviousWriteFailureWhenNoNewMailArrives() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: PersistenceTestCredentials(), clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("password"))
        client.messages = [sampleMessage()]
        await store.synchronizeLatest()
        let backup = try blockWrites(to: url)
        store.ignore(client.messages[0].id)
        assertFailed(store)

        try unblockWrites(to: url, backup: backup)
        await store.synchronizeLatest()

        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.syncState, .idle)
        XCTAssertEqual(store.messages.first?.processingState, .pending)
    }

    func testSettingsFailureRestoresAccountAndCredentials() throws {
        let updates: [MailPasswordUpdate] = [.keep, .replace("new-password"), .remove]
        for update in updates {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let credentials = PersistenceTestCredentials()
            let store = MailInboxStore(storageURL: url, credentialStore: credentials)
            let originalSettings = configuredSettings()
            try store.saveSettings(originalSettings, passwordUpdate: .replace("original-password"))
            let backup = try blockWrites(to: url)
            var newSettings = originalSettings
            newSettings.username = "different@example.com"

            XCTAssertThrowsError(try store.saveSettings(newSettings, passwordUpdate: update))

            XCTAssertEqual(store.settings, originalSettings)
            XCTAssertEqual(store.accountEmail, originalSettings.username)
            XCTAssertEqual(credentials.password, "original-password")
            XCTAssertTrue(store.hasStoredPassword)
            XCTAssertFalse(store.isWatching)
            assertFailed(store)
            try unblockWrites(to: url, backup: backup)
            let reloaded = MailInboxStore(storageURL: url, credentialStore: credentials)
            XCTAssertEqual(reloaded.settings, originalSettings)
        }
    }

    func testFailedFirstSettingsSaveRemovesNewCredential() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.saveSettings(configuredSettings(), passwordUpdate: .replace("new-password")))

        XCTAssertNil(credentials.password)
        XCTAssertFalse(store.hasStoredPassword)
        XCTAssertEqual(store.settings, MailInboxSettings())
        assertFailed(store)
    }

    func testCredentialRollbackFailureStopsAutomaticSyncAndExplainsFailure() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials, clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("original-password"))
        await store.enableAutomaticSync()
        defer { store.stopForApplicationTermination() }
        let backup = try blockWrites(to: url)
        credentials.rejectedPassword = "original-password"
        var newSettings = store.settings
        newSettings.username = "different@example.com"

        XCTAssertThrowsError(try store.saveSettings(newSettings, passwordUpdate: .replace("new-password")))

        XCTAssertFalse(store.automaticSyncEnabled)
        XCTAssertFalse(store.isWatching)
        XCTAssertTrue(store.lastError?.contains("凭据还原失败") == true)
        XCTAssertNil(credentials.password)
        let fetchCount = client.fetchCount
        await store.synchronizeLatest()
        XCTAssertEqual(client.fetchCount, fetchCount)
        do {
            try await store.testConnection()
            XCTFail("Connection must remain blocked until credentials are saved again")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("凭据还原失败"))
        }
        assertFailed(store)

        try unblockWrites(to: url, backup: backup)
        XCTAssertThrowsError(try store.saveSettings(configuredSettings(), passwordUpdate: .keep))
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("recovered-password"))
        await store.synchronizeLatest()
        XCTAssertEqual(credentials.password, "recovered-password")
        XCTAssertEqual(client.fetchCount, fetchCount + 1)
        XCTAssertNil(store.lastError)
    }

    func testCredentialCleanupFailureIsExplicitAndConnectionsRemainBlocked() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials, clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("original-password"))
        let backup = try blockWrites(to: url)
        credentials.rejectedPassword = "original-password"
        credentials.rejectsDeletion = true
        var newSettings = configuredSettings()
        newSettings.username = "different@example.com"

        XCTAssertThrowsError(try store.saveSettings(newSettings, passwordUpdate: .replace("new-password")))
        XCTAssertTrue(store.lastError?.contains("无法清除") == true)
        XCTAssertFalse(store.hasStoredPassword)
        await store.synchronizeLatest()
        XCTAssertEqual(client.fetchCount, 0)
        assertFailed(store)

        try unblockWrites(to: url, backup: backup)
        credentials.rejectsDeletion = false
        try store.saveSettings(configuredSettings(), passwordUpdate: .remove)
        XCTAssertNil(credentials.password)
        XCTAssertNil(store.lastError)
        XCTAssertFalse(store.automaticSyncEnabled)
    }

    func testSettingsFailureResumesPreviouslyEnabledPollingAfterCredentialRollback() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials, clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("original-password"))
        await store.enableAutomaticSync()
        defer { store.stopForApplicationTermination() }
        let previousSettings = store.settings
        _ = try blockWrites(to: url)
        var newSettings = previousSettings
        newSettings.username = "different@example.com"

        XCTAssertThrowsError(try store.saveSettings(newSettings, passwordUpdate: .replace("new-password")))

        XCTAssertEqual(store.settings, previousSettings)
        XCTAssertEqual(credentials.password, "original-password")
        XCTAssertTrue(store.automaticSyncEnabled)
        XCTAssertTrue(store.isWatching)
        assertFailed(store)
    }

    func testDisablingAutomaticSyncRemainsStoppedWhenCacheWriteFails() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: PersistenceTestCredentials(), clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("password"))
        await store.enableAutomaticSync()
        XCTAssertTrue(store.isWatching)
        _ = try blockWrites(to: url)

        store.disableAutomaticSync()

        XCTAssertFalse(store.automaticSyncEnabled)
        XCTAssertFalse(store.isWatching)
        assertFailed(store)
    }

    func testEnablingAutomaticSyncDoesNotStartAfterCacheWriteFailure() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let client = PersistenceTestMailClient()
        let store = MailInboxStore(storageURL: url, credentialStore: PersistenceTestCredentials(), clientFactory: { _, _ in client })
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("password"))
        _ = try blockWrites(to: url)

        await store.enableAutomaticSync()

        XCTAssertFalse(store.automaticSyncEnabled)
        XCTAssertFalse(store.isWatching)
        XCTAssertEqual(client.fetchCount, 0)
        assertFailed(store)
    }

    func testRemovingPasswordKeepsCacheFailureVisible() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = PersistenceTestCredentials()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)
        try store.saveSettings(configuredSettings(), passwordUpdate: .replace("password"))
        _ = try blockWrites(to: url)

        try store.removeStoredPassword()

        XCTAssertNil(credentials.password)
        XCTAssertFalse(store.hasStoredPassword)
        XCTAssertFalse(store.automaticSyncEnabled)
        assertFailed(store)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MailInboxPersistenceTests-\(UUID().uuidString)")
            .appendingPathComponent("mail-inbox.json")
    }

    private func blockWrites(to url: URL) throws -> URL {
        let backup = url.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return backup
    }

    private func unblockWrites(to url: URL, backup: URL) throws {
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
    }

    private func configuredSettings() -> MailInboxSettings {
        MailInboxSettings(host: "imap.example.com", username: "person@example.com")
    }

    private func assertFailed(_ store: MailInboxStore, file: StaticString = #filePath, line: UInt = #line) {
        guard let error = store.lastError else {
            XCTFail("Expected a visible persistence error", file: file, line: line)
            return
        }
        XCTAssertEqual(store.syncState, .failed(error), file: file, line: line)
    }

    private func sampleMessage() -> MailInboxMessage {
        let identifier = UUID().uuidString
        return MailInboxMessage(
            providerMessageID: identifier,
            rfcMessageID: "<\(identifier)@example.com>",
            subject: "面试邀请",
            sender: MailSender(name: "HR", email: "hr@example.com"),
            receivedAt: Date(timeIntervalSince1970: 2_000_000_000),
            body: "面试时间：2026年9月8日 14:30",
            bodyFormat: "PLAIN",
            hasAttachments: false,
            category: .schedule,
            confidence: 80,
            processingState: .pending,
            importedAt: Date(timeIntervalSince1970: 2_000_000_001)
        )
    }

    private func sampleAnalysis() -> MailAIAnalysis {
        MailAIAnalysis(
            category: .schedule, confidence: 90, summary: "面试安排",
            companyName: nil, position: nil, eventType: .interview,
            eventTitle: nil, round: nil, startsAt: nil, endsAt: nil,
            format: nil, meetingURL: nil, location: nil, contact: nil,
            actionItems: [], warnings: [], promptInjectionDetected: false,
            analyzedAt: Date(timeIntervalSince1970: 2_000_000_002), model: "test-model"
        )
    }
}
