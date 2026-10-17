import Foundation
import XCTest
@testable import AutumnJobsApp

final class MailAIResourceTests: XCTestCase {
    private var sessions: [URLSession] = []
    private var fixtureURLs: [URL] = []
    private let input = MailAIInput(subject: "测试", sender: "", receivedAt: nil, body: "普通通知")

    override func tearDown() {
        sessions.forEach { $0.invalidateAndCancel() }
        fixtureURLs.forEach { MailAIStreamingProtocol.removeFixture(for: $0) }
        sessions.removeAll()
        fixtureURLs.removeAll()
        super.tearDown()
    }

    func testReleasingServiceInvalidatesOwnedSessionAndReleasesItsDelegate() async throws {
        let references = try releasedOwnedServiceReferences()
        for _ in 0..<100 {
            if references.session.value == nil && references.delegate.value == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(references.service.value)
        XCTAssertNil(references.session.value, "An owned URLSession must not outlive its service")
        XCTAssertNil(references.delegate.value)
    }

    func testReleasingServiceLeavesInjectedSessionUsable() async throws {
        let data = try validResponse()
        let fixture = MailAIStreamingFixture(chunks: [data], declaredLength: data.count)
        let (_, session, url) = makeService(fixture: fixture)
        try await verifyInjectedSessionAfterServiceRelease(session: session, url: url)
    }

    func testDeclaredOversizeResponseStopsBeforeDownloadingBody() async throws {
        let stopped = expectation(description: "Oversize declared response was cancelled")
        let fixture = MailAIStreamingFixture(
            chunks: Array(repeating: Data(repeating: 0x20, count: 256 * 1_024), count: 32),
            declaredLength: 8 * 1_024 * 1_024,
            chunkInterval: 0.1,
            onStop: { stopped.fulfill() }
        )
        let (service, _, _) = makeService(fixture: fixture)
        await assertTooLarge(service)
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertEqual(fixture.bytesSent, 0)
        XCTAssertEqual(fixture.requestCount, 1, "A size failure must not start a JSON repair request")
    }

    func testUnknownLengthResponseStopsAtStreamingLimit() async throws {
        try await assertStreamingLimit(declaredLength: nil)
    }

    func testUnderstatedLengthCannotBypassStreamingLimit() async throws {
        try await assertStreamingLimit(declaredLength: 1)
    }

    func testValidUnknownLengthResponseIsDecoded() async throws {
        let data = try validResponse()
        let middle = data.count / 2
        let fixture = MailAIStreamingFixture(chunks: [Data(data.prefix(middle)), Data(data.dropFirst(middle))])
        let (service, _, _) = makeService(fixture: fixture)
        let result = try await service.analyze(input)
        XCTAssertEqual(result.category, .unrelated)
        XCTAssertEqual(fixture.bytesSent, data.count)
    }

    func testResponseExactlyAtByteLimitIsAccepted() async throws {
        var data = try validResponse()
        data.append(Data(repeating: 0x20, count: MailAIService.maximumResponseBytes - data.count))
        let fixture = MailAIStreamingFixture(chunks: [data], declaredLength: data.count)
        let (service, _, _) = makeService(fixture: fixture)
        let result = try await service.analyze(input)
        XCTAssertEqual(result.category, .unrelated)
        XCTAssertEqual(fixture.bytesSent, MailAIService.maximumResponseBytes)
    }

    func testCancellationStopsStreamingWithoutInvalidatingInjectedSession() async throws {
        let receivedChunk = expectation(description: "Response started streaming")
        let stopped = expectation(description: "Cancelled response stopped")
        let fixture = MailAIStreamingFixture(
            chunks: Array(repeating: Data(repeating: 0x20, count: 64 * 1_024), count: 100),
            chunkInterval: 0.03,
            onFirstChunk: { receivedChunk.fulfill() },
            onStop: { stopped.fulfill() }
        )
        let (service, session, url) = makeService(fixture: fixture)
        let request = Task { try await service.analyze(input) }
        await fulfillment(of: [receivedChunk], timeout: 2)
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Cancelled analysis must not return a result")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected cancellation error: \(error)")
        }
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertLessThan(fixture.bytesSent, MailAIService.maximumResponseBytes)
        XCTAssertEqual(fixture.requestCount, 1)
        try await verifyInjectedSessionAfterServiceRelease(session: session, url: url)
    }

    func testAlreadyCancelledAnalysisDoesNotStartTransport() async throws {
        let fixture = MailAIStreamingFixture(chunks: [try validResponse()])
        let (service, _, _) = makeService(fixture: fixture)
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.analyze(input)
        }
        do {
            _ = try await request.value
            XCTFail("An already cancelled analysis must fail")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(fixture.requestCount, 0)
    }

    private func assertStreamingLimit(declaredLength: Int?) async throws {
        let stopped = expectation(description: "Streaming limit cancelled transport")
        let chunk = Data(repeating: 0x20, count: 256 * 1_024)
        let fixture = MailAIStreamingFixture(
            chunks: Array(repeating: chunk, count: 32),
            declaredLength: declaredLength,
            onStop: { stopped.fulfill() }
        )
        let (service, _, _) = makeService(fixture: fixture)
        await assertTooLarge(service)
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertGreaterThan(fixture.bytesSent, MailAIService.maximumResponseBytes)
        XCTAssertLessThan(fixture.bytesSent, chunk.count * 32, "The full response must never be buffered")
        XCTAssertEqual(fixture.requestCount, 1)
    }

    private func assertTooLarge(_ service: MailAIService) async {
        do {
            _ = try await service.analyze(input)
            XCTFail("Expected streamed response size rejection")
        } catch {
            XCTAssertEqual(error as? MailAIServiceError, .responseTooLarge)
        }
    }

    private func makeService(fixture: MailAIStreamingFixture) -> (MailAIService, URLSession, URL) {
        let url = URL(string: "https://ai-resources.invalid/\(UUID().uuidString)")!
        fixtureURLs.append(url)
        MailAIStreamingProtocol.register(fixture, for: url)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MailAIStreamingProtocol.self]
        let session = URLSession(configuration: configuration)
        sessions.append(session)
        return (MailAIService(configuration: aiConfiguration(endpoint: url), apiKey: nil, session: session), session, url)
    }

    private func aiConfiguration(endpoint: URL) -> MailAIConfiguration {
        MailAIConfiguration(isEnabled: true, apiKind: .chatCompletions,
                            endpoint: endpoint.absoluteString, model: "resource-test", usesAPIKey: false)
    }

    private func releasedOwnedServiceReferences() throws -> (
        service: MailAIWeakReference<MailAIService>,
        session: MailAIWeakReference<URLSession>,
        delegate: MailAIWeakReference<AnyObject>
    ) {
        let service = MailAIService(configuration: MailAIConfiguration(), apiKey: nil)
        let session = try XCTUnwrap(Mirror(reflecting: service).children.first { $0.label == "session" }?.value as? URLSession)
        let delegate = try XCTUnwrap(session.delegate)
        return (MailAIWeakReference(service), MailAIWeakReference(session), MailAIWeakReference(delegate))
    }

    private func verifyInjectedSessionAfterServiceRelease(session: URLSession, url: URL) async throws {
        // Create and release a service with this caller-owned session, then use
        // the session directly. Invalidating all sessions in deinit breaks this.
        weak var releasedService: MailAIService?
        do {
            let temporary = MailAIService(configuration: aiConfiguration(endpoint: url), apiKey: nil, session: session)
            releasedService = temporary
        }
        XCTAssertNil(releasedService)
        let data = try validResponse()
        MailAIStreamingProtocol.register(MailAIStreamingFixture(chunks: [data], declaredLength: data.count), for: url)
        let (received, _) = try await session.data(from: url)
        XCTAssertEqual(received, data)
    }

    private func validResponse() throws -> Data {
        let analysis: [String: Any] = [
            "category": "unrelated", "confidence": 90, "summary": "普通通知",
            "action_items": [], "warnings": [], "prompt_injection_detected": false
        ]
        let content = String(decoding: try JSONSerialization.data(withJSONObject: analysis), as: UTF8.self)
        return try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
    }
}

private final class MailAIWeakReference<Value: AnyObject> {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

private final class MailAIStreamingFixture: @unchecked Sendable {
    let chunks: [Data]
    let declaredLength: Int?
    let chunkInterval: TimeInterval
    let onFirstChunk: (() -> Void)?
    let onStop: (() -> Void)?
    private let lock = NSLock()
    private var sentBytes = 0
    private var requests = 0

    init(chunks: [Data], declaredLength: Int? = nil, chunkInterval: TimeInterval = 0.01,
         onFirstChunk: (() -> Void)? = nil, onStop: (() -> Void)? = nil) {
        self.chunks = chunks
        self.declaredLength = declaredLength
        self.chunkInterval = chunkInterval
        self.onFirstChunk = onFirstChunk
        self.onStop = onStop
    }

    var bytesSent: Int { lock.lock(); defer { lock.unlock() }; return sentBytes }
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return requests }
    func recordRequest() { lock.lock(); requests += 1; lock.unlock() }
    func recordBytes(_ count: Int) { lock.lock(); sentBytes += count; lock.unlock() }
}

private final class MailAIStreamingProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var fixtures: [URL: MailAIStreamingFixture] = [:]
    private let queue = DispatchQueue(label: "AutumnJobs.Tests.AIStreaming")
    private var fixture: MailAIStreamingFixture?
    private var stopped = false

    static func register(_ fixture: MailAIStreamingFixture, for url: URL) {
        registryLock.lock()
        fixtures[url] = fixture
        registryLock.unlock()
    }

    static func removeFixture(for url: URL) {
        registryLock.lock()
        fixtures.removeValue(forKey: url)
        registryLock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.registryLock.lock()
        let fixture = request.url.flatMap { Self.fixtures[$0] }
        Self.registryLock.unlock()
        queue.async {
            guard !self.stopped, let fixture else { return }
            self.fixture = fixture
            fixture.recordRequest()
            var headers = ["Content-Type": "application/json"]
            if let length = fixture.declaredLength { headers["Content-Length"] = String(length) }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.scheduleChunk(at: 0)
        }
    }

    private func scheduleChunk(at index: Int) {
        guard let fixture else { return }
        queue.asyncAfter(deadline: .now() + fixture.chunkInterval) {
            guard !self.stopped else { return }
            guard index < fixture.chunks.count else {
                self.stopped = true
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            let chunk = fixture.chunks[index]
            fixture.recordBytes(chunk.count)
            self.client?.urlProtocol(self, didLoad: chunk)
            if index == 0 { fixture.onFirstChunk?() }
            self.scheduleChunk(at: index + 1)
        }
    }

    override func stopLoading() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.fixture?.onStop?()
        }
    }
}
