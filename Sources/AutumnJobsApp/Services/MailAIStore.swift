import Foundation

enum MailAIKeyUpdate {
    case keep
    case replace(String)
    case remove
}

@MainActor
final class MailAIStore: ObservableObject {
    @Published private(set) var configuration: MailAIConfiguration
    @Published private(set) var hasStoredAPIKey = false
    @Published private(set) var isWorking = false

    private static let configurationKey = "AutumnJobs.MailAI.Configuration.v1"

    private let defaults: UserDefaults
    private let keyStore: MailAIKeyStoring
    private let session: URLSession?

    init(
        defaults: UserDefaults = .standard,
        keyStore: MailAIKeyStoring = MailAIKeychainStore(),
        session: URLSession? = nil
    ) {
        self.defaults = defaults
        self.keyStore = keyStore
        self.session = session
        if let data = defaults.data(forKey: Self.configurationKey),
           let saved = try? JSONDecoder().decode(MailAIConfiguration.self, from: data) {
            configuration = saved
        } else {
            configuration = MailAIConfiguration()
        }
        hasStoredAPIKey = ((try? keyStore.readAPIKey()) ?? nil)?.isEmpty == false
    }

    func save(configuration newValue: MailAIConfiguration, keyUpdate: MailAIKeyUpdate = .keep) throws {
        var validationConfiguration = newValue
        if !validationConfiguration.isEnabled {
            // Disabled settings must remain editable without forcing users to add a key.
            validationConfiguration.isEnabled = true
            validationConfiguration.usesAPIKey = false
        }
        let validatedEndpoint = try MailAIService.validate(
            configuration: validationConfiguration,
            apiKey: validationKey(for: validationConfiguration, update: keyUpdate)
        )
        switch keyUpdate {
        case .keep:
            break
        case .replace(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw MailAIServiceError.missingAPIKey }
            try keyStore.saveAPIKey(trimmed)
        case .remove:
            try keyStore.deleteAPIKey()
        }
        var normalizedValue = newValue
        normalizedValue.endpoint = validatedEndpoint.absoluteString
        configuration = normalizedValue
        if let data = try? JSONEncoder().encode(normalizedValue) {
            defaults.set(data, forKey: Self.configurationKey)
        }
        hasStoredAPIKey = ((try? keyStore.readAPIKey()) ?? nil)?.isEmpty == false
    }

    func removeAPIKey() throws {
        try keyStore.deleteAPIKey()
        hasStoredAPIKey = false
    }

    func analyze(_ input: MailAIInput) async throws -> MailAIAnalysis {
        guard !isWorking else { throw MailAIServiceError.requestFailed("已有 AI 请求正在进行，请稍候。") }
        guard configuration.isEnabled else { throw MailAIServiceError.disabled }
        isWorking = true
        defer { isWorking = false }
        let key = configuration.usesAPIKey ? try keyStore.readAPIKey() : nil
        return try await MailAIService(
            configuration: configuration,
            apiKey: key,
            session: session
        ).analyze(input)
    }

    func testConnection() async throws -> MailAIAnalysis {
        try await analyze(MailAIInput(
            subject: "连接测试",
            sender: "AutumnJobs Local Test",
            receivedAt: nil,
            body: "这是一段固定的 AI 连接测试文本，不包含任何真实邮件或用户数据。请将它分类为非招聘邮件。"
        ))
    }

    private func validationKey(for value: MailAIConfiguration, update: MailAIKeyUpdate) throws -> String? {
        guard value.usesAPIKey else { return nil }
        switch update {
        case .keep:
            return try keyStore.readAPIKey()
        case .replace(let value):
            return value
        case .remove:
            return nil
        }
    }
}
