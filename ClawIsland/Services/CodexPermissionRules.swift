import Foundation

struct CodexPermissionRules {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    @discardableResult
    func persistAlwaysAllowRule(for event: PermissionRequestEvent) -> Bool {
        if let mcpTool = Self.mcpToolApprovalTarget(for: event) {
            return persistMCPToolApproval(serverID: mcpTool.serverID, toolName: mcpTool.toolName, event: event)
        }

        guard let pattern = Self.prefixPattern(for: event), !pattern.isEmpty else {
            return false
        }

        let rulesDirectory = Self.codexHome(for: event) + "/rules"
        let targets = [
            (rulesDirectory + "/clawisland.rules", Self.ruleBlock(for: pattern)),
            (rulesDirectory + "/default.rules", Self.singleLineRule(for: pattern) + "\n"),
        ]

        do {
            try fileManager.createDirectory(atPath: rulesDirectory, withIntermediateDirectories: true)

            for (rulesPath, block) in targets {
                let existing = (try? String(contentsOfFile: rulesPath, encoding: .utf8)) ?? ""
                if Self.containsAllowRule(for: pattern, in: existing) {
                    continue
                }

                let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
                try (existing + separator + block).write(toFile: rulesPath, atomically: true, encoding: .utf8)
            }

            return true
        } catch {
            return false
        }
    }

    func hasAlwaysAllowRule(for event: PermissionRequestEvent) -> Bool {
        guard event.agent == .codex,
              let pattern = Self.prefixPattern(for: event),
              !pattern.isEmpty else {
            return false
        }

        let rulesDirectory = Self.codexHome(for: event) + "/rules"
        for filename in ["default.rules", "clawisland.rules", "codeisland.rules"] {
            let path = rulesDirectory + "/" + filename
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
                continue
            }
            if Self.containsAllowRule(for: pattern, in: contents) {
                return true
            }
        }

        return false
    }

    private func persistMCPToolApproval(serverID: String, toolName: String, event: PermissionRequestEvent) -> Bool {
        let configPath = Self.codexHome(for: event) + "/config.toml"
        let configDirectory = (configPath as NSString).deletingLastPathComponent
        let tablePath = ["mcp_servers", serverID, "tools", toolName]

        do {
            try fileManager.createDirectory(atPath: configDirectory, withIntermediateDirectories: true)
            let existing = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
            let updated = Self.configWithMCPToolApproval(
                existing,
                tablePath: tablePath,
                comment: #"Added by ClawIsland when "Always Allow" is clicked for a Codex MCP tool."#
            )
            try updated.write(toFile: configPath, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    static func prefixPattern(for event: PermissionRequestEvent) -> [String]? {
        if let suggested = findSuggestedPrefixRule(in: event.toolInput) {
            return suggested
        }

        if let suggestions = event.permissionSuggestions {
            for suggestion in suggestions {
                if let suggested = findSuggestedPrefixRule(in: suggestion) {
                    return suggested
                }
            }
        }

        guard let command = event.toolInput["command"]?.description ?? event.toolInput["cmd"]?.description else {
            return nil
        }

        return shellPrefix(from: command, maxTokens: 3)
    }

    static func mcpToolApprovalTarget(for event: PermissionRequestEvent) -> (serverID: String, toolName: String)? {
        guard event.agent == .codex, event.toolName.hasPrefix("mcp__") else {
            return nil
        }

        let rest = String(event.toolName.dropFirst("mcp__".count))
        guard let separator = rest.range(of: "__") else { return nil }
        let serverID = String(rest[..<separator.lowerBound])
        let toolName = String(rest[separator.upperBound...])
        guard !serverID.isEmpty, !toolName.isEmpty else { return nil }
        return (serverID, toolName)
    }

    private static func codexHome(for event: PermissionRequestEvent) -> String {
        if let raw = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            if raw == "~" { return NSHomeDirectory() }
            if raw.hasPrefix("~/") { return NSHomeDirectory() + "/" + String(raw.dropFirst(2)) }
            return raw
        }

        if let transcriptPath = event.transcriptPath,
           let range = transcriptPath.range(of: "/sessions/") {
            return String(transcriptPath[..<range.lowerBound])
        }

        return NSHomeDirectory() + "/.codex"
    }

    private static func patternLine(for pattern: [String]) -> String {
        "pattern = [\(pattern.map(quotedRuleString).joined(separator: ", "))]"
    }

    private static func ruleBlock(for pattern: [String]) -> String {
        """
        # Added by ClawIsland when "Always Allow" is clicked for Codex.
        prefix_rule(
            \(patternLine(for: pattern)),
            decision = "allow",
            justification = "Allowed from ClawIsland Always Allow",
        )

        """
    }

    private static func singleLineRule(for pattern: [String]) -> String {
        "prefix_rule(pattern=[\(pattern.map(quotedRuleString).joined(separator: ", "))], decision=\"allow\")"
    }

    private static func containsAllowRule(for pattern: [String], in contents: String) -> Bool {
        let normalized = tomlWhitespaceNormalized(contents)
        let patternExpression = "pattern=[\(pattern.map(quotedRuleString).joined(separator: ","))]"
        return normalized.contains(patternExpression) && normalized.contains(#"decision="allow""#)
    }

    private static func tomlWhitespaceNormalized(_ contents: String) -> String {
        var result = ""
        var quote: Character?
        var escaping = false

        for char in contents {
            if let activeQuote = quote {
                result.append(char)
                if escaping {
                    escaping = false
                } else if activeQuote == "\"", char == "\\" {
                    escaping = true
                } else if char == activeQuote {
                    quote = nil
                }
                continue
            }

            if char == "\"" || char == "'" {
                quote = char
                result.append(char)
            } else if !char.isWhitespace {
                result.append(char)
            }
        }

        return result
    }

    private static func quotedRuleString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func findSuggestedPrefixRule(in value: JSONValue?) -> [String]? {
        guard let value else { return nil }

        switch value {
        case .object(let dictionary):
            for key in ["prefix_rule", "prefixRule"] {
                if let pattern = stringArray(from: dictionary[key]) {
                    return pattern
                }
            }
            for nested in dictionary.values {
                if let pattern = findSuggestedPrefixRule(in: nested) {
                    return pattern
                }
            }
        case .array(let array):
            for nested in array {
                if let pattern = findSuggestedPrefixRule(in: nested) {
                    return pattern
                }
            }
        default:
            break
        }

        return nil
    }

    private static func stringArray(from value: JSONValue?) -> [String]? {
        guard let value else { return nil }

        if case .array(let array) = value {
            let strings = array.compactMap { item -> String? in
                if case .string(let value) = item { return value }
                return nil
            }
            return strings.count == array.count && !strings.isEmpty ? strings : nil
        }

        if case .object(let dictionary) = value {
            return stringArray(from: dictionary["pattern"])
        }

        return nil
    }

    private static func shellPrefix(from command: String, maxTokens: Int) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false
        var index = command.startIndex

        func appendCurrentToken() {
            guard !current.isEmpty else { return }
            tokens.append(current)
            current = ""
        }

        while index < command.endIndex {
            let char = command[index]
            let next = command.index(after: index)

            if escaping {
                current.append(char)
                escaping = false
                index = next
                continue
            }

            if char == "\\" {
                escaping = true
                index = next
                continue
            }

            if let activeQuote = quote {
                if char == activeQuote {
                    quote = nil
                } else {
                    current.append(char)
                }
                index = next
                continue
            }

            if char == "'" || char == "\"" {
                quote = char
                index = next
                continue
            }

            if char == "$", next < command.endIndex, command[next] == "(" {
                appendCurrentToken()
                break
            }

            if char == "\n" || char == "|" || char == ";" || char == "<" || char == ">" || char == "&" {
                appendCurrentToken()
                break
            }

            if char.isWhitespace {
                appendCurrentToken()
                if tokens.count >= maxTokens {
                    break
                }
            } else {
                current.append(char)
            }

            index = next
        }

        appendCurrentToken()

        let prefix = Array(tokens.prefix(maxTokens))
        guard !prefix.isEmpty, !looksLikeEnvironmentAssignment(prefix[0]) else {
            return nil
        }
        return prefix
    }

    private static func looksLikeEnvironmentAssignment(_ token: String) -> Bool {
        guard let equalsIndex = token.firstIndex(of: "="), equalsIndex != token.startIndex else {
            return false
        }
        let name = token[..<equalsIndex]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func configWithMCPToolApproval(_ contents: String, tablePath: [String], comment: String) -> String {
        var lines = contents.components(separatedBy: .newlines)
        if contents.hasSuffix("\n") {
            lines.removeLast()
        }

        if let headerIndex = lines.firstIndex(where: { tomlTableSegments(from: $0) == tablePath }) {
            let endIndex = lines[(headerIndex + 1)...].firstIndex(where: { tomlTableSegments(from: $0) != nil })
                ?? lines.endIndex
            if let approvalIndex = lines[(headerIndex + 1)..<endIndex].firstIndex(where: { tomlKey(from: $0) == "approval_mode" }) {
                lines[approvalIndex] = #"approval_mode = "approve""#
            } else {
                lines.insert(#"approval_mode = "approve""#, at: headerIndex + 1)
            }
        } else {
            if !lines.isEmpty, lines.last?.isEmpty == false {
                lines.append("")
            }
            lines.append("# \(comment)")
            lines.append("[\(tablePath.map(tomlKeySegment).joined(separator: "."))]")
            lines.append(#"approval_mode = "approve""#)
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private static func tomlKey(from line: String) -> String? {
        let stripped = stripTomlComment(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let equals = stripped.firstIndex(of: "=") else { return nil }
        return String(stripped[..<equals]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tomlTableSegments(from line: String) -> [String]? {
        let trimmed = stripTomlComment(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              trimmed.hasSuffix("]"),
              !trimmed.hasPrefix("[[") else {
            return nil
        }

        let body = String(trimmed.dropFirst().dropLast())
        var segments: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        func appendSegment() {
            let segment = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty {
                segments.append(segment)
            }
            current = ""
        }

        for char in body {
            if let activeQuote = quote {
                if escaping {
                    current.append(char)
                    escaping = false
                } else if activeQuote == "\"", char == "\\" {
                    escaping = true
                } else if char == activeQuote {
                    quote = nil
                } else {
                    current.append(char)
                }
                continue
            }

            if char == "\"" || char == "'" {
                quote = char
            } else if char == "." {
                appendSegment()
            } else {
                current.append(char)
            }
        }
        appendSegment()
        return segments.isEmpty ? nil : segments
    }

    private static func tomlKeySegment(_ value: String) -> String {
        if value.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
            return value
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func stripTomlComment(_ line: String) -> String {
        var result = ""
        var quote: Character?
        var escaping = false

        for char in line {
            if let activeQuote = quote {
                result.append(char)
                if escaping {
                    escaping = false
                } else if activeQuote == "\"", char == "\\" {
                    escaping = true
                } else if char == activeQuote {
                    quote = nil
                }
                continue
            }

            if char == "#" {
                break
            }
            if char == "\"" || char == "'" {
                quote = char
            }
            result.append(char)
        }

        return result
    }
}
