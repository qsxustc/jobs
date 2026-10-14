import Foundation
import XCTest
@testable import AutumnJobsApp

private final class InMemoryCredentialStore: MailCredentialStoring {
    var password: String?

    init(_ password: String? = nil) { self.password = password }
    func readPassword() throws -> String? { password }
    func savePassword(_ value: String) throws { password = value }
    func deletePassword() throws { password = nil }
}

private final class ScriptedMailTransport: MailTransport {
    private var chunks: [Data]
    private(set) var sent = Data()
    private(set) var didConnect = false
    private(set) var didClose = false

    init(_ response: Data, chunkSize: Int = .max) {
        if chunkSize >= response.count {
            chunks = [response]
        } else {
            chunks = stride(from: 0, to: response.count, by: chunkSize).map {
                Data(response[$0..<min($0 + chunkSize, response.count)])
            }
        }
    }

    func connect() async throws { didConnect = true }

    func send(_ data: Data) async throws {
        sent.append(data)
    }

    func receive(maximumLength: Int) async throws -> Data {
        guard !chunks.isEmpty else { throw GenericMailError.connectionClosed }
        var value = chunks.removeFirst()
        if value.count > maximumLength {
            chunks.insert(Data(value.dropFirst(maximumLength)), at: 0)
            value = Data(value.prefix(maximumLength))
        }
        return value
    }

    func close() { didClose = true }

    var sentText: String { String(decoding: sent, as: UTF8.self) }
}

private final class StubMailClient: MailReceiving {
    var messages: [MailInboxMessage] = []
    var skippedMessageCount = 0
    var interruption: String?
    var error: Error?
    private(set) var checked = false
    private(set) var fetchedLimit: Int?
    private(set) var fetchCount = 0

    func checkConnection() async throws {
        checked = true
        if let error { throw error }
    }

    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        fetchCount += 1
        fetchedLimit = limit
        if let error { throw error }
        return MailFetchResult(messages: messages, skippedMessageCount: skippedMessageCount, interruption: interruption)
    }
}

final class MailInboxTests: XCTestCase {
    func testRFC822ParserDecodesHTMLSubjectSenderAndClassification() throws {
        let raw = Data("""
        Subject: =?UTF-8?B?6Z2i6K+V6YKA6K+3?=
        From: =?UTF-8?B?5pif5rW35oub6IGY?= <hr@example.com>
        Date: Fri, 4 Sep 2026 16:30:00 +0800
        Message-ID: <abc@example.com>
        Content-Type: text/html; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        <style>body{display:none}</style><p>=E5=BA=94=E8=81=98=E5=B2=97=E4=BD=8D=EF=BC=9A=E5=90=8E=E7=AB=AF=E5=B7=A5=E7=A8=8B=E5=B8=88</p><p>=E9=9D=A2=E8=AF=95=E6=97=B6=E9=97=B4=EF=BC=9A2026=E5=B9=B49=E6=9C=888=E6=97=A5 14:30</p><script>alert('x')</script>
        """.replacingOccurrences(of: "\n", with: "\r\n").utf8)

        let message = try MailRFC822Parser.message(
            from: raw,
            provider: "imap",
            providerMessageID: "imap|example|42"
        )

        XCTAssertEqual(message.subject, "面试邀请")
        XCTAssertEqual(message.sender.name, "星海招聘")
        XCTAssertEqual(message.sender.email, "hr@example.com")
        XCTAssertEqual(message.rfcMessageID, "<abc@example.com>")
        XCTAssertEqual(message.category, .schedule)
        XCTAssertEqual(message.processingState, .pending)
        XCTAssertTrue(message.body.contains("后端工程师"))
        XCTAssertFalse(message.body.contains("display:none"))
        XCTAssertFalse(message.body.contains("alert('x')"))
    }

    func testRFC822ParserPrefersPlainTextAndDetectsAttachment() throws {
        let plain = Data("请于2026年9月8日参加面试".utf8).base64EncodedString()
        let raw = Data("""
        Subject: multipart test
        From: jobs@example.com
        Content-Type: multipart/mixed; boundary="outer"

        --outer
        Content-Type: multipart/alternative; boundary=inner

        --inner
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        \(plain)
        --inner
        Content-Type: text/html; charset=utf-8

        <p>不应优先显示的 HTML</p>
        --inner--
        --outer
        Content-Type: application/pdf; name="interview.pdf"
        Content-Disposition: attachment; filename="interview.pdf"
        Content-Transfer-Encoding: base64

        JVBERi0xLjQ=
        --outer--
        """.replacingOccurrences(of: "\n", with: "\r\n").utf8)

        let message = try MailRFC822Parser.message(
            from: raw,
            provider: "pop3",
            providerMessageID: "pop3|example|uid"
        )

        XCTAssertEqual(message.body, "请于2026年9月8日参加面试")
        XCTAssertEqual(message.bodyFormat, "PLAIN")
        XCTAssertTrue(message.hasAttachments)
        XCTAssertEqual(message.category, .schedule)
    }

    func testIMAPClientHandlesLiteralAndUsesReadOnlyMailbox() async throws {
        let rawMessage = Data("""
        Subject: Interview invitation
        From: Recruiter <jobs@example.com>
        Date: Fri, 4 Sep 2026 08:30:00 +0000
        Message-ID: <imap-42@example.com>
        Content-Type: text/plain; charset=utf-8

        interview time: 2026-09-08 14:30
        """.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        var response = Data([
            "* OK IMAP ready\r\n",
            "A001 OK LOGIN completed\r\n",
            "* FLAGS (\\Seen)\r\n",
            "A002 OK [READ-ONLY] EXAMINE completed\r\n",
            "* SEARCH 40 41 42\r\n",
            "A003 OK SEARCH completed\r\n",
            "* 3 FETCH (UID 42 RFC822.SIZE \(rawMessage.count))\r\n",
            "A004 OK FETCH completed\r\n",
            "* 3 FETCH (UID 42 BODY[] {\(rawMessage.count)}\r\n",
        ].joined().utf8)
        response.append(rawMessage)
        response.append(Data(")\r\nA005 OK FETCH completed\r\n* BYE\r\nA006 OK LOGOUT completed\r\n".utf8))
        let transport = ScriptedMailTransport(response, chunkSize: 17)
        let settings = MailInboxSettings(host: "imap.example.com", username: "person@example.com")
        let configuration = try MailConnectionConfiguration(settings: settings, password: "secret")
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }

        let messages = try await client.fetchLatest(limit: 1).messages

        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].provider, "imap")
        XCTAssertTrue(messages[0].providerMessageID.hasSuffix("|42"))
        XCTAssertEqual(messages[0].rfcMessageID, "<imap-42@example.com>")
        XCTAssertTrue(transport.sentText.contains("LOGIN \"person@example.com\" \"secret\""))
        XCTAssertTrue(transport.sentText.contains("EXAMINE INBOX"))
        XCTAssertTrue(transport.sentText.contains("BODY.PEEK[]"))
        XCTAssertFalse(transport.sentText.contains("SELECT INBOX"))
        XCTAssertTrue(transport.didClose)
    }

    func testIMAPClientIdentifiesCoremailBeforeMailboxAccess() async throws {
        let response = Data([
            "* OK Coremail ready\r\n",
            "A001 OK LOGIN completed\r\n",
            "* ID (\"name\" \"Coremail\")\r\n",
            "A002 OK ID completed\r\n",
            "* FLAGS (\\Seen)\r\n",
            "A003 OK [READ-ONLY] EXAMINE completed\r\n",
            "* SEARCH\r\n",
            "A004 OK SEARCH completed\r\n",
            "* BYE\r\n",
            "A005 OK LOGOUT completed\r\n",
        ].joined().utf8)
        let transport = ScriptedMailTransport(response, chunkSize: 13)
        let settings = MailInboxSettings(host: "imap.188.com", username: "person@188.com")
        let configuration = try MailConnectionConfiguration(settings: settings, password: "authorization-code")
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }

        let messages = try await client.fetchLatest(limit: 1).messages

        XCTAssertTrue(messages.isEmpty)
        let sent = transport.sentText
        let idRange = try XCTUnwrap(sent.range(of: "A002 ID ("))
        let examineRange = try XCTUnwrap(sent.range(of: "A003 EXAMINE INBOX"))
        XCTAssertLessThan(idRange.lowerBound, examineRange.lowerBound)
        XCTAssertTrue(sent.contains(#""name" "Autumn Jobs""#))
    }

    func testIMAPClientRetriesUnsafeLoginAfterIdentifying() async throws {
        let response = Data([
            "* OK Coremail ready\r\n",
            "A001 OK LOGIN completed\r\n",
            "A002 NO EXAMINE Unsafe Login. Please contact support@example.com for help\r\n",
            "* ID (\"name\" \"Coremail\")\r\n",
            "A003 OK ID completed\r\n",
            "* FLAGS (\\Seen)\r\n",
            "A004 OK [READ-ONLY] EXAMINE completed\r\n",
            "* SEARCH\r\n",
            "A005 OK SEARCH completed\r\n",
            "* BYE\r\n",
            "A006 OK LOGOUT completed\r\n",
        ].joined().utf8)
        let transport = ScriptedMailTransport(response, chunkSize: 19)
        let settings = MailInboxSettings(host: "mail.example.com", username: "person@example.com")
        let configuration = try MailConnectionConfiguration(settings: settings, password: "authorization-code")
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }

        let messages = try await client.fetchLatest(limit: 1).messages

        XCTAssertTrue(messages.isEmpty)
        XCTAssertTrue(transport.sentText.contains("A002 EXAMINE INBOX\r\n"))
        XCTAssertTrue(transport.sentText.contains("A003 ID ("))
        XCTAssertTrue(transport.sentText.contains("A004 EXAMINE INBOX\r\n"))
    }

    func testIMAPClientMapsLoginFailure() async throws {
        let response = Data("* OK ready\r\nA001 NO invalid credentials\r\n".utf8)
        let transport = ScriptedMailTransport(response)
        let settings = MailInboxSettings(host: "imap.example.com", username: "person@example.com")
        let configuration = try MailConnectionConfiguration(settings: settings, password: "bad")
        let client = IMAPMailClient(configuration: configuration) { _, _ in transport }

        do {
            try await client.checkConnection()
            XCTFail("Expected authentication failure")
        } catch let error as GenericMailError {
            guard case .authenticationFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testPOP3ClientUsesUIDLAndRemovesDotStuffing() async throws {
        let response = Data("""
        +OK POP3 ready\r
        +OK user accepted\r
        +OK pass accepted\r
        +OK uid listing\r
        1 old-uid\r
        2 newest-uid\r
        .\r
        +OK 2 180\r
        +OK 180 octets\r
        Subject: Application update\r
        From: jobs@example.com\r
        Message-ID: <pop-new@example.com>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        ..投递成功，简历已收到\r
        .\r
        +OK bye\r
        """.utf8)
        let transport = ScriptedMailTransport(response, chunkSize: 11)
        let settings = MailInboxSettings(
            receivingProtocol: .pop3,
            host: "pop.example.com",
            port: 995,
            username: "person@example.com"
        )
        let configuration = try MailConnectionConfiguration(settings: settings, password: "secret")
        let client = POP3MailClient(configuration: configuration) { _, _ in transport }

        let messages = try await client.fetchLatest(limit: 1).messages

        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].provider, "pop3")
        XCTAssertTrue(messages[0].providerMessageID.hasSuffix("|newest-uid"))
        XCTAssertTrue(messages[0].body.hasPrefix(".投递成功"))
        XCTAssertEqual(messages[0].category, .applicationUpdate)
        XCTAssertTrue(transport.sentText.contains("UIDL\r\n"))
        XCTAssertTrue(transport.sentText.contains("RETR 2\r\n"))
        XCTAssertFalse(transport.sentText.contains("RETR 1\r\n"))
    }

    func testConnectionConfigurationRequiresTLSDefaultsAndRejectsUnsafeCredentials() throws {
        XCTAssertEqual(MailReceivingProtocol.imap.defaultPort, 993)
        XCTAssertEqual(MailReceivingProtocol.pop3.defaultPort, 995)
        XCTAssertThrowsError(try MailConnectionConfiguration(
            settings: MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            password: "line1\nline2"
        )) { error in
            XCTAssertEqual(error as? GenericMailError, .unsafeCredential)
        }
    }

    func testClassifierKeepsCancellationOutOfNewScheduleFlow() {
        let classification = MailMessageClassifier.classify(
            subject: "面试取消通知",
            body: "原定于明天下午的技术面试取消，请等待后续安排。"
        )
        XCTAssertEqual(classification.category, .cancellation)
        XCTAssertFalse(classification.category.supportsEventImport)
    }

    func testClassifierRecognizesOfferBeforeGenericRecruitingTerms() {
        let classification = MailMessageClassifier.classify(
            subject: "录用通知",
            body: "恭喜你通过招聘流程，请查收薪资方案。"
        )
        XCTAssertEqual(classification.category, .offer)
        XCTAssertGreaterThanOrEqual(classification.confidence, 80)
    }

    @MainActor
    func testInboxSynchronizesThroughInjectedGenericClientAndDeduplicates() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mail-inbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentialStore = InMemoryCredentialStore("secret")
        let client = StubMailClient()
        let message = sampleMessage()
        client.messages = [message, message]
        let store = MailInboxStore(
            storageURL: url,
            credentialStore: credentialStore,
            clientFactory: { _, password in
                XCTAssertEqual(password, "secret")
                return client
            }
        )
        try store.saveSettings(
            MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("secret")
        )

        await store.synchronizeLatest()

        XCTAssertEqual(client.fetchedLimit, 20)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertNil(store.lastError)
        XCTAssertNotNil(store.lastSyncedAt)

        let applicationID = UUID()
        store.markProcessed(message.id, linkedApplicationID: applicationID)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: credentialStore) { _, _ in client }
        XCTAssertEqual(reloaded.messages.first?.processingState, .processed)
        XCTAssertEqual(reloaded.messages.first?.linkedApplicationID, applicationID)
    }

    @MainActor
    func testPasswordIsKeptOutOfPersistedJSON() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mail-password-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentials = InMemoryCredentialStore()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)

        try store.saveSettings(
            MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("super-secret-value")
        )

        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(saved.contains("super-secret-value"))
        XCTAssertEqual(credentials.password, "super-secret-value")
        XCTAssertTrue(store.hasStoredPassword)
    }

    @MainActor
    func testPollingDoesNotRetainReleasedInbox() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mail-lifetime-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let sleeping = expectation(description: "轮询进入等待")
        let cancelled = expectation(description: "对象释放时取消轮询")
        let client = StubMailClient()
        var store: MailInboxStore? = MailInboxStore(
            storageURL: url,
            credentialStore: InMemoryCredentialStore(),
            pollingSleep: { _ in
                sleeping.fulfill()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    cancelled.fulfill()
                    throw error
                }
            },
            clientFactory: { _, _ in client }
        )
        try store?.saveSettings(
            MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("test-password")
        )
        await store?.enableAutomaticSync()
        await fulfillment(of: [sleeping], timeout: 1)

        weak var releasedStore = store
        store = nil
        XCTAssertNil(releasedStore)
        releasedStore?.stopForApplicationTermination()
        await fulfillment(of: [cancelled], timeout: 1)
    }

    @MainActor
    func testRepeatedWindowStartsShareOnePollingTaskAndDisableCancelsIt() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mail-polling-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let sleeping = expectation(description: "只有一个轮询计时器")
        let resumed = expectation(description: "已取消的等待返回")
        var continuation: CheckedContinuation<Void, Never>?
        let client = StubMailClient()
        let store = MailInboxStore(
            storageURL: url,
            credentialStore: InMemoryCredentialStore(),
            pollingSleep: { _ in
                await withCheckedContinuation {
                    continuation = $0
                    sleeping.fulfill()
                }
                resumed.fulfill()
            },
            clientFactory: { _, _ in client }
        )
        try store.saveSettings(
            MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("test-password")
        )
        await store.enableAutomaticSync()
        await fulfillment(of: [sleeping], timeout: 1)
        for _ in 0..<10 { await store.startIfEnabled() }
        XCTAssertEqual(client.fetchCount, 1)
        XCTAssertTrue(store.keepsApplicationAliveForMail)

        store.disableAutomaticSync()
        continuation?.resume()
        await fulfillment(of: [resumed], timeout: 1)
        XCTAssertEqual(client.fetchCount, 1)
        XCTAssertFalse(store.isWatching)
        XCTAssertFalse(store.keepsApplicationAliveForMail)
    }

    @MainActor
    func testLegacySnapshotMigratesWithoutRestartingAutomaticCollection() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mail-old-schema-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let oldJSON = Data("""
        {"schemaVersion":2,"messages":[],"settings":{"automaticSyncEnabled":true,"latestSyncLimit":20}}
        """.utf8)
        try oldJSON.write(to: url)

        let store = MailInboxStore(storageURL: url, credentialStore: InMemoryCredentialStore())

        XCTAssertEqual(store.settings.receivingProtocol, .imap)
        XCTAssertEqual(store.settings.port, 993)
        XCTAssertFalse(store.automaticSyncEnabled)
        XCTAssertFalse(store.keepsApplicationAliveForMail)
    }

    @MainActor
    func testChangingAccountWithoutNewPasswordClearsOldCredential() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mail-account-change-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentials = InMemoryCredentialStore("old-secret")
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)

        try store.saveSettings(
            MailInboxSettings(host: "imap.new.example", username: "new@example.com"),
            passwordUpdate: .keep
        )

        XCTAssertNil(credentials.password)
        XCTAssertFalse(store.hasStoredPassword)
    }

    private func sampleMessage() -> MailInboxMessage {
        MailInboxMessage(
            provider: "imap",
            providerMessageID: "imap|example|same",
            rfcMessageID: "<same@example.com>",
            subject: "笔试邀请",
            sender: MailSender(name: "招聘团队", email: "jobs@example.com"),
            receivedAt: Date(timeIntervalSince1970: 2_000_000_000),
            body: "请于2026年9月8日参加笔试",
            bodyFormat: "PLAIN",
            hasAttachments: false,
            category: .schedule,
            confidence: 90,
            processingState: .pending,
            importedAt: Date(timeIntervalSince1970: 2_000_000_001)
        )
    }
}

extension MailInboxTests {
    func testHTMLInvitationRetainsMeetingLinksAndQueryParameters() throws {
        let target = "https://meeting.example.com/join?id=123&code=abc"
        let anchors = [
            "<a href=\"https://meeting.example.com/join?id=123&amp;code=abc\"><b>点击进入会议</b></a>",
            "<A HREF='https://meeting.example.com/join?id=123&#38;code=abc'>点击进入会议</A>",
            "<a href=https://meeting.example.com/join?id=123&amp;code=abc>点击进入会议</a>",
            "<a title=\" href='https://wrong.example.com'\" data-href='https://wrong.example.com' href='https://meeting.example.com/join?id=123&amp;code=abc'>点击进入会议</a>"
        ]
        for anchor in anchors {
            let raw = Data("""
            Subject: 面试邀请
            Content-Type: text/html; charset=utf-8

            <p>面试时间：2026年9月22日14:30</p>
            <p>会议链接：\(anchor)</p>
            """.utf8)
            let message = try MailRFC822Parser.message(from: raw, provider: "imap", providerMessageID: "html")
            XCTAssertTrue(message.body.contains(target))
            XCTAssertFalse(message.body.contains("<a"))
            XCTAssertEqual(MailNoticeParser.analyze(message.analysisText).meetingURL, target)
        }
    }

    func testHTMLLinkExtractionKeepsUnsafeTargetsAndScriptsOutOfText() {
        let result = MailBodySanitizer.plainText(fromHTML: """
        <script><a href="https://hidden.example.com">script</a></script>
        <a href="javascript:alert(1)">不安全链接</a>
        <a href="file:///private/file">文件链接</a>
        <a href="/relative">相对链接</a>
        <a href="https://meeting.example.com/?literal=&amp;lt;">会议</a>
        """)
        XCTAssertFalse(result.contains("hidden.example.com"))
        XCTAssertFalse(result.contains("javascript:"))
        XCTAssertFalse(result.contains("file:"))
        XCTAssertFalse(result.contains("/relative"))
        XCTAssertTrue(result.contains("https://meeting.example.com/?literal=&lt;"))
        XCTAssertTrue(result.contains("不安全链接"))
    }

    func testIMAPSkipsLargeAndMalformedMailAndContinuesFetching() async throws {
        let first = rawInvitation(id: "first")
        let malformed = Data("Content-Type: multipart/mixed\r\n\r\nbroken MIME".utf8)
        let last = rawInvitation(id: "last")
        var transcript = [
            "* OK ready\r\n", "A001 OK LOGIN\r\n", "A002 OK EXAMINE\r\n",
            "* SEARCH 1 2 3 4\r\n", "A003 OK SEARCH\r\n",
            "* 1 FETCH (UID 1 RFC822.SIZE \(first.count))\r\n", "A004 OK FETCH\r\n"
        ].joined()
        transcript += imapLiteral(first, uid: 1, tag: "A005")
        transcript += "* 2 FETCH (UID 2 RFC822.SIZE 2097153)\r\nA006 OK FETCH\r\n"
        transcript += "* 3 FETCH (RFC822.SIZE \(malformed.count) UID 3)\r\nA007 OK FETCH\r\n"
        transcript += imapLiteral(malformed, uid: 3, tag: "A008")
        transcript += "* 4 FETCH (UID 4 RFC822.SIZE \(last.count))\r\nA009 OK FETCH\r\n"
        transcript += imapLiteral(last, uid: 4, tag: "A010")
        transcript += "* BYE\r\nA011 OK LOGOUT\r\n"
        let transport = ScriptedMailTransport(Data(transcript.utf8), chunkSize: 23)
        let settings = MailInboxSettings(host: "imap.example.com", username: "person@example.com")
        let config = try MailConnectionConfiguration(settings: settings, password: "secret")
        let client = IMAPMailClient(configuration: config) { _, _ in transport }

        let result = try await client.fetchLatest(limit: 4)

        XCTAssertEqual(result.messages.map(\.rfcMessageID), ["<first@example.com>", "<last@example.com>"])
        XCTAssertEqual(result.skippedMessageCount, 2)
        XCTAssertNotNil(result.warning)
        XCTAssertNil(result.interruption)
        XCTAssertFalse(transport.sentText.contains("UID FETCH 2 (BODY"))
        XCTAssertTrue(transport.sentText.contains("UID FETCH 4 (BODY.PEEK[])"))
        XCTAssertTrue(transport.sentText.contains("A011 LOGOUT"))
    }

    func testPOP3SkipsLargeAndMalformedMailAndContinuesFetching() async throws {
        let first = String(decoding: rawInvitation(id: "first"), as: UTF8.self)
        let last = String(decoding: rawInvitation(id: "last"), as: UTF8.self)
        let transcript = [
            "+OK ready\r\n", "+OK user\r\n", "+OK pass\r\n", "+OK UIDL\r\n",
            "1 first\r\n2 big\r\n3 broken\r\n4 last\r\n.\r\n",
            "+OK 1 300\r\n", "+OK RETR\r\n", first, ".\r\n",
            "+OK 2 2097153\r\n",
            "+OK 3 200\r\n", "+OK RETR\r\n", "Content-Type: multipart/mixed\r\n\r\nbroken MIME\r\n.\r\n",
            "+OK 4 300\r\n", "+OK RETR\r\n", last, ".\r\n", "+OK bye\r\n"
        ].joined()
        let transport = ScriptedMailTransport(Data(transcript.utf8), chunkSize: 19)
        let settings = MailInboxSettings(receivingProtocol: .pop3, host: "pop.example.com", port: 995, username: "person@example.com")
        let config = try MailConnectionConfiguration(settings: settings, password: "secret")
        let client = POP3MailClient(configuration: config) { _, _ in transport }

        let result = try await client.fetchLatest(limit: 4)

        XCTAssertEqual(result.messages.map(\.rfcMessageID), ["<first@example.com>", "<last@example.com>"])
        XCTAssertEqual(result.skippedMessageCount, 2)
        XCTAssertNil(result.interruption)
        XCTAssertFalse(transport.sentText.contains("RETR 2\r\n"))
        XCTAssertTrue(transport.sentText.contains("RETR 4\r\n"))
        XCTAssertTrue(transport.sentText.contains("QUIT\r\n"))
    }

    func testIMAPKeepsCompletedMailWhenServerUnderstatesSize() async throws {
        let first = rawInvitation(id: "first")
        var transcript = [
            "* OK ready\r\n", "A001 OK LOGIN\r\n", "A002 OK EXAMINE\r\n",
            "* SEARCH 1 2 3\r\n", "A003 OK SEARCH\r\n",
            "* 1 FETCH (UID 1 RFC822.SIZE \(first.count))\r\n", "A004 OK FETCH\r\n"
        ].joined()
        transcript += imapLiteral(first, uid: 1, tag: "A005")
        transcript += "* 2 FETCH (UID 2 RFC822.SIZE 100)\r\nA006 OK FETCH\r\n"
        transcript += "* 2 FETCH (UID 2 BODY[] {2097153}\r\n"
        let transport = ScriptedMailTransport(Data(transcript.utf8))
        let settings = MailInboxSettings(host: "imap.example.com", username: "person@example.com")
        let config = try MailConnectionConfiguration(settings: settings, password: "secret")
        let client = IMAPMailClient(configuration: config) { _, _ in transport }

        let result = try await client.fetchLatest(limit: 3)

        XCTAssertEqual(result.messages.map(\.rfcMessageID), ["<first@example.com>"])
        XCTAssertNotNil(result.interruption)
        XCTAssertTrue(transport.didClose)
        XCTAssertFalse(transport.sentText.contains("UID FETCH 3"))
        XCTAssertFalse(transport.sentText.contains("LOGOUT"))
    }

    @MainActor
    func testInboxPersistsPartialResultsAndShowsSkippedMailWarning() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mail-partial-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentials = InMemoryCredentialStore()
        let client = StubMailClient()
        client.messages = [sampleMessage()]
        client.skippedMessageCount = 2
        let store = MailInboxStore(storageURL: url, credentialStore: credentials) { _, _ in client }
        try store.saveSettings(MailInboxSettings(host: "imap.example.com", username: "person@example.com"), passwordUpdate: .replace("secret"))

        await store.synchronizeLatest()

        XCTAssertEqual(store.messages.count, 1)
        XCTAssertTrue(store.lastWarning?.contains("2 封") == true)
        XCTAssertNil(store.lastError)
        XCTAssertNotNil(store.lastSyncedAt)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: credentials) { _, _ in client }
        XCTAssertEqual(reloaded.messages.count, 1)

        client.skippedMessageCount = 0
        await store.synchronizeLatest()
        XCTAssertNil(store.lastWarning)
        XCTAssertEqual(store.messages.count, 1)
    }

    @MainActor
    func testInboxRetainsCompletedMailAndFailureStateDuringAutomaticRetry() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mail-interrupted-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentials = InMemoryCredentialStore()
        let client = StubMailClient()
        client.messages = [sampleMessage()]
        client.interruption = "连接中断"
        let store = MailInboxStore(storageURL: url, credentialStore: credentials) { _, _ in client }
        try store.saveSettings(MailInboxSettings(host: "imap.example.com", username: "person@example.com"), passwordUpdate: .replace("secret"))
        defer { store.stopForApplicationTermination() }

        await store.enableAutomaticSync()

        XCTAssertEqual(store.messages.count, 1)
        XCTAssertTrue(store.isWatching)
        XCTAssertNil(store.lastSyncedAt)
        guard case .failed = store.syncState else { return XCTFail("同步中断不能显示为正常轮询") }
        XCTAssertTrue(store.lastError?.contains("已保留") == true)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: credentials) { _, _ in client }
        XCTAssertEqual(reloaded.messages.count, 1)
    }

    @MainActor
    func testResyncRestoresHTMLLinksWithoutResettingProcessingState() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mail-html-refresh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let credentials = InMemoryCredentialStore()
        let store = MailInboxStore(storageURL: url, credentialStore: credentials)
        var oldMessage = sampleMessage()
        oldMessage.bodyFormat = "HTML"
        oldMessage.body = "会议链接：点击进入会议"
        _ = store.ingest([oldMessage])
        let applicationID = UUID()
        store.markProcessed(oldMessage.id, linkedApplicationID: applicationID)
        let processedAt = store.messages.first?.processedAt

        var refreshed = oldMessage
        refreshed.id = UUID()
        refreshed.body = "会议链接：点击进入会议 (https://meeting.example.com/join)"
        let insertedCount = store.ingest([refreshed])

        XCTAssertEqual(insertedCount, 0)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.first?.id, oldMessage.id)
        XCTAssertEqual(store.messages.first?.body, refreshed.body)
        XCTAssertEqual(store.messages.first?.processingState, .processed)
        XCTAssertEqual(store.messages.first?.linkedApplicationID, applicationID)
        XCTAssertEqual(store.messages.first?.processedAt, processedAt)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: credentials)
        XCTAssertEqual(reloaded.messages.first?.body, refreshed.body)
        XCTAssertEqual(reloaded.messages.first?.processingState, .processed)
    }

    private func rawInvitation(id: String) -> Data {
        Data("Subject: 面试邀请\r\nMessage-ID: <\(id)@example.com>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n面试时间：2026年9月22日14:30\r\n".utf8)
    }

    private func imapLiteral(_ data: Data, uid: Int, tag: String) -> String {
        "* \(uid) FETCH (UID \(uid) BODY[] {\(data.count)}\r\n" + String(decoding: data, as: UTF8.self) + ")\r\n\(tag) OK FETCH\r\n"
    }
}
