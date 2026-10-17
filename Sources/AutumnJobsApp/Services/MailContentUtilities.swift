import Foundation
import CoreFoundation

enum MailBodySanitizer {
    static func plainText(fromHTML html: String) -> String {
        var value = html
        value = replacing(#"(?is)<(script|style|noscript)[^>]*>.*?</\1>"#, in: value, with: " ")
        value = preservingLinks(in: value)
        value = replacing(#"(?i)<br\s*/?>"#, in: value, with: "\n")
        value = replacing(#"(?i)</(p|div|li|tr|h[1-6])\s*>"#, in: value, with: "\n")
        value = replacing(#"(?s)<[^>]+>"#, in: value, with: " ")
        value = decodeEntities(value)
        value = replacing(#"[ \t]+"#, in: value, with: " ")
        value = replacing(#"\n[ \t]+"#, in: value, with: "\n")
        value = replacing(#"\n{3,}"#, in: value, with: "\n\n")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func preservingLinks(in html: String) -> String {
        guard let anchors = try? NSRegularExpression(
            pattern: #"<a\b((?:"[^"]*"|'[^']*'|[^'">])*)>(.*?)</a\s*>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ), let attributePattern = try? NSRegularExpression(
            pattern: #"([^\s"'=<>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))"#,
            options: .caseInsensitive
        ) else { return html }
        let source = html as NSString
        let result = NSMutableString(capacity: source.length)
        var cursor = 0
        // Work in the source's UTF-16 coordinates and append each span once.
        // Repeatedly converting ranges into a changing Swift String is quadratic.
        for anchor in anchors.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let attributes = source.substring(with: anchor.range(at: 1)) as NSString
            let attributeMatches = attributePattern.matches(in: attributes as String, range: NSRange(location: 0, length: attributes.length))
            guard let match = attributeMatches.first(where: { attributes.substring(with: $0.range(at: 1)).lowercased() == "href" }),
                  let valueRange = (2...4).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
            let target = decodeEntities(attributes.substring(with: valueRange))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: target), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host?.isEmpty == false else { continue }
            // Keep the URL as inert text. Escape it until the remaining tags have
            // been removed so an encoded angle bracket cannot become markup.
            let escapedTarget = target.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let label = source.substring(with: anchor.range(at: 2))
            result.append(source.substring(with: NSRange(location: cursor, length: anchor.range.location - cursor)))
            result.append("\(label) (\(escapedTarget))")
            cursor = NSMaxRange(anchor.range)
        }
        result.append(source.substring(from: cursor))
        return result as String
    }

    private static func decodeEntities(_ value: String) -> String {
        let entities = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">",
            "quot": "\"", "apos": "'"
        ]
        guard let expression = try? NSRegularExpression(
            pattern: #"&([a-z]+|#x[0-9a-f]+|#[0-9]+);"#,
            options: .caseInsensitive
        ) else { return value }
        let source = value as NSString
        let result = NSMutableString(capacity: source.length)
        var cursor = 0
        for match in expression.matches(in: value, range: NSRange(location: 0, length: source.length)) {
            let token = source.substring(with: match.range(at: 1)).lowercased()
            let decoded: String?
            if token.hasPrefix("#") {
                let number = token.hasPrefix("#x")
                    ? UInt32(token.dropFirst(2), radix: 16)
                    : UInt32(token.dropFirst(), radix: 10)
                decoded = number.flatMap(UnicodeScalar.init).map(String.init)
            } else {
                decoded = entities[token]
            }
            guard let decoded else { continue }
            result.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            result.append(decoded)
            cursor = NSMaxRange(match.range)
        }
        result.append(source.substring(from: cursor))
        return result as String
    }

    private static func replacing(_ pattern: String, in value: String, with replacement: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..., in: value)
        return expression.stringByReplacingMatches(in: value, range: range, withTemplate: replacement)
    }
}

enum MailRFC822Error: LocalizedError, Equatable {
    case messageTooLarge
    case malformedMessage(String)
    case invalidTransferEncoding

    var errorDescription: String? {
        switch self {
        case .messageTooLarge:
            return "邮件内容超过安全读取上限。"
        case .malformedMessage(let detail):
            return "邮件格式无法解析：\(detail)"
        case .invalidTransferEncoding:
            return "邮件正文的传输编码无效。"
        }
    }
}

enum MailRFC822Parser {
    static let maximumRawMessageBytes = 2 * 1_024 * 1_024
    static let maximumBodyCharacters = 100_000
    private static let maximumMIMEDepth = 12

    private struct ParsedContent {
        var plainTexts: [String] = []
        var htmlTexts: [String] = []
        var hasAttachments = false
    }

    static func message(
        from data: Data,
        provider: String,
        providerMessageID: String,
        now: () -> Date = Date.init
    ) throws -> MailInboxMessage {
        guard data.count <= maximumRawMessageBytes else { throw MailRFC822Error.messageTooLarge }
        let (headerData, bodyData) = splitHeaderAndBody(data)
        let headers = parseHeaders(headerData)
        let subject = clipped(decodeHeader(headers["subject"] ?? ""), maximum: 1_000)
        let sender = parseSender(decodeHeader(headers["from"] ?? ""))
        let content = try parseContent(headers: headers, body: bodyData, depth: 0)
        let selectedPlain = content.plainTexts.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let selectedHTML = content.htmlTexts.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let body: String
        let bodyFormat: String
        if let selectedPlain {
            body = clipped(cleanPlainText(selectedPlain), maximum: maximumBodyCharacters)
            bodyFormat = "PLAIN"
        } else if let selectedHTML {
            body = clipped(MailBodySanitizer.plainText(fromHTML: selectedHTML), maximum: maximumBodyCharacters)
            bodyFormat = "HTML"
        } else {
            body = ""
            bodyFormat = "PLAIN"
        }
        let classification = MailMessageClassifier.classify(subject: subject, body: body)

        return MailInboxMessage(
            provider: provider,
            providerMessageID: providerMessageID,
            rfcMessageID: clipped(headers["message-id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", maximum: 1_000),
            subject: subject,
            sender: sender,
            receivedAt: parseMailDate(headers["date"]) ?? now(),
            body: body,
            bodyFormat: bodyFormat,
            hasAttachments: content.hasAttachments,
            category: classification.category,
            confidence: classification.confidence,
            processingState: classification.category.isRecruitingRelated ? .pending : .ignored,
            importedAt: now()
        )
    }

    static func decodeHeader(_ value: String) -> String {
        guard let expression = try? NSRegularExpression(
            pattern: #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#
        ) else { return value }
        let source = value as NSString
        let matches = expression.matches(in: value, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return value.trimmingCharacters(in: .whitespacesAndNewlines) }

        var result = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let gap = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                if !(gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !result.isEmpty) {
                    result += gap
                }
            }
            let charset = source.substring(with: match.range(at: 1))
            let encoding = source.substring(with: match.range(at: 2)).lowercased()
            let payload = source.substring(with: match.range(at: 3))
            let decodedData: Data?
            if encoding == "b" {
                decodedData = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
            } else {
                decodedData = decodeQuotedPrintable(Data(payload.replacingOccurrences(of: "_", with: " ").utf8), headerMode: true)
            }
            result += decodedData.map { decodeText($0, charset: charset) } ?? source.substring(with: match.range)
            cursor = match.range.location + match.range.length
        }
        if cursor < source.length {
            result += source.substring(from: cursor)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseContent(headers: [String: String], body: Data, depth: Int) throws -> ParsedContent {
        guard depth <= maximumMIMEDepth else {
            throw MailRFC822Error.malformedMessage("MIME 嵌套层级过深")
        }
        let contentTypeValue = headers["content-type"] ?? "text/plain; charset=utf-8"
        let contentType = mainHeaderValue(contentTypeValue).lowercased()
        let dispositionValue = headers["content-disposition"] ?? ""
        let disposition = mainHeaderValue(dispositionValue).lowercased()
        let filename = parameter(named: "filename", in: dispositionValue)
            ?? parameter(named: "name", in: contentTypeValue)
        let isAttachment = disposition == "attachment" || filename?.isEmpty == false

        if contentType.hasPrefix("multipart/") {
            guard let boundary = parameter(named: "boundary", in: contentTypeValue), !boundary.isEmpty else {
                throw MailRFC822Error.malformedMessage("multipart 邮件缺少 boundary")
            }
            var combined = ParsedContent()
            for partData in multipartParts(body, boundary: boundary) {
                let (partHeadersData, partBody) = splitHeaderAndBody(partData)
                let child = try parseContent(headers: parseHeaders(partHeadersData), body: partBody, depth: depth + 1)
                combined.plainTexts.append(contentsOf: child.plainTexts)
                combined.htmlTexts.append(contentsOf: child.htmlTexts)
                combined.hasAttachments = combined.hasAttachments || child.hasAttachments
            }
            combined.hasAttachments = combined.hasAttachments || isAttachment
            return combined
        }

        if isAttachment || (!contentType.hasPrefix("text/") && contentType != "message/rfc822") {
            return ParsedContent(hasAttachments: true)
        }
        if contentType == "message/rfc822" {
            let (nestedHeaders, nestedBody) = splitHeaderAndBody(body)
            return try parseContent(headers: parseHeaders(nestedHeaders), body: nestedBody, depth: depth + 1)
        }

        let decoded = try decodeTransfer(body, encoding: headers["content-transfer-encoding"])
        let charset = parameter(named: "charset", in: contentTypeValue) ?? "utf-8"
        let text = decodeText(decoded, charset: charset)
        if contentType == "text/html" {
            return ParsedContent(htmlTexts: [text])
        }
        return ParsedContent(plainTexts: [text])
    }

    private static func parseHeaders(_ data: Data) -> [String: String] {
        let raw = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var unfolded: [String] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                unfolded.append(line)
            }
        }
        var result: [String: String] = [:]
        for line in unfolded {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let old = result[name], !old.isEmpty {
                result[name] = old + ", " + value
            } else {
                result[name] = value
            }
        }
        return result
    }

    private static func splitHeaderAndBody(_ data: Data) -> (Data, Data) {
        if let range = data.range(of: Data([13, 10, 13, 10])) {
            return (data[..<range.lowerBound], data[range.upperBound...])
        }
        if let range = data.range(of: Data([10, 10])) {
            return (data[..<range.lowerBound], data[range.upperBound...])
        }
        return (data, Data())
    }

    private static func multipartParts(_ data: Data, boundary: String) -> [Data] {
        let marker = Data("--\(boundary)".utf8)
        let closing = Data("--\(boundary)--".utf8)
        var parts: [Data] = []
        var current: Data?
        for rawLine in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
            var line = Data(rawLine)
            if line.last == 0x0D { line.removeLast() }
            if line == marker || line == closing {
                if let value = current, !value.isEmpty { parts.append(value) }
                current = line == closing ? nil : Data()
                if line == closing { break }
            } else if current != nil {
                current?.append(line)
                current?.append(0x0A)
            }
        }
        if let value = current, !value.isEmpty { parts.append(value) }
        return parts
    }

    private static func decodeTransfer(_ data: Data, encoding: String?) throws -> Data {
        switch encoding?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "base64":
            guard let decoded = Data(base64Encoded: data, options: [.ignoreUnknownCharacters]) else {
                throw MailRFC822Error.invalidTransferEncoding
            }
            return decoded
        case "quoted-printable":
            guard let decoded = decodeQuotedPrintable(data, headerMode: false) else {
                throw MailRFC822Error.invalidTransferEncoding
            }
            return decoded
        default:
            return data
        }
    }

    private static func decodeQuotedPrintable(_ data: Data, headerMode: Bool) -> Data? {
        let bytes = [UInt8](data)
        var output = Data()
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x3D { // =
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 2
                    continue
                }
                if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                    index += 3
                    continue
                }
                guard index + 2 < bytes.count,
                      let high = hexValue(bytes[index + 1]),
                      let low = hexValue(bytes[index + 2]) else {
                    if headerMode {
                        output.append(bytes[index])
                        index += 1
                        continue
                    }
                    return nil
                }
                output.append(high * 16 + low)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func decodeText(_ data: Data, charset: String) -> String {
        let normalized = charset.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
        let encoding: String.Encoding
        switch normalized {
        case "us-ascii", "ascii", "utf-8", "utf8":
            encoding = .utf8
        case "iso-8859-1", "latin1", "latin-1":
            encoding = .isoLatin1
        case "windows-1252", "cp1252":
            encoding = .windowsCP1252
        case "gb18030", "gbk", "gb2312":
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(0x0632)
            ))
        default:
            encoding = .utf8
        }
        return String(data: data, encoding: encoding)
            ?? String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    private static func parseSender(_ value: String) -> MailSender {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed[open...].firstIndex(of: ">") {
            let name = trimmed[..<open]
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            let email = trimmed[trimmed.index(after: open)..<close]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return MailSender(name: name, email: email)
        }
        if trimmed.contains("@") {
            return MailSender(name: "", email: trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
        }
        return MailSender(name: trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")), email: "")
    }

    private static func parseMailDate(_ value: String?) -> Date? {
        guard var value else { return nil }
        value = value.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
        let formats = [
            "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm Z",
            "EEE, dd MMM yyyy HH:mm:ss Z", "dd MMM yyyy HH:mm:ss Z"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return ISO8601DateFormatter().date(from: value)
    }

    private static func mainHeaderValue(_ value: String) -> String {
        value.split(separator: ";", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func parameter(named name: String, in value: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        guard let expression = try? NSRegularExpression(
            pattern: "(?:^|;)\\s*\(escaped)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^;\\s]*))",
            options: [.caseInsensitive]
        ) else { return nil }
        let source = value as NSString
        guard let match = expression.firstMatch(in: value, range: NSRange(location: 0, length: source.length)) else {
            return nil
        }
        for index in 1..<match.numberOfRanges where match.range(at: index).location != NSNotFound {
            return decodeHeader(source.substring(with: match.range(at: index)))
        }
        return nil
    }

    private static func cleanPlainText(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\u{0000}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clipped(_ value: String, maximum: Int) -> String {
        guard value.count > maximum else { return value }
        return String(value.prefix(maximum))
    }
}
