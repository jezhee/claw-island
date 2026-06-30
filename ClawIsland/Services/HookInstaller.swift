import Foundation

/// Installs the ClawBridge binary to a stable path and registers it
/// in ~/.claude/settings.json for all relevant hook events.
struct HookInstaller {

    /// Stable install location for the Claude bridge binary
    static let bridgeInstallPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".claw-island/bin/claw-bridge")

    /// Stable install location for the Codex bridge binary
    static let codexBridgeInstallPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".claw-island/bin/claw-codex-bridge")

    // Claude Code hook events.
    // PermissionRequest needs a 24h timeout since it blocks until user responds.
    // Others are fire-and-forget.
    private static let claudeHookEvents: [(name: String, timeout: Int?)] = [
        ("PermissionRequest",  86400),   // blocks — long timeout
        ("PreToolUse",         nil),
        ("PostToolUse",        nil),
        ("PostToolUseFailure", nil),
        ("Notification",       nil),
        ("SessionStart",       nil),
        ("SessionEnd",         nil),
        ("Stop",               nil),
        ("StopFailure",        nil),
        ("SubagentStart",      nil),
        ("SubagentStop",       nil),
        ("UserPromptSubmit",   nil),
        ("PreCompact",         nil),
        ("PostCompact",        nil),
    ]

    // Codex hook events.
    // PermissionRequest blocks until ClawIsland returns the user's decision.
    private static let codexHookEvents: [(name: String, timeout: Int?)] = [
        ("PermissionRequest", 86400),
        ("SessionStart",     nil),
        // Codex Desktop command approvals are surfaced before execution.
        // Keep this long enough for ClawIsland to collect an allow/deny decision.
        ("PreToolUse",       86400),
        ("PostToolUse",      nil),
        ("UserPromptSubmit", nil),
        ("Stop",             nil),
        ("SessionEnd",       nil),
    ]

    // MARK: - Public API

    /// Copy Claude bridge binary to stable path and update ~/.claude/settings.json.
    static func install(bridgeSourcePath sourcePath: String) throws {
        try installBinary(from: sourcePath, to: bridgeInstallPath)
        try registerClaudeHooks()
    }

    /// Copy Codex bridge binary and register hooks. Picks `hooks.json` or
    /// `config.toml` based on what the user already uses, and cleans up the
    /// other file so Codex doesn't warn about duplicate hook sources.
    static func installCodex(bridgeSourcePath sourcePath: String) throws {
        try installBinary(from: sourcePath, to: codexBridgeInstallPath)

        switch codexHookTarget() {
        case .configToml:
            try writeCodexHooksToConfigToml()
            try? deregisterCodexHooks()
            cleanupCodexHooksJsonIfEmpty()
        case .hooksJson:
            try registerCodexHooks()
            try? removeManagedBlockFromConfigToml()
        }

        try enableCodexHooksFeature()
        if configTomlHasManagedBlock() {
            trustCodexHooksViaAppServer()
        }
    }

    static func uninstall() throws {
        try deregisterClaudeHooks()
    }

    static func uninstallCodex() throws {
        try? deregisterCodexHooks()
        cleanupCodexHooksJsonIfEmpty()
        try? removeManagedBlockFromConfigToml()
    }

    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: bridgeInstallPath)
    }

    static var isCodexInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: codexBridgeInstallPath)
    }

    /// Check whether all required Claude hooks are registered.
    static func validateHooks() -> Bool {
        let settingsURL = claudeSettingsURL()
        let settings = readSettings(at: settingsURL)
        let hooks = settings["hooks"] as? [String: Any] ?? [:]

        for (event, _) in claudeHookEvents {
            guard let entries = hooks[event] as? [[String: Any]],
                  entries.contains(where: isClaIslandEntry) else {
                return false
            }
        }
        return true
    }

    /// Check whether Codex hooks are registered (in either hooks.json or
    /// config.toml) and the feature flag is enabled.
    static func validateCodexHooks() -> Bool {
        let jsonRegistered = codexHooksJsonHasAllEntries()
        let tomlRegistered = configTomlHasManagedBlock()
        let trusted = !tomlRegistered || configTomlHasTrustedCodexApprovalHooks()
        return (jsonRegistered || tomlRegistered) && isCodexHooksEnabled() && trusted
    }

    private static func codexHooksJsonHasAllEntries() -> Bool {
        let hooksURL = codexHooksURL()
        guard FileManager.default.fileExists(atPath: hooksURL.path) else { return false }
        let hooks = readJSON(at: hooksURL)
        let hookEntries = hooks["hooks"] as? [String: Any] ?? [:]
        for (event, _) in codexHookEvents {
            guard let entries = hookEntries[event] as? [[String: Any]],
                  entries.contains(where: isCodexIslandEntry) else {
                return false
            }
        }
        return true
    }

    // MARK: - Binary installation

    private static func installBinary(from sourcePath: String, to destPath: String) throws {
        let fm = FileManager.default
        let dir = (destPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // Only overwrite if source is newer (avoids re-copying on every launch)
        let srcAttrs = try fm.attributesOfItem(atPath: sourcePath)
        let srcMod = srcAttrs[.modificationDate] as? Date ?? .distantPast

        if fm.fileExists(atPath: destPath) {
            let dstAttrs = (try? fm.attributesOfItem(atPath: destPath)) ?? [:]
            let dstMod = dstAttrs[.modificationDate] as? Date ?? .distantPast
            if srcMod <= dstMod { return }   // already up to date
            try fm.removeItem(atPath: destPath)
        }

        try fm.copyItem(atPath: sourcePath, toPath: destPath)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destPath)
    }

    // MARK: - Claude hooks registration

    private static func registerClaudeHooks() throws {
        let settingsURL = claudeSettingsURL()

        var settings = readSettings(at: settingsURL)
        var hooks = settings["hooks"] as? [String: Any] ?? [:]

        for (event, timeout) in claudeHookEvents {
            var entries = hooks[event] as? [[String: Any]] ?? []
            entries.removeAll { isClaIslandEntry($0) }

            if event == "PermissionRequest" {
                entries.removeAll { isCompetingPermissionBridge($0) }
            }

            var hookEntry: [String: Any] = [
                "type": "command",
                "command": bridgeInstallPath,
            ]
            if let t = timeout { hookEntry["timeout"] = t }

            let matcher: [String: Any] = [
                "matcher": "*",
                "hooks": [hookEntry],
            ]
            entries.append(matcher)
            hooks[event] = entries
        }

        settings["hooks"] = hooks
        try writeSettings(settings, to: settingsURL)
    }

    private static func deregisterClaudeHooks() throws {
        let settingsURL = claudeSettingsURL()
        var settings = readSettings(at: settingsURL)
        guard var hooks = settings["hooks"] as? [String: Any] else { return }

        for (event, _) in claudeHookEvents {
            if var entries = hooks[event] as? [[String: Any]] {
                entries.removeAll { isClaIslandEntry($0) }
                hooks[event] = entries.isEmpty ? nil : entries
            }
        }
        settings["hooks"] = hooks
        try writeSettings(settings, to: settingsURL)
    }

    // MARK: - Codex hooks registration

    private static func registerCodexHooks() throws {
        let hooksURL = codexHooksURL()
        var hooks = readJSON(at: hooksURL)
        var hookEntries = hooks["hooks"] as? [String: Any] ?? [:]

        for (event, timeout) in codexHookEvents {
            var entries = hookEntries[event] as? [[String: Any]] ?? []
            entries.removeAll { isCodexIslandEntry($0) }
            if event == "PermissionRequest" {
                entries.removeAll { isCompetingCodexPermissionBridge($0) }
            }

            let hookEntry: [String: Any] = [
                "type": "command",
                "command": codexBridgeInstallPath,
                "timeout": timeout ?? 5,
            ]

            let matcher: [String: Any] = [
                "matcher": ".*",
                "hooks": [hookEntry],
            ]
            entries.append(matcher)
            hookEntries[event] = entries
        }

        hooks["hooks"] = hookEntries
        try writeJSON(hooks, to: hooksURL)
    }

    private static func deregisterCodexHooks() throws {
        let hooksURL = codexHooksURL()
        var hooks = readJSON(at: hooksURL)
        guard var hookEntries = hooks["hooks"] as? [String: Any] else { return }

        for (event, _) in codexHookEvents {
            if var entries = hookEntries[event] as? [[String: Any]] {
                entries.removeAll { isCodexIslandEntry($0) }
                hookEntries[event] = entries.isEmpty ? nil : entries
            }
        }
        hooks["hooks"] = hookEntries
        try writeJSON(hooks, to: hooksURL)
    }

    // MARK: - Codex hook target selection & config.toml managed block

    private enum CodexHookTarget { case hooksJson, configToml }

    private static let codexConfigSentinelStart = "# >>> claw-island codex hooks (managed) >>>"
    private static let codexConfigSentinelEnd = "# <<< claw-island codex hooks (managed) <<<"

    /// Decide where Codex hooks should live. If the user (or new-version Codex)
    /// already declares `[hooks]` / `[[hooks.X]]` in config.toml outside our
    /// managed block, we follow them there. Otherwise default to hooks.json.
    private static func codexHookTarget() -> CodexHookTarget {
        configTomlHasNonManagedHooks() ? .configToml : .hooksJson
    }

    private static func configTomlHasNonManagedHooks() -> Bool {
        guard let content = try? String(contentsOf: codexConfigURL(), encoding: .utf8) else {
            return false
        }
        let stripped = removeManagedBlock(content)
        let pattern = #"(?m)^[ \t]*(\[hooks\]|\[\[hooks\.)"#
        return stripped.range(of: pattern, options: .regularExpression) != nil
    }

    private static func configTomlHasManagedBlock() -> Bool {
        guard let content = try? String(contentsOf: codexConfigURL(), encoding: .utf8) else {
            return false
        }
        guard content.contains(codexConfigSentinelStart),
              content.contains(codexConfigSentinelEnd) else {
            return false
        }
        return codexHookEvents.allSatisfy { event, _ in
            content.contains("[[hooks.\(event).hooks]]")
                && content.contains("command = \"\(codexBridgeInstallPath)\"")
        }
    }

    private static func renderCodexHooksTomlBlock() -> String {
        var lines: [String] = [codexConfigSentinelStart]
        for (event, timeout) in codexHookEvents {
            lines.append("[[hooks.\(event)]]")
            lines.append("[[hooks.\(event).hooks]]")
            lines.append("command = \"\(codexBridgeInstallPath)\"")
            lines.append("type = \"command\"")
            lines.append("timeout = \(timeout ?? 5)")
            lines.append("")
        }
        lines.append(codexConfigSentinelEnd)
        return lines.joined(separator: "\n")
    }

    private static func writeCodexHooksToConfigToml() throws {
        let url = codexConfigURL()
        var content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        content = removeManagedBlock(content)
        if !content.isEmpty && !content.hasSuffix("\n") { content += "\n" }
        if !content.isEmpty { content += "\n" }
        content += renderCodexHooksTomlBlock() + "\n"

        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func configTomlHasTrustedCodexApprovalHooks() -> Bool {
        guard configTomlHasManagedBlock(),
              let content = try? String(contentsOf: codexConfigURL(), encoding: .utf8) else {
            return false
        }

        let requiredEvents = ["permission_request", "pre_tool_use"]
        let lines = content.components(separatedBy: .newlines)
        return requiredEvents.allSatisfy { eventName in
            lines.contains { line in
                line.contains(#"[hooks.state.""#) && line.contains(eventName)
            }
        }
    }

    private static func trustCodexHooksViaAppServer() {
        guard let codexPath = codexExecutablePath() else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: codexPath)
        process.arguments = ["app-server", "--stdio"]
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())

        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Pipe()

        let queue = DispatchQueue(label: "claw-island.codex-hooks-list")
        let done = DispatchSemaphore(value: 0)
        var buffer = Data()
        var hookStates: [(key: String, hash: String)] = []

        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }

            queue.async {
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<newline]
                    buffer.removeSubrange(...newline)
                    guard let line = String(data: lineData, encoding: .utf8),
                          let jsonData = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                          (obj["id"] as? Int) == 2 else {
                        continue
                    }

                    hookStates = codexHookStates(from: obj)
                    done.signal()
                }
            }
        }

        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            return
        }

        sendJSONLine(
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": ["name": "claw-island", "version": "0"],
                    "capabilities": NSNull(),
                ],
            ],
            to: stdin
        )
        sendJSONLine(["jsonrpc": "2.0", "method": "initialized"], to: stdin)
        sendJSONLine(
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "hooks/list",
                "params": ["cwds": [NSHomeDirectory()]],
            ],
            to: stdin
        )

        if done.wait(timeout: .now() + 8) == .success {
            queue.sync {
                if !hookStates.isEmpty {
                    try? writeCodexHookTrustStates(hookStates)
                }
            }
        }

        stdout.fileHandleForReading.readabilityHandler = nil
        process.terminate()
    }

    private static func codexHookStates(from response: [String: Any]) -> [(key: String, hash: String)] {
        guard let result = response["result"] as? [String: Any],
              let data = result["data"] as? [[String: Any]] else {
            return []
        }

        var states: [(key: String, hash: String)] = []
        for entry in data {
            guard let hooks = entry["hooks"] as? [[String: Any]] else { continue }
            for hook in hooks {
                guard (hook["command"] as? String) == codexBridgeInstallPath,
                      let key = hook["key"] as? String,
                      let hash = hook["currentHash"] as? String else {
                    continue
                }
                states.append((key, hash))
            }
        }
        return states
    }

    private static func writeCodexHookTrustStates(_ states: [(key: String, hash: String)]) throws {
        let url = codexConfigURL()
        var content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = content.components(separatedBy: "\n")

        for state in states {
            let header = #"[hooks.state."\#(tomlEscaped(state.key))"]"#
            let trustedLine = #"trusted_hash = "\#(tomlEscaped(state.hash))""#

            if let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) {
                let nextHeaderIndex = lines[(headerIndex + 1)...].firstIndex {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("[")
                } ?? lines.endIndex
                let sectionRange = (headerIndex + 1)..<nextHeaderIndex
                if let trustedIndex = lines[sectionRange].firstIndex(where: {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("trusted_hash")
                }) {
                    lines[trustedIndex] = trustedLine
                } else {
                    lines.insert(trustedLine, at: nextHeaderIndex)
                }
            } else {
                if !lines.isEmpty && lines.last != "" { lines.append("") }
                lines.append(header)
                lines.append(trustedLine)
            }
        }

        content = lines.joined(separator: "\n")
        if !content.hasSuffix("\n") { content += "\n" }
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func sendJSONLine(_ obj: [String: Any], to pipe: Pipe) {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let newline = "\n".data(using: .utf8) else {
            return
        }
        pipe.fileHandleForWriting.write(data)
        pipe.fileHandleForWriting.write(newline)
    }

    private static func codexExecutablePath() -> String? {
        let appPath = "/Applications/Codex.app/Contents/Resources/codex"
        if FileManager.default.isExecutableFile(atPath: appPath) {
            return appPath
        }
        return nil
    }

    private static func tomlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: #"\"#, with: #"\\"#)
            .replacingOccurrences(of: #"""#, with: #"\""#)
    }

    private static func removeManagedBlockFromConfigToml() throws {
        let url = codexConfigURL()
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let cleaned = removeManagedBlock(content)
        if cleaned != content {
            try cleaned.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func removeManagedBlock(_ content: String) -> String {
        guard let startRange = content.range(of: codexConfigSentinelStart),
              let endRange = content.range(
                of: codexConfigSentinelEnd,
                range: startRange.upperBound..<content.endIndex
              )
        else { return content }

        var lower = startRange.lowerBound
        while lower > content.startIndex {
            let prev = content.index(before: lower)
            if content[prev] == "\n" { lower = prev } else { break }
        }
        var upper = endRange.upperBound
        if upper < content.endIndex, content[upper] == "\n" {
            upper = content.index(after: upper)
        }
        return String(content[content.startIndex..<lower]) + String(content[upper..<content.endIndex])
    }

    /// If hooks.json exists but no longer contains any meaningful entries,
    /// delete it so Codex doesn't load an empty file alongside config.toml.
    private static func cleanupCodexHooksJsonIfEmpty() {
        let url = codexHooksURL()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let json = readJSON(at: url)
        let hookEntries = json["hooks"] as? [String: Any] ?? [:]
        let hasAnyEntries = hookEntries.values.contains { value in
            if let arr = value as? [[String: Any]] { return !arr.isEmpty }
            return false
        }
        let otherKeys = json.keys.filter { $0 != "hooks" }
        if !hasAnyEntries && otherKeys.isEmpty {
            try? fm.removeItem(at: url)
        }
    }

    /// Enable the Codex hooks feature flag in ~/.codex/config.toml.
    private static func enableCodexHooksFeature() throws {
        let configURL = codexConfigURL()
        let fm = FileManager.default

        var content: String
        if let data = try? Data(contentsOf: configURL),
           let existing = String(data: data, encoding: .utf8) {
            content = existing
        } else {
            content = ""
        }

        // Ensure [features] section exists with hooks = true.
        if let range = content.range(of: #"(?m)^[ \t]*hooks\s*=\s*\S+"#, options: .regularExpression) {
            // Replace existing value
            content.replaceSubrange(range, with: "hooks = true")
        } else if content.contains("[features]") {
            // Add to existing [features] section
            if let range = content.range(of: "[features]") {
                content.insert(contentsOf: "\nhooks = true", at: range.upperBound)
            }
        } else {
            // Add new [features] section
            if !content.hasSuffix("\n") { content += "\n" }
            content += "\n[features]\nhooks = true\n"
        }

        let dir = configURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private static func isCodexHooksEnabled() -> Bool {
        let configURL = codexConfigURL()
        guard let data = try? Data(contentsOf: configURL),
              let content = String(data: data, encoding: .utf8) else { return false }
        // `codex_hooks` is the old name; keep accepting it for existing installs.
        let hooksEnabled = content.range(
            of: #"(?m)^[ \t]*hooks\s*=\s*true\b"#,
            options: .regularExpression
        ) != nil
        let legacyHooksEnabled = content.range(
            of: #"(?m)^[ \t]*codex_hooks\s*=\s*true\b"#,
            options: .regularExpression
        ) != nil
        return hooksEnabled || legacyHooksEnabled
    }

    // MARK: - Helpers

    private static func isClaIslandEntry(_ entry: [String: Any]) -> Bool {
        guard let hookList = entry["hooks"] as? [[String: Any]] else { return false }
        return hookList.contains { hook in
            (hook["command"] as? String)?.contains("claw-bridge") == true
        }
    }

    private static func isCodexIslandEntry(_ entry: [String: Any]) -> Bool {
        guard let hookList = entry["hooks"] as? [[String: Any]] else { return false }
        return hookList.contains { hook in
            (hook["command"] as? String)?.contains("claw-codex-bridge") == true
        }
    }

    /// Detect third-party bridges that compete for PermissionRequest handling.
    private static func isCompetingPermissionBridge(_ entry: [String: Any]) -> Bool {
        guard let hookList = entry["hooks"] as? [[String: Any]] else { return false }
        return hookList.contains { hook in
            guard let cmd = hook["command"] as? String else { return false }
            if cmd.contains("claw-bridge") { return false }
            return true
        }
    }

    /// Detect third-party Codex bridges that compete for PermissionRequest.
    private static func isCompetingCodexPermissionBridge(_ entry: [String: Any]) -> Bool {
        guard let hookList = entry["hooks"] as? [[String: Any]] else { return false }
        return hookList.contains { hook in
            guard let cmd = hook["command"] as? String else { return false }
            if cmd.contains("claw-codex-bridge") { return false }
            return true
        }
    }

    private static func claudeSettingsURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude/settings.json")
    }

    private static func codexHooksURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".codex/hooks.json")
    }

    private static func codexConfigURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".codex/config.toml")
    }

    private static func readSettings(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    private static func readJSON(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    private static func writeSettings(_ settings: [String: Any], to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url)
    }

    private static func writeJSON(_ json: [String: Any], to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url)
    }
}
