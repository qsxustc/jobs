import Foundation

struct LocalBackup: Identifiable, Hashable {
    let url: URL
    let createdAt: Date
    let byteCount: Int

    var id: URL { url }
}

enum BackupService {
    static let maximumRollingBackupCount = 20

    /// Shared read/write policy. Kept outside user settings and the backup format
    /// so tests can exercise boundaries without allocating production-size data.
    struct StorageLimits {
        var maximumBytes = AppDataLimits.maximumBackupBytes
        var maximumPrimaryRecords = AppDataLimits.maximumPrimaryRecords
        var maximumRelatedRecords = AppDataLimits.maximumRelatedRecords

        static let standard = StorageLimits()
    }

    static func encode(_ snapshot: AppSnapshot, limits: StorageLimits = .standard) throws -> Data {
        try validateRecordCounts(snapshot, limits: limits)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try validateByteCount(data.count, limits: limits)
        return data
    }

    static func decode(_ data: Data, limits: StorageLimits = .standard) throws -> AppSnapshot {
        try validateByteCount(data.count, limits: limits)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(AppSnapshot.self, from: data)
        return try prepare(snapshot, limits: limits)
    }

    static func prepare(_ source: AppSnapshot, limits: StorageLimits = .standard) throws -> AppSnapshot {
        var snapshot = source
        guard snapshot.schemaVersion > 0 else {
            throw BackupError.invalidData("数据版本号无效。")
        }
        guard snapshot.schemaVersion <= AppSnapshot.currentSchemaVersion else {
            throw BackupError.unsupportedSchemaVersion(snapshot.schemaVersion)
        }

        if snapshot.schemaVersion < 2 {
            if snapshot.tags?.isEmpty != false {
                snapshot.tags = [
                    JobTag(name: "重点关注", colorKey: "orange"),
                    JobTag(name: "需要跟进", colorKey: "red"),
                    JobTag(name: "准备中", colorKey: "blue")
                ]
            }
            if snapshot.resumeVersions?.isEmpty != false {
                snapshot.resumeVersions = [ResumeVersion(name: "通用简历", target: "通用", isDefault: true)]
            }
            snapshot.customStages = snapshot.customStages ?? []
        }
        // v3 added Offer salary. v4 adds optional deadlines and trash entries.
        // Older snapshots decode with defaults, then migrate on the next write.
        snapshot.schemaVersion = AppSnapshot.currentSchemaVersion

        try validate(snapshot, limits: limits)
        return snapshot
    }

    static func rollingBackupDirectory(for storageURL: URL) -> URL {
        let storageName = storageURL.deletingPathExtension().lastPathComponent
        return storageURL.deletingLastPathComponent()
            .appendingPathComponent("\(storageName)-backups", isDirectory: true)
    }

    @discardableResult
    static func createRollingBackup(
        _ snapshot: AppSnapshot,
        in directory: URL,
        now: Date = Date(),
        maximumCount: Int = maximumRollingBackupCount,
        limits: StorageLimits = .standard
    ) throws -> LocalBackup {
        try createRollingBackup(
            encodedSnapshot: encode(snapshot, limits: limits),
            in: directory,
            now: now,
            maximumCount: maximumCount,
            limits: limits
        )
    }

    /// Reuses the bytes already written to the primary store so an automatic
    /// backup does not encode the entire snapshot again on the main actor.
    @discardableResult
    static func createRollingBackup(
        encodedSnapshot data: Data,
        in directory: URL,
        now: Date = Date(),
        maximumCount: Int = maximumRollingBackupCount,
        limits: StorageLimits = .standard
    ) throws -> LocalBackup {
        try validateByteCount(data.count, limits: limits)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        let url = directory.appendingPathComponent(
            "autumn-jobs-\(milliseconds)-\(UUID().uuidString.prefix(8)).json"
        )
        try data.write(to: url, options: .atomic)

        let backups = localBackups(in: directory)
        for obsolete in backups.dropFirst(max(1, maximumCount)) {
            try? manager.removeItem(at: obsolete.url)
        }
        return LocalBackup(url: url, createdAt: now, byteCount: data.count)
    }

    static func localBackups(in directory: URL) -> [LocalBackup] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls.compactMap { url in
            guard url.pathExtension.lowercased() == "json",
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return LocalBackup(
                url: url,
                createdAt: values.contentModificationDate ?? .distantPast,
                byteCount: values.fileSize ?? 0
            )
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    static func validateByteCount(_ count: Int, limits: StorageLimits = .standard) throws {
        guard count <= limits.maximumBytes else { throw BackupError.fileTooLarge }
    }

    static func validateRecordCounts(_ snapshot: AppSnapshot, limits: StorageLimits = .standard) throws {
        let trash = snapshot.deletedApplications ?? []
        try requireCount(snapshot.companies.count, name: "公司", maximum: limits.maximumPrimaryRecords)
        try requireCount(snapshot.projects.count, name: "招聘项目", maximum: limits.maximumPrimaryRecords)
        try requireCount(snapshot.applications.count + trash.count, name: "投递", maximum: limits.maximumPrimaryRecords)
        try requireCount(snapshot.events.count + trash.reduce(0) { $0 + $1.events.count }, name: "流程事件", maximum: limits.maximumRelatedRecords)
        try requireCount(snapshot.todos.count + trash.reduce(0) { $0 + $1.todos.count }, name: "待办", maximum: limits.maximumRelatedRecords)
        try requireCount(snapshot.statusHistory.count + trash.reduce(0) { $0 + $1.history.count }, name: "状态历史", maximum: limits.maximumRelatedRecords)
        try requireCount(snapshot.customStages?.count ?? 0, name: "自定义状态", maximum: limits.maximumPrimaryRecords)
        try requireCount(snapshot.tags?.count ?? 0, name: "标签", maximum: limits.maximumPrimaryRecords)
        try requireCount(snapshot.resumeVersions?.count ?? 0, name: "简历版本", maximum: limits.maximumPrimaryRecords)
    }

    private static func validate(_ snapshot: AppSnapshot, limits: StorageLimits) throws {
        try validateRecordCounts(snapshot, limits: limits)
        try requireUniqueIDs(snapshot.companies, name: "公司")
        try requireUniqueIDs(snapshot.projects, name: "招聘项目")
        var applicationIDs = try requireUniqueIDs(snapshot.applications, name: "投递")
        var eventIDs = try requireUniqueIDs(snapshot.events, name: "流程事件")
        var todoIDs = try requireUniqueIDs(snapshot.todos, name: "待办")
        var historyIDs = try requireUniqueIDs(snapshot.statusHistory, name: "状态历史")
        try requireUniqueIDs(snapshot.customStages ?? [], name: "自定义状态")
        try requireUniqueIDs(snapshot.tags ?? [], name: "标签")
        try requireUniqueIDs(snapshot.resumeVersions ?? [], name: "简历版本")

        let companyIDs = Set(snapshot.companies.map(\.id))
        let projectByID = Dictionary(uniqueKeysWithValues: snapshot.projects.map { ($0.id, $0) })
        let stageIDs = Set((snapshot.customStages ?? []).map(\.id))
        let tagIDs = Set((snapshot.tags ?? []).map(\.id))
        let resumeIDs = Set((snapshot.resumeVersions ?? []).map(\.id))

        for project in snapshot.projects where !companyIDs.contains(project.companyID) {
            throw BackupError.invalidData("招聘项目“\(project.name)”引用了不存在的公司。")
        }
        for application in snapshot.applications {
            guard companyIDs.contains(application.companyID) else {
                throw BackupError.invalidData("岗位“\(application.position)”引用了不存在的公司。")
            }
            if let projectID = application.projectID {
                guard let project = projectByID[projectID], project.companyID == application.companyID else {
                    throw BackupError.invalidData("岗位“\(application.position)”关联了无效的招聘项目。")
                }
            }
            if let stageID = application.customStageID, !stageIDs.contains(stageID) {
                throw BackupError.invalidData("岗位“\(application.position)”关联了无效的自定义状态。")
            }
            if !(application.tagIDs ?? []).allSatisfy(tagIDs.contains) {
                throw BackupError.invalidData("岗位“\(application.position)”关联了无效的标签。")
            }
            if let resumeID = application.resumeVersionID, !resumeIDs.contains(resumeID) {
                throw BackupError.invalidData("岗位“\(application.position)”关联了无效的简历版本。")
            }
        }
        for event in snapshot.events {
            guard applicationIDs.contains(event.applicationID) else {
                throw BackupError.invalidData("流程事件“\(event.title)”引用了不存在的投递。")
            }
            if let endsAt = event.endsAt, endsAt < event.startsAt {
                throw BackupError.invalidData("流程事件“\(event.title)”的结束时间早于开始时间。")
            }
            guard event.reminderMinutes.allSatisfy(validReminder) else {
                throw BackupError.invalidData("流程事件“\(event.title)”包含无效的提醒时间。")
            }
        }
        for todo in snapshot.todos {
            if let applicationID = todo.applicationID, !applicationIDs.contains(applicationID) {
                throw BackupError.invalidData("待办“\(todo.title)”引用了不存在的投递。")
            }
            if let reminder = todo.reminderMinutes {
                guard todo.dueAt != nil, validReminder(reminder) else {
                    throw BackupError.invalidData("待办“\(todo.title)”包含无效的提醒时间。")
                }
            }
        }
        for history in snapshot.statusHistory where !applicationIDs.contains(history.applicationID) {
            throw BackupError.invalidData("状态历史引用了不存在的投递。")
        }
        // Check deleted children against each other and live IDs so restoring
        // any entry cannot create duplicate records or attach unrelated data.
        for entry in snapshot.deletedApplications ?? [] {
            guard applicationIDs.insert(entry.id).inserted,
                  entry.company.id == entry.application.companyID,
                  entry.project?.id == entry.application.projectID,
                  entry.project.map({ $0.companyID == entry.company.id }) ?? true,
                  entry.events.allSatisfy({ event in
                      event.applicationID == entry.id && eventIDs.insert(event.id).inserted &&
                      (event.endsAt ?? event.startsAt) >= event.startsAt &&
                      event.reminderMinutes.allSatisfy(validReminder)
                  }),
                  entry.todos.allSatisfy({ todo in
                      todo.applicationID == entry.id && todoIDs.insert(todo.id).inserted &&
                      (todo.reminderMinutes.map { todo.dueAt != nil && validReminder($0) } ?? true)
                  }),
                  entry.history.allSatisfy({ $0.applicationID == entry.id && historyIDs.insert($0.id).inserted }) else {
                throw BackupError.invalidData("回收站中有重复或关联无效的记录。")
            }
        }
        if (snapshot.resumeVersions ?? []).filter(\.isDefault).count > 1 {
            throw BackupError.invalidData("备份中存在多个默认简历版本。")
        }
    }

    private static func validReminder(_ minutes: Int) -> Bool {
        (1...AppDataLimits.maximumReminderMinutes).contains(minutes)
    }

    private static func requireCount(_ count: Int, name: String, maximum: Int) throws {
        guard count <= maximum else {
            throw BackupError.invalidData("\(name)记录超过允许的数量上限。")
        }
    }

    @discardableResult
    private static func requireUniqueIDs<T: Identifiable>(_ values: [T], name: String) throws -> Set<T.ID> {
        let ids = Set(values.lazy.map(\.id))
        guard ids.count == values.count else {
            throw BackupError.invalidData("\(name)记录中存在重复 ID。")
        }
        return ids
    }
}

enum BackupError: LocalizedError {
    case unsupportedSchemaVersion(Int)
    case fileTooLarge
    case invalidData(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "该备份来自更高版本（数据版本 \(version)），请先升级秋招助手。"
        case .fileTooLarge:
            return "备份文件过大，最大支持 100 MB。"
        case .invalidData(let message):
            return "备份数据无效：\(message)"
        }
    }
}
