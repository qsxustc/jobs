import SwiftUI

struct MailAccountSettingsView: View {
    private enum ProviderPreset: String, CaseIterable, Identifiable {
        case custom = "自定义"
        case gmail = "Gmail"
        case outlook = "Outlook / Microsoft 365"
        case qq = "QQ 邮箱"
        case netease163 = "163 邮箱"
        case netease126 = "126 邮箱"
        case netease188 = "188 邮箱"

        var id: String { rawValue }

        func host(for protocolKind: MailReceivingProtocol) -> String {
            switch (self, protocolKind) {
            case (.gmail, .imap): return "imap.gmail.com"
            case (.gmail, .pop3): return "pop.gmail.com"
            case (.outlook, .imap): return "outlook.office365.com"
            case (.outlook, .pop3): return "outlook.office365.com"
            case (.qq, .imap): return "imap.qq.com"
            case (.qq, .pop3): return "pop.qq.com"
            case (.netease163, .imap): return "imap.163.com"
            case (.netease163, .pop3): return "pop.163.com"
            case (.netease126, .imap): return "imap.126.com"
            case (.netease126, .pop3): return "pop.126.com"
            case (.netease188, .imap): return "imap.188.com"
            case (.netease188, .pop3): return "pop.188.com"
            case (.custom, _): return ""
            }
        }
    }

    @EnvironmentObject private var inbox: MailInboxStore
    @Environment(\.dismiss) private var dismiss

    @State private var draft = MailInboxSettings()
    @State private var preset: ProviderPreset = .custom
    @State private var password = ""
    @State private var didLoad = false
    @State private var isTesting = false
    @State private var feedback: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("收件邮箱设置")
                        .font(.title2.bold())
                    Text("通过标准 IMAP 或 POP3 只读收取邮件")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
            }
            .padding(20)

            Divider()

            Form {
                Section("邮箱账号") {
                    Picker("服务商预设", selection: $preset) {
                        ForEach(ProviderPreset.allCases) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    .onChange(of: preset) { _, newValue in
                        guard newValue != .custom else { return }
                        applyPreset(newValue)
                    }

                    Picker("收件协议", selection: $draft.receivingProtocol) {
                        ForEach(MailReceivingProtocol.allCases) { value in
                            Text(value.displayName).tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: draft.receivingProtocol) { oldValue, newValue in
                        if draft.port == oldValue.defaultPort {
                            draft.port = newValue.defaultPort
                        }
                        if preset != .custom { applyPreset(preset) }
                    }

                    TextField("服务器", text: $draft.host, prompt: Text("imap.example.com"))
                        .textContentType(.URL)
                    TextField("端口", value: $draft.port, format: .number)
                    TextField("用户名", text: $draft.username, prompt: Text("name@example.com"))
                        .textContentType(.username)
                    SecureField(
                        inbox.hasStoredPassword ? "留空则保留钥匙串中的密码" : "邮箱密码或应用专用密码",
                        text: $password
                    )
                    .textContentType(.password)

                    HStack {
                        Label("始终使用 TLS 加密连接", systemImage: "lock.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Text(draft.receivingProtocol == .imap ? "默认端口 993" : "默认端口 995")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }

                Section("同步") {
                    Stepper("每次读取最近 \(draft.latestSyncLimit) 封", value: $draft.latestSyncLimit, in: 1...50)
                    Stepper("自动收取间隔：\(draft.syncIntervalMinutes) 分钟", value: $draft.syncIntervalMinutes, in: 1...60)
                }

                Section("安全说明") {
                    Text("应用只读取收件箱，不发送、删除、移动或标记服务器上的邮件。收取邮件时可能传输附件内容，但不会保存或打开附件，也不会自动访问邮件链接。邮箱密码保存在 macOS 钥匙串，不会写入邮件缓存。")
                    Text("Gmail、Outlook、QQ 和网易邮箱通常需要先在网页端开启 IMAP/POP3，并使用应用专用密码或授权码；当前版本暂不支持 OAuth2。")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if let feedback {
                    Label(feedback, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if inbox.hasStoredPassword {
                    Button("删除已保存密码", role: .destructive) {
                        do {
                            try inbox.removeStoredPassword()
                            password = ""
                            feedback = "已从钥匙串删除邮箱密码。"
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                Spacer()
                Button("保存") { saveAndClose() }
                    .keyboardShortcut("s", modifiers: .command)
                Button {
                    testConnection()
                } label: {
                    Label(isTesting ? "测试中…" : "保存并测试连接", systemImage: "network")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTesting)
            }
            .padding(20)
        }
        .frame(width: 640, height: 650)
        .onAppear { loadOnce() }
        .interactiveDismissDisabled(isTesting)
    }

    private func loadOnce() {
        guard !didLoad else { return }
        didLoad = true
        draft = inbox.settings
        preset = matchingPreset(for: draft)
    }

    private func applyPreset(_ value: ProviderPreset) {
        guard value != .custom else { return }
        draft.host = value.host(for: draft.receivingProtocol)
        draft.port = draft.receivingProtocol.defaultPort
    }

    private func matchingPreset(for value: MailInboxSettings) -> ProviderPreset {
        ProviderPreset.allCases.first {
            $0 != .custom && $0.host(for: value.receivingProtocol).caseInsensitiveCompare(value.host) == .orderedSame
        } ?? .custom
    }

    private func passwordUpdate() -> MailPasswordUpdate {
        password.isEmpty ? .keep : .replace(password)
    }

    private func saveAndClose() {
        do {
            try inbox.saveSettings(draft, passwordUpdate: passwordUpdate())
            dismiss()
        } catch {
            feedback = nil
            errorMessage = error.localizedDescription
        }
    }

    private func testConnection() {
        do {
            try inbox.saveSettings(draft, passwordUpdate: passwordUpdate())
            draft = inbox.settings
            password = ""
            feedback = nil
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isTesting = true
        Task {
            do {
                try await inbox.testConnection()
                feedback = "连接成功，服务器已接受当前账号凭据。"
                errorMessage = nil
            } catch {
                feedback = nil
                errorMessage = error.localizedDescription
            }
            isTesting = false
        }
    }
}
