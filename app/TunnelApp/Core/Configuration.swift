import Foundation

struct IngressRule: Identifiable, Equatable, Sendable {
    let id: UUID
    var hostname: String?
    var path: String?
    var service: String
    var preservedLines: [String]
    fileprivate var fieldOffset = 2
    var hostnameComment: String?
    var pathComment: String?
    var serviceComment: String?

    init(
        id: UUID = UUID(),
        hostname: String? = nil,
        path: String? = nil,
        service: String,
        preservedLines: [String] = [],
        hostnameComment: String? = nil,
        pathComment: String? = nil,
        serviceComment: String? = nil
    ) {
        self.id = id
        self.hostname = hostname
        self.path = path
        self.service = service
        self.preservedLines = preservedLines
        self.hostnameComment = hostnameComment
        self.pathComment = pathComment
        self.serviceComment = serviceComment
    }

    var isCatchAll: Bool {
        let host = Self.normalized(hostname)
        return (host == nil || host == "*") && Self.normalized(path) == nil
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}

struct ConfigValidationIssue: Identifiable, Equatable, Sendable {
    enum Severity: String, Sendable {
        case warning
        case error
    }

    var id: String { "\(ruleID?.uuidString ?? "global")|\(severity.rawValue)|\(message)" }
    let severity: Severity
    let message: String
    let ruleID: UUID?
}

struct CloudflaredConfigDocument: Equatable, Sendable {
    var sourceURL: URL?
    var tunnel: String?
    var credentialsFile: String?
    var originCertificate: String?
    var logLevel: String?
    var registrationLogsVisible: Bool {
        !["warn", "warning", "error", "fatal", "panic", "disabled"].contains(logLevel?.lowercased() ?? "info")
    }
    var ingress: [IngressRule]

    fileprivate var prefixLines: [String]
    fileprivate var suffixLines: [String]
    fileprivate var ingressLeadingLines: [String]
    fileprivate var ingressHeaderLine: String
    fileprivate var ingressRuleIndent: Int
    fileprivate var originalTunnel: String?
    var sourceSnapshot: ConfigurationSourceSnapshot?

    func resolvePath(_ raw: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        for prefix in ["~/", "$HOME/", "${HOME}/"] where path.hasPrefix(prefix) {
            path = home.appendingPathComponent(String(path.dropFirst(prefix.count))).path
            break
        }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        return sourceURL?.deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL
    }

    var accountContext: TunnelAccountContext {
        TunnelAccountContext(arguments: accountArguments)
    }

    var accountArguments: [String] {
        var arguments = sourceURL.map { ["--config", $0.path] } ?? []
        if let certificate = resolvePath(originCertificate) { arguments += ["--origincert", certificate.path] }
        if let credentials = resolvePath(credentialsFile) { arguments += ["--credentials-file", credentials.path] }
        return arguments
    }

    var primaryIngressRule: IngressRule? {
        ingress.first(where: { !$0.isCatchAll })
    }

    init(
        sourceURL: URL? = nil,
        tunnel: String? = nil,
        credentialsFile: String? = nil,
        ingress: [IngressRule],
        prefixLines: [String] = [],
        suffixLines: [String] = [],
        ingressLeadingLines: [String] = [],
        ingressHeaderLine: String = "ingress:",
        ingressRuleIndent: Int = 2,
        sourceSnapshot: ConfigurationSourceSnapshot? = nil
    ) {
        self.sourceURL = sourceURL
        self.tunnel = tunnel
        self.credentialsFile = credentialsFile
        self.ingress = ingress
        self.prefixLines = prefixLines
        self.suffixLines = suffixLines
        self.ingressLeadingLines = ingressLeadingLines
        self.ingressHeaderLine = ingressHeaderLine
        self.ingressRuleIndent = ingressRuleIndent
        originalTunnel = tunnel
        self.sourceSnapshot = sourceSnapshot
    }

    mutating func markPersistedOnDisk() {
        originalTunnel = tunnel
    }

    mutating func upsert(hostname: String, path: String? = nil, service: String) {
        let cleanHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanService = service.trimmingCharacters(in: .whitespacesAndNewlines)

        let existingIndex = ingress.firstIndex(where: {
            $0.hostname?.caseInsensitiveCompare(cleanHostname) == .orderedSame &&
            ($0.path ?? "") == (cleanPath ?? "")
        })
        var rule = existingIndex.map { ingress.remove(at: $0) } ?? IngressRule(service: cleanService)
        rule.hostname = cleanHostname
        rule.path = cleanPath?.isEmpty == true ? nil : cleanPath
        rule.service = cleanService

        let hostnameLower = cleanHostname.lowercased()
        let firstBroaderRule = ingress.firstIndex { prior in
            guard prior.path?.isEmpty != false || prior.path == rule.path else { return false }
            guard let host = prior.hostname?.lowercased(), !host.isEmpty, host != "*" else { return true }
            if host == hostnameLower { return prior.path?.isEmpty != false && rule.path != nil }
            return host.hasPrefix("*.") && hostnameLower.hasSuffix(String(host.dropFirst()))
        }
        let insertion = min(existingIndex ?? ingress.endIndex, firstBroaderRule ?? ingress.endIndex)
        ingress.insert(rule, at: insertion)
        if !ingress.contains(where: \.isCatchAll) {
            ingress.append(IngressRule(service: "http_status:404"))
        }
    }

    func validationIssues() -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []

        if ingress.isEmpty {
            issues.append(ConfigValidationIssue(
                severity: .error,
                message: "至少需要一条 ingress 规则。",
                ruleID: nil
            ))
            return issues
        }

        for (index, rule) in ingress.enumerated() {
            let service = rule.service.trimmingCharacters(in: .whitespacesAndNewlines)
            if service.isEmpty {
                issues.append(ConfigValidationIssue(
                    severity: .error,
                    message: "第 \(index + 1) 条规则需要设置 service。",
                    ruleID: rule.id
                ))
            }

            if let hostname = rule.hostname?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hostname.isEmpty,
               hostname.contains("://") || hostname.contains(where: \.isWhitespace) {
                issues.append(ConfigValidationIssue(
                    severity: .error,
                    message: "hostname 不能包含 URL 协议或空格。",
                    ruleID: rule.id
                ))
            }

            if rule.isCatchAll && index != ingress.index(before: ingress.endIndex) {
                issues.append(ConfigValidationIssue(
                    severity: .error,
                    message: "兜底规则必须位于最后。",
                    ruleID: rule.id
                ))
            }
        }

        if !ingress.last!.isCatchAll {
            issues.append(ConfigValidationIssue(
                severity: .error,
                message: "最后一条 ingress 规则必须是兜底 service。",
                ruleID: ingress.last?.id
            ))
        }
        return issues
    }
}

enum ConfigParsingError: LocalizedError, Equatable {
    case missingIngress
    case malformedIngress(String)

    var errorDescription: String? {
        switch self {
        case .missingIngress:
            return "此配置中没有 ingress 部分。"
        case let .malformedIngress(message):
            return "无法读取 ingress 部分：\(message)"
        }
    }
}

private enum YAMLScalar {
    static func decode(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.first == "'", value.last == "'" {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            let inner = String(value.dropFirst().dropLast())
            return decodeDoubleQuotedScalar(inner)
        }
        return value
    }

    private static func decodeDoubleQuotedScalar(_ value: String) -> String {
        var result = ""
        var index = value.startIndex

        while index < value.endIndex {
            let character = value[index]
            guard character == "\\" else {
                result.append(character)
                index = value.index(after: index)
                continue
            }

            let escapeIndex = value.index(after: index)
            guard escapeIndex < value.endIndex else {
                result.append("\\")
                break
            }

            let escape = value[escapeIndex]
            switch escape {
            case "0": result.append("\0")
            case "a": result.append("\u{7}")
            case "b": result.append("\u{8}")
            case "t", "\t": result.append("\t")
            case "n": result.append("\n")
            case "v": result.append("\u{B}")
            case "f": result.append("\u{C}")
            case "r": result.append("\r")
            case "e": result.append("\u{1B}")
            case " ": result.append(" ")
            case "\"": result.append("\"")
            case "/": result.append("/")
            case "\\": result.append("\\")
            case "N": result.append("\u{85}")
            case "_": result.append("\u{A0}")
            case "L": result.append("\u{2028}")
            case "P": result.append("\u{2029}")
            case "x", "u", "U":
                let digitCount = escape == "x" ? 2 : (escape == "u" ? 4 : 8)
                let digitsStart = value.index(after: escapeIndex)
                guard let digitsEnd = value.index(
                    digitsStart,
                    offsetBy: digitCount,
                    limitedBy: value.endIndex
                ) else {
                    result.append("\\")
                    result.append(escape)
                    index = digitsStart
                    continue
                }
                let digits = String(value[digitsStart..<digitsEnd])
                if let scalarValue = UInt32(digits, radix: 16),
                   let scalar = UnicodeScalar(scalarValue) {
                    result.unicodeScalars.append(scalar)
                    index = digitsEnd
                    continue
                }
                result.append("\\")
                result.append(escape)
                index = digitsStart
                continue
            default:
                // Keep invalid or unsupported YAML escapes losslessly. The official
                // cloudflared validation step will still reject an invalid scalar.
                result.append("\\")
                result.append(escape)
            }
            index = value.index(after: escapeIndex)
        }

        return result
    }
}

private enum YAMLTopLevelScalarLine {
    static func rawValue(for key: String, in line: String) -> String? {
        guard line.first?.isWhitespace != true else { return nil }

        guard let colon = line.firstIndex(of: ":") else { return nil }
        let spelling = line[..<colon].trimmingCharacters(in: .whitespaces)
        guard YAMLScalar.decode(spelling) == key else { return nil }
        let value = line[line.index(after: colon)...]
        guard value.isEmpty || value.first?.isWhitespace == true else { return nil }
        return String(value)
    }

    static func matches(_ key: String, in line: String) -> Bool {
        rawValue(for: key, in: line) != nil
    }
}

struct CloudflaredConfigParser: Sendable {
    func parse(contents: String, sourceURL: URL? = nil) throws -> CloudflaredConfigDocument {
        let normalizedContents = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalizedContents.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }

        if lines.contains(where: { line in
            line.prefix(while: { $0 == " " || $0 == "\t" }).contains("\t")
        }) {
            throw ConfigParsingError.malformedIngress("配置使用了 Tab 缩进；请改用空格后再导入，以免保存时破坏结构。")
        }

        var hasDocument = false
        var endedDocument = false
        var ingressHeader: Int?
        for (index, line) in lines.enumerated() where line.first?.isWhitespace != true {
            let content = splitTrailingComment(line).value.trimmingCharacters(in: .whitespaces)
            if content.isEmpty || content.hasPrefix("%") { continue }
            if endedDocument || (content == "---" && hasDocument) {
                throw ConfigParsingError.malformedIngress("配置包含多个 YAML 文档。请将要编辑的 Tunnel 单独保存为一份配置。")
            }
            hasDocument = true
            if content == "..." { endedDocument = true }
            if YAMLTopLevelScalarLine.matches("<<", in: line) {
                throw ConfigParsingError.malformedIngress("顶层配置使用了 YAML 合并键，请展开字段后再导入。")
            }
            if let raw = YAMLTopLevelScalarLine.rawValue(for: "ingress", in: line) {
                guard ingressHeader == nil, splitTrailingComment(raw).value.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw ConfigParsingError.malformedIngress("需要一个使用块列表的 ingress 字段。")
                }
                ingressHeader = index
            }
        }
        guard let ingressIndex = ingressHeader else { throw ConfigParsingError.missingIngress }

        let ingressIndent = leadingWhitespaceCount(lines[ingressIndex])
        var endIndex = lines.endIndex
        if ingressIndex + 1 < lines.endIndex {
            for index in (ingressIndex + 1)..<lines.endIndex {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty,
                   !trimmed.hasPrefix("#"),
                   leadingWhitespaceCount(lines[index]) <= ingressIndent,
                   trimmed != "-", !trimmed.hasPrefix("- ") {
                    endIndex = index
                    break
                }
            }
        }

        let prefix = Array(lines[..<ingressIndex])
        let body = Array(lines[(ingressIndex + 1)..<endIndex])
        let suffix = endIndex < lines.endIndex ? Array(lines[endIndex...]) : []
        let parsedBody = try parseIngressBody(body, parentIndent: ingressIndent)

        var document = CloudflaredConfigDocument(
            sourceURL: sourceURL,
            tunnel: try scalarValue(for: "tunnel", in: prefix + suffix),
            credentialsFile: try scalarValue(for: "credentials-file", in: prefix + suffix),
            ingress: parsedBody.rules,
            prefixLines: prefix,
            suffixLines: suffix,
            ingressLeadingLines: parsedBody.leadingLines,
            ingressHeaderLine: lines[ingressIndex],
            ingressRuleIndent: parsedBody.ruleIndent
        )
        document.originCertificate = try scalarValue(for: "origincert", in: prefix + suffix)
        document.logLevel = try scalarValue(for: "loglevel", in: prefix + suffix)
        return document
    }

    private func parseIngressBody(
        _ lines: [String],
        parentIndent: Int
    ) throws -> (rules: [IngressRule], leadingLines: [String], ruleIndent: Int) {
        var rules: [IngressRule] = []
        var leadingLines: [String] = []
        var current: ParsedRule?
        let ruleIndent = lines.compactMap { line -> Int? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = leadingWhitespaceCount(line)
            guard indent >= parentIndent, trimmed == "-" || trimmed.hasPrefix("- ") else { return nil }
            return indent
        }.min()

        func finishCurrent(_ current: inout ParsedRule?, into rules: inout [IngressRule]) throws {
            guard let value = current else { return }
            guard let service = value.service, !service.isEmpty else {
                throw ConfigParsingError.malformedIngress("每条规则都需要设置 service。")
            }
            var rule = IngressRule(
                hostname: value.hostname?.isEmpty == false ? value.hostname : nil,
                path: value.path?.isEmpty == false ? value.path : nil,
                service: service,
                preservedLines: value.preservedLines,
                hostnameComment: value.hostnameComment,
                pathComment: value.pathComment,
                serviceComment: value.serviceComment
            )
            rule.fieldOffset = (value.fieldIndent ?? value.ruleIndent + 2) - value.ruleIndent
            rules.append(rule)
            current = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = leadingWhitespaceCount(line)
            let isRuleStart = indent == ruleIndent && (trimmed == "-" || trimmed.hasPrefix("- "))

            if isRuleStart {
                try finishCurrent(&current, into: &rules)
                current = ParsedRule(ruleIndent: indent)
                let afterDash = trimmed.dropFirst()
                let remainder = String(afterDash).trimmingCharacters(in: .whitespaces)
                if !remainder.isEmpty {
                    let fieldIndent = indent + 1 + afterDash.prefix(while: { $0 == " " }).count
                    if !remainder.hasPrefix("#") { current?.fieldIndent = fieldIndent }
                    guard remainder.hasPrefix("#") || isPlainMappingField(remainder) else {
                        throw ConfigParsingError.malformedIngress(
                            "规则首行只支持普通 key: value；暂不支持 YAML 锚点、别名、标签或流式写法。"
                        )
                    }
                    // A list item's first field shares the `-` line. Unknown fields must
                    // be preserved as fields of this map, not as a second list item when
                    // the rule is serialized after the editable fields.
                    let preservedFieldLine = String(repeating: " ", count: fieldIndent) + remainder
                    try applyKnownField(remainder, originalLine: preservedFieldLine, to: &current!)
                }
                continue
            }

            guard var value = current else {
                leadingLines.append(line)
                continue
            }

            if value.fieldIndent == nil, !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                guard indent > value.ruleIndent else { throw ConfigParsingError.malformedIngress("规则字段缩进无效。") }
                value.fieldIndent = indent
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                value.preservedLines.append(line)
            } else if indent == value.fieldIndent {
                try applyKnownField(trimmed, originalLine: line, to: &value)
            } else if value.previousFieldIsEditable {
                throw ConfigParsingError.malformedIngress("hostname、path 和 service 需要使用单行值。请展开多行字段后再导入。")
            } else {
                value.preservedLines.append(line)
            }
            current = value
        }
        try finishCurrent(&current, into: &rules)
        return (rules, leadingLines, ruleIndent ?? parentIndent + 2)
    }

    private func isPlainMappingField(_ field: String) -> Bool {
        guard let colonIndex = field.firstIndex(of: ":") else { return false }
        let key = YAMLScalar.decode(field[..<colonIndex].trimmingCharacters(in: .whitespaces))
        guard !key.isEmpty,
              key == "<<" || key.unicodeScalars.allSatisfy({ scalar in
                  (48...57).contains(scalar.value)
                      || (65...90).contains(scalar.value)
                      || (97...122).contains(scalar.value)
                      || scalar.value == 45
                      || scalar.value == 95
              }) else {
            return false
        }

        let valueStart = field.index(after: colonIndex)
        return valueStart == field.endIndex || field[valueStart].isWhitespace
    }

    private struct ParsedRule {
        let ruleIndent: Int
        var fieldIndent: Int?
        var previousFieldIsEditable = false
        var hostname: String?
        var path: String?
        var service: String?
        var preservedLines: [String] = []
        var hostnameComment: String?
        var pathComment: String?
        var serviceComment: String?
    }

    private func applyKnownField(
        _ field: String,
        originalLine: String,
        to rule: inout ParsedRule
    ) throws {
        if YAMLTopLevelScalarLine.matches("<<", in: field) {
            throw ConfigParsingError.malformedIngress("规则使用了 YAML 合并键。请先展开合并的字段后再导入。")
        }
        rule.previousFieldIsEditable = true
        if let value = try parsedField("hostname", from: field) {
            guard rule.hostname == nil else { throw ConfigParsingError.malformedIngress("同一条规则包含重复的 hostname。") }
            rule.hostname = value.value
            rule.hostnameComment = value.trailingComment
        } else if let value = try parsedField("path", from: field) {
            guard rule.path == nil else { throw ConfigParsingError.malformedIngress("同一条规则包含重复的 path。") }
            rule.path = value.value
            rule.pathComment = value.trailingComment
        } else if let value = try parsedField("service", from: field) {
            guard rule.service == nil else { throw ConfigParsingError.malformedIngress("同一条规则包含重复的 service。") }
            rule.service = value.value
            rule.serviceComment = value.trailingComment
        } else {
            rule.previousFieldIsEditable = false
            rule.preservedLines.append(originalLine)
        }
    }

    private func scalarValue(for key: String, in lines: [String]) throws -> String? {
        var result: String?
        for (index, line) in lines.enumerated() {
            guard let value = try parsedField(key, from: line) else { continue }
            let next = lines.dropFirst(index + 1).first {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("#")
            }
            if let next, next.first?.isWhitespace == true {
                throw ConfigParsingError.malformedIngress("\(key) 需要使用单行值。")
            }
            guard result == nil else { throw ConfigParsingError.malformedIngress("重复的顶层字段 \(key)。") }
            result = value.value
        }
        return result?.isEmpty == false ? result : nil
    }

    private struct ParsedField {
        let value: String
        let trailingComment: String?
    }

    private func parsedField(_ key: String, from field: String) throws -> ParsedField? {
        guard let raw = YAMLTopLevelScalarLine.rawValue(for: key, in: field) else { return nil }
        let parts = splitTrailingComment(raw.trimmingCharacters(in: .whitespaces))
        if let first = parts.value.first, "*&!>|[{".contains(first) {
            throw ConfigParsingError.malformedIngress("\(key) 使用了别名、锚点或复杂 YAML 值。请在文本编辑器中修改这份配置，或将该字段改为单行字符串后再导入。")
        }
        let isNull = ["~", "null", "Null", "NULL"].contains(parts.value)
        return ParsedField(value: isNull ? "" : YAMLScalar.decode(parts.value), trailingComment: parts.comment)
    }

    private func splitTrailingComment(_ raw: String) -> (value: String, comment: String?) {
        var isInsideSingleQuote = false
        var isInsideDoubleQuote = false
        var isEscaped = false
        var previousWasWhitespace = true

        for index in raw.indices {
            let character = raw[index]
            if isInsideDoubleQuote, character == "\\", !isEscaped {
                isEscaped = true
                previousWasWhitespace = false
                continue
            }
            if character == "'", !isInsideDoubleQuote {
                isInsideSingleQuote.toggle()
            } else if character == "\"", !isInsideSingleQuote, !isEscaped {
                isInsideDoubleQuote.toggle()
            } else if character == "#", !isInsideSingleQuote, !isInsideDoubleQuote, previousWasWhitespace {
                let value = String(raw[..<index]).trimmingCharacters(in: .whitespaces)
                return (value, String(raw[index...]))
            }
            previousWasWhitespace = character.isWhitespace
            isEscaped = false
        }
        return (raw, nil)
    }

    private func leadingWhitespaceCount(_ line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }
}

struct CloudflaredConfigSerializer: Sendable {
    func serialize(_ document: CloudflaredConfigDocument) -> String {
        var prefixLines = document.prefixLines
        var suffixLines = document.suffixLines
        let normalizedTunnel = normalized(document.tunnel)
        let tunnelChanged = normalizedTunnel != normalized(document.originalTunnel)
        let tunnelExists = containsTopLevelScalar("tunnel", in: prefixLines)
            || containsTopLevelScalar("tunnel", in: suffixLines)

        if normalizedTunnel != nil || tunnelChanged {
            let prefixResult = replacingTopLevelScalar(
                "tunnel",
                value: normalizedTunnel,
                in: prefixLines
            )
            prefixLines = prefixResult.lines
            var tunnelWasFound = prefixResult.found
            if !tunnelWasFound {
                let suffixResult = replacingTopLevelScalar(
                    "tunnel",
                    value: normalizedTunnel,
                    in: suffixLines
                )
                suffixLines = suffixResult.lines
                tunnelWasFound = suffixResult.found
            }
            if !tunnelWasFound, let normalizedTunnel {
                insertTopLevelScalar(
                    "tunnel",
                    value: normalizedTunnel,
                    into: &prefixLines
                )
            }
        } else if !tunnelExists, let normalizedTunnel {
            insertTopLevelScalar(
                "tunnel",
                value: normalizedTunnel,
                into: &prefixLines
            )
        }

        var lines = prefixLines
        lines.append(document.ingressHeaderLine)
        lines.append(contentsOf: document.ingressLeadingLines)
        let ruleIndent = String(repeating: " ", count: document.ingressRuleIndent)
        for rule in document.ingress {
            let fieldIndent = ruleIndent + String(repeating: " ", count: rule.fieldOffset)
            let firstFieldPrefix = rule.fieldOffset == 1
                ? ruleIndent + "-\n" + fieldIndent
                : ruleIndent + "-" + String(repeating: " ", count: rule.fieldOffset - 1)
            var fields: [(key: String, value: String, comment: String?)] = []
            if let hostname = normalized(rule.hostname) {
                fields.append(("hostname", hostname, rule.hostnameComment))
            }
            if let path = normalized(rule.path) {
                fields.append(("path", path, rule.pathComment))
            }
            fields.append((
                "service",
                rule.service.trimmingCharacters(in: .whitespacesAndNewlines),
                rule.serviceComment
            ))

            if let first = fields.first {
                lines.append("\(firstFieldPrefix)\(first.key): \(quoted(first.value))\(formatted(first.comment))")
                for field in fields.dropFirst() {
                    lines.append("\(fieldIndent)\(field.key): \(quoted(field.value))\(formatted(field.comment))")
                }
            }
            lines.append(contentsOf: rule.preservedLines)
        }
        lines.append(contentsOf: suffixLines)
        return lines.joined(separator: "\n") + "\n"
    }

    private func containsTopLevelScalar(_ key: String, in lines: [String]) -> Bool {
        lines.contains { YAMLTopLevelScalarLine.matches(key, in: $0) }
    }

    private func replacingTopLevelScalar(
        _ key: String,
        value: String?,
        in lines: [String]
    ) -> (lines: [String], found: Bool) {
        guard let index = lines.firstIndex(where: {
            YAMLTopLevelScalarLine.matches(key, in: $0)
        }) else {
            return (lines, false)
        }

        var result = lines
        guard let value else {
            result.remove(at: index)
            return (result, true)
        }
        let comment = trailingComment(in: result[index])
        result[index] = "\(key): \(quoted(value))\(formatted(comment))"
        return (result, true)
    }

    private func insertTopLevelScalar(
        _ key: String,
        value: String,
        into lines: inout [String]
    ) {
        let insertionIndex = lines.lastIndex(where: {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }).map { lines.index(after: $0) } ?? lines.startIndex
        lines.insert("\(key): \(quoted(value))", at: insertionIndex)
    }

    private func trailingComment(in line: String) -> String? {
        var singleQuoted = false
        var doubleQuoted = false
        var escaped = false
        var previousWasWhitespace = true

        for index in line.indices {
            let character = line[index]
            if doubleQuoted, character == "\\", !escaped {
                escaped = true
                previousWasWhitespace = false
                continue
            }
            if character == "'", !doubleQuoted {
                singleQuoted.toggle()
            } else if character == "\"", !singleQuoted, !escaped {
                doubleQuoted.toggle()
            } else if character == "#", !singleQuoted, !doubleQuoted, previousWasWhitespace {
                return String(line[index...])
            }
            previousWasWhitespace = character.isWhitespace
            escaped = false
        }
        return nil
    }

    private func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private func quoted(_ value: String) -> String {
        if value.unicodeScalars.contains(where: { scalar in
            scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) ||
                scalar.value == 0x2028 || scalar.value == 0x2029
        }) {
            return doubleQuoted(value)
        }
        return "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private func doubleQuoted(_ value: String) -> String {
        var encoded = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x00: encoded += "\\0"
            case 0x07: encoded += "\\a"
            case 0x08: encoded += "\\b"
            case 0x09: encoded += "\\t"
            case 0x0A: encoded += "\\n"
            case 0x0B: encoded += "\\v"
            case 0x0C: encoded += "\\f"
            case 0x0D: encoded += "\\r"
            case 0x1B: encoded += "\\e"
            case 0x22: encoded += "\\\""
            case 0x5C: encoded += "\\\\"
            case 0x85: encoded += "\\N"
            case 0xA0: encoded += "\\_"
            case 0x2028: encoded += "\\L"
            case 0x2029: encoded += "\\P"
            case 0x01...0x1F, 0x7F...0x9F:
                encoded += String(format: "\\x%02X", scalar.value)
            default:
                encoded.unicodeScalars.append(scalar)
            }
        }
        return "\"\(encoded)\""
    }

    private func formatted(_ comment: String?) -> String {
        guard let comment, !comment.isEmpty else { return "" }
        return " \(comment)"
    }
}

enum ConfigurationActivationPlanner {
    static func routableHostnames(in document: CloudflaredConfigDocument) -> [String] {
        var seen = Set<String>()
        var hostnames: [String] = []
        for rule in document.ingress where !rule.isCatchAll {
            guard let hostname = normalizedHostname(rule.hostname) else { continue }
            if seen.insert(hostname.lowercased()).inserted {
                hostnames.append(hostname)
            }
        }
        return hostnames
    }

    static func addedHostnames(
        from previous: CloudflaredConfigDocument?,
        to current: CloudflaredConfigDocument
    ) -> [String] {
        let previousHosts = Set((previous.map { routableHostnames(in: $0) } ?? []).map { $0.lowercased() })
        return routableHostnames(in: current).filter { !previousHosts.contains($0.lowercased()) }
    }

    private struct IngressRouteSignature: Equatable {
        let hostname: String
        let path: String
        let service: String
    }

    private static func ingressRoutes(in document: CloudflaredConfigDocument) -> [IngressRouteSignature] {
        document.ingress
            .map { rule in
                IngressRouteSignature(
                    hostname: rule.hostname?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "",
                    path: rule.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                    service: rule.service.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
    }

    static func uniqueHostnames(_ hostnames: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for hostname in hostnames {
            guard let clean = normalizedHostname(hostname) else { continue }
            if seen.insert(clean.lowercased()).inserted {
                unique.append(clean)
            }
        }
        return unique
    }

    static func plan(
        previous: CloudflaredConfigDocument?,
        current: CloudflaredConfigDocument,
        dnsHostnames: [String],
        tunnelName: String?,
        connectorIsActive: Bool,
        canStartConnector: Bool,
        expectedTunnelID: UUID? = nil
    ) -> ConfigurationActivationPlan {
        let cleanTunnel = tunnelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usableTunnel = !cleanTunnel.isEmpty && !cleanTunnel.hasPrefix("-")
        let revision = UUID()
        let dnsPlans = usableTunnel
            ? uniqueHostnames(dnsHostnames).map {
                DNSRoutePlan(tunnelName: cleanTunnel, hostname: $0, accountArguments: current.accountArguments, expectedTunnelID: expectedTunnelID, revision: revision)
            }
            : []
        let routesChanged = previous.map { ingressRoutes(in: $0) } != ingressRoutes(in: current)

        let connectorAction: ConfigurationActivationPlan.ConnectorFollowUp?
        if usableTunnel, routesChanged {
            if connectorIsActive {
                connectorAction = .restart(tunnelName: cleanTunnel)
            } else if canStartConnector, !dnsPlans.isEmpty {
                connectorAction = .start(tunnelName: cleanTunnel)
            } else {
                connectorAction = nil
            }
        } else {
            connectorAction = nil
        }

        return ConfigurationActivationPlan(dnsPlans: dnsPlans, connectorAction: connectorAction)
    }

    private static func normalizedHostname(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value == "*" ? nil : value
    }
}
