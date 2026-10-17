import Foundation
import XCTest
@testable import AutumnJobsApp

final class MailCancellationTests: XCTestCase {
    func testCancelledClientsDoNotStartAConnection() async throws {
        for receivingProtocol in [MailReceivingProtocol.imap, .pop3] {
            let transport = BlockingMailTransport(response: Data(), blocked: nil)
            let client = try makeClient(receivingProtocol, transport: transport)
            let task = Task {
                // Cancellation is established before entering the mail client.
                try? await Task.sleep(for: .seconds(60))
                return try await client.fetchLatest(limit: 3)
            }
            task.cancel()
            await assertCancellation(task)
            XCTAssertFalse(transport.didConnect)
            XCTAssertEqual(transport.sentText, "")
        }
    }

    func testIMAPCancellationClosesBlockedReceiveAndDiscardsCompletedMessages() async throws {
        let raw = invitation("completed")
        let transcript = "* OK ready\r\nA001 OK LOGIN\r\nA002 OK EXAMINE\r\n"
            + "* SEARCH 1 2\r\nA003 OK SEARCH\r\n"
            + "* 1 FETCH (UID 1 RFC822.SIZE \(raw.count))\r\nA004 OK FETCH\r\n"
            + "* 1 FETCH (UID 1 BODY[] {\(raw.count)}\r\n\(raw))\r\nA005 OK FETCH\r\n"
        let blocked = expectation(description: "second message metadata receive is blocked")
        let transport = BlockingMailTransport(response: Data(transcript.utf8), blocked: blocked)
        let client = try makeClient(.imap, transport: transport)
        let task = Task { try await client.fetchLatest(limit: 2) }
        await fulfillment(of: [blocked], timeout: 2)

        task.cancel()

        await assertCancellation(task)
        XCTAssertTrue(transport.didClose)
        XCTAssertTrue(transport.sentText.contains("UID FETCH 2 (RFC822.SIZE)"))
        XCTAssertFalse(transport.sentText.contains("UID FETCH 2 (BODY.PEEK[])"))
        XCTAssertFalse(transport.sentText.contains("LOGOUT"))
    }

    func testPOP3CancellationClosesBlockedReceiveAndDiscardsCompletedMessages() async throws {
        let raw = invitation("completed")
        let transcript = "+OK ready\r\n+OK USER\r\n+OK PASS\r\n+OK UIDL\r\n1 first\r\n2 second\r\n.\r\n"
            + "+OK 1 \(raw.utf8.count)\r\n+OK RETR\r\n\(raw).\r\n"
        let blocked = expectation(description: "second message size receive is blocked")
        let transport = BlockingMailTransport(response: Data(transcript.utf8), blocked: blocked)
        let client = try makeClient(.pop3, transport: transport)
        let task = Task { try await client.fetchLatest(limit: 2) }
        await fulfillment(of: [blocked], timeout: 2)

        task.cancel()

        await assertCancellation(task)
        XCTAssertTrue(transport.didClose)
        XCTAssertTrue(transport.sentText.contains("LIST 2"))
        XCTAssertFalse(transport.sentText.contains("RETR 2"))
        XCTAssertFalse(transport.sentText.contains("QUIT"))
    }

    func testConnectionChecksClosePendingReceiveWhenCancelled() async throws {
        for receivingProtocol in [MailReceivingProtocol.imap, .pop3] {
            let blocked = expectation(description: "greeting receive is blocked")
            let transport = BlockingMailTransport(response: Data(), blocked: blocked)
            let client = try makeClient(receivingProtocol, transport: transport)
            let task = Task { try await client.checkConnection() }
            await fulfillment(of: [blocked], timeout: 2)
            task.cancel()
            do {
                try await task.value
                XCTFail("Cancelled connection check returned success")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertTrue(transport.didClose)
        }
    }

    func testNetworkContinuationHandlesCancellationBeforeInstallationAndLateCallbacks() async {
        let box = MailContinuationBox<Int>()
        box.resume(throwing: CancellationError())
        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                box.resume(returning: 1)
                box.resume(throwing: GenericMailError.connectionTimedOut)
            }
            XCTFail("Cancelled continuation returned success")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testNetworkContinuationResumesOnceWhenCompletionAndCancellationRace() async {
        for _ in 0..<30 {
            let box = MailContinuationBox<Int>()
            let group = DispatchGroup()
            do {
                let value = try await withCheckedThrowingContinuation { continuation in
                    box.install(continuation)
                    for success in [true, false] {
                        group.enter()
                        DispatchQueue.global().async {
                            if success { box.resume(returning: 42) }
                            else { box.resume(throwing: CancellationError()) }
                            group.leave()
                        }
                    }
                }
                XCTAssertEqual(value, 42)
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            await withCheckedContinuation { continuation in
                group.notify(queue: .global()) { continuation.resume() }
            }
            // A timeout after either outcome must also be ignored.
            box.resume(throwing: GenericMailError.connectionTimedOut)
        }
    }

    @MainActor
    func testDisablingSyncCancelsManualWorkerAndDoesNotPersistLatePartialResults() async throws {
        let started = expectation(description: "manual sync started")
        let cancelled = expectation(description: "manual worker cancelled")
        let client = PendingCancellationMailClient(started: started, cancelled: cancelled,
            lateResult: MailFetchResult(messages: [try message("old")], interruption: "closed"))
        let url = temporaryInboxURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try makeStore(url: url, clientFactory: { _, _ in client })
        let task = Task { await store.synchronizeLatest() }
        await fulfillment(of: [started], timeout: 2)

        store.disableAutomaticSync()
        await fulfillment(of: [cancelled], timeout: 2)
        await task.value

        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertNil(store.lastSyncedAt)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.syncState, .idle)
        let reloaded = MailInboxStore(storageURL: url, credentialStore: CancellationCredentialStore())
        XCTAssertTrue(reloaded.messages.isEmpty)
    }

    @MainActor
    func testCancellingManualCallerCancelsItsTrackedWorker() async throws {
        let started = expectation(description: "manual sync started")
        let cancelled = expectation(description: "manual cancellation reached client")
        let client = PendingCancellationMailClient(started: started, cancelled: cancelled)
        let url = temporaryInboxURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try makeStore(url: url, clientFactory: { _, _ in client })
        let task = Task { await store.synchronizeLatest() }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        await task.value
        XCTAssertEqual(store.syncState, .idle)
        XCTAssertNil(store.lastError)
    }

    @MainActor
    func testTerminationCancelsStartupWorkerAndRestartUsesANewWorker() async throws {
        let started = expectation(description: "startup sync started")
        let cancelled = expectation(description: "startup sync cancelled")
        let first = PendingCancellationMailClient(started: started, cancelled: cancelled,
            lateResult: MailFetchResult(messages: [try message("old")]))
        let fresh = ImmediateCancellationMailClient(result: MailFetchResult(messages: [try message("new")]))
        let url = temporaryInboxURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var settings = MailInboxSettings(host: "imap.example.com", username: "person@example.com")
        settings.automaticSyncEnabled = true
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(MailInboxSnapshot(messages: [], settings: settings)).write(to: url)
        var clientCount = 0
        let store = MailInboxStore(storageURL: url, credentialStore: CancellationCredentialStore("secret"),
            clientFactory: { _, _ in
                clientCount += 1
                return clientCount == 1 ? first : fresh
            })
        defer { store.stopForApplicationTermination() }
        let startup = Task { await store.startIfEnabled() }
        await fulfillment(of: [started], timeout: 2)
        store.stopForApplicationTermination()
        await fulfillment(of: [cancelled], timeout: 2)
        await startup.value

        await store.startIfEnabled()

        XCTAssertEqual(clientCount, 2)
        XCTAssertEqual(store.messages.map(\.rfcMessageID), ["<new@example.com>"])
        XCTAssertTrue(store.isWatching)
        XCTAssertNil(store.lastError)
    }

    @MainActor
    func testAccountChangeCancelsSettingsWorkerAndKeepsOnlyNewAccountResults() async throws {
        let started = expectation(description: "old settings sync started")
        let cancelled = expectation(description: "old account worker cancelled")
        let freshCompleted = expectation(description: "new account fetched")
        let first = PendingCancellationMailClient(started: started, cancelled: cancelled,
            lateResult: MailFetchResult(messages: [try message("old-account")]))
        let fresh = ImmediateCancellationMailClient(result: MailFetchResult(messages: [try message("new-account")]),
            completed: freshCompleted)
        let url = temporaryInboxURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = MailInboxStore(storageURL: url, credentialStore: CancellationCredentialStore(),
            clientFactory: { settings, _ in
                if settings.username == "old@example.com" { return first }
                return fresh
            })
        defer { store.stopForApplicationTermination() }
        var settings = MailInboxSettings(host: "imap.example.com", username: "old@example.com")
        settings.automaticSyncEnabled = true
        try store.saveSettings(settings, passwordUpdate: .replace("old-secret"))
        await fulfillment(of: [started], timeout: 2)

        settings.username = "new@example.com"
        try store.saveSettings(settings, passwordUpdate: .replace("new-secret"))
        await fulfillment(of: [cancelled, freshCompleted], timeout: 2)
        // Wait for the tracked worker's completion callback on the main actor.
        for _ in 0..<10 where store.isSyncing { await Task.yield() }

        XCTAssertEqual(store.accountEmail, "new@example.com")
        XCTAssertEqual(store.messages.map(\.rfcMessageID), ["<new-account@example.com>"])
        XCTAssertNil(store.lastError)
        XCTAssertTrue(store.isWatching)
    }

    @MainActor
    func testPollingDoesNotRetainStoreWhileItsNetworkWorkerIsBlocked() async throws {
        let sleeping = expectation(description: "polling sleep started")
        let started = expectation(description: "polling fetch started")
        let cancelled = expectation(description: "released inbox cancels blocked worker")
        let gate = CancellationPollingGate(sleeping: sleeping)
        let initial = ImmediateCancellationMailClient(result: MailFetchResult())
        let blocked = PendingCancellationMailClient(started: started, cancelled: cancelled)
        let url = temporaryInboxURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var clientCount = 0
        var store: MailInboxStore? = MailInboxStore(storageURL: url, credentialStore: CancellationCredentialStore(),
            pollingSleep: { _ in await gate.sleep() }, clientFactory: { _, _ in
                clientCount += 1
                // enableAutomaticSync validates the client once before fetching.
                return clientCount <= 2 ? initial : blocked
            })
        try store?.saveSettings(MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("secret"))
        await store?.enableAutomaticSync()
        await fulfillment(of: [sleeping], timeout: 2)
        await gate.resume()
        await fulfillment(of: [started], timeout: 2)

        weak var released = store
        store = nil

        XCTAssertNil(released)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    private func makeClient(_ receivingProtocol: MailReceivingProtocol, transport: MailTransport) throws -> MailReceiving {
        let settings = MailInboxSettings(receivingProtocol: receivingProtocol, host: "mail.example.com",
            port: receivingProtocol.defaultPort, username: "person@example.com")
        let configuration = try MailConnectionConfiguration(settings: settings, password: "fake-secret")
        switch receivingProtocol {
        case .imap: return IMAPMailClient(configuration: configuration) { _, _ in transport }
        case .pop3: return POP3MailClient(configuration: configuration) { _, _ in transport }
        }
    }

    private func assertCancellation(_ task: Task<MailFetchResult, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("Cancelled fetch returned partial results", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    @MainActor
    private func makeStore(url: URL, clientFactory: @escaping MailClientFactory) throws -> MailInboxStore {
        let store = MailInboxStore(storageURL: url, credentialStore: CancellationCredentialStore(), clientFactory: clientFactory)
        try store.saveSettings(MailInboxSettings(host: "imap.example.com", username: "person@example.com"),
            passwordUpdate: .replace("secret"))
        return store
    }

    private func invitation(_ id: String) -> String {
        "Subject: 面试邀请\r\nMessage-ID: <\(id)@example.com>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n面试时间：2026年10月20日14:00\r\n"
    }

    private func message(_ id: String) throws -> MailInboxMessage {
        try MailRFC822Parser.message(from: Data(invitation(id).utf8), provider: "imap", providerMessageID: id)
    }

    private func temporaryInboxURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mail-cancellation-\(UUID()).json")
    }
}

private final class CancellationCredentialStore: MailCredentialStoring {
    var password: String?
    init(_ password: String? = nil) { self.password = password }
    func readPassword() throws -> String? { password }
    func savePassword(_ value: String) throws { password = value }
    func deletePassword() throws { password = nil }
}

private final class BlockingMailTransport: MailTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var response: Data
    private var continuation: CheckedContinuation<Data, Error>?
    private let blocked: XCTestExpectation?
    private var connected = false
    private var closed = false
    private var sent = Data()

    init(response: Data, blocked: XCTestExpectation?) {
        self.response = response
        self.blocked = blocked
    }

    var didConnect: Bool { lock.withLock { connected } }
    var didClose: Bool { lock.withLock { closed } }
    var sentText: String { lock.withLock { String(decoding: sent, as: UTF8.self) } }
    func connect() async throws { lock.withLock { connected = true } }
    func send(_ data: Data) async throws { lock.withLock { sent.append(data) } }
    func receive(maximumLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: GenericMailError.connectionClosed)
            } else if !response.isEmpty {
                let value = Data(response.prefix(maximumLength))
                response.removeFirst(value.count)
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
                lock.unlock()
                blocked?.fulfill()
            }
        }
    }
    func close() {
        lock.lock()
        closed = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: GenericMailError.connectionClosed)
    }
}

private actor PendingCancellationMailClient: MailReceiving {
    let started: XCTestExpectation
    let cancelled: XCTestExpectation
    let lateResult: MailFetchResult?
    private var continuation: CheckedContinuation<MailFetchResult, Error>?

    init(started: XCTestExpectation, cancelled: XCTestExpectation, lateResult: MailFetchResult? = nil) {
        self.started = started
        self.cancelled = cancelled
        self.lateResult = lateResult
    }
    func checkConnection() async throws {}
    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        started.fulfill()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation = $0 }
        } onCancel: {
            Task { await self.cancelFetch() }
        }
    }
    private func cancelFetch() {
        let pending = continuation
        continuation = nil
        if let lateResult { pending?.resume(returning: lateResult) }
        else { pending?.resume(throwing: CancellationError()) }
        cancelled.fulfill()
    }
}

private actor ImmediateCancellationMailClient: MailReceiving {
    let result: MailFetchResult
    let completed: XCTestExpectation?
    init(result: MailFetchResult, completed: XCTestExpectation? = nil) {
        self.result = result
        self.completed = completed
    }
    func checkConnection() async throws {}
    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        completed?.fulfill()
        return result
    }
}

private actor CancellationPollingGate {
    let sleeping: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    init(sleeping: XCTestExpectation) { self.sleeping = sleeping }
    func sleep() async {
        await withCheckedContinuation {
            continuation = $0
            sleeping.fulfill()
        }
    }
    func resume() { continuation?.resume(); continuation = nil }
}
