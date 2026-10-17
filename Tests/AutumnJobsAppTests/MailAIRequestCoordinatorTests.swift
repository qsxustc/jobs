import XCTest
@testable import AutumnJobsApp

@MainActor
final class MailAIRequestCoordinatorTests: XCTestCase {
    private func message() -> MailInboxMessage {
        MailInboxMessage(providerMessageID: "request-fixture", rfcMessageID: "fixture@example.com",
                         subject: "面试邀请", sender: MailSender(name: "招聘团队", email: "hr@example.com"),
                         receivedAt: Date(timeIntervalSince1970: 2_000_000_000),
                         body: "公司名称：星海科技\r\n岗位：客户端工程师\r\n面试时间：2033年5月20日 14:00",
                         bodyFormat: "PLAIN", hasAttachments: false, category: .schedule, confidence: 80,
                         processingState: .pending, importedAt: Date(timeIntervalSince1970: 2_000_000_001))
    }

    private func analysis(title: String = "AI 技术面试") -> MailAIAnalysis {
        MailAIAnalysis(category: .schedule, confidence: 90, summary: "面试日程", companyName: "星海科技",
                       position: "客户端工程师", eventType: .interview, eventTitle: title, round: 1,
                       startsAt: Date(timeIntervalSince1970: 2_000_100_000), endsAt: nil, format: .online,
                       meetingURL: nil, location: nil, contact: nil, actionItems: [], warnings: [],
                       promptInjectionDetected: false, analyzedAt: Date(timeIntervalSince1970: 2_000_000_100),
                       model: "fixture-model")
    }

    func testCurrentResponseUpdatesDraftAndCachesOnlyItsOriginalMessage() async {
        let harness = RecognitionHarness(message: message())
        let response = analysis()
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        pending.succeed(response)
        await task.value

        XCTAssertEqual(harness.draft.title, response.eventTitle)
        XCTAssertEqual(harness.cache[harness.message.id], response)
        XCTAssertEqual(pending.input?.subject, harness.message.subject)
        XCTAssertEqual(pending.input?.receivedAt, harness.message.receivedAt)
        XCTAssertNil(harness.error)
    }

    func testChangedSourceRejectsLateSuccessEvenBeforeCancellationRuns() async {
        let harness = RecognitionHarness(message: message())
        let originalDraft = harness.draft
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        harness.sourceText = "来自另一封邮件的新内容"
        pending.succeed(analysis())
        await task.value

        XCTAssertEqual(harness.draft, originalDraft)
        XCTAssertTrue(harness.cache.isEmpty)
        XCTAssertNil(harness.error)
    }

    func testManualDraftAndApplicationEditsAreNotOverwritten() async {
        let harness = RecognitionHarness(message: message())
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        harness.draft.title = "用户校对后的二面"
        harness.selectedApplicationID = UUID()
        let manualDraft = harness.draft
        let selectedID = harness.selectedApplicationID
        pending.succeed(analysis())
        await task.value

        XCTAssertEqual(harness.draft, manualDraft)
        XCTAssertEqual(harness.selectedApplicationID, selectedID)
        XCTAssertTrue(harness.cache.isEmpty)
    }

    func testLocalReanalysisCancelsResponseEvenWhenDraftValuesAreUnchanged() async {
        let harness = RecognitionHarness(message: message())
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        harness.coordinator.cancel()
        let localDraft = MailNoticeParser.analyze(harness.sourceText, receivedAt: harness.message.receivedAt)
        harness.draft = localDraft
        pending.succeed(analysis())
        await task.value

        XCTAssertEqual(harness.draft, localDraft)
        XCTAssertTrue(harness.cache.isEmpty)
    }

    func testClearingDraftSuppressesLateFailureAndFallback() async {
        let harness = RecognitionHarness(message: message())
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        harness.coordinator.cancel()
        harness.sourceText = ""
        harness.draft = MailNoticeAnalysis()
        pending.fail()
        await task.value

        XCTAssertEqual(harness.draft, MailNoticeAnalysis())
        XCTAssertNil(harness.error)
        XCTAssertTrue(harness.cache.isEmpty)
    }

    func testEarlierRequestCannotReplaceNewerResultAfterReturningOutOfOrder() async {
        let harness = RecognitionHarness(message: message())
        let first = PendingAnalysis(started: expectation(description: "first request started"))
        let firstTask = harness.start(first)
        await fulfillment(of: [first.started], timeout: 2)
        let second = PendingAnalysis(started: expectation(description: "second request started"))
        let secondTask = harness.start(second)
        await fulfillment(of: [second.started], timeout: 2)
        let latest = analysis(title: "新的识别结果")
        second.succeed(latest)
        await secondTask.value
        first.succeed(analysis(title: "过期识别结果"))
        await firstTask.value

        XCTAssertEqual(harness.draft.title, latest.eventTitle)
        XCTAssertEqual(harness.cache[harness.message.id], latest)
    }

    func testEditedSourceGetsIndependentAnalysisWithoutOriginalMetadataOrCache() async {
        let harness = RecognitionHarness(message: message())
        harness.sourceText = "另一公司的面试安排：明天 15:00"
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        let task = harness.start(pending)
        await fulfillment(of: [pending.started], timeout: 2)
        let response = analysis(title: "新邮件识别结果")
        pending.succeed(response)
        await task.value

        XCTAssertEqual(harness.draft.title, response.eventTitle)
        XCTAssertEqual(pending.input?.body, harness.sourceText)
        XCTAssertEqual(pending.input?.subject, "")
        XCTAssertEqual(pending.input?.sender, "")
        XCTAssertNil(pending.input?.receivedAt)
        XCTAssertTrue(harness.cache.isEmpty)
    }

    func testSourceIdentityProtectsCacheAndProcessedMarkerAfterMailOrTextChanges() {
        let original = message()
        let source = MailRecognitionSource(sourceText: " \n" + original.analysisText + "\n", initialMessage: original)
        XCTAssertTrue(source.matches(sourceText: original.analysisText))
        XCTAssertTrue(source.matches(sourceText: " \n" + original.analysisText + "\n"))
        XCTAssertFalse(source.matches(sourceText: "已改为另一封邮件"))
        XCTAssertEqual(source.cacheID(for: original), original.id)
        XCTAssertEqual(source.processedMessageID(sourceText: original.analysisText, currentMessage: original), original.id)
        XCTAssertNil(source.processedMessageID(sourceText: "已改为另一封邮件", currentMessage: original))

        var refreshed = original
        refreshed.body += "\n新的正文"
        XCTAssertNil(source.cacheID(for: refreshed))
        XCTAssertNil(source.processedMessageID(sourceText: original.analysisText, currentMessage: refreshed))
        XCTAssertNil(source.cacheID(for: nil))

        let pasted = MailRecognitionSource(sourceText: "不同的邮件", initialMessage: original)
        XCTAssertNil(pasted.cacheID(for: original))
        XCTAssertNil(pasted.processedMessageID(sourceText: original.analysisText, currentMessage: original))
        // Local parsing normalizes CRLF, while provenance retains the actual input.
        XCTAssertNotEqual(MailNoticeParser.analyze(original.analysisText).sourceText, original.analysisText)
        XCTAssertEqual(source.processedMessageID(sourceText: original.analysisText, currentMessage: original), original.id)
    }

    func testClosingReleasesCallbacksBeforeUncooperativeTransportCompletes() async {
        final class CallbackOwner {}
        let coordinator = MailAIRequestCoordinator<String>()
        let pending = PendingAnalysis(started: expectation(description: "request started"))
        var owner: CallbackOwner? = CallbackOwner()
        weak var weakOwner = owner
        let task = coordinator.start(
            context: "open", currentContext: { "open" },
            operation: { try await pending.analyze(MailAIInput(subject: "", sender: "", receivedAt: nil, body: "fixture")) },
            onSuccess: { [owner] _ in _ = owner; XCTFail("Closed view must not receive success") },
            onFailure: { _ in XCTFail("Closed view must not receive failure") }
        )
        owner = nil
        await fulfillment(of: [pending.started], timeout: 2)
        XCTAssertNotNil(weakOwner)
        coordinator.cancel()
        XCTAssertNil(weakOwner)
        pending.succeed(analysis())
        await task.value
    }
}

@MainActor
private final class PendingAnalysis {
    let started: XCTestExpectation
    private var continuation: CheckedContinuation<MailAIAnalysis, Error>?
    private(set) var input: MailAIInput?

    init(started: XCTestExpectation) { self.started = started }

    func analyze(_ input: MailAIInput) async throws -> MailAIAnalysis {
        self.input = input
        // Intentionally ignores cancellation to simulate a late network response.
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func succeed(_ analysis: MailAIAnalysis) {
        continuation?.resume(returning: analysis)
        continuation = nil
    }

    func fail() {
        continuation?.resume(throwing: MailAIServiceError.requestFailed("fixture failure"))
        continuation = nil
    }
}

@MainActor
private final class RecognitionHarness {
    let coordinator = MailAIRequestCoordinator<MailRecognitionDraftContext>()
    var message: MailInboxMessage
    var sourceText: String
    var draft: MailNoticeAnalysis
    var selectedApplicationID: UUID?
    var cache: [UUID: MailAIAnalysis] = [:]
    var error: String?

    init(message: MailInboxMessage) {
        self.message = message
        sourceText = message.analysisText
        draft = MailNoticeParser.analyze(message.analysisText, receivedAt: message.receivedAt)
    }

    private var context: MailRecognitionDraftContext {
        MailRecognitionDraftContext(sourceText: sourceText, draft: draft,
                                    selectedApplicationID: selectedApplicationID, applicationSearchText: "")
    }

    func start(_ pending: PendingAnalysis) -> Task<Void, Never> {
        let source = MailRecognitionSource(sourceText: sourceText, initialMessage: message)
        return coordinator.start(
            context: context, currentContext: { [weak self] in self?.context },
            operation: { try await pending.analyze(source.input) },
            onSuccess: { [weak self] result in
                guard let self else { return }
                let fallback = MailNoticeParser.analyze(source.input.body, receivedAt: source.input.receivedAt)
                draft = result.applying(to: fallback, sourceText: source.input.body)
                if let id = source.cacheID(for: message) { cache[id] = result }
            },
            onFailure: { [weak self] error in
                self?.error = error.localizedDescription
                self?.draft = MailNoticeParser.analyze(source.input.body, receivedAt: source.input.receivedAt)
            }
        )
    }
}
