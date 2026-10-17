import Foundation
import XCTest
@testable import AutumnJobsApp

final class MailParsingResourceTests: XCTestCase {
    func testHTMLPreservesUnicodeAndSafeLinksWithoutDecodingEntitiesTwice() {
        let html = """
        <script>hidden()</script>前缀 <a href="https://example.com/面试?a=1&amp;b=2"><b>中💼é</b></a>
        <a href="javascript:alert(1)">无效链接</a> &amp;lt; &#x1F600; &#20013; &unknown;
        """
        let result = MailBodySanitizer.plainText(fromHTML: html)
        XCTAssertTrue(result.contains("中💼é (https://example.com/面试?a=1&b=2)"))
        XCTAssertTrue(result.contains("无效链接"))
        XCTAssertTrue(result.contains("&lt; 😀 中 &unknown;"))
        XCTAssertFalse(result.contains("hidden"))
        XCTAssertFalse(result.contains("javascript:"))
    }

    func testLargeHTMLKeepsEveryLinkWithLinearAssembly() {
        let count = 40_000
        let html = String(repeating: "<a href='https://example.com'>中</a>", count: count)
        XCTAssertLessThan(html.utf8.count, MailRFC822Parser.maximumRawMessageBytes)
        let start = Date()
        let result = MailBodySanitizer.plainText(fromHTML: html)
        XCTAssertEqual(result, String(repeating: "中 (https://example.com)", count: count))
        // A generous budget detects the previous ~50 second quadratic path.
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testLargeEntityBodyKeepsUnknownEntitiesAndUnicodeOrder() {
        let unit = "中&amp;&#x1F600;&unknown;"
        let result = MailBodySanitizer.plainText(fromHTML: String(repeating: unit, count: 40_000))
        XCTAssertEqual(result, String(repeating: "中&😀&unknown;", count: 40_000))
    }

    func testManyShortLinesStillFindFieldsNearEndWithoutBlockingForSeconds() throws {
        let text = String(repeating: "a\n", count: 48_000) + """
        公司名称 ： 星海科技
        应聘岗位：客户端工程师
        面试时间：2033年5月20日 14:00
        HR：hr@example.com
        面试地点：研发中心：三楼
        """
        let start = Date()
        let analysis = MailNoticeParser.analyze(text)
        XCTAssertEqual(analysis.companyName, "星海科技")
        XCTAssertEqual(analysis.position, "客户端工程师")
        XCTAssertEqual(analysis.interviewer, "hr@example.com")
        XCTAssertEqual(analysis.location, "研发中心：三楼")
        XCTAssertNotNil(analysis.startsAt)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testLargePastedInputHasExplicitAnalysisBudgetAndRetainsSource() {
        let text = String(repeating: "a", count: MailNoticeParser.maximumAnalysisCharacters) + "\n公司：超出预算公司"
        let analysis = MailNoticeParser.analyze(text)
        XCTAssertTrue(analysis.companyName.isEmpty)
        XCTAssertEqual(analysis.sourceText, text)
        XCTAssertTrue(analysis.warnings.contains { $0.contains("仅识别前") })
    }

    func testConcurrentParsingSharesPatternsWithoutChangingResults() async {
        let text = "公司：星海科技\n岗位：客户端工程师\n面试时间：2033年5月20日 14:00\nHR：负责人"
        let expected = MailNoticeParser.analyze(text)
        await withTaskGroup(of: MailNoticeAnalysis.self) { group in
            for _ in 0..<32 { group.addTask { MailNoticeParser.analyze(text) } }
            for await result in group { XCTAssertEqual(result, expected) }
        }
    }

    func testCancelledBackgroundAnalysisDoesNotReturnDraft() async {
        let task = Task { try await MailNoticeParser.analyzeInBackground(String(repeating: "a\n", count: 50_000)) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled background work must not return a usable draft")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testLocalDraftCoordinatorStopsBusyStateWhenContextBecomesStale() async {
        let coordinator = MailAnalysisRequestCoordinator<String, MailNoticeAnalysis>()
        var context = "original"
        var pending: CheckedContinuation<MailNoticeAnalysis, Never>?
        let started = expectation(description: "background parsing started")
        let task = coordinator.start(
            context: context, currentContext: { context },
            operation: {
                await withCheckedContinuation { continuation in
                    pending = continuation
                    started.fulfill()
                }
            },
            onSuccess: { _ in XCTFail("A stale local draft must not overwrite edits") },
            onFailure: { _ in XCTFail("A stale local draft must not change the view") }
        )
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(coordinator.isWorking)
        context = "edited"
        pending?.resume(returning: MailNoticeAnalysis())
        await task.value
        XCTAssertFalse(coordinator.isWorking)
    }

    @MainActor
    func testLocalDraftCoordinatorCancelImmediatelyClearsBusyState() async {
        let coordinator = MailAnalysisRequestCoordinator<String, MailNoticeAnalysis>()
        let task = coordinator.start(
            context: "open", currentContext: { "open" },
            operation: { try await MailNoticeParser.analyzeInBackground("明天14:00面试") },
            onSuccess: { _ in XCTFail("Closed views must not receive local drafts") },
            onFailure: { _ in XCTFail("Closed views must not receive errors") }
        )
        XCTAssertTrue(coordinator.isWorking)
        coordinator.cancel()
        XCTAssertFalse(coordinator.isWorking)
        await task.value
    }
}
