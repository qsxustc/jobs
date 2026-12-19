import Foundation

struct CSVImportResult {
    let importedCount: Int
    let skippedDuplicateCount: Int
}

enum AppStoreError: LocalizedError {
    case persistenceFailed(String)

    var errorDescription: String? {
        switch self {
        case .persistenceFailed(let message): return message
        }
    }
}

private extension Array where Element: Identifiable, Element.ID == UUID {
    var indicesByID: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: indices.lazy.map { (self[$0].id, $0) })
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var companies: [Company] = [] {
        didSet { companyIndices = nil }
    }
    @Published private(set) var projects: [RecruitmentProject] = [] {
        didSet { projectIndices = nil }
    }
    @Published private(set) var applications: [JobApplication] = [] {
        didSet { applicationIndices = nil }
    }
    @Published private(set) var events: [ProcessEvent] = [] {
        didSet { eventIndices = nil }
    }
    @Published private(set) var todos: [TodoItem] = []
    @Published private(set) var statusHistory: [StatusHistory] = []
    @Published private(set) var customStages: [CustomStage] = [] {
        didSet { stageIndices = nil }
    }
    @Published private(set) var tags: [JobTag] = [] {
        didSet { tagIndices = nil }
    }
    @Published private(set) var resumeVersions: [ResumeVersion] = [] {
        didSet { resumeIndices = nil }
    }
    @Published private(set) var settings = UserSettings()
    @Published private(set) var localBackups: [LocalBackup] = []
    @Published private(set) var lastSuccessfulBackupAt: Date?
    @Published private(set) var lastBackupError: String?
    @Published var lastSaveError: String?
    @Published var lastNotificationError: String?

    @Published private(set) var deletedApplications: [DeletedApplication] = []

    // Store offsets only. Published collection changes (including restores and
    // failed-save rollbacks) invalidate the corresponding index before reuse.
    private var applicationIndices: [UUID: Int]?
    private var companyIndices: [UUID: Int]?
    private var projectIndices: [UUID: Int]?
    private var stageIndices: [UUID: Int]?
    private var tagIndices: [UUID: Int]?
    private var resumeIndices: [UUID: Int]?
    private var eventIndices: [UUID: [Int]]?

    private let storageURL: URL
    private let backupDirectoryURL: URL
    private let storageLimits: BackupService.StorageLimits
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var lastPersistedSnapshot: AppSnapshot?
    private var protectsUnreadableStorage = false

    init(
        storageURL: URL? = nil,
        loadSampleIfEmpty: Bool = true,
        storageLimits: BackupService.StorageLimits = .standard
    ) {
        let baseURL = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("AutumnJobs", isDirectory: true)
        self.storageURL = storageURL ?? baseURL.appendingPathComponent("job-data.json")
        self.backupDirectoryURL = BackupService.rollingBackupDirectory(for: self.storageURL)
        self.storageLimits = storageLimits

        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        lastPersistedSnapshot = currentSnapshot()
        refreshLocalBackups()

        if FileManager.default.fileExists(atPath: self.storageURL.path) {
            _ = load()
        } else if loadSampleIfEmpty {
            seedSampleData()
            seedV2Defaults()
            _ = persist()
        }
    }

    var activeApplications: [JobApplication] {
        applications.filter { !$0.isArchived }
    }

    var upcomingEvents: [ProcessEvent] {
        let now = Date()
        return events
            .filter { event in
                event.startsAt >= now && event.result.isPending &&
                application(id: event.applicationID)?.isArchived == false
            }
            .sorted { $0.startsAt < $1.startsAt }
    }

    func isOpen(_ todo: TodoItem) -> Bool {
        !todo.isCompleted && application(id: todo.applicationID)?.isArchived != true
    }

    var openTodos: [TodoItem] {
        todos.filter(isOpen).sorted(by: TodoItem.dueSooner)
    }

    func company(for application: JobApplication) -> Company? {
        company(id: application.companyID)
    }

    func company(id: UUID) -> Company? {
        if companyIndices == nil { companyIndices = companies.indicesByID }
        guard let index = companyIndices?[id] else { return nil }
        return companies[index]
    }

    func customStage(id: UUID?) -> CustomStage? {
        guard let id else { return nil }
        if stageIndices == nil { stageIndices = customStages.indicesByID }
        guard let index = stageIndices?[id] else { return nil }
        return customStages[index]
    }

    func tags(for application: JobApplication) -> [JobTag] {
        guard let ids = application.tagIDs, !ids.isEmpty else { return [] }
        if tagIndices == nil { tagIndices = tags.indicesByID }
        return Set(ids).compactMap { tagIndices?[$0] }.sorted().map { tags[$0] }
    }

    func resumeVersion(for application: JobApplication) -> ResumeVersion? {
        guard let id = application.resumeVersionID else { return nil }
        if resumeIndices == nil { resumeIndices = resumeVersions.indicesByID }
        guard let index = resumeIndices?[id] else { return nil }
        return resumeVersions[index]
    }

    func effectiveStatusName(for application: JobApplication) -> String {
        customStage(id: application.customStageID)?.name ?? application.status.rawValue
    }

    func analysisCategory(for application: JobApplication) -> ApplicationAnalysisCategory {
        customStage(id: application.customStageID)?.analysisCategory ?? application.status.analysisCategory
    }

    func applicationCount(in category: ApplicationAnalysisCategory) -> Int {
        activeApplications.lazy.filter { self.analysisCategory(for: $0) == category }.count
    }

    func isSubmitted(_ application: JobApplication) -> Bool {
        application.appliedAt != nil || analysisCategory(for: application) != .notSubmitted
    }

    func hasResponse(_ application: JobApplication) -> Bool {
        if customStage(id: application.customStageID) != nil {
            return [.interview, .offer, .ended].contains(analysisCategory(for: application))
        }
        return ![.applied, .evaluating, .toApply].contains(application.status)
    }

    func isActive(_ application: JobApplication) -> Bool {
        if let stage = customStage(id: application.customStageID) {
            return !stage.isTerminal
        }
        return application.status.isActive
    }

    func project(for application: JobApplication) -> RecruitmentProject? {
        guard let projectID = application.projectID else { return nil }
        if projectIndices == nil { projectIndices = projects.indicesByID }
        guard let index = projectIndices?[projectID] else { return nil }
        return projects[index]
    }

    func application(id: UUID?) -> JobApplication? {
        guard let id else { return nil }
        if applicationIndices == nil { applicationIndices = applications.indicesByID }
        guard let index = applicationIndices?[id] else { return nil }
        return applications[index]
    }

    private func eventOffsets(for applicationID: UUID) -> [Int] {
        if eventIndices == nil {
            eventIndices = Dictionary(grouping: events.indices) { events[$0].applicationID }
        }
        return eventIndices?[applicationID] ?? []
    }

    func events(for applicationID: UUID) -> [ProcessEvent] {
        eventOffsets(for: applicationID).map { events[$0] }.sorted { $0.startsAt < $1.startsAt }
    }

    func duplicateEvent(
        applicationID: UUID,
        type: EventType,
        startsAt: Date,
        excluding excludedID: UUID? = nil,
        tolerance: TimeInterval = 60
    ) -> ProcessEvent? {
        let allowedDifference = max(0, tolerance)
        return events.first { event in
            event.id != excludedID &&
            event.applicationID == applicationID &&
            event.type == type &&
            event.result != .cancelled &&
            abs(event.startsAt.timeIntervalSince(startsAt)) <= allowedDifference
        }
    }

    func todos(for applicationID: UUID) -> [TodoItem] {
        todos.filter { $0.applicationID == applicationID }.sorted {
            ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture)
        }
    }

    func history(for applicationID: UUID) -> [StatusHistory] {
        statusHistory.filter { $0.applicationID == applicationID }.sorted { $0.changedAt > $1.changedAt }
    }

    func firstResponseDate(for application: JobApplication) -> Date? {
        guard let appliedAt = application.appliedAt else { return nil }
        return statusHistory
            .filter {
                $0.applicationID == application.id &&
                $0.changedAt >= appliedAt &&
                ($0.toCustomName != nil || ![.evaluating, .toApply, .applied].contains($0.toStatus))
            }
            .map(\.changedAt)
            .min()
    }

    /// Resolve each application's earliest response in one history pass. Building
    /// this metric in a view must not rescan the full history for every row.
    var averageFirstResponseDays: Double? {
        let stagesByID = Dictionary(customStages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var appliedDatesByID: [UUID: Date] = [:]
        for application in applications where !application.isArchived {
            guard let appliedAt = application.appliedAt else { continue }
            let responded: Bool
            if let stage = application.customStageID.flatMap({ stagesByID[$0] }) {
                responded = [.interview, .offer, .ended].contains(stage.analysisCategory)
            } else {
                responded = ![.applied, .evaluating, .toApply].contains(application.status)
            }
            if responded { appliedDatesByID[application.id] = appliedAt }
        }

        var firstResponsesByID: [UUID: Date] = [:]
        for history in statusHistory {
            guard let appliedAt = appliedDatesByID[history.applicationID],
                  history.changedAt >= appliedAt,
                  history.toCustomName != nil || ![.evaluating, .toApply, .applied].contains(history.toStatus) else {
                continue
            }
            if firstResponsesByID[history.applicationID].map({ history.changedAt < $0 }) ?? true {
                firstResponsesByID[history.applicationID] = history.changedAt
            }
        }
        guard !firstResponsesByID.isEmpty else { return nil }
        var totalDays = 0.0
        for (id, responseDate) in firstResponsesByID {
            guard let appliedAt = appliedDatesByID[id] else { continue }
            totalDays += max(0, responseDate.timeIntervalSince(appliedAt) / 86_400)
        }
        return totalDays / Double(firstResponsesByID.count)
    }

    func interviewCount(for applicationID: UUID) -> Int {
        eventOffsets(for: applicationID).lazy.filter { [events] in
            events[$0].type.isInterview && events[$0].result != .cancelled
        }.count
    }

    func nextEvent(for applicationID: UUID, now: Date = Date()) -> ProcessEvent? {
        let offsets = eventOffsets(for: applicationID)
        guard !offsets.isEmpty else { return nil }
        return offsets.lazy.map { [events] in events[$0] }
            .filter { $0.startsAt >= now && $0.result.isPending }
            .min { $0.startsAt < $1.startsAt }
    }

    func formData(for application: JobApplication) -> ApplicationFormData {
        let company = company(for: application)
        let project = project(for: application)
        return ApplicationFormData(
            selectedCompanyID: company?.id,
            companyName: company?.name ?? "",
            companyIndustry: company?.industry ?? "",
            companyNature: company?.nature ?? "",
            companyWebsite: company?.website ?? "",
            recruitmentURL: company?.recruitmentURL ?? "",
            selectedProjectID: project?.id,
            projectName: project?.name ?? "",
            projectType: project?.type ?? "",
            projectURL: project?.url ?? "",
            projectDeadline: project?.deadline,
            position: application.position,
            category: application.category,
            department: application.department,
            location: application.location,
            jdURL: application.jdURL,
            jdText: application.jdText ?? "",
            requirements: application.requirements ?? "",
            channel: application.channel,
            referrer: application.referrer,
            appliedAt: application.appliedAt,
            status: application.status,
            customStageID: application.customStageID,
            tagIDs: Set(application.tagIDs ?? []),
            resumeVersionID: application.resumeVersionID,
            priority: application.priority,
            salary: application.salary,
            offerSalary: application.offerSalary,
            offerDeadline: application.offerDeadline,
            notes: application.notes
        )
    }

    @discardableResult
    func saveApplication(id: UUID? = nil, data: ApplicationFormData) -> UUID {
        removeOrphanedCompaniesAndProjects()
        let applicationID = upsertApplication(id: id, data: data, updateSharedMetadata: true)
        removeOrphanedCompaniesAndProjects()
        _ = persist()
        return applicationID
    }

    /// Finds likely duplicate company + position combinations. Matching is
    /// intentionally conservative: both the company and the meaningful part of
    /// the position must be similar before the editor interrupts creation.
    func possibleDuplicateApplications(
        for data: ApplicationFormData,
        excluding excludedID: UUID? = nil
    ) -> [JobApplication] {
        let requestedCompany = canonicalCompanyName(data.companyName)
        let requestedPosition = canonicalPositionName(data.position)
        guard !requestedCompany.isEmpty, !requestedPosition.isEmpty else { return [] }

        return applications
            .filter { $0.id != excludedID }
            .compactMap { application -> (JobApplication, Double)? in
                guard let company = company(for: application) else { return nil }
                let companyName = canonicalCompanyName(company.name)
                let position = canonicalPositionName(application.position)
                let companySimilarity = textSimilarity(requestedCompany, companyName)
                let positionSimilarity = textSimilarity(requestedPosition, position)
                let companyMatches = requestedCompany == companyName || companySimilarity >= 0.82
                let positionMatches = requestedPosition == position ||
                    (min(requestedPosition.count, position.count) >= 4 &&
                        (requestedPosition.contains(position) || position.contains(requestedPosition))) ||
                    positionSimilarity >= 0.62
                guard companyMatches, positionMatches else { return nil }
                return (application, companySimilarity + positionSimilarity)
            }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.0.updatedAt > $1.0.updatedAt
            }
            .map(\.0)
    }

    /// Merges newly pasted JD information into an existing application without
    /// resetting its workflow status, tags, resume, or other established data.
    @discardableResult
    func mergeApplication(id: UUID, with incoming: ApplicationFormData) -> UUID {
        guard let application = application(id: id) else {
            return saveApplication(data: incoming)
        }
        var merged = formData(for: application)
        fillIfEmpty(&merged.companyIndustry, from: incoming.companyIndustry)
        fillIfEmpty(&merged.companyNature, from: incoming.companyNature)
        fillIfEmpty(&merged.companyWebsite, from: incoming.companyWebsite)
        fillIfEmpty(&merged.recruitmentURL, from: incoming.recruitmentURL)
        if merged.projectName.isEmpty || merged.projectName.caseInsensitiveCompare(incoming.projectName) == .orderedSame {
            fillIfEmpty(&merged.projectType, from: incoming.projectType)
        }
        fillIfEmpty(&merged.projectName, from: incoming.projectName)
        fillIfEmpty(&merged.projectURL, from: incoming.projectURL)
        if merged.projectDeadline == nil { merged.projectDeadline = incoming.projectDeadline }
        fillIfEmpty(&merged.category, from: incoming.category)
        fillIfEmpty(&merged.department, from: incoming.department)
        fillIfEmpty(&merged.location, from: incoming.location)
        fillIfEmpty(&merged.jdURL, from: incoming.jdURL)
        merged.jdText = mergedText(existing: merged.jdText, incoming: incoming.jdText, sectionName: "新增 JD")
        merged.requirements = mergedText(existing: merged.requirements, incoming: incoming.requirements, sectionName: "新增岗位要求")
        fillIfEmpty(&merged.salary, from: incoming.salary)
        fillIfEmpty(&merged.offerSalary, from: incoming.offerSalary)
        if merged.offerDeadline == nil { merged.offerDeadline = incoming.offerDeadline }
        fillIfEmpty(&merged.notes, from: incoming.notes)
        return saveApplication(id: id, data: merged)
    }

    func importApplications(_ forms: [ApplicationFormData]) throws -> CSVImportResult {
        guard forms.count <= max(0, AppDataLimits.maximumPrimaryRecords - applications.count) else {
            throw CSVError.tooManyRecords
        }
        // Stage the whole batch locally. Mutating @Published arrays for every
        // imported row repeatedly publishes and copies their growing contents.
        var batch = currentSnapshot()
        let referencedProjectIDs = Set(applications.compactMap(\.projectID))
        let referencedCompanyIDs = Set(applications.map(\.companyID))
        batch.projects.removeAll { !referencedProjectIDs.contains($0.id) }
        batch.companies.removeAll { !referencedCompanyIDs.contains($0.id) }
        var stages = customStages
        var importedTags = tags
        var resumes = resumeVersions
        var companyIndices = importedNameIndices(batch.companies, name: \.name)
        var projectIndices: [ImportProjectKey: Int] = [:]
        for (index, project) in batch.projects.enumerated() {
            let key = ImportProjectKey(companyID: project.companyID, name: importedNameKey(project.name))
            if projectIndices[key] == nil { projectIndices[key] = index }
        }
        var stageIndices = importedNameIndices(stages, name: \.name)
        var tagIndices = importedNameIndices(importedTags, name: \.name)
        var resumeIndices = importedNameIndices(resumes, name: \.name)
        var stagesByID = Dictionary(stages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var tagOrderByID = Dictionary(importedTags.enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: { first, _ in first })
        var resumeIDs = Set(resumes.map(\.id))
        let companyByID = Dictionary(batch.companies.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projectByID = Dictionary(batch.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var importedCount = 0
        var skippedDuplicateCount = 0
        var importKeys = Set(applications.compactMap {
            importKey($0, companiesByID: companyByID, projectsByID: projectByID)
        })

        for form in forms {
            let key = importKey(form)
            guard importKeys.insert(key).inserted else {
                skippedDuplicateCount += 1
                continue
            }
            var prepared = form
            if !form.importedCustomStageName.isEmpty {
                let index = ensureImportedRecord(name: form.importedCustomStageName, records: &stages, indices: &stageIndices) {
                    CustomStage(name: $0, colorKey: "indigo", order: $1)
                }
                prepared.customStageID = stages[index].id
                stagesByID[stages[index].id] = stages[index]
            }
            for name in form.importedTagNames {
                let index = ensureImportedRecord(name: name, records: &importedTags, indices: &tagIndices) { name, _ in
                    JobTag(name: name, colorKey: "blue")
                }
                prepared.tagIDs.insert(importedTags[index].id)
                tagOrderByID[importedTags[index].id] = index
            }
            if !form.importedResumeName.isEmpty {
                let index = ensureImportedRecord(name: form.importedResumeName, records: &resumes, indices: &resumeIndices) { name, _ in
                    ResumeVersion(name: name)
                }
                prepared.resumeVersionID = resumes[index].id
                resumeIDs.insert(resumes[index].id)
            }

            let companyIndex = ensureImportedRecord(name: prepared.companyName, records: &batch.companies, indices: &companyIndices) { name, _ in
                Company(name: name, industry: prepared.companyIndustry, nature: prepared.companyNature,
                        website: prepared.companyWebsite, recruitmentURL: prepared.recruitmentURL)
            }
            let companyID = batch.companies[companyIndex].id
            var projectID: UUID?
            let projectName = resolvedProjectName(for: prepared)
            if !projectName.isEmpty {
                let key = ImportProjectKey(companyID: companyID, name: importedNameKey(projectName))
                if let index = projectIndices[key] {
                    projectID = batch.projects[index].id
                } else {
                    let project = RecruitmentProject(companyID: companyID, name: projectName, type: prepared.projectType,
                                                     url: prepared.projectURL, deadline: prepared.projectDeadline)
                    projectIndices[key] = batch.projects.count
                    batch.projects.append(project)
                    projectID = project.id
                }
            }
            let validStageID = prepared.customStageID.flatMap { stagesByID[$0]?.id }
            let validTagIDs = prepared.tagIDs.compactMap { id in tagOrderByID[id].map { (id: id, order: $0) } }
                .sorted { $0.order < $1.order }.map(\.id)
            let validResumeID = prepared.resumeVersionID.flatMap { resumeIDs.contains($0) ? $0 : nil }
            let application = makeApplication(
                companyID: companyID, projectID: projectID, data: prepared,
                customStageID: validStageID, tagIDs: validTagIDs, resumeVersionID: validResumeID
            )
            batch.applications.append(application)
            batch.statusHistory.append(StatusHistory(applicationID: application.id, fromStatus: nil, toStatus: prepared.status,
                                                     toCustomName: validStageID.flatMap { stagesByID[$0]?.name }))
            importedCount += 1
        }

        batch.customStages = stages
        batch.tags = importedTags
        batch.resumeVersions = resumes
        apply(batch)
        guard persist() else {
            throw AppStoreError.persistenceFailed(lastSaveError ?? "导入数据保存失败。")
        }
        return CSVImportResult(importedCount: importedCount, skippedDuplicateCount: skippedDuplicateCount)
    }

    private func upsertApplication(
        id: UUID?,
        data: ApplicationFormData,
        updateSharedMetadata: Bool
    ) -> UUID {
        let normalizedCompanyName = data.companyName.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalApplication = id.flatMap { application(id: $0) }
        let validCustomStageID = data.customStageID.flatMap { customStage(id: $0)?.id }
        let validTagIDs = tags.filter { data.tagIDs.contains($0.id) }.map(\.id)
        let validResumeVersionID = data.resumeVersionID.flatMap { id in
            resumeVersions.contains(where: { $0.id == id }) ? id : nil
        }
        let companyID: UUID
        if let index = companies.firstIndex(where: { $0.name.caseInsensitiveCompare(normalizedCompanyName) == .orderedSame }) {
            let isEditingSelectedCompany = originalApplication?.companyID == companies[index].id ||
                data.selectedCompanyID == companies[index].id
            if updateSharedMetadata, isEditingSelectedCompany {
                var updated = companies[index]
                updated.industry = data.companyIndustry
                updated.nature = data.companyNature
                updated.website = data.companyWebsite
                updated.recruitmentURL = data.recruitmentURL
                if companies[index] != updated { companies[index] = updated }
            }
            companyID = companies[index].id
        } else {
            let company = Company(
                name: normalizedCompanyName,
                industry: data.companyIndustry,
                nature: data.companyNature,
                website: data.companyWebsite,
                recruitmentURL: data.recruitmentURL
            )
            companies.append(company)
            companyID = company.id
        }

        var projectID: UUID?
        let normalizedProjectName = resolvedProjectName(for: data)
        if !normalizedProjectName.isEmpty {
            if let index = projects.firstIndex(where: {
                $0.companyID == companyID && $0.name.caseInsensitiveCompare(normalizedProjectName) == .orderedSame
            }) {
                let isEditingSelectedProject = originalApplication?.projectID == projects[index].id ||
                    data.selectedProjectID == projects[index].id
                if updateSharedMetadata, isEditingSelectedProject {
                    var updated = projects[index]
                    updated.type = data.projectType
                    updated.url = data.projectURL
                    updated.deadline = data.projectDeadline
                    if projects[index] != updated { projects[index] = updated }
                }
                projectID = projects[index].id
            } else {
                let project = RecruitmentProject(
                    companyID: companyID,
                    name: normalizedProjectName,
                    type: data.projectType,
                    url: data.projectURL,
                    deadline: data.projectDeadline
                )
                projects.append(project)
                projectID = project.id
            }
        }

        let now = Date()
        let applicationID: UUID
        if let id, let index = applications.firstIndex(where: { $0.id == id }) {
            let previousStatus = applications[index].status
            let previousCustomStageID = applications[index].customStageID
            let previousCustomName = customStage(id: previousCustomStageID)?.name
            var updated = makeApplication(
                companyID: companyID, projectID: projectID, data: data,
                customStageID: validCustomStageID, tagIDs: validTagIDs, resumeVersionID: validResumeVersionID,
                now: now
            )
            updated.id = id
            updated.createdAt = applications[index].createdAt
            updated.isArchived = applications[index].isArchived
            updated.followUpReminderAt = applications[index].followUpReminderAt
            applications[index] = updated
            applicationID = id
            if previousStatus != data.status || previousCustomStageID != validCustomStageID {
                statusHistory.append(StatusHistory(
                    applicationID: id,
                    fromStatus: previousStatus,
                    toStatus: data.status,
                    fromCustomName: previousCustomName,
                    toCustomName: customStage(id: validCustomStageID)?.name
                ))
            }
        } else {
            let application = makeApplication(
                companyID: companyID, projectID: projectID, data: data,
                customStageID: validCustomStageID, tagIDs: validTagIDs, resumeVersionID: validResumeVersionID,
                now: now
            )
            applications.append(application)
            statusHistory.append(StatusHistory(
                applicationID: application.id,
                fromStatus: nil,
                toStatus: data.status,
                toCustomName: customStage(id: validCustomStageID)?.name
            ))
            applicationID = application.id
        }
        return applicationID
    }

    private func makeApplication(
        companyID: UUID, projectID: UUID?, data: ApplicationFormData,
        customStageID: UUID?, tagIDs: [UUID], resumeVersionID: UUID?, now: Date = Date()
    ) -> JobApplication {
        JobApplication(
            companyID: companyID, projectID: projectID,
            position: data.position.trimmingCharacters(in: .whitespacesAndNewlines),
            category: data.category, department: data.department, location: data.location,
            jdURL: data.jdURL, jdText: data.jdText.nilIfBlank, requirements: data.requirements.nilIfBlank,
            channel: data.channel, referrer: data.referrer, appliedAt: data.appliedAt, status: data.status,
            customStageID: customStageID, tagIDs: tagIDs, resumeVersionID: resumeVersionID,
            priority: data.priority, salary: data.salary, offerSalary: data.offerSalary,
            offerDeadline: data.offerDeadline, notes: data.notes, updatedAt: now
        )
    }

    func updatePriority(applicationID: UUID, to priority: Priority) {
        guard let index = applications.firstIndex(where: { $0.id == applicationID }),
              applications[index].priority != priority else { return }
        var updated = applications[index]
        updated.priority = priority
        updated.updatedAt = Date()
        applications[index] = updated
        _ = persist()
    }

    func updateStatus(applicationID: UUID, to status: ApplicationStatus) {
        guard let index = applications.firstIndex(where: { $0.id == applicationID }) else { return }
        let oldStatus = applications[index].status
        let previousCustomName = customStage(id: applications[index].customStageID)?.name
        guard oldStatus != status || applications[index].customStageID != nil else { return }
        var updated = applications[index]
        updated.status = status
        updated.customStageID = nil
        updated.updatedAt = Date()
        applications[index] = updated
        statusHistory.append(StatusHistory(
            applicationID: applicationID,
            fromStatus: oldStatus,
            toStatus: status,
            fromCustomName: previousCustomName
        ))
        _ = persist()
    }

    func updateCustomStage(applicationID: UUID, customStageID: UUID) {
        guard let index = applications.firstIndex(where: { $0.id == applicationID }),
              let destination = customStage(id: customStageID) else { return }
        let previousStatus = applications[index].status
        let previousCustomName = customStage(id: applications[index].customStageID)?.name
        guard applications[index].customStageID != customStageID else { return }
        var updated = applications[index]
        updated.customStageID = customStageID
        updated.updatedAt = Date()
        applications[index] = updated
        statusHistory.append(StatusHistory(
            applicationID: applicationID,
            fromStatus: previousStatus,
            toStatus: previousStatus,
            fromCustomName: previousCustomName,
            toCustomName: destination.name
        ))
        _ = persist()
    }

    func deleteApplication(id: UUID) {
        guard let item = application(id: id), let company = company(for: item) else { return }
        deletedApplications.insert(DeletedApplication(
            deletedAt: Date(), application: item, company: company, project: project(for: item),
            events: events.filter { $0.applicationID == id },
            todos: todos.filter { $0.applicationID == id },
            history: statusHistory.filter { $0.applicationID == id }
        ), at: 0)
        applications.removeAll { $0.id == id }
        events.removeAll { $0.applicationID == id }
        todos.removeAll { $0.applicationID == id }
        statusHistory.removeAll { $0.applicationID == id }
        removeOrphanedCompaniesAndProjects()
        _ = persist()
    }

    @discardableResult
    func restoreApplication(id: UUID) -> Bool {
        guard let index = deletedApplications.firstIndex(where: { $0.id == id }),
              application(id: id) == nil else { return false }
        let entry = deletedApplications[index]
        var restored = entry.application
        // A company or project may have been recreated while this record was
        // in the trash. Keep the current shared metadata in that case.
        let currentCompany = company(id: entry.company.id) ?? companies.first {
            $0.name.caseInsensitiveCompare(entry.company.name) == .orderedSame
        }
        restored.companyID = currentCompany?.id ?? entry.company.id
        if var project = entry.project {
            if let current = projects.first(where: {
                $0.companyID == restored.companyID &&
                ($0.id == project.id || $0.name.caseInsensitiveCompare(project.name) == .orderedSame)
            }) {
                restored.projectID = current.id
            } else {
                if projects.contains(where: { $0.id == project.id }) { project.id = UUID() }
                project.companyID = restored.companyID
                restored.projectID = project.id
                projects.append(project)
            }
        }
        if currentCompany == nil { companies.append(entry.company) }
        if customStage(id: restored.customStageID) == nil { restored.customStageID = nil }
        if resumeVersion(for: restored) == nil { restored.resumeVersionID = nil }
        if restored.tagIDs != nil { restored.tagIDs = tags(for: restored).map(\.id) }
        applications.append(restored)
        events.append(contentsOf: entry.events)
        todos.append(contentsOf: entry.todos)
        statusHistory.append(contentsOf: entry.history)
        deletedApplications.remove(at: index)
        return persist()
    }

    func permanentlyDeleteApplication(id: UUID) {
        guard let index = deletedApplications.firstIndex(where: { $0.id == id }) else { return }
        deletedApplications.remove(at: index)
        _ = persist()
    }

    func archiveApplication(id: UUID) {
        guard let index = applications.firstIndex(where: { $0.id == id }) else { return }
        var updated = applications[index]
        updated.isArchived.toggle()
        updated.updatedAt = Date()
        applications[index] = updated
        _ = persist()
    }

    func touchApplication(id: UUID, now: Date = Date()) {
        guard let index = applications.firstIndex(where: { $0.id == id }) else { return }
        var updated = applications[index]
        updated.updatedAt = now
        updated.followUpReminderAt = nil
        applications[index] = updated
        _ = persist()
    }

    func postponeApplicationFollowUp(id: UUID, byDays days: Int, now: Date = Date()) {
        guard days > 0,
              let index = applications.firstIndex(where: { $0.id == id }),
              !applications[index].isArchived, isActive(applications[index]),
              let date = Calendar.current.date(byAdding: .day, value: days, to: now) else { return }
        applications[index].followUpReminderAt = date
        _ = persist()
    }

    @discardableResult
    func saveEvent(id: UUID? = nil, applicationID: UUID, data: EventFormData) -> UUID? {
        guard application(id: applicationID) != nil else {
            lastSaveError = "日程未保存：关联的投递记录已不存在，请关闭当前编辑页并重新选择投递。"
            return nil
        }
        let normalizedTitle = data.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEnd = data.endsAt.map { max($0, data.startsAt) }
        let normalizedReminders = Array(Set(data.reminderMinutes.filter {
            (1...AppDataLimits.maximumReminderMinutes).contains($0)
        })).sorted(by: >)
        let eventID: UUID
        if let id, let index = events.firstIndex(where: { $0.id == id }) {
            var updated = events[index]
            updated.applicationID = applicationID
            updated.type = data.type
            updated.title = normalizedTitle
            updated.round = data.type.isInterview ? data.round : nil
            updated.startsAt = data.startsAt
            updated.endsAt = normalizedEnd
            updated.format = data.format
            updated.meetingURL = data.meetingURL
            updated.location = data.location
            updated.interviewer = data.interviewer
            updated.result = data.result
            updated.questions = data.questions
            updated.review = data.review
            updated.notes = data.notes
            updated.reminderMinutes = normalizedReminders
            updated.updatedAt = Date()
            events[index] = updated
            eventID = id
        } else {
            let event = ProcessEvent(
                applicationID: applicationID,
                type: data.type,
                title: normalizedTitle,
                round: data.type.isInterview ? data.round : nil,
                startsAt: data.startsAt,
                endsAt: normalizedEnd,
                format: data.format,
                meetingURL: data.meetingURL,
                location: data.location,
                interviewer: data.interviewer,
                result: data.result,
                questions: data.questions,
                review: data.review,
                notes: data.notes,
                reminderMinutes: normalizedReminders
            )
            events.append(event)
            eventID = event.id
        }
        if data.type.isInterview, data.result.isPending,
           let appIndex = applications.firstIndex(where: { $0.id == applicationID }),
           applications[appIndex].customStageID == nil,
           applications[appIndex].status.isActive,
           applications[appIndex].status.sortOrder < ApplicationStatus.interviewing.sortOrder {
            let old = applications[appIndex].status
            var updated = applications[appIndex]
            updated.status = .interviewing
            updated.updatedAt = Date()
            applications[appIndex] = updated
            statusHistory.append(StatusHistory(applicationID: applicationID, fromStatus: old, toStatus: .interviewing, note: "添加面试安排"))
        }
        guard persist() else { return nil }
        return eventID
    }

    func eventFormData(for event: ProcessEvent) -> EventFormData {
        EventFormData(
            type: event.type,
            title: event.title,
            round: event.round,
            startsAt: event.startsAt,
            endsAt: event.endsAt,
            format: event.format,
            meetingURL: event.meetingURL,
            location: event.location,
            interviewer: event.interviewer,
            result: event.result,
            questions: event.questions,
            review: event.review,
            notes: event.notes,
            reminderMinutes: event.reminderMinutes
        )
    }

    func deleteEvent(id: UUID) {
        events.removeAll { $0.id == id }
        _ = persist()
    }

    @discardableResult
    func saveTodo(id: UUID? = nil, data: TodoFormData) -> UUID {
        let normalizedTitle = data.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let validApplicationID = data.applicationID.flatMap { application(id: $0)?.id }
        let validReminder = data.dueAt == nil ? nil : data.reminderMinutes.flatMap {
            (1...AppDataLimits.maximumReminderMinutes).contains($0) ? $0 : nil
        }
        if let id, let index = todos.firstIndex(where: { $0.id == id }) {
            var updated = todos[index]
            updated.applicationID = validApplicationID
            updated.title = normalizedTitle
            updated.dueAt = data.dueAt
            updated.priority = data.priority
            updated.notes = data.notes
            updated.reminderMinutes = validReminder
            todos[index] = updated
            _ = persist()
            return id
        }
        let todo = TodoItem(
            applicationID: validApplicationID,
            title: normalizedTitle,
            dueAt: data.dueAt,
            priority: data.priority,
            notes: data.notes,
            reminderMinutes: validReminder
        )
        todos.append(todo)
        _ = persist()
        return todo.id
    }

    func todoFormData(for todo: TodoItem) -> TodoFormData {
        TodoFormData(
            applicationID: todo.applicationID,
            title: todo.title,
            dueAt: todo.dueAt,
            priority: todo.priority,
            notes: todo.notes,
            reminderMinutes: todo.reminderMinutes
        )
    }

    func toggleTodo(id: UUID) {
        guard let index = todos.firstIndex(where: { $0.id == id }) else { return }
        var updated = todos[index]
        updated.isCompleted.toggle()
        updated.completedAt = updated.isCompleted ? Date() : nil
        todos[index] = updated
        _ = persist()
    }

    func postponeTodo(id: UUID, byDays days: Int, from now: Date = Date(), calendar: Calendar = .current) {
        guard days > 0, let index = todos.firstIndex(where: { $0.id == id }), !todos[index].isCompleted else { return }
        todos[index].dueAt = calendar.date(byAdding: .day, value: days, to: now) ?? now.addingTimeInterval(Double(days) * 86_400)
        _ = persist()
    }

    func deleteTodo(id: UUID) {
        todos.removeAll { $0.id == id }
        _ = persist()
    }

    func updateSettings(_ newSettings: UserSettings) {
        settings = sanitizedSettings(newSettings)
        _ = persist()
    }

    @discardableResult
    func addCustomStage(
        name: String,
        colorKey: String,
        isTerminal: Bool,
        analysisCategory: ApplicationAnalysisCategory? = nil
    ) -> UUID {
        let id = ensureCustomStage(
            name: name,
            colorKey: colorKey,
            isTerminal: isTerminal,
            analysisCategory: analysisCategory ?? (isTerminal ? .ended : .submitted)
        )
        _ = persist()
        return id
    }

    func updateCustomStageCategory(id: UUID, to category: ApplicationAnalysisCategory) {
        guard let index = customStages.firstIndex(where: { $0.id == id }),
              customStages[index].analysisCategory != category else { return }
        customStages[index].analysisCategory = category
        _ = persist()
    }

    func deleteCustomStage(id: UUID) {
        customStages.removeAll { $0.id == id }
        var updated = applications
        for index in updated.indices where updated[index].customStageID == id {
            updated[index].customStageID = nil
            updated[index].updatedAt = Date()
        }
        applications = updated
        _ = persist()
    }

    @discardableResult
    func addTag(name: String, colorKey: String) -> UUID {
        let id = ensureTag(name: name, colorKey: colorKey)
        _ = persist()
        return id
    }

    func deleteTag(id: UUID) {
        tags.removeAll { $0.id == id }
        var updated = applications
        for index in updated.indices {
            updated[index].tagIDs?.removeAll { $0 == id }
        }
        applications = updated
        _ = persist()
    }

    @discardableResult
    func saveResumeVersion(id: UUID? = nil, data: ResumeFormData) -> UUID {
        if data.isDefault {
            for index in resumeVersions.indices { resumeVersions[index].isDefault = false }
        }
        if let id, let index = resumeVersions.firstIndex(where: { $0.id == id }) {
            resumeVersions[index].name = data.name.trimmingCharacters(in: .whitespacesAndNewlines)
            resumeVersions[index].target = data.target
            resumeVersions[index].filePath = data.filePath
            resumeVersions[index].notes = data.notes
            resumeVersions[index].isDefault = data.isDefault
            resumeVersions[index].updatedAt = Date()
            _ = persist()
            return id
        }
        let resume = ResumeVersion(
            name: data.name.trimmingCharacters(in: .whitespacesAndNewlines),
            target: data.target,
            filePath: data.filePath,
            notes: data.notes,
            isDefault: data.isDefault
        )
        resumeVersions.append(resume)
        _ = persist()
        return resume.id
    }

    func resumeFormData(for resume: ResumeVersion) -> ResumeFormData {
        ResumeFormData(name: resume.name, target: resume.target, filePath: resume.filePath, notes: resume.notes, isDefault: resume.isDefault)
    }

    func deleteResumeVersion(id: UUID) {
        resumeVersions.removeAll { $0.id == id }
        var updated = applications
        for index in updated.indices where updated[index].resumeVersionID == id {
            updated[index].resumeVersionID = nil
        }
        applications = updated
        _ = persist()
    }

    func replace(with snapshot: AppSnapshot) throws {
        let prepared = try BackupService.prepare(snapshot, limits: storageLimits)
        let previousSnapshot = currentSnapshot()
        // Preserve one last recoverable copy of the current state before a
        // valid restore replaces it. Validate its encoded size before creating
        // that copy so a rejected restore does not rotate existing backups.
        apply(prepared)
        guard persist(allowReplacingUnreadableStorage: true, backupBeforeReplacing: previousSnapshot) else {
            throw AppStoreError.persistenceFailed(lastSaveError ?? "恢复后的数据无法保存。")
        }
    }

    func currentSnapshot() -> AppSnapshot {
        AppSnapshot(
            companies: companies,
            projects: projects,
            applications: applications,
            events: events,
            todos: todos,
            statusHistory: statusHistory,
            settings: settings,
            customStages: customStages,
            tags: tags,
            resumeVersions: resumeVersions,
            deletedApplications: deletedApplications.isEmpty ? nil : deletedApplications
        )
    }

    private func load() -> Bool {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return false }
        do {
            let values = try storageURL.resourceValues(forKeys: [.fileSizeKey])
            if let fileSize = values.fileSize {
                try BackupService.validateByteCount(fileSize, limits: storageLimits)
            }
            let data = try Data(contentsOf: storageURL, options: .mappedIfSafe)
            try BackupService.validateByteCount(data.count, limits: storageLimits)
            let decoded = try decoder.decode(AppSnapshot.self, from: data)
            let originalSchemaVersion = decoded.schemaVersion
            let snapshot = try BackupService.prepare(decoded, limits: storageLimits)
            apply(snapshot)
            // A failed migration write must roll back to the data that was just read,
            // rather than the empty snapshot created during initialization.
            lastPersistedSnapshot = currentSnapshot()
            if originalSchemaVersion < AppSnapshot.currentSchemaVersion {
                let migrationBackupURL = storageURL.deletingLastPathComponent()
                    .appendingPathComponent("job-data-v\(originalSchemaVersion)-backup.json")
                if !FileManager.default.fileExists(atPath: migrationBackupURL.path) {
                    try FileManager.default.copyItem(at: storageURL, to: migrationBackupURL)
                }
                guard persist() else { return false }
            } else {
                lastSaveError = nil
            }
            return true
        } catch {
            protectsUnreadableStorage = true
            lastSaveError = "读取本地数据失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    private func persist(
        allowReplacingUnreadableStorage: Bool = false,
        backupBeforeReplacing previousSnapshot: AppSnapshot? = nil
    ) -> Bool {
        let candidate = currentSnapshot()
        guard !protectsUnreadableStorage || allowReplacingUnreadableStorage else {
            if let lastPersistedSnapshot { apply(lastPersistedSnapshot) }
            lastSaveError = "本地数据文件无法读取，为避免覆盖原文件，本次修改未保存。请先恢复一份有效备份。"
            return false
        }
        do {
            try BackupService.validateRecordCounts(candidate, limits: storageLimits)
            let data = try encoder.encode(candidate)
            try BackupService.validateByteCount(data.count, limits: storageLimits)
            if let previousSnapshot {
                createRollingBackup(encodedSnapshot: {
                    try BackupService.encode(previousSnapshot, limits: storageLimits)
                })
            }
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: storageURL, options: .atomic)
            protectsUnreadableStorage = false
            lastPersistedSnapshot = candidate
            lastSaveError = nil
            createRollingBackup(encodedSnapshot: { data })
            return true
        } catch {
            if let lastPersistedSnapshot {
                apply(lastPersistedSnapshot)
            }
            lastSaveError = "保存失败：\(error.localizedDescription)"
            return false
        }
    }

    private func apply(_ snapshot: AppSnapshot) {
        companies = snapshot.companies
        projects = snapshot.projects
        applications = snapshot.applications
        events = snapshot.events
        todos = snapshot.todos
        statusHistory = snapshot.statusHistory
        settings = sanitizedSettings(snapshot.settings)
        customStages = snapshot.customStages ?? []
        tags = snapshot.tags ?? []
        resumeVersions = snapshot.resumeVersions ?? []
        deletedApplications = snapshot.deletedApplications ?? []
    }

    private func sanitizedSettings(_ value: UserSettings) -> UserSettings {
        var result = value
        result.deadlineReminderDays = [1, 3, 7].filter(value.deadlineReminderDays.contains)
        result.staleDays = min(max(result.staleDays, 1), 365)
        result.defaultReminderMinutes = min(
            max(result.defaultReminderMinutes, 0),
            AppDataLimits.maximumReminderMinutes
        )
        if ![0, 5, 15, 30, 60].contains(result.backgroundIdleMinutes) {
            result.backgroundIdleMinutes = 15
        }
        return result
    }

    private func ensureCustomStage(
        name: String,
        colorKey: String,
        isTerminal: Bool,
        analysisCategory: ApplicationAnalysisCategory = .submitted
    ) -> UUID {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = customStages.first(where: {
            $0.name.caseInsensitiveCompare(normalizedName) == .orderedSame
        }) {
            return existing.id
        }
        let stage = CustomStage(
            name: normalizedName,
            colorKey: colorKey,
            order: customStages.count,
            isTerminal: isTerminal,
            analysisCategory: analysisCategory
        )
        customStages.append(stage)
        return stage.id
    }

    private func ensureTag(name: String, colorKey: String) -> UUID {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = tags.first(where: {
            $0.name.caseInsensitiveCompare(normalizedName) == .orderedSame
        }) {
            return existing.id
        }
        let tag = JobTag(name: normalizedName, colorKey: colorKey)
        tags.append(tag)
        return tag.id
    }

    private struct ImportKey: Hashable {
        let company: String
        let project: String
        let position: String
        let appliedAtSecond: Int64?
    }

    private struct ImportProjectKey: Hashable {
        let companyID: UUID
        let name: String
    }

    /// Foundation case folding matches caseInsensitiveCompare, including names
    /// such as “Straße”/“STRASSE” that lowercased() alone cannot unify.
    private func importedNameKey(_ value: String) -> String {
        value.folding(options: .caseInsensitive, locale: nil)
    }

    private func importedNameIndices<T>(_ records: [T], name: KeyPath<T, String>) -> [String: Int] {
        var indices: [String: Int] = [:]
        for (index, record) in records.enumerated() {
            let key = importedNameKey(record[keyPath: name])
            if indices[key] == nil { indices[key] = index }
        }
        return indices
    }

    private func ensureImportedRecord<T>(
        name: String, records: inout [T], indices: inout [String: Int],
        create: (String, Int) -> T
    ) -> Int {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = importedNameKey(normalizedName)
        if let index = indices[key] { return index }
        let index = records.count
        records.append(create(normalizedName, index))
        indices[key] = index
        return index
    }

    private func importKey(_ form: ApplicationFormData) -> ImportKey {
        ImportKey(
            company: normalizedImportText(form.companyName),
            project: normalizedImportText(resolvedProjectName(for: form)),
            position: normalizedImportText(form.position),
            appliedAtSecond: form.appliedAt.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
        )
    }

    /// Saving and duplicate detection must use the same fallback for unnamed projects.
    private func resolvedProjectName(for data: ApplicationFormData) -> String {
        let name = data.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let type = data.projectType.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetails = !type.isEmpty ||
            !data.projectURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            data.projectDeadline != nil
        return hasDetails ? (type.isEmpty ? "未命名项目" : type) : ""
    }

    private func importKey(
        _ application: JobApplication,
        companiesByID: [UUID: Company], projectsByID: [UUID: RecruitmentProject]
    ) -> ImportKey? {
        guard let company = companiesByID[application.companyID] else { return nil }
        return ImportKey(
            company: normalizedImportText(company.name),
            project: normalizedImportText(application.projectID.flatMap { projectsByID[$0]?.name } ?? ""),
            position: normalizedImportText(application.position),
            appliedAtSecond: application.appliedAt.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
        )
    }

    private func removeOrphanedCompaniesAndProjects() {
        let referencedProjectIDs = Set(applications.compactMap(\.projectID))
        if referencedProjectIDs.count < projects.count {
            projects.removeAll { !referencedProjectIDs.contains($0.id) }
        }

        let referencedCompanyIDs = Set(applications.map(\.companyID))
        if referencedCompanyIDs.count < companies.count {
            companies.removeAll { !referencedCompanyIDs.contains($0.id) }
        }
    }

    private func normalizedImportText(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func createRollingBackup(encodedSnapshot: () throws -> Data) {
        do {
            _ = try BackupService.createRollingBackup(
                encodedSnapshot: encodedSnapshot(),
                in: backupDirectoryURL,
                limits: storageLimits
            )
            refreshLocalBackups()
            lastBackupError = nil
        } catch {
            lastBackupError = "自动备份失败：\(error.localizedDescription)"
        }
    }

    private func refreshLocalBackups() {
        localBackups = BackupService.localBackups(in: backupDirectoryURL)
        lastSuccessfulBackupAt = localBackups.first?.createdAt
    }

    private func canonicalCompanyName(_ value: String) -> String {
        let withoutParenthetical = value.replacingOccurrences(
            of: #"[(（][^)）]*[)）]"#,
            with: "",
            options: .regularExpression
        )
        var normalized = canonicalText(withoutParenthetical)
        for suffix in ["股份有限公司", "有限责任公司", "有限公司", "集团", "公司"] {
            if normalized.hasSuffix(suffix), normalized.count > suffix.count {
                normalized.removeLast(suffix.count)
                break
            }
        }
        return normalized
    }

    private func canonicalPositionName(_ value: String) -> String {
        var normalized = canonicalText(value)
        for suffix in ["工程师", "实习生", "管培生", "经理", "专员", "岗位", "职位"] {
            if normalized.hasSuffix(suffix), normalized.count > suffix.count {
                normalized.removeLast(suffix.count)
                break
            }
        }
        normalized = normalized.replacingOccurrences(of: "研发", with: "开发")
        return normalized
    }

    private func canonicalText(_ value: String) -> String {
        value.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private func textSimilarity(_ left: String, _ right: String) -> Double {
        if left == right { return 1 }
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        if left.count == 1 || right.count == 1 { return 0 }
        let leftPairs = Set(zip(left, left.dropFirst()).map { String([$0, $1]) })
        let rightPairs = Set(zip(right, right.dropFirst()).map { String([$0, $1]) })
        guard !leftPairs.isEmpty, !rightPairs.isEmpty else { return 0 }
        return Double(leftPairs.intersection(rightPairs).count * 2) /
            Double(leftPairs.count + rightPairs.count)
    }

    private func fillIfEmpty(_ destination: inout String, from source: String) {
        if destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            destination = source
        }
    }

    private func mergedText(existing: String, incoming: String, sectionName: String) -> String {
        let old = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return existing }
        guard !old.isEmpty else { return incoming }
        guard old != new, !old.contains(new) else { return existing }
        guard !new.contains(old) else { return incoming }
        return "\(old)\n\n--- \(sectionName) ---\n\(new)"
    }

    private func seedSampleData() {
        let calendar = Calendar.current
        let now = Date()
        // These fictional records demonstrate the workflow without referencing live vacancies.
        let technology = Company(name: "示例科技", industry: "互联网", nature: "民企")
        let interactive = Company(name: "示例互动", industry: "互联网", nature: "民企")
        let bank = Company(name: "示例银行", industry: "金融", nature: "国企")
        companies = [technology, interactive, bank]

        let autumn = RecruitmentProject(companyID: technology.id, name: "校园招聘（演示）", deadline: calendar.date(byAdding: .day, value: 25, to: now))
        let early = RecruitmentProject(companyID: interactive.id, name: "提前批（演示）", type: "提前批", deadline: calendar.date(byAdding: .day, value: 12, to: now))
        let bankAutumn = RecruitmentProject(companyID: bank.id, name: "科技岗招聘（演示）", deadline: calendar.date(byAdding: .day, value: 40, to: now))
        projects = [autumn, early, bankAutumn]

        let first = JobApplication(companyID: technology.id, projectID: autumn.id, position: "后端开发工程师", category: "研发", department: "技术研发", location: "上海", channel: "官网", appliedAt: calendar.date(byAdding: .day, value: -6, to: now), status: .interviewing, priority: .high, notes: "演示记录：准备系统设计、数据库与项目经历。", updatedAt: now)
        let second = JobApplication(companyID: interactive.id, projectID: early.id, position: "产品经理", category: "产品", department: "产品研发", location: "深圳", channel: "官网", appliedAt: calendar.date(byAdding: .day, value: -3, to: now), status: .screening, priority: .high, notes: "演示记录：跟进简历筛选进度。", updatedAt: calendar.date(byAdding: .day, value: -2, to: now) ?? now)
        let third = JobApplication(companyID: bank.id, projectID: bankAutumn.id, position: "金融科技管培生", category: "管培生", location: "北京", channel: "官网", status: .toApply, priority: .medium, notes: "演示记录：根据岗位要求调整简历。", updatedAt: now)
        applications = [first, second, third]

        let interviewDate = calendar.date(byAdding: .day, value: 2, to: now) ?? now
        events = [
            ProcessEvent(applicationID: first.id, type: .interview, title: "一面 · 技术面", round: 1, startsAt: interviewDate, endsAt: calendar.date(byAdding: .minute, value: 60, to: interviewDate), format: .online, meetingURL: "https://meeting.example.com/demo", interviewer: "业务技术面试官")
        ]
        todos = [
            TodoItem(applicationID: first.id, title: "准备一面项目介绍与系统设计", dueAt: calendar.date(byAdding: .day, value: 1, to: now), priority: .high),
            TodoItem(applicationID: third.id, title: "完成金融科技岗定制简历", dueAt: calendar.date(byAdding: .day, value: 3, to: now), priority: .medium),
            TodoItem(title: "整理本周投递复盘", dueAt: calendar.date(byAdding: .day, value: 5, to: now), priority: .low)
        ]
        statusHistory = [
            StatusHistory(applicationID: first.id, fromStatus: nil, toStatus: .applied, changedAt: calendar.date(byAdding: .day, value: -6, to: now) ?? now),
            StatusHistory(applicationID: first.id, fromStatus: .applied, toStatus: .interviewing, changedAt: now),
            StatusHistory(applicationID: second.id, fromStatus: nil, toStatus: .screening, changedAt: calendar.date(byAdding: .day, value: -3, to: now) ?? now),
            StatusHistory(applicationID: third.id, fromStatus: nil, toStatus: .toApply, changedAt: now)
        ]
    }

    private func seedV2Defaults() {
        if tags.isEmpty {
            tags = [
                JobTag(name: "重点关注", colorKey: "orange"),
                JobTag(name: "需要跟进", colorKey: "red"),
                JobTag(name: "准备中", colorKey: "blue")
            ]
        }
        if resumeVersions.isEmpty {
            resumeVersions = [ResumeVersion(name: "通用简历", target: "通用", isDefault: true)]
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}

extension TodoItem {
    static func dueSooner(_ lhs: TodoItem, _ rhs: TodoItem) -> Bool {
        if lhs.dueAt != rhs.dueAt { return (lhs.dueAt ?? .distantFuture) < (rhs.dueAt ?? .distantFuture) }
        return lhs.priority.sortValue > rhs.priority.sortValue
    }
}
