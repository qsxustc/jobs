import Foundation
import Combine

/// Cancellation alone cannot prevent an uncooperative transport from returning
/// a result. Deliver callbacks only while both the request and its draft remain current.
@MainActor
final class MailAnalysisRequestCoordinator<Context: Equatable, Analysis>: ObservableObject {
    @Published private(set) var isWorking = false
    private struct Request {
        let id: UUID
        let context: Context
        let currentContext: () -> Context?
        let onSuccess: (Analysis) -> Void
        let onFailure: (Error) -> Void
    }

    private var task: Task<Void, Never>?
    private var request: Request?

    deinit {
        task?.cancel()
    }

    @discardableResult
    func start(
        context: Context,
        currentContext: @escaping () -> Context?,
        operation: @escaping () async throws -> Analysis,
        onSuccess: @escaping (Analysis) -> Void,
        onFailure: @escaping (Error) -> Void
    ) -> Task<Void, Never> {
        cancel()
        isWorking = true
        let id = UUID()
        request = Request(id: id, context: context, currentContext: currentContext,
                          onSuccess: onSuccess, onFailure: onFailure)
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await operation()
                self?.finish(id: id, result: .success(result))
            } catch {
                self?.finish(id: id, result: .failure(error))
            }
        }
        self.task = task
        return task
    }

    func cancel() {
        // Drop UI callbacks immediately, even if the transport ignores cancellation.
        request = nil
        task?.cancel()
        task = nil
        isWorking = false
    }

    private func finish(id: UUID, result: Result<Analysis, Error>) {
        guard let request, request.id == id else { return }
        self.request = nil
        task = nil
        isWorking = false
        guard !Task.isCancelled, request.currentContext() == request.context else { return }
        switch result {
        case .success(let analysis): request.onSuccess(analysis)
        case .failure(let error): request.onFailure(error)
        }
    }
}

typealias MailAIRequestCoordinator<Context: Equatable> = MailAnalysisRequestCoordinator<Context, MailAIAnalysis>

struct MailRecognitionDraftContext: Equatable {
    var sourceText: String
    var draft: MailNoticeAnalysis
    var selectedApplicationID: UUID?
    var applicationSearchText: String
}

/// Pasted or edited text no longer carries the original email's identity,
/// sender, or receipt date, and must not replace that email's cached analysis.
struct MailRecognitionSource {
    let input: MailAIInput
    let cacheMessageID: UUID?

    init(sourceText: String, initialMessage: MailInboxMessage?) {
        let normalized = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = initialMessage.flatMap { message in
            normalized == message.analysisText.trimmingCharacters(in: .whitespacesAndNewlines) ? message : nil
        }
        input = MailAIInput(
            subject: original?.subject ?? "",
            sender: original?.sender.displayName ?? "",
            receivedAt: original?.receivedAt,
            body: normalized
        )
        cacheMessageID = original?.id
    }

    func cacheID(for currentMessage: MailInboxMessage?) -> UUID? {
        guard let currentMessage, currentMessage.id == cacheMessageID,
              MailRecognitionSource(sourceText: input.body, initialMessage: currentMessage).input == input else { return nil }
        return currentMessage.id
    }

    func processedMessageID(sourceText: String, currentMessage: MailInboxMessage?) -> UUID? {
        guard matches(sourceText: sourceText) else { return nil }
        return cacheID(for: currentMessage)
    }

    func matches(sourceText: String) -> Bool {
        sourceText.trimmingCharacters(in: .whitespacesAndNewlines) == input.body
    }
}
