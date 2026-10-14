import Foundation

enum MailSyncState: Equatable {
    case idle
    case syncing
    case watching
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未启动"
        case .syncing: return "正在同步"
        case .watching: return "自动轮询已开启"
        case .failed: return "需要处理"
        }
    }
}

@MainActor
final class MailInboxStore: ObservableObject {
    @Published private(set) var messages: [MailInboxMessage] = []
    @Published private(set) var settings = MailInboxSettings()
    @Published private(set) var syncState: MailSyncState = .idle
    @Published private(set) var accountEmail = ""
    @Published private(set) var hasStoredPassword = false
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var lastWarning: String?

    private static let maximumStoredMessages = 500

    private let storageURL: URL
    private let credentialStore: MailCredentialStoring
    private let pollingSleep: @MainActor (Duration) async throws -> Void
    private let clientFactory: MailClientFactory
    private var pollingTask: Task<Void, Never>?
    private var synchronizationGeneration = 0

    init(
        storageURL: URL? = nil,
        credentialStore: MailCredentialStoring = MailCredentialKeychainStore(),
        pollingSleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        clientFactory: @escaping MailClientFactory = GenericMailClientFactory.make
    ) {
        let baseURL = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("AutumnJobs", isDirectory: true)
        self.storageURL = storageURL ?? baseURL.appendingPathComponent("mail-inbox.json")
        self.credentialStore = credentialStore
        self.pollingSleep = pollingSleep
        self.clientFactory = clientFactory
        load()
        accountEmail = settings.username
        hasStoredPassword = ((try? credentialStore.readPassword()) ?? nil)?.isEmpty == false
    }

    var pendingMessages: [MailInboxMessage] {
        messages
            .filter { $0.processingState == .pending && $0.category.isRecruitingRelated }
            .sorted { $0.receivedAt > $1.receivedAt }
    }

    deinit {
        pollingTask?.cancel()
    }

    var processedMessages: [MailInboxMessage] {
        messages
            .filter { $0.processingState != .pending && $0.category.isRecruitingRelated }
            .sorted { $0.receivedAt > $1.receivedAt }
    }

    var automaticSyncEnabled: Bool { settings.automaticSyncEnabled }
    var isWatching: Bool { pollingTask != nil }
    var isSyncing: Bool { syncState == .syncing }
    var keepsApplicationAliveForMail: Bool {
        settings.automaticSyncEnabled && (pollingTask != nil || isSyncing)
    }

    func startIfEnabled() async {
        guard settings.automaticSyncEnabled, pollingTask == nil else { return }
        await synchronizeLatest()
    }

    func saveSettings(_ newValue: MailInboxSettings, passwordUpdate: MailPasswordUpdate) throws {
        var normalized = newValue
        normalized.host = normalized.host.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.username = normalized.username.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.latestSyncLimit = min(max(normalized.latestSyncLimit, 1), 50)
        normalized.syncIntervalMinutes = min(max(normalized.syncIntervalMinutes, 1), 60)
        _ = try MailConnectionConfiguration(settings: normalized, password: "validation-placeholder")

        let identityChanged = settings.receivingProtocol != normalized.receivingProtocol
            || settings.host.caseInsensitiveCompare(normalized.host) != .orderedSame
            || settings.port != normalized.port
            || settings.username.caseInsensitiveCompare(normalized.username) != .orderedSame

        switch passwordUpdate {
        case .keep:
            if identityChanged {
                try credentialStore.deletePassword()
            }
        case .replace(let password):
            guard !password.isEmpty else { throw GenericMailError.missingPassword }
            guard !password.contains("\r"), !password.contains("\n") else {
                throw GenericMailError.unsafeCredential
            }
            try credentialStore.savePassword(password)
        case .remove:
            try credentialStore.deletePassword()
        }

        cancelPolling()
        synchronizationGeneration &+= 1
        hasStoredPassword = ((try? credentialStore.readPassword()) ?? nil)?.isEmpty == false
        if !hasStoredPassword { normalized.automaticSyncEnabled = false }
        settings = normalized
        accountEmail = normalized.username
        lastError = nil
        lastWarning = nil
        syncState = .idle
        persist()

        if settings.automaticSyncEnabled {
            Task { @MainActor [weak self] in
                await self?.synchronizeLatest()
            }
        }
    }

    func removeStoredPassword() throws {
        disableAutomaticSync()
        try credentialStore.deletePassword()
        hasStoredPassword = false
        lastError = nil
    }

    func testConnection() async throws {
        let client = try configuredClient()
        try await client.checkConnection()
    }

    func synchronizeLatest() async {
        guard !isSyncing else { return }

        synchronizationGeneration &+= 1
        let generation = synchronizationGeneration
        syncState = .syncing
        lastError = nil
        lastWarning = nil

        do {
            let client = try configuredClient()
            let limit = min(max(settings.latestSyncLimit, 1), 50)
            let imported = try await client.fetchLatest(limit: limit)
            guard synchronizationGeneration == generation else { return }
            _ = ingest(imported.messages)
            lastWarning = imported.warning
            accountEmail = settings.username
            if let interruption = imported.interruption {
                fail("同步中断，已保留本次成功读取的 \(imported.messages.count) 封邮件：\(interruption)")
            } else {
                lastSyncedAt = Date()
                syncState = settings.automaticSyncEnabled ? .watching : .idle
            }
            if settings.automaticSyncEnabled { startPolling() }
        } catch {
            guard synchronizationGeneration == generation else { return }
            fail(error.localizedDescription)
            if settings.automaticSyncEnabled { startPolling() }
        }
    }

    func enableAutomaticSync() async {
        guard !settings.automaticSyncEnabled || pollingTask == nil else { return }
        do {
            _ = try configuredClient()
        } catch {
            fail(error.localizedDescription)
            return
        }
        settings.automaticSyncEnabled = true
        persist()
        await synchronizeLatest()
    }

    func disableAutomaticSync() {
        settings.automaticSyncEnabled = false
        synchronizationGeneration &+= 1
        cancelPolling()
        syncState = .idle
        persist()
    }

    func stopForApplicationTermination() {
        synchronizationGeneration &+= 1
        cancelPolling()
        syncState = .idle
    }

    func markProcessed(_ messageID: UUID, linkedApplicationID: UUID?) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index].processingState = .processed
        messages[index].linkedApplicationID = linkedApplicationID
        messages[index].processedAt = Date()
        persist()
    }

    func ignore(_ messageID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index].processingState = .ignored
        messages[index].processedAt = Date()
        persist()
    }

    func restoreToPending(_ messageID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index].processingState = .pending
        messages[index].processedAt = nil
        persist()
    }

    func saveAIAnalysis(_ analysis: MailAIAnalysis, for messageID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index].aiAnalysis = analysis
        persist()
    }

    func clearAIAnalysis(for messageID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].aiAnalysis != nil else { return }
        messages[index].aiAnalysis = nil
        persist()
    }

    @discardableResult
    func ingest(_ incoming: [MailInboxMessage]) -> Int {
        var knownProviderIDs = Set(messages.map { "\($0.provider)|\($0.providerMessageID)" })
        var knownRFCIDs = Set(messages.map(\.rfcMessageID).filter { !$0.isEmpty })
        var inserted = 0
        var refreshedBody = false

        for message in incoming {
            let scopedProviderID = "\(message.provider)|\(message.providerMessageID)"
            guard knownProviderIDs.insert(scopedProviderID).inserted else {
                // Re-sync can recover URLs stripped by older HTML parsing.
                // Keep the cached identity, review state, and linked application.
                if message.bodyFormat == "HTML",
                   let index = messages.firstIndex(where: {
                       $0.provider == message.provider && $0.providerMessageID == message.providerMessageID &&
                       $0.rfcMessageID == message.rfcMessageID
                   }),
                   messages[index].body != message.body {
                    messages[index].body = message.body
                    refreshedBody = true
                }
                continue
            }
            if !message.rfcMessageID.isEmpty,
               !knownRFCIDs.insert(message.rfcMessageID).inserted {
                continue
            }
            messages.append(message)
            inserted += 1
        }

        if inserted > 0 || refreshedBody {
            messages.sort { $0.receivedAt > $1.receivedAt }
            if messages.count > Self.maximumStoredMessages {
                messages = Array(messages.prefix(Self.maximumStoredMessages))
            }
            persist()
        }
        return inserted
    }

    private func configuredClient() throws -> MailReceiving {
        guard settings.isConfigured else {
            if settings.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GenericMailError.invalidHost
            }
            if settings.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GenericMailError.missingUsername
            }
            throw GenericMailError.invalidPort
        }
        guard let password = try credentialStore.readPassword(), !password.isEmpty else {
            hasStoredPassword = false
            throw GenericMailError.missingPassword
        }
        hasStoredPassword = true
        return try clientFactory(settings, password)
    }

    private func startPolling() {
        guard pollingTask == nil, settings.automaticSyncEnabled else { return }
        if lastError == nil { syncState = .watching }
        pollingTask = Task { @MainActor [weak self, pollingSleep] in
            while !Task.isCancelled {
                // Read value types before sleeping. Binding `self` across the
                // wait would keep this store alive for the entire polling loop.
                guard self?.settings.automaticSyncEnabled == true,
                      let minutes = self?.settings.syncIntervalMinutes else { return }
                do {
                    try await pollingSleep(.seconds(minutes * 60))
                } catch {
                    return
                }
                guard !Task.isCancelled, self?.settings.automaticSyncEnabled == true else { return }
                await self?.synchronizeLatest()
            }
        }
    }

    private func cancelPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func fail(_ message: String) {
        lastError = message
        syncState = .failed(message)
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL, options: .mappedIfSafe)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(MailInboxSnapshot.self, from: data)
            messages = snapshot.messages
            settings = snapshot.settings
            if snapshot.schemaVersion < 3 {
                // Legacy automatic collection cannot resume until a standard mail server is configured.
                settings.automaticSyncEnabled = false
            }
        } catch {
            lastError = "邮件缓存读取失败：\(error.localizedDescription)"
        }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let snapshot = MailInboxSnapshot(messages: messages, settings: settings)
            try encoder.encode(snapshot).write(to: storageURL, options: .atomic)
        } catch {
            lastError = "邮件缓存保存失败：\(error.localizedDescription)"
        }
    }
}
