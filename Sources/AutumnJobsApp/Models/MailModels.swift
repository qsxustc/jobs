import Foundation

enum MailMessageCategory: String, Codable, CaseIterable, Identifiable {
    case schedule = "面试/笔试日程"
    case reschedule = "日程改期"
    case cancellation = "日程取消"
    case offer = "Offer 通知"
    case result = "流程结果"
    case applicationUpdate = "投递进展"
    case actionRequired = "需要处理"
    case recruiting = "其他招聘邮件"
    case unrelated = "非招聘邮件"

    var id: String { rawValue }

    var isRecruitingRelated: Bool { self != .unrelated }

    var supportsEventImport: Bool {
        self == .schedule
    }

    var icon: String {
        switch self {
        case .schedule: return "calendar.badge.plus"
        case .reschedule: return "calendar.badge.clock"
        case .cancellation: return "calendar.badge.minus"
        case .offer: return "checkmark.seal"
        case .result: return "flag.checkered"
        case .applicationUpdate: return "arrow.triangle.2.circlepath"
        case .actionRequired: return "exclamationmark.circle"
        case .recruiting: return "briefcase"
        case .unrelated: return "envelope"
        }
    }
}

enum MailProcessingState: String, Codable, CaseIterable, Identifiable {
    case pending = "待处理"
    case processed = "已应用"
    case ignored = "已忽略"

    var id: String { rawValue }
}

struct MailSender: Codable, Hashable {
    var name: String
    var email: String

    var displayName: String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return trimmedEmail.isEmpty ? "未知发件人" : trimmedEmail }
        if trimmedEmail.isEmpty { return trimmedName }
        return "\(trimmedName) <\(trimmedEmail)>"
    }
}

struct MailInboxMessage: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var provider: String = "generic-mail"
    var providerMessageID: String
    var rfcMessageID: String
    var subject: String
    var sender: MailSender
    var receivedAt: Date
    var body: String
    var bodyFormat: String
    var hasAttachments: Bool
    var category: MailMessageCategory
    var confidence: Int
    var processingState: MailProcessingState
    var linkedApplicationID: UUID?
    var importedAt: Date
    var processedAt: Date?
    var aiAnalysis: MailAIAnalysis? = nil

    /// A saved AI review can correct the local classifier without destroying
    /// its original result. Clearing the review restores the local category.
    var effectiveCategory: MailMessageCategory {
        aiAnalysis?.category.mailCategory ?? category
    }

    var supportsEventImport: Bool { effectiveCategory.supportsEventImport }

    var analysisText: String {
        var lines: [String] = []
        if !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("主题：\(subject)")
        }
        lines.append("发件人：\(sender.displayName)")
        lines.append("")
        lines.append(body)
        return lines.joined(separator: "\n")
    }
}

enum MailReceivingProtocol: String, Codable, CaseIterable, Identifiable {
    case imap
    case pop3

    var id: String { rawValue }
    var displayName: String { rawValue.uppercased() }
    var defaultPort: Int { self == .imap ? 993 : 995 }
}

struct MailInboxSettings: Codable, Hashable {
    var receivingProtocol: MailReceivingProtocol
    var host: String
    var port: Int
    var username: String
    var automaticSyncEnabled: Bool
    var latestSyncLimit: Int
    var syncIntervalMinutes: Int

    init(
        receivingProtocol: MailReceivingProtocol = .imap,
        host: String = "",
        port: Int = MailReceivingProtocol.imap.defaultPort,
        username: String = "",
        automaticSyncEnabled: Bool = false,
        latestSyncLimit: Int = 20,
        syncIntervalMinutes: Int = 5
    ) {
        self.receivingProtocol = receivingProtocol
        self.host = host
        self.port = port
        self.username = username
        self.automaticSyncEnabled = automaticSyncEnabled
        self.latestSyncLimit = latestSyncLimit
        self.syncIntervalMinutes = syncIntervalMinutes
    }

    var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (1...65_535).contains(port)
    }

    var connectionSummary: String {
        guard isConfigured else { return "尚未配置邮箱服务器" }
        return "\(receivingProtocol.displayName) · \(host):\(port)"
    }

    private enum CodingKeys: String, CodingKey {
        case receivingProtocol, host, port, username
        case automaticSyncEnabled, latestSyncLimit, syncIntervalMinutes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        receivingProtocol = try values.decodeIfPresent(MailReceivingProtocol.self, forKey: .receivingProtocol) ?? .imap
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try values.decodeIfPresent(Int.self, forKey: .port) ?? receivingProtocol.defaultPort
        username = try values.decodeIfPresent(String.self, forKey: .username) ?? ""
        automaticSyncEnabled = try values.decodeIfPresent(Bool.self, forKey: .automaticSyncEnabled) ?? false
        latestSyncLimit = try values.decodeIfPresent(Int.self, forKey: .latestSyncLimit) ?? 20
        syncIntervalMinutes = try values.decodeIfPresent(Int.self, forKey: .syncIntervalMinutes) ?? 5
    }
}

struct MailInboxSnapshot: Codable {
    static let currentSchemaVersion = 3

    var schemaVersion = Self.currentSchemaVersion
    var messages: [MailInboxMessage]
    var settings: MailInboxSettings
}

struct MailClassification: Equatable {
    let category: MailMessageCategory
    let confidence: Int
    let summary: String
}

enum MailMessageClassifier {
    static func classify(subject: String, body: String) -> MailClassification {
        let text = "\(subject)\n\(body)".lowercased()
        let notice = MailNoticeParser.analyze("主题：\(subject)\n\(body)")

        if containsAny(["取消面试", "面试取消", "取消本次", "取消原定", "日程取消", "考试取消"], in: text) {
            return MailClassification(category: .cancellation, confidence: 90, summary: "邮件可能取消了已有招聘日程，请人工核对。")
        }
        if containsAny(["面试改期", "时间调整", "时间变更", "重新安排", "改约", "变更面试"], in: text) {
            return MailClassification(category: .reschedule, confidence: 88, summary: "邮件可能调整了已有招聘日程，请核对新旧时间。")
        }
        if containsAny(["offer", "录用通知", "录取通知", "薪资方案", "入职邀请", "签约通知"], in: text) {
            return MailClassification(category: .offer, confidence: 88, summary: "识别为 Offer 或录用相关邮件。")
        }
        if containsAny(["未通过", "遗憾通知", "流程终止", "不再推进", "淘汰", "面试结果"], in: text) {
            return MailClassification(category: .result, confidence: 86, summary: "识别为招聘流程结果，请确认后再更新投递状态。")
        }
        if notice.isLikelyNotice {
            return MailClassification(
                category: .schedule,
                confidence: max(55, notice.confidence),
                summary: "识别到新的\(notice.type.rawValue)日程，可校对后写入投递流程。"
            )
        }
        if containsAny(["投递成功", "申请已收到", "简历已收到", "进入下一轮", "简历筛选", "招聘进展"], in: text) {
            return MailClassification(category: .applicationUpdate, confidence: 78, summary: "识别为投递进展邮件。")
        }
        if containsAny(["请于", "请在", "截止", "补充材料", "上传材料", "确认参加", "确认是否参加"], in: text),
           containsAny(recruitingTerms, in: text) {
            return MailClassification(category: .actionRequired, confidence: 72, summary: "邮件可能包含需要完成的招聘事项或截止时间。")
        }
        if containsAny(recruitingTerms, in: text) {
            return MailClassification(category: .recruiting, confidence: 58, summary: "邮件可能与招聘流程有关，但暂未识别出可自动写入的事项。")
        }
        return MailClassification(category: .unrelated, confidence: 20, summary: "未识别到明确的招聘流程信息。")
    }

    private static let recruitingTerms = [
        "招聘", "应聘", "候选人", "岗位", "职位", "简历", "面试", "笔试", "测评", "校招", "秋招", "春招", "hr"
    ]

    private static func containsAny(_ values: [String], in text: String) -> Bool {
        values.contains { text.localizedCaseInsensitiveContains($0) }
    }
}
