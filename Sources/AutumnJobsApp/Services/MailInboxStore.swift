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

enum MailInboxPersistenceError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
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
    private var synchronizationTask: Task<Void, Never>?
    private var synchronizationGeneration = 0
    private var persistedMessages: [MailInboxMessage] = []
    private var protectsUnreadableStorage = false
    private var lastPersistenceError: String?
    private var credentialRecoveryError: String?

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
            .filter { $0.processingState == .pending && $0.effectiveCategory.isRecruitingRelated }
            .sorted { $0.receivedAt > $1.receivedAt }
    }

    deinit {
        pollingTask?.cancel()
        synchronizationTask?.cancel()
    }

    var processedMessages: [MailInboxMessage] {
        messages
            .filter { $0.processingState != .pending && $0.effectiveCategory.isRecruitingRelated }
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
        guard !protectsUnreadableStorage else {
            let message = unreadableStorageMessage
            recordPersistenceFailure(message)
            throw MailInboxPersistenceError.failed(message)
        }
        if let credentialRecoveryError, case .keep = passwordUpdate {
            throw MailInboxPersistenceError.failed(credentialRecoveryError)
        }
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

        let previousSettings = settings
        let previousAccountEmail = accountEmail
        let previousPassword = try credentialStore.readPassword()
        let previouslyRequiredCredentialRecovery = credentialRecoveryError != nil
        let shouldResumePolling = settings.automaticSyncEnabled && (pollingTask != nil || isSyncing)
        var credentialsChanged = false

        switch passwordUpdate {
        case .keep:
            if identityChanged {
                try credentialStore.deletePassword()
                credentialsChanged = true
            }
        case .replace(let password):
            guard !password.isEmpty else { throw GenericMailError.missingPassword }
            guard !password.contains("\r"), !password.contains("\n") else {
                throw GenericMailError.unsafeCredential
            }
            try credentialStore.savePassword(password)
            credentialsChanged = true
        case .remove:
            try credentialStore.deletePassword()
            credentialsChanged = true
        }

        cancelPolling()
        cancelSynchronization()
        hasStoredPassword = ((try? credentialStore.readPassword()) ?? nil)?.isEmpty == false
        if !hasStoredPassword { normalized.automaticSyncEnabled = false }
        settings = normalized
        accountEmail = normalized.username
        lastError = nil
        lastWarning = nil
        syncState = .idle
        guard persist() else {
            settings = previousSettings
            accountEmail = previousAccountEmail
            let saveError = lastPersistenceError ?? "邮件缓存保存失败。"
            if credentialsChanged {
                do {
                    if let previousPassword, !previouslyRequiredCredentialRecovery {
                        try credentialStore.savePassword(previousPassword)
                    } else {
                        try credentialStore.deletePassword()
                    }
                } catch {
                    settings.automaticSyncEnabled = false
                    var message = "\(saveError) 邮箱凭据还原失败：\(error.localizedDescription)。"
                    do {
                        // Never leave a new account's password attached to the old
                        // account on disk when restoring the previous secret failed.
                        try credentialStore.deletePassword()
                    } catch {
                        message += "无法清除未还原的邮箱凭据：\(error.localizedDescription)。"
                    }
                    hasStoredPassword = false
                    message += "自动收取已停止；重新保存邮箱设置和密码前，已阻止连接邮箱。"
                    credentialRecoveryError = message
                    recordPersistenceFailure(message)
                    throw MailInboxPersistenceError.failed(message)
                }
            }
            hasStoredPassword = !previouslyRequiredCredentialRecovery && previousPassword?.isEmpty == false
            if shouldResumePolling && credentialRecoveryError == nil { startPolling() }
            throw MailInboxPersistenceError.failed(saveError)
        }
        credentialRecoveryError = nil
        lastError = nil
        syncState = .idle

        if settings.automaticSyncEnabled {
            _ = beginSynchronization()
        }
    }

    func removeStoredPassword() throws {
        disableAutomaticSync()
        try credentialStore.deletePassword()
        hasStoredPassword = false
        if lastPersistenceError == nil { lastError = nil }
    }

    func testConnection() async throws {
        let client = try configuredClient()
        try await client.checkConnection()
    }

    func synchronizeLatest() async {
        guard !Task.isCancelled, let task = beginSynchronization() else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func beginSynchronization() -> Task<Void, Never>? {
        guard synchronizationTask == nil else { return nil }

        synchronizationGeneration &+= 1
        let generation = synchronizationGeneration
        syncState = .syncing
        lastError = nil
        lastWarning = nil

        let client: MailReceiving
        do {
            client = try configuredClient()
        } catch {
            fail(error.localizedDescription)
            if settings.automaticSyncEnabled { startPolling() }
            return nil
        }
        let limit = min(max(settings.latestSyncLimit, 1), 50)
        let task = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let imported = try await client.fetchLatest(limit: limit)
                try Task.checkCancellation()
                self?.completeSynchronization(imported, generation: generation)
            } catch {
                self?.completeSynchronization(error: error, generation: generation, cancelled: Task.isCancelled)
            }
        }
        synchronizationTask = task
        return task
    }

    private func completeSynchronization(_ imported: MailFetchResult, generation: Int) {
        guard synchronizationGeneration == generation else { return }
        synchronizationTask = nil
        _ = ingest(imported.messages)
        guard lastPersistenceError == nil else {
            if settings.automaticSyncEnabled { startPolling() }
            return
        }
        lastWarning = imported.warning
        accountEmail = settings.username
        if let interruption = imported.interruption {
            fail("同步中断，已保留本次成功读取的 \(imported.messages.count) 封邮件：\(interruption)")
        } else {
            lastSyncedAt = Date()
            syncState = settings.automaticSyncEnabled ? .watching : .idle
        }
        if settings.automaticSyncEnabled { startPolling() }
    }

    private func completeSynchronization(error: Error, generation: Int, cancelled: Bool) {
        guard synchronizationGeneration == generation else { return }
        synchronizationTask = nil
        if cancelled || error is CancellationError {
            syncState = settings.automaticSyncEnabled ? .watching : .idle
        } else {
            fail(error.localizedDescription)
        }
        if settings.automaticSyncEnabled { startPolling() }
    }

    func enableAutomaticSync() async {
        guard !settings.automaticSyncEnabled || pollingTask == nil else { return }
        do {
            _ = try configuredClient()
        } catch {
            fail(error.localizedDescription)
            return
        }
        let wasEnabled = settings.automaticSyncEnabled
        settings.automaticSyncEnabled = true
        guard persist() else {
            settings.automaticSyncEnabled = wasEnabled
            return
        }
        await synchronizeLatest()
    }

    func disableAutomaticSync() {
        settings.automaticSyncEnabled = false
        cancelPolling()
        cancelSynchronization()
        syncState = .idle
        persist()
    }

    func stopForApplicationTermination() {
        cancelPolling()
        cancelSynchronization()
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
        var providerIndices: [ProviderMessageKey: Int] = [:]
        for index in messages.indices {
            providerIndices[ProviderMessageKey(messages[index])] = index
        }
        var knownRFCIDs = Set(messages.map(\.rfcMessageID).filter { !$0.isEmpty })
        var inserted = 0
        var refreshed = false

        for message in incoming {
            let key = ProviderMessageKey(message)
            var existingIndex = providerIndices[key]
            if existingIndex == nil, !message.rfcMessageID.isEmpty,
               let legacyID = MailMessageIdentity.legacyProviderID(for: message.providerMessageID, provider: message.provider) {
                var legacyKey = key
                legacyKey.providerMessageID = legacyID
                if let index = providerIndices[legacyKey] {
                    // Upgrade only a proven match in the same account. Keeping the
                    // existing object preserves its UUID, review state and AI result.
                    messages[index].providerMessageID = message.providerMessageID
                    providerIndices.removeValue(forKey: legacyKey)
                    providerIndices[key] = index
                    existingIndex = index
                    refreshed = true
                }
            }
            if let index = existingIndex {
                // Re-sync can recover URLs stripped by older HTML parsing.
                if message.bodyFormat == "HTML", messages[index].body != message.body {
                    messages[index].body = message.body
                    messages[index].category = message.category
                    messages[index].confidence = message.confidence
                    messages[index].aiAnalysis = nil
                    refreshed = true
                }
                continue
            }
            if !message.rfcMessageID.isEmpty,
               !knownRFCIDs.insert(message.rfcMessageID).inserted {
                continue
            }
            providerIndices[key] = messages.count
            messages.append(message)
            inserted += 1
        }

        if inserted > 0 || refreshed {
            messages.sort { $0.receivedAt > $1.receivedAt }
            if messages.count > Self.maximumStoredMessages {
                messages = Array(messages.prefix(Self.maximumStoredMessages))
            }
            guard persist() else { return 0 }
        } else if lastPersistenceError != nil {
            // Retry a previous failed write even when the server has no new mail.
            // An unreadable cache remains protected until it is recovered externally.
            _ = persist()
        }
        return inserted
    }

    private struct ProviderMessageKey: Hashable {
        var provider: String
        var providerMessageID: String
        var rfcMessageID: String

        init(_ message: MailInboxMessage) {
            provider = message.provider
            providerMessageID = message.providerMessageID
            rfcMessageID = message.rfcMessageID
        }
    }

    private func configuredClient() throws -> MailReceiving {
        if let credentialRecoveryError {
            throw MailInboxPersistenceError.failed(credentialRecoveryError)
        }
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
                // The worker only holds this store weakly across network I/O.
                // Keeping an async self call here would retain it until I/O ends.
                guard let task = self?.beginSynchronization() else { continue }
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
            }
        }
    }

    private func cancelPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func cancelSynchronization() {
        synchronizationGeneration &+= 1
        synchronizationTask?.cancel()
        synchronizationTask = nil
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
            persistedMessages = snapshot.messages
            settings = snapshot.settings
            if snapshot.schemaVersion < 3 {
                // Legacy automatic collection cannot resume until a standard mail server is configured.
                settings.automaticSyncEnabled = false
            }
        } catch {
            protectsUnreadableStorage = true
            recordPersistenceFailure("邮件缓存读取失败：\(error.localizedDescription)")
        }
    }

    private var unreadableStorageMessage: String {
        "邮件缓存无法读取，为避免覆盖原文件，本次修改未保存。请先恢复有效的邮件缓存并重新打开应用。"
    }

    private func recordPersistenceFailure(_ message: String) {
        lastPersistenceError = message
        fail(message)
    }

    @discardableResult
    private func persist() -> Bool {
        guard !protectsUnreadableStorage else {
            messages = persistedMessages
            recordPersistenceFailure(unreadableStorageMessage)
            return false
        }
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
            persistedMessages = messages
            if let credentialRecoveryError {
                fail(credentialRecoveryError)
            } else if let previousError = lastPersistenceError, lastError == previousError {
                lastError = nil
                if syncState == .failed(previousError) {
                    syncState = pollingTask == nil ? .idle : .watching
                }
            }
            lastPersistenceError = nil
            return true
        } catch {
            messages = persistedMessages
            recordPersistenceFailure("邮件缓存保存失败：\(error.localizedDescription)")
            return false
        }
    }
}
