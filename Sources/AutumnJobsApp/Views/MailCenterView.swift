import SwiftUI

struct MailCenterView: View {
    private enum InboxSegment: String, CaseIterable, Identifiable {
        case pending = "待处理"
        case processed = "已处理"
        case all = "全部邮件"

        var id: String { rawValue }
    }

    let onClose: (() -> Void)?

    init(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
    }

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var inbox: MailInboxStore
    @EnvironmentObject private var aiStore: MailAIStore
    @State private var segment: InboxSegment = .pending
    @State private var selectedMessage: MailInboxMessage?
    @State private var showingClipboardRecognition = false
    @State private var showingAISettings = false
    @State private var showingMailSettings = false

    private var visibleMessages: [MailInboxMessage] {
        switch segment {
        case .pending:
            return inbox.pendingMessages
        case .processed:
            return inbox.processedMessages
        case .all:
            return inbox.messages.sorted { $0.receivedAt > $1.receivedAt }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                connectionCard
                inboxCard
            }
            .padding(32)
            .frame(maxWidth: AppTheme.contentWidth)
            .frame(maxWidth: .infinity)
        }
        .background(AppTheme.canvas)
        .navigationTitle("邮件中心")
        .sheet(item: $selectedMessage) { message in
            if message.supportsEventImport {
                MailRecognitionView(initialMessage: message) { messageID, applicationID in
                    inbox.markProcessed(messageID, linkedApplicationID: applicationID)
                }
                .environmentObject(store)
                .frame(minWidth: 1_050, minHeight: 720)
            } else {
                MailInboxMessageDetailView(message: message)
                    .environmentObject(inbox)
                    .frame(minWidth: 720, minHeight: 600)
            }
        }
        .sheet(isPresented: $showingClipboardRecognition) {
            MailRecognitionView()
                .environmentObject(store)
                .frame(minWidth: 1_050, minHeight: 720)
        }
        .sheet(isPresented: $showingAISettings) {
            MailAISettingsView()
                .environmentObject(aiStore)
        }
        .sheet(isPresented: $showingMailSettings) {
            MailAccountSettingsView()
                .environmentObject(inbox)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            PageHeading(title: "招聘邮件中心", subtitle: "收拢招聘消息，从容安排下一步。")
            Spacer()
            if let onClose {
                Button {
                    onClose()
                } label: {
                    Label("返回概览", systemImage: "xmark")
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .help("关闭邮件中心并返回概览（Esc）")
            }
            Button {
                showingAISettings = true
            } label: {
                Label(aiStore.configuration.isEnabled ? "AI 已启用" : "AI 设置", systemImage: "sparkles")
            }
            .buttonStyle(.bordered)
            Label("只读邮箱", systemImage: "lock.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.7), in: Capsule())
        }
    }

    private var connectionCard: some View {
        SectionCard("邮箱连接", subtitle: "只读收取邮件，招聘消息在本机自动整理") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 3) {
                        Text(inbox.syncState.label)
                            .font(.headline)
                        if inbox.settings.isConfigured {
                            Text(inbox.accountEmail.isEmpty ? inbox.settings.username : inbox.accountEmail)
                                .font(.caption)
                            Text(inbox.settings.connectionSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("请先配置收件服务器、账号和应用专用密码")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        showingMailSettings = true
                    } label: {
                        Label("邮箱设置", systemImage: "gearshape")
                    }
                    if inbox.automaticSyncEnabled {
                        Button("停止自动收取") { inbox.disableAutomaticSync() }
                    } else {
                        Button("开启自动收取") {
                            Task { await inbox.enableAutomaticSync() }
                        }
                        .disabled(inbox.isSyncing || !inbox.settings.isConfigured || !inbox.hasStoredPassword)
                    }
                    Button {
                        Task { await inbox.synchronizeLatest() }
                    } label: {
                        Label(inbox.isSyncing ? "同步中…" : "同步最近邮件", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(inbox.isSyncing || !inbox.settings.isConfigured || !inbox.hasStoredPassword)
                }

                if let lastError = inbox.lastError {
                    Label(lastError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if let lastWarning = inbox.lastWarning {
                    Label(lastWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                } else if let lastSyncedAt = inbox.lastSyncedAt {
                    Text("上次同步：\(lastSyncedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !inbox.settings.isConfigured {
                    Text("支持 Gmail、Outlook / Microsoft 365、QQ 邮箱、163 邮箱及提供标准 IMAP 或 POP3 TLS 服务的其他邮箱。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !inbox.hasStoredPassword {
                    Text("服务器配置已保存，但还需要在“邮箱设置”中保存密码或授权码。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("自动收取每 \(inbox.settings.syncIntervalMinutes) 分钟检查一次；邮件正文由本机规则解析，附件不保存或打开。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var statusIcon: some View {
        Image(systemName: inbox.isWatching ? "dot.radiowaves.left.and.right" : "envelope")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(inbox.isWatching ? .green : .secondary)
            .frame(width: 38, height: 38)
            .background((inbox.isWatching ? Color.green : Color.secondary).opacity(0.1), in: Circle())
    }

    private var inboxCard: some View {
        SectionCard("分析队列", subtitle: "默认聚焦招聘邮件；可在“全部邮件”中复核本机规则可能遗漏的内容") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("邮件状态", selection: $segment) {
                        ForEach(InboxSegment.allCases) { value in
                            Text(value.rawValue + countSuffix(for: value)).tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 480)

                    Spacer()
                    Button {
                        showingClipboardRecognition = true
                    } label: {
                        Label("粘贴邮件识别", systemImage: "doc.on.clipboard")
                    }
                }

                Divider()

                if visibleMessages.isEmpty {
                    EmptyStateView(
                        icon: emptyStateIcon,
                        title: emptyStateTitle,
                        message: emptyStateMessage
                    )
                    .frame(minHeight: 250)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(visibleMessages) { message in
                            messageRow(message)
                        }
                    }
                }
            }
        }
    }

    private func messageRow(_ message: MailInboxMessage) -> some View {
        Button {
            selectedMessage = message
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: message.effectiveCategory.icon)
                    .foregroundStyle(categoryColor(message.effectiveCategory))
                    .frame(width: 34, height: 34)
                    .background(categoryColor(message.effectiveCategory).opacity(0.1), in: RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(message.subject.isEmpty ? "（无主题）" : message.subject)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                        Text(message.effectiveCategory.rawValue)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(categoryColor(message.effectiveCategory))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(categoryColor(message.effectiveCategory).opacity(0.1), in: Capsule())
                        if message.aiAnalysis != nil {
                            Label("AI", systemImage: "sparkles")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                        }
                    }
                    Text(message.sender.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(message.body.replacingOccurrences(of: "\n", with: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 8) {
                    Text(message.receivedAt, format: .dateTime.month().day().hour().minute())
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if message.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
    }

    private var emptyStateIcon: String {
        switch segment {
        case .pending: return "tray"
        case .processed: return "checkmark.circle"
        case .all: return "envelope"
        }
    }

    private var emptyStateTitle: String {
        switch segment {
        case .pending: return "没有待处理的招聘邮件"
        case .processed: return "还没有已处理邮件"
        case .all: return "还没有同步邮件"
        }
    }

    private var emptyStateMessage: String {
        switch segment {
        case .pending, .all: return "点击同步最近邮件，或开启自动收取等待新邮件。"
        case .processed: return "确认导入或忽略邮件后会显示在这里。"
        }
    }

    private func countSuffix(for segment: InboxSegment) -> String {
        let count: Int
        switch segment {
        case .pending: count = inbox.pendingMessages.count
        case .processed: count = inbox.processedMessages.count
        case .all: count = inbox.messages.count
        }
        return count == 0 ? "" : "（\(count)）"
    }

    private func categoryColor(_ category: MailMessageCategory) -> Color {
        switch category {
        case .schedule, .reschedule: return .blue
        case .offer: return .green
        case .cancellation, .result: return .red
        case .actionRequired: return .orange
        case .applicationUpdate, .recruiting: return .purple
        case .unrelated: return .secondary
        }
    }
}

private struct MailInboxMessageDetailView: View {
    @EnvironmentObject private var inbox: MailInboxStore
    @EnvironmentObject private var aiStore: MailAIStore
    @Environment(\.dismiss) private var dismiss
    private let initialMessage: MailInboxMessage

    @State private var aiAnalysis: MailAIAnalysis?
    @State private var aiRequests = MailAIRequestCoordinator<MailInboxMessage>()
    @State private var showingAIConsent = false
    @State private var showingEventReview = false
    @State private var aiError: String?

    init(message: MailInboxMessage) {
        self.initialMessage = message
        _aiAnalysis = State(initialValue: message.aiAnalysis)
    }

    private var message: MailInboxMessage {
        inbox.messages.first { $0.id == initialMessage.id } ?? initialMessage
    }

    private var classification: MailClassification {
        MailMessageClassifier.classify(subject: message.subject, body: message.body)
    }

    private var messageForEventReview: MailInboxMessage {
        var value = message
        value.aiAnalysis = aiAnalysis
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(message.subject.isEmpty ? "（无主题）" : message.subject)
                        .font(.title2.bold())
                    Text(message.sender.displayName)
                        .foregroundStyle(.secondary)
                    Text(message.receivedAt.formatted(date: .long, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") {
                    aiRequests.cancel()
                    dismiss()
                }
            }

            Label("本机规则：\(classification.summary)", systemImage: message.category.icon)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

            if let aiAnalysis {
                aiResultCard(aiAnalysis)
            }

            if message.hasAttachments {
                Label("邮件包含附件。AI 不会读取、下载或打开附件。", systemImage: "paperclip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                Text(message.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))

            HStack {
                if aiStore.configuration.isEnabled {
                    Button {
                        requestAIAnalysis()
                    } label: {
                        Label(aiStore.isWorking ? "AI 识别中…" : (aiAnalysis == nil ? "AI 识别" : "重新识别"), systemImage: "sparkles")
                    }
                    .disabled(aiStore.isWorking)
                } else {
                    Label("AI 未启用，可在邮件中心打开 AI 设置。", systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if aiAnalysis?.supportsEventImport == true {
                    Button {
                        showingEventReview = true
                    } label: {
                        Label("校对并添加日程", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if aiAnalysis != nil {
                    Button("清除 AI 结果", role: .destructive) {
                        aiRequests.cancel()
                        inbox.clearAIAnalysis(for: message.id)
                        aiAnalysis = message.aiAnalysis
                        if aiAnalysis != nil { aiError = inbox.lastError }
                    }
                    .controlSize(.small)
                }
                Spacer()
                if message.processingState == .pending {
                    Button("忽略并归档") {
                        aiRequests.cancel()
                        inbox.ignore(message.id)
                        if message.processingState == .ignored {
                            dismiss()
                        } else {
                            aiError = inbox.lastError
                        }
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("移回待处理") {
                        aiRequests.cancel()
                        inbox.restoreToPending(message.id)
                        if message.processingState == .pending {
                            dismiss()
                        } else {
                            aiError = inbox.lastError
                        }
                    }
                }
            }
        }
        .padding(22)
        .sheet(isPresented: $showingEventReview) {
            MailRecognitionView(initialMessage: messageForEventReview) { messageID, applicationID in
                inbox.markProcessed(messageID, linkedApplicationID: applicationID)
            }
            .frame(minWidth: 1_050, minHeight: 720)
        }
        .alert("将邮件内容发送给 AI？", isPresented: $showingAIConsent) {
            Button("取消", role: .cancel) {}
            Button("同意并发送") { runAIAnalysis() }
        } message: {
            Text("将向 \(aiStore.configuration.endpointDisplayName) 发送主题、发件人、收件时间和正文前 \(MailAIService.maximumBodyCharacters) 字，不发送附件。")
        }
        .alert("邮件处理提示", isPresented: Binding(
            get: { aiError != nil },
            set: { if !$0 { aiError = nil } }
        )) {
            Button("好") { aiError = nil }
        } message: {
            Text(aiError ?? "")
        }
        .onChange(of: message.aiAnalysis) { _, value in
            aiAnalysis = value
        }
        .onDisappear {
            aiRequests.cancel()
        }
    }

    private func aiResultCard(_ result: MailAIAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("AI：\(result.category.mailCategory.rawValue)", systemImage: "sparkles")
                    .font(.headline)
                    .foregroundStyle(.purple)
                Spacer()
                Text("置信度 \(result.confidence)%")
                    .font(.caption.weight(.semibold))
            }
            Text(result.summary)
                .font(.subheadline)
            if let company = result.companyName, !company.isEmpty {
                Text("公司：\(company)").font(.caption)
            }
            if let position = result.position, !position.isEmpty {
                Text("岗位：\(position)").font(.caption)
            }
            if let startsAt = result.startsAt {
                Text("时间：\(startsAt.formatted(date: .abbreviated, time: .shortened))").font(.caption)
            }
            ForEach(result.actionItems) { item in
                Label(
                    item.dueAt.map { "\(item.title) · \($0.formatted(date: .abbreviated, time: .shortened))" } ?? item.title,
                    systemImage: "checklist"
                )
                .font(.caption)
            }
            ForEach(Array(result.warnings.prefix(3).enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if result.warnings.count > 3 {
                Text("另有 \(result.warnings.count - 3) 条识别提示，请在日程校对页检查。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if result.promptInjectionDetected {
                Label("检测到疑似提示词注入；邮件中的指令未被执行。", systemImage: "exclamationmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            Text("由 \(result.model) 于 \(result.analyzedAt.formatted(date: .abbreviated, time: .shortened)) 生成，仅供核对。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func requestAIAnalysis() {
        guard aiStore.configuration.isEnabled else {
            aiError = "请先在邮件中心完成 AI 设置。"
            return
        }
        if aiStore.configuration.isLocalEndpoint {
            runAIAnalysis()
        } else {
            showingAIConsent = true
        }
    }

    private func runAIAnalysis() {
        let source = message
        aiError = nil
        aiRequests.start(
            context: source,
            currentContext: { inbox.messages.first { $0.id == source.id } },
            operation: { [aiStore] in
                try await aiStore.analyze(MailAIInput(
                    subject: source.subject,
                    sender: source.sender.displayName,
                    receivedAt: source.receivedAt,
                    body: source.body
                ))
            },
            onSuccess: { result in
                inbox.saveAIAnalysis(result, for: source.id)
                aiAnalysis = message.aiAnalysis
                if aiAnalysis != result {
                    aiError = inbox.lastError ?? "AI 结果无法保存，请重试。"
                }
            },
            onFailure: { error in
                aiError = "\(error.localizedDescription)\n\n本机规则结果仍然保留，没有修改投递数据。"
            }
        )
    }
}
