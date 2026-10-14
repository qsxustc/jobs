import Foundation
import Security

enum MailPasswordUpdate {
    case keep
    case replace(String)
    case remove
}

protocol MailCredentialStoring {
    func readPassword() throws -> String?
    func savePassword(_ value: String) throws
    func deletePassword() throws
}

enum MailCredentialError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "状态码 \(status)"
            return "无法访问钥匙串：\(detail)"
        case .invalidData:
            return "钥匙串中的邮箱密码格式无效。"
        }
    }
}

final class MailCredentialKeychainStore: MailCredentialStoring {
    private let service: String
    private let account: String

    init(service: String = "com.autumnjobs.incoming-mail", account: String = "primary-account-password") {
        self.service = service
        self.account = account
    }

    func readPassword() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw MailCredentialError.unexpectedStatus(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw MailCredentialError.invalidData
        }
        return value
    }

    func savePassword(_ value: String) throws {
        let data = Data(value.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var insert = baseQuery
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let insertStatus = SecItemAdd(insert as CFDictionary, nil)
            guard insertStatus == errSecSuccess else {
                throw MailCredentialError.unexpectedStatus(insertStatus)
            }
        } else if status != errSecSuccess {
            throw MailCredentialError.unexpectedStatus(status)
        }
    }

    func deletePassword() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MailCredentialError.unexpectedStatus(status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
