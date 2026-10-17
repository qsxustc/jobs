import Foundation
import XCTest
@testable import AutumnJobsApp

private final class UnavailableAIKeyStore: MailAIKeyStoring {
    private(set) var readCount = 0

    func readAPIKey() throws -> String? {
        readCount += 1
        throw MailAIKeychainError.invalidData
    }

    func saveAPIKey(_ value: String) throws {}
    func deleteAPIKey() throws {}
}

private final class KeylessAIURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.value(forHTTPHeaderField: "Authorization") == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let analysis: [String: Any] = [
            "category": "unrelated", "confidence": 90, "summary": "普通通知",
            "company_name": NSNull(), "position": NSNull(), "event_type": NSNull(),
            "event_title": NSNull(), "round": NSNull(), "starts_at": NSNull(),
            "ends_at": NSNull(), "format": NSNull(), "meeting_url": NSNull(),
            "location": NSNull(), "contact": NSNull(), "action_items": [],
            "warnings": [], "prompt_injection_detected": false
        ]
        do {
            let content = String(decoding: try JSONSerialization.data(withJSONObject: analysis), as: UTF8.self)
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class MailAIStoreAccessTests: XCTestCase {
    func testKeylessAnalysisWorksWhenKeychainIsUnavailable() async throws {
        let suiteName = "MailAIStoreAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keys = UnavailableAIKeyStore()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [KeylessAIURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.invalidateAndCancel() }
        let store = MailAIStore(defaults: defaults, keyStore: keys, session: session)
        let configuration = MailAIConfiguration(
            isEnabled: true, apiKind: .chatCompletions,
            endpoint: "http://localhost:11434/v1/chat/completions", model: "test-model", usesAPIKey: false
        )
        try store.save(configuration: configuration)
        let readsBeforeAnalysis = keys.readCount

        let result = try await store.analyze(MailAIInput(subject: "通知", sender: "", receivedAt: nil, body: "普通通知"))

        XCTAssertEqual(result.category, .unrelated)
        XCTAssertEqual(keys.readCount, readsBeforeAnalysis)
        XCTAssertFalse(store.isWorking)
    }

    func testDisabledAIReportsDisabledWithoutReadingKeychain() async throws {
        let suiteName = "MailAIStoreAccessTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keys = UnavailableAIKeyStore()
        let store = MailAIStore(defaults: defaults, keyStore: keys)
        let readsBeforeAnalysis = keys.readCount

        do {
            _ = try await store.analyze(MailAIInput(subject: "", sender: "", receivedAt: nil, body: "test"))
            XCTFail("Disabled AI must reject the request")
        } catch {
            XCTAssertEqual(error as? MailAIServiceError, .disabled)
        }
        XCTAssertEqual(keys.readCount, readsBeforeAnalysis)
        XCTAssertFalse(store.isWorking)
    }
}
