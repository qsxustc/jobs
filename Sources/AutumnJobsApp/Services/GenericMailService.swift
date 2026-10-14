import Foundation
import Network

enum GenericMailError: LocalizedError, Equatable {
    case invalidHost
    case invalidPort
    case missingUsername
    case missingPassword
    case unsafeCredential
    case connectionTimedOut
    case connectionFailed(String)
    case connectionClosed
    case responseTooLarge
    case malformedResponse(String)
    case authenticationFailed(String)
    case serverRejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost: return "请填写有效的收件服务器地址。"
        case .invalidPort: return "收件服务器端口必须在 1 到 65535 之间。"
        case .missingUsername: return "请填写邮箱用户名（通常是完整邮箱地址）。"
        case .missingPassword: return "尚未在钥匙串中保存邮箱密码或应用专用密码。"
        case .unsafeCredential: return "用户名或密码包含协议不允许的换行字符。"
        case .connectionTimedOut: return "连接邮箱服务器超时。"
        case .connectionFailed(let detail): return "无法连接邮箱服务器：\(detail)"
        case .connectionClosed: return "邮箱服务器提前断开了连接。"
        case .responseTooLarge: return "邮箱服务器返回的数据超过安全读取上限。"
        case .malformedResponse(let detail): return "邮箱服务器响应无法解析：\(detail)"
        case .authenticationFailed(let detail):
            return detail.isEmpty ? "邮箱登录失败，请检查用户名和应用专用密码。" : "邮箱登录失败：\(detail)"
        case .serverRejected(let detail): return "邮箱服务器拒绝了请求：\(detail)"
        }
    }
}

private extension GenericMailError {
    var isUnsafeLoginRejection: Bool {
        guard case .serverRejected(let detail) = self else { return false }
        return detail.localizedCaseInsensitiveContains("unsafe login")
    }
}

struct MailConnectionConfiguration: Equatable {
    let receivingProtocol: MailReceivingProtocol
    let host: String
    let port: Int
    let username: String
    let password: String

    init(settings: MailInboxSettings, password: String) throws {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }),
              !host.contains("/"),
              !host.contains("://") else { throw GenericMailError.invalidHost }
        guard (1...65_535).contains(settings.port) else { throw GenericMailError.invalidPort }
        guard !username.isEmpty else { throw GenericMailError.missingUsername }
        guard !password.isEmpty else { throw GenericMailError.missingPassword }
        guard !username.contains("\r"), !username.contains("\n"),
              !password.contains("\r"), !password.contains("\n") else {
            throw GenericMailError.unsafeCredential
        }
        self.receivingProtocol = settings.receivingProtocol
        self.host = host
        self.port = settings.port
        self.username = username
        self.password = password
    }

    var providerPrefix: String {
        "\(receivingProtocol.rawValue)|\(host.lowercased())|\(username.lowercased())"
    }
}

struct MailFetchResult {
    var messages: [MailInboxMessage] = []
    var skippedMessageCount = 0
    var interruption: String?

    var warning: String? {
        guard skippedMessageCount > 0 else { return nil }
        return "本次已读取 \(messages.count) 封邮件，跳过 \(skippedMessageCount) 封超过 2 MiB、格式异常或无法读取的邮件，请在邮箱客户端中查看。"
    }
}

protocol MailReceiving {
    func checkConnection() async throws
    func fetchLatest(limit: Int) async throws -> MailFetchResult
}

protocol MailTransport: AnyObject {
    func connect() async throws
    func send(_ data: Data) async throws
    func receive(maximumLength: Int) async throws -> Data
    func close()
}

typealias MailTransportFactory = (_ host: String, _ port: Int) throws -> MailTransport
typealias MailClientFactory = (_ settings: MailInboxSettings, _ password: String) throws -> MailReceiving

enum GenericMailClientFactory {
    static func make(settings: MailInboxSettings, password: String) throws -> MailReceiving {
        let configuration = try MailConnectionConfiguration(settings: settings, password: password)
        switch configuration.receivingProtocol {
        case .imap:
            return IMAPMailClient(configuration: configuration)
        case .pop3:
            return POP3MailClient(configuration: configuration)
        }
    }
}

private final class MailContinuationBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Value) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let value = continuation
        continuation = nil
        return value
    }
}

final class NWMailTransport: MailTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "AutumnJobs.GenericMail.TLS")
    private let timeout: TimeInterval

    init(host: String, port: Int, timeout: TimeInterval = 20) throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw GenericMailError.invalidPort
        }
        let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = false
        connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        self.timeout = timeout
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = MailContinuationBox(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.resume(returning: ())
                case .failed(let error):
                    box.resume(throwing: GenericMailError.connectionFailed(error.localizedDescription))
                case .cancelled:
                    box.resume(throwing: GenericMailError.connectionClosed)
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                box.resume(throwing: GenericMailError.connectionTimedOut)
            }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = MailContinuationBox(continuation)
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    box.resume(throwing: GenericMailError.connectionFailed(error.localizedDescription))
                } else {
                    box.resume(returning: ())
                }
            })
            queue.asyncAfter(deadline: .now() + timeout) {
                box.resume(throwing: GenericMailError.connectionTimedOut)
            }
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let box = MailContinuationBox(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
                if let error {
                    box.resume(throwing: GenericMailError.connectionFailed(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    box.resume(returning: data)
                } else if isComplete {
                    box.resume(throwing: GenericMailError.connectionClosed)
                } else {
                    box.resume(throwing: GenericMailError.connectionClosed)
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                box.resume(throwing: GenericMailError.connectionTimedOut)
            }
        }
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

final class MailBufferedConnection {
    private static let chunkSize = 64 * 1_024
    private let transport: MailTransport
    private var buffer = Data()

    init(transport: MailTransport) {
        self.transport = transport
    }

    func connect() async throws {
        try await transport.connect()
    }

    func close() {
        transport.close()
    }

    func writeLine(_ value: String) async throws {
        try await transport.send(Data((value + "\r\n").utf8))
    }

    func readLine(maximumBytes: Int = 64 * 1_024) async throws -> Data {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if line.last == 0x0D { line.removeLast() }
                guard line.count <= maximumBytes else { throw GenericMailError.responseTooLarge }
                return line
            }
            guard buffer.count <= maximumBytes else { throw GenericMailError.responseTooLarge }
            buffer.append(try await transport.receive(maximumLength: Self.chunkSize))
        }
    }

    func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0, count <= MailRFC822Parser.maximumRawMessageBytes else {
            throw GenericMailError.responseTooLarge
        }
        while buffer.count < count {
            buffer.append(try await transport.receive(maximumLength: Self.chunkSize))
            guard buffer.count <= MailRFC822Parser.maximumRawMessageBytes + Self.chunkSize else {
                throw GenericMailError.responseTooLarge
            }
        }
        let value = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return value
    }

    func readDotTerminated(maximumBytes: Int = MailRFC822Parser.maximumRawMessageBytes) async throws -> Data {
        var result = Data()
        while true {
            var line = try await readLine(maximumBytes: maximumBytes)
            if line == Data([0x2E]) { return result }
            if line.starts(with: [0x2E, 0x2E]) { line.removeFirst() }
            guard result.count + line.count + 2 <= maximumBytes else {
                throw GenericMailError.responseTooLarge
            }
            result.append(line)
            result.append(contentsOf: [0x0D, 0x0A])
        }
    }
}

final class IMAPMailClient: MailReceiving {
    private struct Response {
        var lines: [String]
        var literals: [Data]
    }

    private final class TagSequence {
        private var number = 0

        func next() -> String {
            number += 1
            return String(format: "A%03d", number)
        }
    }

    private let configuration: MailConnectionConfiguration
    private let transportFactory: MailTransportFactory

    init(
        configuration: MailConnectionConfiguration,
        transportFactory: @escaping MailTransportFactory = { try NWMailTransport(host: $0, port: $1) }
    ) {
        self.configuration = configuration
        self.transportFactory = transportFactory
    }

    func checkConnection() async throws {
        let connection = try makeConnection()
        let tags = TagSequence()
        defer { connection.close() }
        try await connection.connect()
        try await readGreeting(connection)
        _ = try await command(
            connection,
            tag: tags.next(),
            value: "LOGIN \(quote(configuration.username)) \(quote(configuration.password))"
        )
        try await openReadOnlyInbox(connection, tags: tags)
        _ = try? await command(connection, tag: tags.next(), value: "LOGOUT")
    }

    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        let connection = try makeConnection()
        let tags = TagSequence()
        defer { connection.close() }
        try await connection.connect()
        try await readGreeting(connection)
        _ = try await command(
            connection,
            tag: tags.next(),
            value: "LOGIN \(quote(configuration.username)) \(quote(configuration.password))"
        )
        try await openReadOnlyInbox(connection, tags: tags)
        let search = try await command(connection, tag: tags.next(), value: "UID SEARCH ALL")
        let allUIDs = search.lines
            .filter { $0.uppercased().hasPrefix("* SEARCH") }
            .flatMap { $0.split(separator: " ").dropFirst(2).compactMap { UInt64($0) } }
        let selectedUIDs = Array(allUIDs.suffix(min(max(limit, 1), 50)))
        var result = MailFetchResult()
        for uid in selectedUIDs {
            do {
                let metadata = try await command(connection, tag: tags.next(), value: "UID FETCH \(uid) (RFC822.SIZE)")
                guard let size = Self.messageSize(in: metadata, uid: uid),
                      size <= MailRFC822Parser.maximumRawMessageBytes else {
                    result.skippedMessageCount += 1
                    continue
                }
                let response = try await command(
                    connection,
                    tag: tags.next(),
                    value: "UID FETCH \(uid) (BODY.PEEK[])",
                    maximumResponseBytes: MailRFC822Parser.maximumRawMessageBytes + 128 * 1_024
                )
                guard let raw = response.literals.first else {
                    result.skippedMessageCount += 1
                    continue
                }
                result.messages.append(try MailRFC822Parser.message(
                    from: raw,
                    provider: "imap",
                    providerMessageID: "\(configuration.providerPrefix)|\(uid)"
                ))
            } catch is MailRFC822Error {
                // The entire response was consumed, so the next command is safe.
                result.skippedMessageCount += 1
            } catch GenericMailError.serverRejected {
                result.skippedMessageCount += 1
            } catch {
                // A transport/size failure can leave unread bytes in the stream.
                // Close it rather than sending another command, retaining completed mail.
                result.interruption = error.localizedDescription
                return result
            }
        }
        _ = try? await command(connection, tag: tags.next(), value: "LOGOUT")
        return result
    }

    private static func messageSize(in response: Response, uid: UInt64) -> UInt64? {
        let uidPattern = "\\bUID\\s+\(uid)\\b"
        guard let sizePattern = try? NSRegularExpression(pattern: #"\bRFC822\.SIZE\s+([0-9]+)\b"#, options: .caseInsensitive) else { return nil }
        for line in response.lines where line.uppercased().hasPrefix("* ") &&
            line.range(of: uidPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            guard let match = sizePattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let range = Range(match.range(at: 1), in: line) else { continue }
            return UInt64(line[range])
        }
        return nil
    }

    private func openReadOnlyInbox(_ connection: MailBufferedConnection, tags: TagSequence) async throws {
        var didIdentify = false
        if requiresClientIdentification {
            try await identify(connection, tags: tags)
            didIdentify = true
        }

        do {
            _ = try await command(connection, tag: tags.next(), value: "EXAMINE INBOX")
        } catch let error as GenericMailError {
            guard !didIdentify, error.isUnsafeLoginRejection else { throw error }
            try await identify(connection, tags: tags)
            _ = try await command(connection, tag: tags.next(), value: "EXAMINE INBOX")
        }
    }

    private func identify(_ connection: MailBufferedConnection, tags: TagSequence) async throws {
        // NetEase/Coremail rejects mailbox access as "Unsafe Login" unless the
        // client identifies itself with RFC 2971 ID after authentication.
        _ = try await command(
            connection,
            tag: tags.next(),
            value: #"ID ("name" "Autumn Jobs" "version" "2.0" "vendor" "Autumn Jobs")"#
        )
    }

    private var requiresClientIdentification: Bool {
        let host = configuration.host.lowercased()
        return ["163.com", "126.com", "yeah.net", "188.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    private func makeConnection() throws -> MailBufferedConnection {
        MailBufferedConnection(transport: try transportFactory(configuration.host, configuration.port))
    }

    private func readGreeting(_ connection: MailBufferedConnection) async throws {
        let line = String(decoding: try await connection.readLine(), as: UTF8.self)
        guard line.uppercased().hasPrefix("* OK") else {
            throw GenericMailError.serverRejected(sanitized(line))
        }
    }

    private func command(
        _ connection: MailBufferedConnection,
        tag: String,
        value: String,
        maximumResponseBytes: Int = 4 * 1_024 * 1_024
    ) async throws -> Response {
        try await connection.writeLine("\(tag) \(value)")
        var lines: [String] = []
        var literals: [Data] = []
        var byteCount = 0
        while true {
            let lineData = try await connection.readLine(maximumBytes: maximumResponseBytes)
            byteCount += lineData.count + 2
            guard byteCount <= maximumResponseBytes else { throw GenericMailError.responseTooLarge }
            let line = String(decoding: lineData, as: UTF8.self)
            lines.append(line)
            if let literalCount = Self.literalByteCount(in: line) {
                guard literalCount <= MailRFC822Parser.maximumRawMessageBytes,
                      byteCount + literalCount <= maximumResponseBytes else {
                    throw GenericMailError.responseTooLarge
                }
                literals.append(try await connection.readExactly(literalCount))
                byteCount += literalCount
            }
            if line.uppercased().hasPrefix(tag.uppercased() + " ") {
                let status = line.split(separator: " ", maxSplits: 2).dropFirst().first?.uppercased() ?? ""
                guard status == "OK" else {
                    let detail = sanitized(line)
                    if value.uppercased().hasPrefix("LOGIN ") {
                        throw GenericMailError.authenticationFailed(detail)
                    }
                    throw GenericMailError.serverRejected(detail)
                }
                return Response(lines: lines, literals: literals)
            }
        }
    }

    private static func literalByteCount(in line: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: #"\{([0-9]+)\+?\}$"#),
              let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return Int(line[range])
    }

    private func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

final class POP3MailClient: MailReceiving {
    private let configuration: MailConnectionConfiguration
    private let transportFactory: MailTransportFactory

    init(
        configuration: MailConnectionConfiguration,
        transportFactory: @escaping MailTransportFactory = { try NWMailTransport(host: $0, port: $1) }
    ) {
        self.configuration = configuration
        self.transportFactory = transportFactory
    }

    func checkConnection() async throws {
        let connection = try makeConnection()
        defer { connection.close() }
        try await connection.connect()
        _ = try await positiveLine(connection)
        try await authenticate(connection)
        try await connection.writeLine("QUIT")
        _ = try? await positiveLine(connection)
    }

    func fetchLatest(limit: Int) async throws -> MailFetchResult {
        let connection = try makeConnection()
        defer { connection.close() }
        try await connection.connect()
        _ = try await positiveLine(connection)
        try await authenticate(connection)
        try await connection.writeLine("UIDL")
        _ = try await positiveLine(connection)
        let listing = try await connection.readDotTerminated(maximumBytes: 4 * 1_024 * 1_024)
        let entries = String(decoding: listing, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> (number: Int, uid: String)? in
                let fields = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard fields.count == 2, let number = Int(fields[0]), !fields[1].isEmpty else { return nil }
                return (number, fields[1])
            }
        var result = MailFetchResult()
        for entry in entries.suffix(min(max(limit, 1), 50)) {
            do {
                try await connection.writeLine("LIST \(entry.number)")
                let sizeLine = try await positiveLine(connection)
                let fields = sizeLine.split(whereSeparator: \.isWhitespace)
                guard fields.count >= 3, Int(fields[1]) == entry.number,
                      let size = UInt64(fields[2]), size <= MailRFC822Parser.maximumRawMessageBytes else {
                    result.skippedMessageCount += 1
                    continue
                }
                try await connection.writeLine("RETR \(entry.number)")
                _ = try await positiveLine(connection)
                let raw = try await connection.readDotTerminated()
                result.messages.append(try MailRFC822Parser.message(
                    from: raw,
                    provider: "pop3",
                    providerMessageID: "\(configuration.providerPrefix)|\(entry.uid)"
                ))
            } catch is MailRFC822Error {
                result.skippedMessageCount += 1
            } catch GenericMailError.serverRejected {
                result.skippedMessageCount += 1
            } catch {
                result.interruption = error.localizedDescription
                return result
            }
        }
        try? await connection.writeLine("QUIT")
        _ = try? await positiveLine(connection)
        return result
    }

    private func makeConnection() throws -> MailBufferedConnection {
        MailBufferedConnection(transport: try transportFactory(configuration.host, configuration.port))
    }

    private func authenticate(_ connection: MailBufferedConnection) async throws {
        try await connection.writeLine("USER \(configuration.username)")
        do {
            _ = try await positiveLine(connection)
            try await connection.writeLine("PASS \(configuration.password)")
            _ = try await positiveLine(connection)
        } catch let error as GenericMailError {
            if case .serverRejected(let detail) = error {
                throw GenericMailError.authenticationFailed(detail)
            }
            throw error
        }
    }

    private func positiveLine(_ connection: MailBufferedConnection) async throws -> String {
        let line = String(decoding: try await connection.readLine(), as: UTF8.self)
        guard line.uppercased().hasPrefix("+OK") else {
            throw GenericMailError.serverRejected(sanitized(line))
        }
        return line
    }
}

private func sanitized(_ serverResponse: String) -> String {
    String(serverResponse
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .prefix(500))
}
