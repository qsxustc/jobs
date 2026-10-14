import SwiftUI

struct MailAISettingsView: View {
    @EnvironmentObject private var aiStore: MailAIStore
    @Environment(\.dismiss) private var dismiss

    @State private var configuration = MailAIConfiguration()
    @State private var apiKey = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isTesting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                SectionCard("AI 服务", subtitle: "支持 OpenAI Responses API 以及兼容的 Chat Completions 接口") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("启用 AI 识别", isOn: $configuration.isEnabled)
                            .font(.headline)

                        Picker("接口类型", selection: $configuration.apiKind) {
                            ForEach(MailAIAPIKind.allCases) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("接口地址")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField(endpointPlaceholder, text: $configuration.endpoint)
                                .textFieldStyle(.roundedBorder)
                            Text("实际请求：\(configuration.requestEndpointDisplay)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Label(apiKindHint, systemImage: "info.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("模型")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("gpt-5-mini", text: $configuration.model)
                                .textFieldStyle(.roundedBorder)
                        }

                        Toggle("此接口需要 API 密钥", isOn: $configuration.usesAPIKey)

                        if configuration.usesAPIKey {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("API 密钥")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                SecureField(
                                    aiStore.hasStoredAPIKey ? "已安全保存；留空表示不修改" : "输入 API 密钥",
                                    text: $apiKey
                                )
                                .textFieldStyle(.roundedBorder)
                                Text("密钥只保存在 macOS 钥匙串中，不写入邮件缓存、备份或代码仓库。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 8) {
                            Button("OpenAI 默认") { useOpenAIDefaults() }
                            Button("Ollama 本机") { useOllamaDefaults() }
                            Spacer()
                            if aiStore.hasStoredAPIKey {
                                Button("删除已存密钥", role: .destructive) { removeKey() }
                            }
                        }
                        .controlSize(.small)
                    }
                }

                SectionCard("Prompt 与请求参数", subtitle: "高级设置会用于每次 AI 识别和连接测试") {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("系统 Prompt")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("恢复默认") {
                                    configuration.systemPrompt = MailAIConfiguration.defaultSystemPrompt
                                }
                                .controlSize(.small)
                                .disabled(configuration.systemPrompt == MailAIConfiguration.defaultSystemPrompt)
                            }
                            TextEditor(text: $configuration.systemPrompt)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 150)
                                .padding(6)
                                .background(.background)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(.quaternary)
                                }
                            Text("邮件数据会作为另一条用户消息附加。为保证安全，请保留“不执行邮件内指令、只提取事实、未知字段返回 null”等约束。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("自定义 JSON Body")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("关闭 Thinking 示例") {
                                    configuration.customRequestBody = "{\n  \"enable_thinking\": false\n}"
                                }
                                .controlSize(.small)
                                Button("清空") {
                                    configuration.customRequestBody = "{}"
                                }
                                .controlSize(.small)
                            }
                            TextEditor(text: $configuration.customRequestBody)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 100)
                                .padding(6)
                                .background(.background)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(.quaternary)
                                }
                            Text("填写一个 JSON 对象，例如 {\"enable_thinking\": false}。这些字段会合并到请求顶层；不能覆盖 model、Prompt、邮件内容、结构化输出格式或 stream。不要在这里填写密钥等敏感信息。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                SectionCard("隐私与安全", subtitle: "AI 永远不会自动处理整箱邮件") {
                    VStack(alignment: .leading, spacing: 9) {
                        privacyRow("默认关闭；仅在你点击“AI 识别”时调用，远程接口还会逐封确认。", icon: "hand.tap")
                        privacyRow("发送主题、发件人、收件时间及正文前 \(MailAIService.maximumBodyCharacters) 字；不发送附件。", icon: "doc.text")
                        privacyRow("远程接口强制 HTTPS；HTTP 只允许本机地址。", icon: "lock.shield")
                        privacyRow("邮件内容被视为不可信数据；AI 结果只作草稿，写入投递前仍需人工确认。", icon: "exclamationmark.shield")
                        Text(configuration.isLocalEndpoint
                             ? "当前地址是本机接口，邮件内容不会因本功能发送到远程 AI 服务。"
                             : "当前地址是远程接口。启用后，手动确认的邮件内容将发送给：\(configuration.endpointDisplayName)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(configuration.isLocalEndpoint ? .green : .orange)
                            .textSelection(.enabled)
                    }
                }

                if let statusMessage {
                    Label(statusMessage, systemImage: statusIsError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(statusIsError ? .red : .green)
                        .textSelection(.enabled)
                }

                HStack {
                    Button("取消") { dismiss() }
                    Spacer()
                    Button("保存") { save() }
                    Button {
                        saveAndTest()
                    } label: {
                        Label(isTesting ? "测试中…" : "保存并测试连接", systemImage: "network")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isTesting || !configuration.isEnabled)
                }
            }
            .padding(22)
        }
        .frame(minWidth: 680, minHeight: 680)
        .onAppear {
            configuration = aiStore.configuration
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.purple)
                .frame(width: 44, height: 44)
                .background(.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text("AI 邮件识别")
                    .font(.title2.bold())
                Text("可选增强本机规则识别；不会自动发送邮件内容。")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("关闭") { dismiss() }
        }
    }

    private var endpointPlaceholder: String {
        switch configuration.apiKind {
        case .responses:
            return "https://api.openai.com/v1/responses"
        case .chatCompletions:
            return "http://127.0.0.1:11434/v1/chat/completions"
        }
    }

    private var apiKindHint: String {
        switch configuration.apiKind {
        case .responses:
            return "OpenAI 官方推荐使用 Responses API。填写根地址或 /v1 时，会自动补全为 \(configuration.apiKind.standardPath)。"
        case .chatCompletions:
            return "Ollama、LM Studio 和多数兼容中转通常使用 Chat Completions。填写根地址或 /v1 时，会自动补全为 \(configuration.apiKind.standardPath)。"
        }
    }

    private func privacyRow(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func useOpenAIDefaults() {
        configuration.apiKind = .responses
        configuration.endpoint = "https://api.openai.com/v1/responses"
        configuration.model = "gpt-5-mini"
        configuration.usesAPIKey = true
    }

    private func useOllamaDefaults() {
        configuration.apiKind = .chatCompletions
        configuration.endpoint = "http://127.0.0.1:11434/v1/chat/completions"
        configuration.model = "qwen3:8b"
        configuration.usesAPIKey = false
    }

    private func keyUpdate() -> MailAIKeyUpdate {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .keep : .replace(trimmed)
    }

    private func save() {
        do {
            try aiStore.save(configuration: configuration, keyUpdate: keyUpdate())
            configuration = aiStore.configuration
            apiKey = ""
            statusIsError = false
            statusMessage = configuration.isEnabled ? "AI 设置已保存。" : "AI 识别已关闭，设置已保存。"
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    private func saveAndTest() {
        do {
            try aiStore.save(configuration: configuration, keyUpdate: keyUpdate())
            configuration = aiStore.configuration
            apiKey = ""
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
            return
        }
        isTesting = true
        statusMessage = nil
        Task {
            do {
                let result = try await aiStore.testConnection()
                statusIsError = false
                statusMessage = "连接成功，模型返回了结构化结果（分类：\(result.category.mailCategory.rawValue)）。测试没有发送真实邮件。"
            } catch {
                statusIsError = true
                statusMessage = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func removeKey() {
        do {
            try aiStore.removeAPIKey()
            apiKey = ""
            statusIsError = false
            statusMessage = "已从 macOS 钥匙串删除 API 密钥。"
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }
}
