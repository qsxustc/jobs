import Foundation
import XCTest
@testable import AutumnJobsApp

private final class IdentityTestCredentials: MailCredentialStoring {
    func readPassword() throws -> String? { nil }
    func savePassword(_ value: String) throws {}
    func deletePassword() throws {}
}

private final class IdentityTestTransport: MailTransport {
    private var response: Data
    private(set) var didClose = false

    init(_ response: Data) { self.response = response }
    func connect() async throws {}
    func send(_ data: Data) async throws {}
    func close() { didClose = true }

    func receive(maximumLength: Int) async throws -> Data {
        guard !response.isEmpty else { throw GenericMailError.connectionClosed }
        let count = min(maximumLength, min(17, response.count))
        let next = Data(response.prefix(count))
        response.removeFirst(count)
        return next
    }
}

@MainActor
final class MailIdentityTests: XCTestCase {
    func testUIDValiditySeparatesReusedUIDsAcrossMailboxRecreation() async throws {
        let first = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] UIDs valid"], raw: rawMail(id: "old"))
        let second = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 200] UIDs valid"], raw: rawMail(id: "new"))
        XCTAssertNotEqual(first.providerMessageID, second.providerMessageID)
        XCTAssertTrue(first.providerMessageID.contains("|uidvalidity:100|42"))
        XCTAssertTrue(second.providerMessageID.contains("|uidvalidity:200|42"))

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([first, second]), 2)
        XCTAssertEqual(store.ingest([first, second]), 0)
        XCTAssertEqual(Set(store.messages.map(\.rfcMessageID)), ["<old@example.com>", "<new@example.com>"])
    }

    func testCustomPortsKeepIndependentMailboxUIDsSeparate() async throws {
        let first = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: rawMail(id: "port-993"), port: 993)
        let second = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: rawMail(id: "port-1993"), port: 1993)
        XCTAssertNotEqual(first.providerMessageID, second.providerMessageID)

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([first, second]), 2)
    }

    func testMissingOrInvalidUIDValidityUsesStableContentIdentity() async throws {
        let scenarios = [
            [],
            ["* OK [UIDVALIDITY 0] invalid"],
            ["* OK [UIDVALIDITY 4294967296] overflow"],
            ["* OK [UIDVALIDITY invalid] malformed"],
            ["* OK [UIDVALIDITY 100] first", "* OK [UIDVALIDITY 200] conflicting"],
            ["* OK Server text mentions UIDVALIDITY 100 without a response code"]
        ]
        let firstRaw = rawMail(id: nil, body: "First invitation")
        let secondRaw = rawMail(id: nil, body: "Different invitation reusing UID 42")
        for lines in scenarios {
            let first = try await fetchIMAP(validityLines: lines, raw: firstRaw)
            let repeated = try await fetchIMAP(validityLines: lines, raw: firstRaw)
            let second = try await fetchIMAP(validityLines: lines, raw: secondRaw)
            XCTAssertTrue(first.providerMessageID.contains("|sha256:"))
            XCTAssertEqual(first.providerMessageID, repeated.providerMessageID)
            XCTAssertNotEqual(first.providerMessageID, second.providerMessageID)

            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
            XCTAssertEqual(store.ingest([first, repeated, second]), 2)
        }
    }

    func testUIDValidityAcceptsCaseInsensitiveResponseAndMaximumValue() async throws {
        let message = try await fetchIMAP(
            validityLines: ["* ok [uidvalidity 4294967295] valid"],
            raw: rawMail(id: "maximum")
        )
        XCTAssertTrue(message.providerMessageID.contains("|uidvalidity:4294967295|42"))
    }

    func testUIDValidityIsReadFromSuccessfulExamineAfterUnsafeLoginRetry() async throws {
        let raw = rawMail(id: "retry")
        let lines = [
            "* OK ready", "A001 OK login", "A002 NO Unsafe Login", "A003 OK ID accepted",
            "* OK [UIDVALIDITY 900] valid", "A004 OK [READ-ONLY] opened",
            "* SEARCH 42", "A005 OK search",
            "* 1 FETCH (UID 42 RFC822.SIZE \(raw.count))", "A006 OK size",
            "* 1 FETCH (UID 42 BODY[] {\(raw.count)}"
        ]
        var response = Data(lines.joined(separator: "\r\n").appending("\r\n").utf8)
        response.append(raw)
        response.append(Data(")\r\nA007 OK body\r\n* BYE\r\nA008 OK logout\r\n".utf8))
        let transport = IdentityTestTransport(response)
        let configuration = try MailConnectionConfiguration(
            settings: MailInboxSettings(host: "imap.example.com", username: "person@example.com"), password: "test"
        )
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }
        let result = try await client.fetchLatest(limit: 1)
        let message = try XCTUnwrap(result.messages.first)
        XCTAssertTrue(message.providerMessageID.contains("|uidvalidity:900|42"))
        XCTAssertTrue(transport.didClose)
    }

    func testLegacyIdentityMigrationPreservesReviewAndAIWithEscapedAccount() async throws {
        let host = "2001:db8::1"
        let username = "candidate|percent%tag@example.com"
        let raw = rawMail(id: "migration", body: "<p>Interview <a href='https://meeting.example.com'>join</a></p>", html: true)
        let current = try await fetchIMAP(
            validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: raw, port: 1993,
            host: host, username: username
        )
        var legacy = current
        legacy.id = UUID()
        legacy.providerMessageID = "imap|\(host)|\(username)|42"
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([legacy]), 1)
        let applicationID = UUID()
        store.markProcessed(legacy.id, linkedApplicationID: applicationID)
        let analysis = sampleAnalysis()
        store.saveAIAnalysis(analysis, for: legacy.id)
        let processedAt = store.messages.first?.processedAt

        XCTAssertEqual(store.ingest([current]), 0)

        let saved = try XCTUnwrap(store.messages.first)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(saved.providerMessageID, current.providerMessageID)
        XCTAssertEqual(saved.id, legacy.id)
        XCTAssertEqual(saved.processingState, .processed)
        XCTAssertEqual(saved.linkedApplicationID, applicationID)
        XCTAssertEqual(saved.processedAt, processedAt)
        XCTAssertEqual(saved.aiAnalysis, analysis)
        XCTAssertEqual(saved.body, current.body)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(reloaded.messages.first?.providerMessageID, current.providerMessageID)
        XCTAssertEqual(reloaded.messages.first?.id, legacy.id)
        XCTAssertEqual(reloaded.messages.first?.aiAnalysis, analysis)
    }

    func testLegacyUIDCollisionWithDifferentRFCIDsImportsBothMessages() throws {
        let first = try MailRFC822Parser.message(from: rawMail(id: "first"), provider: "imap", providerMessageID: "imap|imap.example.com|person@example.com|42")
        let second = try MailRFC822Parser.message(from: rawMail(id: "second"), provider: "imap", providerMessageID: first.providerMessageID)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())

        XCTAssertEqual(store.ingest([first, second]), 2)
        XCTAssertEqual(store.ingest([first, second]), 0)
        XCTAssertEqual(store.messages.count, 2)
    }

    func testLegacyIdentityWithoutRFCIDIsNotAssumedToBeTheSameMessage() async throws {
        let current = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: rawMail(id: nil))
        var legacy = current
        legacy.id = UUID()
        legacy.providerMessageID = "imap|imap.example.com|person@example.com|42"
        legacy.processingState = .processed
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())

        XCTAssertEqual(store.ingest([legacy, current]), 2)
        XCTAssertEqual(store.messages.first(where: { $0.id == legacy.id })?.processingState, .processed)
        XCTAssertEqual(store.ingest([current]), 0)
    }

    func testMatchingRFCIDDoesNotUpgradeAnotherAccountsLegacyIdentity() async throws {
        let raw = rawMail(id: "shared-copy")
        let current = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: raw, username: "second@example.com")
        let legacy = try MailRFC822Parser.message(
            from: raw, provider: "imap", providerMessageID: "imap|imap.example.com|first@example.com|42"
        )
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([legacy]), 1)

        XCTAssertEqual(store.ingest([current]), 0)
        XCTAssertEqual(store.messages.first?.providerMessageID, legacy.providerMessageID)
        XCTAssertEqual(store.messages.first?.id, legacy.id)
    }

    func testIdentityMigrationRollsBackWhenCacheCannotBeWritten() async throws {
        let current = try await fetchIMAP(validityLines: ["* OK [UIDVALIDITY 100] valid"], raw: rawMail(id: "rollback"))
        var legacy = current
        legacy.providerMessageID = "imap|imap.example.com|person@example.com|42"
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([legacy]), 1)
        let backup = url.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        XCTAssertEqual(store.ingest([current]), 0)
        XCTAssertEqual(store.messages.first?.providerMessageID, legacy.providerMessageID)
        XCTAssertNotNil(store.lastError)

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
        XCTAssertEqual(store.ingest([current]), 0)
        XCTAssertEqual(store.messages.first?.providerMessageID, current.providerMessageID)
        XCTAssertNil(store.lastError)
    }

    func testHTMLBodyRefreshInvalidatesAIAndRollsBackBothOnWriteFailure() async throws {
        let original = try await fetchIMAP(
            validityLines: ["* OK [UIDVALIDITY 100] valid"],
            raw: rawMail(id: "html-refresh", body: "<p>Interview invitation</p>", html: true)
        )
        let refreshed = try await fetchIMAP(
            validityLines: ["* OK [UIDVALIDITY 100] valid"],
            raw: rawMail(id: "html-refresh", body: "<p>Interview <a href='https://meeting.example.com/new'>join</a></p>", html: true)
        )
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([original]), 1)
        let applicationID = UUID()
        store.markProcessed(original.id, linkedApplicationID: applicationID)
        store.saveAIAnalysis(sampleAnalysis(), for: original.id)
        let saved = try XCTUnwrap(store.messages.first)
        let backup = url.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        XCTAssertEqual(store.ingest([refreshed]), 0)
        XCTAssertEqual(store.messages.first, saved)
        XCTAssertNotNil(store.lastError)

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
        XCTAssertEqual(store.ingest([refreshed]), 0)
        let updated = try XCTUnwrap(store.messages.first)
        XCTAssertEqual(updated.body, refreshed.body)
        XCTAssertNil(updated.aiAnalysis)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.processingState, .processed)
        XCTAssertEqual(updated.linkedApplicationID, applicationID)
        XCTAssertEqual(updated.processedAt, saved.processedAt)
        XCTAssertNil(store.lastError)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(reloaded.messages.first?.body, refreshed.body)
        XCTAssertNil(reloaded.messages.first?.aiAnalysis)
    }

    func testPOP3IdentitiesIncludePortAndMigrateLegacyUIDWithSeparators() async throws {
        let first = try await fetchPOP3(port: 995)
        let second = try await fetchPOP3(port: 1995)
        XCTAssertNotEqual(first.providerMessageID, second.providerMessageID)
        var legacy = first
        legacy.providerMessageID = "pop3|pop.example.com|person|tag@example.com|message|uid%42"
        legacy.processingState = .ignored
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: IdentityTestCredentials())
        XCTAssertEqual(store.ingest([legacy]), 1)
        XCTAssertEqual(store.ingest([first]), 0)
        XCTAssertEqual(store.messages.first?.providerMessageID, first.providerMessageID)
        XCTAssertEqual(store.messages.first?.processingState, .ignored)
    }

    private func fetchIMAP(
        validityLines: [String], raw: Data, port: Int = 993,
        host: String = "imap.example.com", username: String = "person@example.com"
    ) async throws -> MailInboxMessage {
        var response = Data(([
            "* OK ready", "A001 OK login"
        ] + validityLines + [
            "A002 OK [READ-ONLY] opened", "* SEARCH 42", "A003 OK search",
            "* 1 FETCH (UID 42 RFC822.SIZE \(raw.count))", "A004 OK size",
            "* 1 FETCH (UID 42 BODY[] {\(raw.count)}"
        ]).joined(separator: "\r\n").appending("\r\n").utf8)
        response.append(raw)
        response.append(Data(")\r\nA005 OK body\r\n* BYE\r\nA006 OK logout\r\n".utf8))
        let transport = IdentityTestTransport(response)
        let configuration = try MailConnectionConfiguration(
            settings: MailInboxSettings(host: host, port: port, username: username), password: "test"
        )
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }
        let result = try await client.fetchLatest(limit: 1)
        XCTAssertNil(result.interruption)
        XCTAssertTrue(transport.didClose)
        return try XCTUnwrap(result.messages.first)
    }

    private func fetchPOP3(port: Int) async throws -> MailInboxMessage {
        let raw = rawMail(id: "pop3-\(port)")
        let lines = ["+OK ready", "+OK user", "+OK password", "+OK listing",
                     "1 message|uid%42", ".", "+OK 1 \(raw.count)", "+OK content"]
        var response = Data(lines.joined(separator: "\r\n").appending("\r\n").utf8)
        response.append(raw)
        response.append(Data("\r\n.\r\n+OK bye\r\n".utf8))
        let transport = IdentityTestTransport(response)
        let configuration = try MailConnectionConfiguration(
            settings: MailInboxSettings(receivingProtocol: .pop3, host: "pop.example.com", port: port, username: "person|tag@example.com"),
            password: "test"
        )
        let client = POP3MailClient(configuration: configuration) { _, _ in transport }
        let result = try await client.fetchLatest(limit: 1)
        XCTAssertNil(result.interruption)
        return try XCTUnwrap(result.messages.first)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MailIdentityTests-\(UUID().uuidString)")
            .appendingPathComponent("mail-inbox.json")
    }

    private func rawMail(id: String?, body: String = "Interview invitation", html: Bool = false) -> Data {
        let messageID = id.map { "Message-ID: <\($0)@example.com>\r\n" } ?? ""
        return Data((
            "Subject: Interview invitation\r\nFrom: hr@example.com\r\n" +
            "Date: Fri, 4 Sep 2026 08:30:00 +0000\r\n" + messageID +
            "Content-Type: text/\(html ? "html" : "plain"); charset=utf-8\r\n\r\n\(body)\r\n"
        ).utf8)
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
