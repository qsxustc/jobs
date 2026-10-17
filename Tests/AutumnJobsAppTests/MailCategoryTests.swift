import Foundation
import XCTest
@testable import AutumnJobsApp

private final class CategoryTestCredentials: MailCredentialStoring {
    func readPassword() throws -> String? { nil }
    func savePassword(_ value: String) throws {}
    func deletePassword() throws {}
}

@MainActor
final class MailCategoryTests: XCTestCase {
    func testAICorrectionMovesMissedMailIntoPendingAndProcessedQueues() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: CategoryTestCredentials())
        let message = sampleMessage(category: .unrelated)
        store.ingest([message])
        XCTAssertTrue(store.pendingMessages.isEmpty)

        store.saveAIAnalysis(analysis(category: .schedule), for: message.id)
        XCTAssertEqual(store.pendingMessages.map(\.id), [message.id])
        XCTAssertEqual(store.messages.first?.category, .unrelated)
        XCTAssertEqual(store.messages.first?.effectiveCategory, .schedule)
        XCTAssertTrue(store.messages.first?.supportsEventImport == true)

        store.ignore(message.id)
        XCTAssertTrue(store.pendingMessages.isEmpty)
        XCTAssertEqual(store.processedMessages.map(\.id), [message.id])
        store.restoreToPending(message.id)
        XCTAssertEqual(store.pendingMessages.map(\.id), [message.id])
        let reloaded = MailInboxStore(storageURL: url, credentialStore: CategoryTestCredentials())
        XCTAssertEqual(reloaded.pendingMessages.map(\.id), [message.id])
        XCTAssertEqual(reloaded.messages.first?.effectiveCategory, .schedule)
    }

    func testClearingAICorrectionRestoresLocalClassificationAndQueueMembership() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: CategoryTestCredentials())
        let message = sampleMessage(category: .schedule)
        store.ingest([message])
        store.saveAIAnalysis(analysis(category: .unrelated), for: message.id)

        XCTAssertTrue(store.pendingMessages.isEmpty)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertFalse(try XCTUnwrap(store.messages.first).supportsEventImport)

        store.clearAIAnalysis(for: message.id)

        XCTAssertEqual(store.pendingMessages.map(\.id), [message.id])
        XCTAssertEqual(store.messages.first?.effectiveCategory, .schedule)
        XCTAssertTrue(try XCTUnwrap(store.messages.first).supportsEventImport)
    }

    func testAICancellationAndRescheduleDoNotOpenNewEventImport() {
        for category in MailAICategory.allCases {
            var message = sampleMessage(category: .schedule)
            message.aiAnalysis = analysis(category: category)
            XCTAssertEqual(message.effectiveCategory, category.mailCategory)
            XCTAssertEqual(message.supportsEventImport, category == .schedule, category.rawValue)
        }
    }

    func testLegacyMessageWithoutAIUsesOriginalCategory() throws {
        let original = sampleMessage(category: .offer)
        let data = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "aiAnalysis")
        let decoded = try JSONDecoder().decode(MailInboxMessage.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertEqual(decoded.effectiveCategory, .offer)
        XCTAssertFalse(decoded.supportsEventImport)
    }

    func testRefreshedHTMLUsesClassificationOfItsCurrentBody() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = MailInboxStore(storageURL: url, credentialStore: CategoryTestCredentials())
        var original = sampleMessage(category: .recruiting)
        original.bodyFormat = "HTML"
        store.ingest([original])
        store.saveAIAnalysis(analysis(category: .schedule), for: original.id)
        var refreshed = original
        refreshed.body = "更新后的普通通知正文"
        refreshed.category = .unrelated
        refreshed.confidence = 95

        XCTAssertEqual(store.ingest([refreshed]), 0)

        XCTAssertEqual(store.messages.first?.id, original.id)
        XCTAssertNil(store.messages.first?.aiAnalysis)
        XCTAssertEqual(store.messages.first?.effectiveCategory, .unrelated)
        XCTAssertEqual(store.messages.first?.confidence, 95)
        XCTAssertTrue(store.pendingMessages.isEmpty)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MailCategoryTests-\(UUID().uuidString)")
            .appendingPathComponent("mail-inbox.json")
    }

    private func sampleMessage(category: MailMessageCategory) -> MailInboxMessage {
        MailInboxMessage(
            providerMessageID: UUID().uuidString,
            rfcMessageID: "<\(UUID().uuidString)@example.com>",
            subject: "通知", sender: MailSender(name: "HR", email: "hr@example.com"),
            receivedAt: Date(timeIntervalSince1970: 2_000_000_000), body: "请核对招聘安排。",
            bodyFormat: "PLAIN", hasAttachments: false, category: category,
            confidence: 50, processingState: .pending,
            importedAt: Date(timeIntervalSince1970: 2_000_000_001)
        )
    }

    private func analysis(category: MailAICategory) -> MailAIAnalysis {
        MailAIAnalysis(
            category: category, confidence: 90, summary: "分类校正",
            companyName: nil, position: nil, eventType: nil, eventTitle: nil,
            round: nil, startsAt: nil, endsAt: nil, format: nil, meetingURL: nil,
            location: nil, contact: nil, actionItems: [], warnings: [],
            promptInjectionDetected: false, analyzedAt: Date(timeIntervalSince1970: 2_000_000_002),
            model: "test-model"
        )
    }
}
