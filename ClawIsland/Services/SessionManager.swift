import AppKit
import Foundation

@MainActor
final class SessionManager: ObservableObject {
    @Published var sessions: [Session] = []
    /// 当前正在展示 ApprovalView 的 session id；nil 表示无待审批
    @Published var activeApprovalId: String?

    /// Controller sets this to be notified when a session needs the panel auto-expanded
    var onAutoExpand: (() -> Void)?

    /// Called after approval/deny to schedule panel auto-collapse.
    var onAutoCollapse: (() -> Void)?

    var soundManager: SoundManager?

    private let socketServer = SocketServer()
    private let codexDesktopVisibleInterval: TimeInterval = 60 * 60
    private var codexDesktopWatcherTask: Task<Void, Never>?
    private var codexDesktopFileStamps: [String: String] = [:]
    private var codexDesktopSessionIds = Set<String>()
    private var codexSessionIndexStamp: String?
    private var codexSessionTitles: [String: String] = [:]

    func start() {
        try? socketServer.start { [weak self] event in
            guard let self else { return nil }
            return await self.handle(event: event)
        }
        recoverExistingSessions()
        startCodexDesktopWatcher()
    }

    // MARK: - Event routing

    private func handle(event: HookEvent) async -> HookResponse? {
        switch event {
        case .sessionStart(let e):      handleSessionStart(e)
        case .permissionRequest(let e): return await handlePermissionRequest(e)
        case .preToolUse(let e):
            if Self.requiresCodexPreToolUseApproval(e) {
                return await handleCodexPreToolUseApproval(e)
            }
            handlePreToolUse(e)
        case .postToolUse(let e):       handlePostToolUse(e)
        case .notification(let e):
            handleNotification(e)
        case .stop(let e):              handleStop(e)
        case .sessionEnd(let e):        handleSessionEnd(e)
        case .userPromptSubmit(let e):  handleUserPromptSubmit(e)
        case .preCompact(let e):        handlePreCompact(e)
        case .postCompact(let e):       handlePostCompact(e)
        case .postToolUseFailure(let e): handlePostToolUseFailure(e)
        case .stopFailure(let e):       handleStopFailure(e)
        case .subagentStart(let e):     handleSubagentStart(e)
        case .subagentStop(let e):      handleSubagentStop(e)
        case .unknown:                  break
        }
        return nil
    }

    // MARK: - Handlers

    private func handleSessionStart(_ e: SessionStartEvent) {
        debugLog("handleSessionStart id=\(e.sessionId) sessions.count=\(sessions.count)")
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        s.lastActivity = Date()
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        debugLog("handleSessionStart id=\(e.sessionId.prefix(8)) pid=\(e.pid.map(String.init) ?? "nil") tty=\(e.tty ?? "nil") cwd=\(e.cwd ?? "nil") agent=\(e.agent)")
        // compact / resume: session continues — preserve title, start time, and status.
        // startup / clear / unknown: fresh session, fully reset.
        let isContinuation = e.source == "compact" || e.source == "resume"
        if isContinuation {
            s.subagentCount = 0
            // Keep current status (e.g. .compacting → stays until next event updates it)
            // rather than flashing back to idle mid-conversation.
        } else {
            s.status = .idle
            s.currentTool = nil
            s.startTime = Date()
            s.customTitle = nil
            s.subagentCount = 0
            soundManager?.play(.sessionStart)
        }
        // Read initial title & model from transcript JSONL (Claude only)
        if e.agent == .claude, let path = e.transcriptPath {
            let info = Self.parseTranscript(path: path)
            if let t = info.title, s.customTitle == nil { s.customTitle = t }
            if let m = info.model, s.model == nil { s.model = m }
            // Derive cwd from transcript path as fallback (event cwd preferred)
            if s.cwd == nil {
                let dirName = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
                if dirName.hasPrefix("-") {
                    s.cwd = "/" + String(dirName.dropFirst()).replacingOccurrences(of: "-", with: "/")
                }
            }
        }
    }

    private func handlePermissionRequest(_ e: PermissionRequestEvent) async -> HookResponse? {
        debugLog("handlePermissionRequest: session \(e.sessionId.prefix(8)), tool=\(e.toolName)")
        let s = findOrNearest(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        resolveStaleApproval(session: s, reason: "Overtaken by new approval request")
        if e.agent == .codex, CodexPermissionRules().hasAlwaysAllowRule(for: e) {
            debugLog("handlePermissionRequest: auto-allowing matched Codex rule for session \(s.id.prefix(8))")
            return HookResponse(decision: .allow, reason: nil, updatedPermissions: nil, answers: nil)
        }
        s.status = .waitingApproval(e)
        s.lastActivity = Date()
        if activeApprovalId == nil { activeApprovalId = s.id }
        onAutoExpand?()
        soundManager?.play(.permissionRequest)

        debugLog("handlePermissionRequest: waiting for user action on session \(s.id.prefix(8))")
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                s.pendingApprovalContinuation = continuation
                debugLog("handlePermissionRequest: continuation stored for session \(s.id.prefix(8)), continuation present: \(s.pendingApprovalContinuation != nil)")
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                debugLog("handlePermissionRequest: cancelled (bridge disconnected) for session \(s.id.prefix(8))")
                s.pendingApprovalContinuation?.resume(
                    returning: HookResponse(decision: .deny, reason: "Bridge disconnected", updatedPermissions: nil, answers: nil)
                )
                s.pendingApprovalContinuation = nil
                s.status = .running(toolName: s.currentTool ?? "thinking")
                advanceActiveApproval(resolved: s.id)
            }
        }
        debugLog("handlePermissionRequest: got response decision=\(response.decision) for session \(s.id.prefix(8))")
        return response
    }

    private func handleCodexPreToolUseApproval(_ e: PreToolUseEvent) async -> HookResponse? {
        debugLog("handleCodexPreToolUseApproval: session \(e.sessionId.prefix(8)), tool=\(e.toolName)")
        handlePreToolUse(e)
        let permissionEvent = PermissionRequestEvent(
            sessionId: e.sessionId,
            transcriptPath: e.transcriptPath,
            toolName: e.toolName,
            toolInput: e.toolInput,
            cwd: e.cwd,
            model: e.model,
            tty: e.tty,
            pid: e.pid,
            agent: e.agent
        )
        return await handlePermissionRequest(permissionEvent)
    }

    private static func requiresCodexPreToolUseApproval(_ e: PreToolUseEvent) -> Bool {
        guard e.agent == .codex else { return false }
        return e.toolInput["sandbox_permissions"]?.description == "require_escalated"
            || e.toolInput["with_escalated_permissions"]?.description == "true"
    }

    private func handlePreToolUse(_ e: PreToolUseEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        // 清理残留的 pending approval（bridge 断连后新事件到达）
        resolveStaleApproval(session: s, reason: "Overtaken by new event")
        let desc = Self.toolDescription(name: e.toolName, input: e.toolInput, cwd: s.cwd)
        s.status      = .running(toolName: desc)
        s.currentTool = e.toolName
        s.lastActivity = Date()
    }

    /// Build a single-line tool description: "ToolName: key_param"
    /// Strips cwd prefix from file paths for cleaner display.
    private static func toolDescription(name: String, input: JSONValue, cwd: String?) -> String {
        let raw: String? = {
            switch name {
            case "Bash":   return input["command"]?.description
            case "Read":   return input["file_path"]?.description
            case "Write":  return input["file_path"]?.description
            case "Edit":   return input["file_path"]?.description
            case "Grep":   return input["pattern"]?.description
            case "Glob":   return input["pattern"]?.description
            case "Agent":  return input["description"]?.description
            case "WebFetch", "WebSearch": return input["query"]?.description ?? input["url"]?.description
            default:       return nil
            }
        }()
        guard let raw else { return name }
        var display = raw
        if let cwd, display.hasPrefix(cwd + "/") {
            display = String(display.dropFirst(cwd.count + 1))
        }
        return "\(name): \(display)"
    }

    private func handlePostToolUse(_ e: PostToolUseEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        if case .waitingApproval = s.status, s.pendingApprovalContinuation == nil {
            let desc = Self.toolDescription(name: e.toolName, input: e.toolInput, cwd: s.cwd)
            s.status = .running(toolName: desc)
            s.currentTool = e.toolName
            advanceActiveApproval(resolved: s.id)
        }
        // Stay in running state — next pre_tool_use will update the tool name,
        // or stop will transition to completed. No idle flash mid-conversation.
        s.lastActivity = Date()
    }

    private func handleNotification(_ e: NotificationEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        let msg = e.message.trimmingCharacters(in: .whitespacesAndNewlines)
        // 不覆盖正在等待审批或运行中的 session
        if case .waitingApproval = s.status { return }
        if case .running = s.status { return }
        s.status = .notifying(message: msg)
        s.lastActivity = Date()
        onAutoExpand?()
        soundManager?.play(.notification)
    }

    private func handleUserPromptSubmit(_ e: UserPromptSubmitEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        resolveStaleApproval(session: s, reason: "Overtaken by new event")
        let trimmed = e.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            // Use the longest meaningful prompt as the title (prefer detailed instructions over "hi")
            if trimmed.count > 5 {
                if s.customTitle == nil || trimmed.count > (s.customTitle?.count ?? 0) {
                    s.customTitle = String(trimmed.prefix(80))
                }
            } else if s.customTitle == nil {
                s.customTitle = trimmed
            }
            s.lastUserPrompt = trimmed
        }
        // Show as running("thinking") — the CLI has received the message and is about to work.
        // pre_tool_use will replace this with the actual tool name shortly.
        s.status = .running(toolName: "thinking")
        s.currentTool = nil
        s.lastActivity = Date()
    }

    private func handlePreCompact(_ e: PreCompactEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        s.status = .compacting
        s.lastActivity = Date()
    }

    private func handlePostCompact(_ e: PostCompactEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        // Compact finished — go back to idle. Next event will update if needed.
        s.status = .idle
        s.lastActivity = Date()
    }

    private func handlePostToolUseFailure(_ e: PostToolUseFailureEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        let desc = Self.toolDescription(name: e.toolName, input: e.toolInput, cwd: s.cwd)
        // Brief error flash, then next event will update status
        s.status = .failed
        s.lastError = "\(desc) failed"
        s.currentTool = nil
        s.lastActivity = Date()
        soundManager?.play(.postToolUseFailure)
        debugLog("handlePostToolUseFailure: \(desc) — \(e.error.prefix(100))")
    }

    private func handleStopFailure(_ e: StopFailureEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        s.status = .failed
        s.lastError = Self.friendlyError(e.error)
        s.currentTool = nil
        s.lastActivity = Date()
        onAutoExpand?()
        soundManager?.play(.stopFailure)
        debugLog("handleStopFailure: error=\(e.error) details=\(e.errorDetails ?? "nil")")
    }

    /// User-friendly error messages for StopFailure error types.
    private static func friendlyError(_ raw: String) -> String {
        switch raw {
        case "rate_limit":          return "Rate limited"
        case "authentication_failed": return "Auth failed"
        case "billing_error":       return "Billing error"
        case "max_output_tokens":   return "Output too long"
        case "server_error":        return "Server error"
        case "invalid_request":     return "Invalid request"
        default:                    return raw
        }
    }

    private func handleStop(_ e: StopEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        applyRuntimeHints(to: s, cwd: e.cwd, model: e.model, tty: e.tty, pid: e.pid)
        resolveStaleApproval(session: s, reason: "Session stopped")
        s.status      = .completed
        s.currentTool = nil
        s.lastActivity = Date()
        onAutoExpand?()
        soundManager?.play(.stop)
        // Do NOT remove here — Stop fires after every response, not just at session end.
        // SessionEnd handles removal when the user actually exits the CLI.
    }

    private func handleSessionEnd(_ e: SessionEndEvent) {
        // User exited the CLI — remove after a brief delay so "Done" is readable.
        soundManager?.play(.sessionEnd)
        Task {
            try? await Task.sleep(for: .seconds(5))
            sessions.removeAll { $0.id == e.sessionId }
        }
    }

    private func handleSubagentStart(_ e: SubagentStartEvent) {
        let s = findOrCreate(id: e.sessionId, transcriptPath: e.transcriptPath, agent: e.agent)
        s.subagentCount += 1
        s.lastActivity = Date()
    }

    private func handleSubagentStop(_ e: SubagentStopEvent) {
        guard let s = sessions.first(where: { $0.id == e.sessionId }) else { return }
        s.subagentCount = max(0, s.subagentCount - 1)
        s.lastActivity = Date()
    }

    // MARK: - Approval (called from UI)

    /// 清理残留的 pending approval：bridge 断连后新事件到达时，
    /// resume 旧的 continuation 防止 Task 永久挂起。
    private func resolveStaleApproval(session: Session, reason: String) {
        guard session.pendingApprovalContinuation != nil else { return }
        debugLog("resolveStaleApproval: session \(session.id.prefix(8)) — \(reason)")
        session.pendingApprovalContinuation?.resume(
            returning: HookResponse(decision: .deny, reason: reason, updatedPermissions: nil, answers: nil)
        )
        session.pendingApprovalContinuation = nil
        session.status = .running(toolName: session.currentTool ?? "thinking")
        advanceActiveApproval(resolved: session.id)
    }

    func approve(session: Session, updatedPermissions: [JSONValue]? = nil, answers: [String: String]? = nil) {
        NSLog("[ClawIsland] approve called — continuation present: %d, updatedPermissions: %d", session.pendingApprovalContinuation != nil ? 1 : 0, updatedPermissions != nil ? 1 : 0)
        if isCodexDesktopSyntheticApproval(session: session) {
            focusCodexDesktopApproval(session: session, action: "approve")
            return
        }
        session.pendingApprovalContinuation?.resume(
            returning: HookResponse(decision: .allow, reason: nil, updatedPermissions: updatedPermissions, answers: answers)
        )
        session.pendingApprovalContinuation = nil
        session.status = .running(toolName: session.currentTool ?? "thinking")
        advanceActiveApproval(resolved: session.id)
        soundManager?.play(.approve)
        scheduleAutoCollapse()
    }

    func approveAlways(session: Session) {
        if case .waitingApproval(let event) = session.status, event.agent == .codex {
            let persisted = CodexPermissionRules().persistAlwaysAllowRule(for: event)
            debugLog("approveAlways: codex rule persisted=\(persisted) session=\(session.id.prefix(8)) tool=\(event.toolName)")
            approve(session: session)
            return
        }

        if case .waitingApproval(let event) = session.status,
           let suggestions = event.permissionSuggestions,
           !suggestions.isEmpty {
            approve(session: session, updatedPermissions: suggestions)
        } else {
            approve(session: session)
        }
    }

    func deny(session: Session, reason: String? = nil) {
        NSLog("[ClawIsland] deny called — continuation present: %d", session.pendingApprovalContinuation != nil ? 1 : 0)
        if isCodexDesktopSyntheticApproval(session: session) {
            focusCodexDesktopApproval(session: session, action: "deny")
            return
        }
        session.pendingApprovalContinuation?.resume(
            returning: HookResponse(decision: .deny, reason: reason, updatedPermissions: nil, answers: nil)
        )
        session.pendingApprovalContinuation = nil
        session.status = .running(toolName: session.currentTool ?? "thinking")
        advanceActiveApproval(resolved: session.id)
        soundManager?.play(.deny)
        scheduleAutoCollapse()
    }

    func canRespondToApproval(session: Session) -> Bool {
        session.pendingApprovalContinuation != nil
    }

    func shouldUseCodexCLIApprovalButtons(session: Session, event: PermissionRequestEvent) -> Bool {
        event.agent == .codex && !isCodexDesktopSession(session)
    }

    func focusCodexDesktopApproval(session: Session, action: String = "open") {
        debugLog("focusCodexDesktopApproval id=\(session.id.prefix(8)) action=\(action) nativeHook=false")
        _ = focusCodexDesktopSession(session)
    }

    /// 解决当前 activeApprovalId 后，切换到下一个待审批 session
    private func advanceActiveApproval(resolved id: String) {
        guard activeApprovalId == id else { return }
        activeApprovalId = sessions.first {
            if case .waitingApproval = $0.status { return true }
            return false
        }?.id
    }

    /// Auto-collapse after a brief delay if no new approval is pending.
    private func scheduleAutoCollapse() {
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !sessions.contains(where: {
                if case .waitingApproval = $0.status { return true }
                return false
            }) else { return }
            onAutoCollapse?()
        }
    }

    // MARK: - Startup recovery

    /// Scan ~/.claude/sessions/ for already-running Claude Code processes
    /// and create placeholder sessions so they appear in the notch UI immediately.
    private func recoverExistingSessions() {
        let sessionsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil
        ) else { return }

        for fileURL in files {
            guard fileURL.pathExtension == "json",
                  let data = try? Data(contentsOf: fileURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = obj["pid"] as? Int,
                  let sessionId = obj["sessionId"] as? String,
                  let cwd = obj["cwd"] as? String
            else { continue }

            // Skip non-CLI sessions (e.g. Xcode sdk-ts integration)
            if (obj["entrypoint"] as? String) == "sdk-ts" { continue }

            // Check if process is still alive
            guard kill(pid_t(pid), 0) == 0 else { continue }

            // Skip if we already have this session (from hooks)
            if sessions.contains(where: { $0.id == sessionId }) { continue }

            // Derive transcriptPath from cwd: "/Users/zhangjin/..." → "-Users-zhangjin-..."
            let projectDir = "-" + cwd.dropFirst().replacingOccurrences(of: "/", with: "-")
            let transcriptPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/projects/\(projectDir)/\(sessionId).jsonl")
                .path

            let s = findOrCreate(id: sessionId, transcriptPath: transcriptPath, agent: .claude)
            s.status = .idle
            s.lastActivity = Date()
            s.cwd = cwd
            s.pid = pid_t(pid)

            // 用 sysctl 获取该进程的 controlling terminal
            var kinfo = kinfo_proc()
            var kinfoSize = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid_t(pid)]
            if sysctl(&mib, 4, &kinfo, &kinfoSize, nil, 0) == 0 {
                let dev = kinfo.kp_eproc.e_tdev
                if dev != 0 && dev != -1, let ptr = devname(dev, S_IFCHR) {
                    s.tty = "/dev/" + String(cString: ptr)
                }
            }

            // Set startTime from startedAt (epoch ms)
            if let startedAt = obj["startedAt"] as? TimeInterval {
                s.startTime = Date(timeIntervalSince1970: startedAt / 1000)
            }

            // Extract title, model & last prompt from transcript
            let info = Self.parseTranscript(path: transcriptPath)
            if let t = info.title { s.customTitle = t }
            if let m = info.model { s.model = m }
            if let p = info.lastUserPrompt { s.lastUserPrompt = p }
            updateSourceName(for: s)

            debugLog("recovered session \(sessionId.prefix(8)) cwd=\(cwd)")
        }
    }

    // MARK: - Codex Desktop recovery

    private enum CodexDesktopStatus {
        case waitingApproval(PermissionRequestEvent)
        case running(String)
        case completed
    }

    private struct CodexDesktopPendingApproval {
        let callId: String
        let toolName: String
        let toolInput: JSONValue
        let requestedAt: Date
    }

    private struct CodexDesktopSnapshot {
        let sessionId: String
        let transcriptPath: String
        let cwd: String?
        let startTime: Date?
        let lastActivity: Date
        let title: String?
        let model: String?
        let lastUserPrompt: String?
        let status: CodexDesktopStatus
    }

    private func startCodexDesktopWatcher() {
        codexDesktopWatcherTask?.cancel()
        codexDesktopWatcherTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.recoverCodexDesktopSessions()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func recoverCodexDesktopSessions() {
        refreshCodexSessionIndexIfNeeded()

        let now = Date()
        for fileURL in codexTranscriptCandidates(now: now) {
            guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else {
                continue
            }
            let modifiedAt = values.contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modifiedAt) < codexDesktopVisibleInterval else { continue }

            let stamp = "\(modifiedAt.timeIntervalSinceReferenceDate):\(values.fileSize ?? 0)"
            let path = fileURL.path
            if codexDesktopFileStamps[path] == stamp { continue }
            codexDesktopFileStamps[path] = stamp

            guard let snapshot = parseCodexDesktopTranscript(fileURL: fileURL, modifiedAt: modifiedAt) else {
                continue
            }
            applyCodexDesktopSnapshot(snapshot)
        }

        finishStaleCodexDesktopSessions(now: now)
    }

    private func codexTranscriptCandidates(now: Date) -> [URL] {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        var files: [URL] = []

        for offset in 0...1 {
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: now) else {
                continue
            }
            let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
            guard let year = components.year, let month = components.month, let day = components.day else {
                continue
            }
            let dir = base
                .appendingPathComponent(String(format: "%04d", year))
                .appendingPathComponent(String(format: "%02d", month))
                .appendingPathComponent(String(format: "%02d", day))
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            files += urls.filter { $0.pathExtension == "jsonl" }
        }

        return files
    }

    private func refreshCodexSessionIndexIfNeeded() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl")
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else {
            return
        }

        let stamp = "\((values.contentModificationDate ?? .distantPast).timeIntervalSinceReferenceDate):\(values.fileSize ?? 0)"
        guard codexSessionIndexStamp != stamp else { return }
        codexSessionIndexStamp = stamp

        guard let data = try? Data(contentsOf: url) else { return }
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = obj["id"] as? String,
                  let title = obj["thread_name"] as? String,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            codexSessionTitles[id] = title
        }
    }

    private func parseCodexDesktopTranscript(fileURL: URL, modifiedAt: Date) -> CodexDesktopSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }

        var sessionId: String?
        var cwd: String?
        var source: String?
        var originator: String?
        var startTime: Date?
        var lastActivity = modifiedAt
        var firstUserPrompt: String?
        var lastUserPrompt: String?
        var lastToolName: String?
        var latestKind = "unknown"
        var pendingApprovals: [String: CodexDesktopPendingApproval] = [:]

        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }

            var eventDate = lastActivity
            if let ts = obj["timestamp"] as? String, let date = Self.parseCodexDate(ts) {
                lastActivity = date
                eventDate = date
            }

            switch obj["type"] as? String {
            case "session_meta":
                guard let payload = obj["payload"] as? [String: Any] else { continue }
                sessionId = payload["session_id"] as? String ?? payload["id"] as? String ?? sessionId
                cwd = payload["cwd"] as? String ?? cwd
                source = payload["source"] as? String ?? source
                originator = payload["originator"] as? String ?? originator
                if let rawStart = payload["timestamp"] as? String {
                    startTime = Self.parseCodexDate(rawStart)
                }

            case "event_msg":
                guard let payload = obj["payload"] as? [String: Any],
                      let payloadType = payload["type"] as? String else { continue }
                switch payloadType {
                case "user_message":
                    if let text = Self.codexPayloadText(payload), Self.isUsefulCodexPrompt(text) {
                        if firstUserPrompt == nil { firstUserPrompt = text }
                        lastUserPrompt = text
                        latestKind = "user"
                    }
                case "task_started":
                    latestKind = "running"
                case "task_complete":
                    latestKind = "completed"
                case "agent_message":
                    latestKind = "assistant"
                default:
                    break
                }

            case "response_item":
                guard let payload = obj["payload"] as? [String: Any],
                      let payloadType = payload["type"] as? String else { continue }
                switch payloadType {
                case "message":
                    let role = payload["role"] as? String
                    if role == "user",
                       let text = Self.codexPayloadText(payload),
                       Self.isUsefulCodexPrompt(text) {
                        if firstUserPrompt == nil { firstUserPrompt = text }
                        lastUserPrompt = text
                        latestKind = "user"
                    } else if role == "assistant" {
                        latestKind = "assistant"
                    }
                case "function_call", "custom_tool_call", "tool_search_call", "web_search_call":
                    let toolName = (payload["name"] as? String) ?? Self.codexToolName(for: payloadType)
                    lastToolName = toolName
                    latestKind = "tool"
                    if let approval = Self.codexDesktopPendingApproval(
                        payload: payload,
                        toolName: toolName,
                        requestedAt: eventDate
                    ) {
                        pendingApprovals[approval.callId] = approval
                        latestKind = "approval"
                    }
                case "function_call_output", "custom_tool_call_output", "tool_search_output":
                    if let callId = payload["call_id"] as? String {
                        pendingApprovals.removeValue(forKey: callId)
                    }
                    latestKind = "toolOutput"
                case "reasoning":
                    latestKind = "running"
                default:
                    break
                }

            default:
                break
            }
        }

        guard let sessionId else { return nil }
        guard Self.isCodexDesktopTranscript(source: source, originator: originator) else { return nil }

        let status: CodexDesktopStatus
        if let approval = pendingApprovals.values.sorted(by: { $0.requestedAt < $1.requestedAt }).last {
            let event = PermissionRequestEvent(
                sessionId: sessionId,
                transcriptPath: fileURL.path,
                toolName: approval.toolName,
                toolInput: approval.toolInput,
                agent: .codex
            )
            lastActivity = max(lastActivity, approval.requestedAt)
            status = .waitingApproval(event)
        } else if latestKind == "completed" || Date().timeIntervalSince(lastActivity) >= 180 {
            status = .completed
        } else {
            status = .running(lastToolName.map { "Codex: \($0)" } ?? "Codex: thinking")
        }

        let title = codexSessionTitles[sessionId] ?? firstUserPrompt.map { String($0.prefix(80)) }
        let model = "Codex Desktop"

        return CodexDesktopSnapshot(
            sessionId: sessionId,
            transcriptPath: fileURL.path,
            cwd: cwd,
            startTime: startTime,
            lastActivity: lastActivity,
            title: title,
            model: model,
            lastUserPrompt: lastUserPrompt.map { String($0.prefix(120)) },
            status: status
        )
    }

    private static func isCodexDesktopTranscript(source: String?, originator: String?) -> Bool {
        let rawOriginator = originator?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rawOriginator == "codex-tui" || source == "cli" { return false }
        if rawOriginator == "codex desktop" { return true }
        return source == "vscode" || source == "exec"
    }

    private static func codexTranscriptIdentity(fileURL: URL) -> (isCLI: Bool, isDesktop: Bool)? {
        guard let line = firstLine(fileURL: fileURL),
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else {
            return nil
        }

        let source = payload["source"] as? String
        let originator = payload["originator"] as? String
        let rawOriginator = originator?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isCLI = source == "cli" || rawOriginator == "codex-tui"
        let isDesktop = isCodexDesktopTranscript(source: source, originator: originator)
        return (isCLI, isDesktop)
    }

    private static func firstLine(fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        let data = handle.readData(ofLength: 128 * 1024)
        guard !data.isEmpty else { return nil }
        let lineData: Data
        if let newline = data.firstIndex(of: 0x0A) {
            lineData = data[..<newline]
        } else {
            lineData = data
        }
        return String(data: lineData, encoding: .utf8)
    }

    private func applyCodexDesktopSnapshot(_ snapshot: CodexDesktopSnapshot) {
        let s = findOrCreate(id: snapshot.sessionId, transcriptPath: snapshot.transcriptPath, agent: .codex)
        codexDesktopSessionIds.insert(snapshot.sessionId)

        if let cwd = snapshot.cwd { s.cwd = cwd }
        if let startTime = snapshot.startTime { s.startTime = startTime }
        if let title = snapshot.title, s.customTitle != title { s.customTitle = title }
        if let model = snapshot.model { s.model = model }
        if let prompt = snapshot.lastUserPrompt { s.lastUserPrompt = prompt }
        s.sourceName = "Codex Desktop"
        s.lastActivity = snapshot.lastActivity

        let wasSyntheticApproval = isCodexDesktopSyntheticApproval(session: s)
        switch snapshot.status {
        case .waitingApproval(let event):
            let wasSameApproval = Self.codexApprovalCallId(from: s.status) == Self.codexApprovalCallId(from: event)
            s.status = .waitingApproval(event)
            s.currentTool = event.toolName
            if activeApprovalId == nil { activeApprovalId = s.id }
            if !wasSameApproval {
                soundManager?.play(.permissionRequest)
                onAutoExpand?()
            }
        case .running(let desc):
            if case .waitingApproval = s.status, !wasSyntheticApproval { break }
            s.status = .running(toolName: desc)
            s.currentTool = desc
            if wasSyntheticApproval { advanceActiveApproval(resolved: s.id) }
        case .completed:
            if case .waitingApproval = s.status, !wasSyntheticApproval { break }
            s.status = .completed
            s.currentTool = nil
            if wasSyntheticApproval { advanceActiveApproval(resolved: s.id) }
        }

        debugLog("codexDesktop snapshot id=\(snapshot.sessionId.prefix(8)) status=\(s.subtitle ?? "nil") cwd=\(snapshot.cwd ?? "nil")")
    }

    private func finishStaleCodexDesktopSessions(now: Date) {
        sessions.removeAll { session in
            codexDesktopSessionIds.contains(session.id) && now.timeIntervalSince(session.lastActivity) > codexDesktopVisibleInterval
        }
        codexDesktopSessionIds = codexDesktopSessionIds.filter { id in
            sessions.contains { $0.id == id }
        }

        for session in sessions where codexDesktopSessionIds.contains(session.id) {
            guard now.timeIntervalSince(session.lastActivity) > 180 else { continue }
            if case .running = session.status {
                session.status = .completed
                session.currentTool = nil
            }
        }
    }

    private static func codexPayloadText(_ payload: [String: Any]) -> String? {
        if let message = payload["message"] as? String {
            return message.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let content = payload["content"] as? String {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let content = payload["content"] as? [[String: Any]] {
            for item in content {
                guard let text = item["text"] as? String else { continue }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func isUsefulCodexPrompt(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ignoredPrefixes = [
            "<environment_context>",
            "<permissions instructions>",
            "<app-context>",
            "<collaboration_mode>",
            "<skills_instructions>",
            "<plugins_instructions>",
        ]
        return !ignoredPrefixes.contains { trimmed.hasPrefix($0) }
    }

    private static func codexToolName(for payloadType: String) -> String {
        switch payloadType {
        case "tool_search_call": return "tool search"
        case "web_search_call":  return "web search"
        default:                 return payloadType
        }
    }

    private static func codexDesktopPendingApproval(
        payload: [String: Any],
        toolName: String,
        requestedAt: Date
    ) -> CodexDesktopPendingApproval? {
        guard let callId = payload["call_id"] as? String,
              let rawArguments = payload["arguments"] as? String,
              let data = rawArguments.data(using: .utf8),
              let arguments = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              arguments["sandbox_permissions"] as? String == "require_escalated" else {
            return nil
        }

        var input: [String: JSONValue] = [:]
        for (key, value) in arguments {
            input[key] = jsonValue(from: value)
        }
        input["call_id"] = .string(callId)

        return CodexDesktopPendingApproval(
            callId: callId,
            toolName: toolName,
            toolInput: .object(input),
            requestedAt: requestedAt
        )
    }

    private static func jsonValue(from value: Any) -> JSONValue {
        if value is NSNull { return .null }
        if let bool = value as? Bool { return .bool(bool) }
        if let int = value as? Int { return .int(int) }
        if let double = value as? Double { return .double(double) }
        if let string = value as? String { return .string(string) }
        if let array = value as? [Any] { return .array(array.map(jsonValue(from:))) }
        if let object = value as? [String: Any] {
            return .object(object.mapValues(jsonValue(from:)))
        }
        return .string(String(describing: value))
    }

    private static func codexApprovalCallId(from status: SessionStatus) -> String? {
        if case .waitingApproval(let event) = status {
            return codexApprovalCallId(from: event)
        }
        return nil
    }

    private static func codexApprovalCallId(from event: PermissionRequestEvent) -> String? {
        event.toolInput["call_id"]?.description
    }

    private static func parseCodexDate(_ raw: String) -> Date? {
        let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractionalSeconds.date(from: raw) { return date }

        let withoutFractionalSeconds = ISO8601DateFormatter()
        withoutFractionalSeconds.formatOptions = [.withInternetDateTime]
        return withoutFractionalSeconds.date(from: raw)
    }

    // MARK: - Helpers

    private func applyRuntimeHints(to session: Session, cwd: String?, model: String?, tty: String?, pid: Int?) {
        let hasCodexCLIHint = session.agent == .codex && tty != nil
        if hasCodexCLIHint {
            codexDesktopSessionIds.remove(session.id)
            if session.model == "Codex Desktop" {
                session.model = nil
            }
        }

        if let cwd, !cwd.isEmpty {
            session.cwd = cwd
        }
        if let tty, !tty.isEmpty {
            session.tty = tty
        }
        if let pid {
            session.pid = pid_t(pid)
        }
        if let model, !model.isEmpty {
            session.model = model
        }

        updateSourceName(for: session)
    }

    private func updateSourceName(for session: Session) {
        if isCodexDesktopSession(session) {
            session.sourceName = "Codex Desktop"
            return
        }

        if let pid = session.pid, let app = appForProcess(pid) {
            session.sourceName = Self.terminalDisplayName(for: app)
            return
        }

        if session.tty != nil {
            session.sourceName = "CLI"
            return
        }

        session.sourceName = nil
    }

    private func isCodexDesktopSession(_ session: Session) -> Bool {
        guard session.agent == .codex else { return false }
        if codexDesktopSessionIds.contains(session.id) { return true }
        if session.tty != nil { return false }
        return session.model == "Codex Desktop"
    }

    private static func terminalDisplayName(for app: NSRunningApplication) -> String {
        if let bundleIdentifier = app.bundleIdentifier {
            switch bundleIdentifier {
            case "com.apple.Terminal":
                return "Terminal"
            case "com.googlecode.iterm2":
                return "iTerm2"
            case "com.mitchellh.ghostty":
                return "Ghostty"
            case "dev.warp.Warp", "dev.warp.Warp-Stable":
                return "Warp"
            case "com.github.wez.wezterm":
                return "WezTerm"
            case "net.kovidgoyal.kitty":
                return "kitty"
            case "org.alacritty", "io.alacritty":
                return "Alacritty"
            default:
                break
            }
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return "CLI" }
        let lower = name.lowercased()
        if lower.contains("ghostty") { return "Ghostty" }
        if lower.contains("iterm") { return "iTerm2" }
        if lower.contains("terminal") { return "Terminal" }
        if lower.contains("wezterm") { return "WezTerm" }
        if lower.contains("alacritty") { return "Alacritty" }
        if lower.contains("warp") { return "Warp" }
        if lower.contains("kitty") { return "kitty" }
        return name
    }

    private func findOrCreate(id: String, transcriptPath: String?, agent: AgentType = .claude) -> Session {
        if let existing = sessions.first(where: { $0.id == id }) {
            existing.adopt(agent: agent)
            return existing
        }
        let s = Session(id: id, transcriptPath: transcriptPath, agent: agent)
        sessions.append(s)
        debugLog("findOrCreate: created new \(agent) session, total=\(sessions.count)")
        return s
    }

    /// Like findOrCreate, but for events that should NOT spawn a new row
    /// (e.g., permission requests from sub-agents). Falls back to the
    /// most-recently-active session if the exact ID isn't found.
    private func findOrNearest(id: String, transcriptPath: String?, agent: AgentType = .claude) -> Session {
        if let existing = sessions.first(where: { $0.id == id }) {
            existing.adopt(agent: agent)
            return existing
        }
        if agent == .codex,
           let transcriptPath,
           let existing = sessions.first(where: {
               $0.agent == .codex && $0.transcriptPath == transcriptPath
           }) {
            debugLog("findOrNearest: matched codex transcript for \(id), attaching to \(existing.id)")
            existing.adopt(agent: agent)
            return existing
        }
        if agent == .codex,
           let transcriptPath,
           let transcriptSessionId = Self.codexSessionId(fromTranscriptPath: transcriptPath),
           let existing = sessions.first(where: { $0.id == transcriptSessionId }) {
            debugLog("findOrNearest: matched codex transcript id \(transcriptSessionId.prefix(8)) for \(id)")
            existing.adopt(agent: agent)
            return existing
        }
        // No exact match — attach to the most recently active session
        if let nearest = sessions.max(by: { $0.lastActivity < $1.lastActivity }) {
            debugLog("findOrNearest: no match for \(id), attaching to \(nearest.id)")
            return nearest
        }
        // No sessions at all — create one as last resort
        return findOrCreate(id: id, transcriptPath: transcriptPath, agent: agent)
    }

    private static func codexSessionId(fromTranscriptPath path: String) -> String? {
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
        guard let range = name.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        return String(name[range])
    }

    private func isCodexDesktopSyntheticApproval(session: Session) -> Bool {
        guard session.pendingApprovalContinuation == nil,
              codexDesktopSessionIds.contains(session.id),
              case .waitingApproval(let event) = session.status else {
            return false
        }
        return event.agent == .codex
    }

    private func debugLog(_ msg: String) {
        let line = "\(Date()) [SM] \(msg)\n"
        if let data = line.data(using: .utf8) {
            let url = URL(fileURLWithPath: "/tmp/claw-island.log")
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Window focus

    /// 点击 session 行时，激活对应的终端或 Codex Desktop 会话。
    func focusWindow(for session: Session) {
        let isCodexDesktop = isCodexDesktopSession(session)
        debugLog("focusWindow id=\(session.id.prefix(8)) agent=\(session.agent) codexDesktop=\(isCodexDesktop) pid=\(session.pid.map(String.init) ?? "nil") tty=\(session.tty ?? "nil")")

        if isCodexDesktop {
            _ = focusCodexDesktopSession(session)
            return
        }

        if focusCLISession(session) {
            return
        }

        debugLog("focusWindow id=\(session.id.prefix(8)) CLI focus failed; not opening Codex Desktop")
    }

    @discardableResult
    private func focusCodexDesktopSession(_ session: Session) -> Bool {
        var opened = false
        if let url = URL(string: "codex://threads/\(session.id)") {
            opened = NSWorkspace.shared.open(url)
            debugLog("focusCodexDesktopSession id=\(session.id.prefix(8)) deepLink=\(url.absoluteString) opened=\(opened)")
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(350))
            _ = self.activateApp(bundleIdentifier: "com.openai.codex", session: session)
        }

        return opened || activateApp(bundleIdentifier: "com.openai.codex", session: session)
    }

    @discardableResult
    private func focusCLISession(_ session: Session) -> Bool {
        let pid = session.pid ?? lookupPID(sessionId: session.id)

        if let pid, let app = appForProcess(pid) {
            return activateTerminalSession(app: app, session: session)
        }

        if let tty = session.tty {
            let apps = runningTerminalApps()
            guard !apps.isEmpty else {
                debugLog("focusCLISession id=\(session.id.prefix(8)) no terminal apps for tty=\(tty)")
                return false
            }

            let preferred = apps.first { app in
                guard let sourceName = session.sourceName else { return false }
                return Self.terminalDisplayName(for: app).localizedCaseInsensitiveContains(sourceName)
                    || sourceName.localizedCaseInsensitiveContains(Self.terminalDisplayName(for: app))
            }
            return activateTerminalSession(app: preferred ?? apps[0], session: session)
        }

        debugLog("focusCLISession id=\(session.id.prefix(8)) no pid/tty focus hints")
        return false
    }

    @discardableResult
    private func activateTerminalSession(app: NSRunningApplication, session: Session) -> Bool {
        let bundleId = app.bundleIdentifier ?? ""
        debugLog("activateTerminalSession id=\(session.id.prefix(8)) app=\(app.localizedName ?? "nil") bundle=\(bundleId) tty=\(session.tty ?? "nil") cwd=\(session.cwd ?? "nil")")

        switch bundleId {
        case "com.mitchellh.ghostty":
            activateGhostty(cwd: session.cwd, tty: session.tty, sessionId: session.id)
            return true
        case "com.googlecode.iterm2":
            activateITermByTtyOrCwd(tty: session.tty, cwd: session.cwd)
            return true
        case "com.apple.Terminal":
            activateTerminalApp(ttyPath: session.tty, cwd: session.cwd)
            return true
        default:
            return bringApplicationToFront(app)
        }
    }

    private func activateGhostty(cwd: String?, tty: String?, sessionId: String) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.mitchellh.ghostty"
        }) else {
            _ = openApplication(bundleIdentifier: "com.mitchellh.ghostty")
            return
        }
        if app.isHidden { app.unhide() }

        guard let cwd, !cwd.isEmpty else {
            _ = openApplication(bundleIdentifier: "com.mitchellh.ghostty")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            func stripTrailingSlashes(_ path: String) -> String {
                var p = path
                while p.count > 1, p.hasSuffix("/") { p.removeLast() }
                return p
            }

            let cwd1 = stripTrailingSlashes(cwd.trimmingCharacters(in: .whitespacesAndNewlines))
            let cwd2 = stripTrailingSlashes(URL(fileURLWithPath: cwd1).resolvingSymlinksInPath().path)
            let dirName = (cwd1 as NSString).lastPathComponent
            let home = NSHomeDirectory()
            let tildeCwd: String = {
                if cwd1 == home { return "~" }
                if cwd1.hasPrefix(home + "/") { return "~" + String(cwd1.dropFirst(home.count)) }
                return ""
            }()

            let escapedCwd1 = Self.escapeAppleScript(cwd1)
            let escapedCwd2 = Self.escapeAppleScript(cwd2)
            let escapedDir = Self.escapeAppleScript(dirName)
            let escapedTilde = Self.escapeAppleScript(tildeCwd)
            let escapedSessionId = Self.escapeAppleScript(String(sessionId.prefix(8)))

            let ttyBlock: String
            if let tty, !tty.isEmpty {
                let escapedTTY = Self.escapeAppleScript(tty)
                ttyBlock = """
                    try
                        set ttyMatches to (every terminal whose tty is "\(escapedTTY)")
                        if (count of ttyMatches) > 0 then
                            focus (item 1 of ttyMatches)
                            activate
                            return
                        end if
                    end try
                """
            } else {
                ttyBlock = ""
            }

            let script = """
            tell application "Ghostty"
                set allTerms to terminals

                \(ttyBlock)

                set matches to {}
                set cwd1 to "\(escapedCwd1)"
                set cwd2 to "\(escapedCwd2)"
                if cwd1 is not "" then
                    try
                        set matches to (every terminal whose working directory is cwd1)
                    end try
                end if
                if (count of matches) = 0 and cwd2 is not "" and cwd2 is not cwd1 then
                    try
                        set matches to (every terminal whose working directory is cwd2)
                    end try
                end if

                if (count of matches) = 0 then
                    set dirName to "\(escapedDir)"
                    set tildeCwd to "\(escapedTilde)"
                    repeat with t in allTerms
                        try
                            set tname to (name of t as text)
                            if (tildeCwd is not "" and tname contains tildeCwd) or (cwd1 is not "" and tname contains cwd1) or (dirName is not "" and tname contains dirName) then
                                set end of matches to t
                            end if
                        end try
                    end repeat
                end if

                repeat with t in matches
                    try
                        if name of t contains "\(escapedSessionId)" then
                            focus t
                            activate
                            return
                        end if
                    end try
                end repeat
                if (count of matches) > 0 then
                    focus (item 1 of matches)
                end if
                activate
            end tell
            """
            Self.runOsaScriptSync(script)
        }
    }

    private func activateITermByTtyOrCwd(tty: String?, cwd: String?) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.googlecode.iterm2"
        }) else {
            _ = openApplication(bundleIdentifier: "com.googlecode.iterm2")
            return
        }
        if app.isHidden { app.unhide() }
        app.activate()

        if let tty, !tty.isEmpty {
            let fullTty = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
            let script = """
            try
                tell application "iTerm2"
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                try
                                    if tty of s is "\(Self.escapeAppleScript(fullTty))" then
                                        try
                                            select w
                                        end try
                                        select t
                                        select s
                                        set index of w to 1
                                        return
                                    end if
                                end try
                            end repeat
                        end repeat
                    end repeat
                end tell
            end try
            """
            Self.runAppleScript(script)
            return
        }

        guard let cwd, !cwd.isEmpty else { return }
        let dirName = (cwd as NSString).lastPathComponent
        let script = """
        try
            tell application "iTerm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            try
                                if name of s contains "\(Self.escapeAppleScript(dirName))" or path of s contains "\(Self.escapeAppleScript(dirName))" then
                                    try
                                        select w
                                    end try
                                    select t
                                    select s
                                    set index of w to 1
                                    return
                                end if
                            end try
                        end repeat
                    end repeat
                end repeat
            end tell
        end try
        """
        Self.runAppleScript(script)
    }

    private func activateTerminalApp(ttyPath: String?, cwd: String?) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.Terminal"
        }) else {
            _ = openApplication(bundleIdentifier: "com.apple.Terminal")
            return
        }
        if app.isHidden { app.unhide() }
        app.activate()

        let ttyEscaped = ttyPath.map(Self.escapeAppleScript) ?? ""
        let dirEscaped = cwd.map { Self.escapeAppleScript(($0 as NSString).lastPathComponent) } ?? ""
        let script = """
        tell application "Terminal"
            set targetTty to "\(ttyEscaped)"
            set targetDir to "\(dirEscaped)"
            set found to false

            if targetTty is not "" then
                repeat with w in windows
                    repeat with t in tabs of w
                        try
                            if tty of t is targetTty then
                                if miniaturized of w then set miniaturized of w to false
                                set selected tab of w to t
                                set index of w to 1
                                set found to true
                                exit repeat
                            end if
                        end try
                    end repeat
                    if found then exit repeat
                end repeat
            end if

            if not found and targetDir is not "" then
                repeat with w in windows
                    repeat with t in tabs of w
                        try
                            if (name of t as text) contains targetDir then
                                if miniaturized of w then set miniaturized of w to false
                                set selected tab of w to t
                                set index of w to 1
                                set found to true
                                exit repeat
                            end if
                        end try
                    end repeat
                    if found then exit repeat
                end repeat
            end if

            activate
        end tell
        """
        Self.runAppleScript(script)
    }

    private func bestWindow(
        appPid: pid_t,
        session: Session,
        preferredMarker: String?,
        allowFirstFallback: Bool
    ) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(appPid)
        var windowsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return nil
        }

        let tokens = focusMatchTokens(for: session)
        var tokenTarget: AXUIElement?

        for window in windows {
            guard let title = windowTitle(window) else { continue }
            debugLog("bestWindow: appPid=\(appPid) title='\(title)'")
            if let preferredMarker, title.contains(preferredMarker) {
                return window
            }
            if tokenTarget == nil,
               tokens.contains(where: { title.localizedCaseInsensitiveContains($0) }) {
                tokenTarget = window
            }
        }

        return tokenTarget ?? (allowFirstFallback ? windows[0] : nil)
    }

    private func raise(window: AXUIElement, app: NSRunningApplication) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        app.activate(options: .activateIgnoringOtherApps)
    }

    private func windowTitle(_ window: AXUIElement) -> String? {
        var titleRef: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success else {
            return nil
        }
        return titleRef as? String
    }

    private func focusMatchTokens(for session: Session) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        func add(_ raw: String?) {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  value.count >= 3,
                  !seen.contains(value.lowercased()) else { return }
            seen.insert(value.lowercased())
            result.append(value)
        }

        add(session.customTitle)
        add(session.title)
        add(session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent })
        add(session.lastUserPrompt.map { String($0.prefix(60)) })
        add(session.shortId)
        add(session.id)

        return result
    }

    @discardableResult
    private func bringApplicationToFront(_ app: NSRunningApplication) -> Bool {
        if app.isHidden { app.unhide() }
        if let bundleIdentifier = app.bundleIdentifier,
           openApplication(bundleIdentifier: bundleIdentifier) {
            return true
        }
        return app.activate()
    }

    @discardableResult
    private func openApplication(bundleIdentifier: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return false
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    nonisolated private static func runAppleScript(_ source: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            if let script = NSAppleScript(source: source) {
                var error: NSDictionary?
                script.executeAndReturnError(&error)
            }
        }
    }

    nonisolated private static func runOsaScriptSync(_ source: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    nonisolated private static func escapeAppleScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    @discardableResult
    private func activateApp(bundleIdentifier: String, session: Session? = nil) -> Bool {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first {
            if AXIsProcessTrusted(), let session,
               let window = bestWindow(
                   appPid: app.processIdentifier,
                   session: session,
                   preferredMarker: nil,
                   allowFirstFallback: true
               ) {
                raise(window: window, app: app)
            } else {
                app.activate(options: .activateIgnoringOtherApps)
            }
            return true
        }

        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    private func appForProcess(_ pid: pid_t) -> NSRunningApplication? {
        if let app = NSRunningApplication(processIdentifier: pid),
           app.bundleIdentifier != nil {
            return app
        }
        return findAncestorApp(of: pid)
    }

    private func runningTerminalApps() -> [NSRunningApplication] {
        let bundleIds: Set<String> = [
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "dev.warp.Warp",
            "dev.warp.Warp-Stable",
            "com.github.wez.wezterm",
            "net.kovidgoyal.kitty",
            "org.alacritty",
            "io.alacritty",
        ]
        let nameHints = ["Terminal", "iTerm", "Ghostty", "Warp", "WezTerm", "kitty", "Alacritty"]

        return NSWorkspace.shared.runningApplications.filter { app in
            if let bundleIdentifier = app.bundleIdentifier, bundleIds.contains(bundleIdentifier) {
                return true
            }
            guard let name = app.localizedName else { return false }
            return nameHints.contains { name.localizedCaseInsensitiveContains($0) }
        }
    }

    /// 从 ~/.claude/sessions/<id>.json 读取 PID。
    private func lookupPID(sessionId: String) -> pid_t? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions/\(sessionId).json")
        guard let data = try? Data(contentsOf: url),
              let obj  = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid  = obj["pid"] as? Int else { return nil }
        return pid_t(pid)
    }

    /// sysctl로 指定 PID 의 부모 PID 를 반환。
    private func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let ppid = info.kp_eproc.e_ppid
        return ppid > 1 ? ppid : nil
    }

    /// 向上遍历进程树，返回第一个有 bundle ID 的 macOS app（即终端/编辑器）。
    private func findAncestorApp(of pid: pid_t) -> NSRunningApplication? {
        var current = pid
        for _ in 0..<10 {
            guard let ppid = parentPID(of: current) else { break }
            if let app = NSRunningApplication(processIdentifier: ppid),
               app.bundleIdentifier != nil {
                return app
            }
            current = ppid
        }
        return nil
    }

    // MARK: - Transcript parsing

    struct TranscriptInfo {
        var title: String?           // first real user message (≤40 chars)
        var model: String?           // last non-synthetic model name
        var lastUserPrompt: String?  // last real user message (≤60 chars)
    }

    /// Scan transcript JSONL: forward for first user message, backward for last model + last user message.
    private static func parseTranscript(path: String) -> TranscriptInfo {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return TranscriptInfo()
        }

        let allLines = data.split(separator: 0x0A, omittingEmptySubsequences: true)

        var firstUserContent: String?
        var lastModel: String?
        var lastUserPrompt: String?

        // Forward pass: find first user message
        for line in allLines {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            if obj["type"] as? String == "user",
               let text = Self.extractUserText(obj) {
                firstUserContent = text
                break
            }
        }

        // Reverse pass: find last model + last user message
        for line in allLines.reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            let type = obj["type"] as? String

            if type == "assistant", lastModel == nil,
               let message = obj["message"] as? [String: Any],
               let model = message["model"] as? String, model != "<synthetic>" {
                lastModel = Self.shortModelName(model)
            }

            if type == "user", lastUserPrompt == nil,
               let text = Self.extractUserText(obj) {
                lastUserPrompt = text
            }

            if lastModel != nil && lastUserPrompt != nil { break }
        }

        return TranscriptInfo(title: firstUserContent, model: lastModel, lastUserPrompt: lastUserPrompt)
    }

    /// Extract real user text from a user-type JSONL entry, skipping meta/system messages.
    private static func extractUserText(_ obj: [String: Any]) -> String? {
        guard let message = obj["message"] as? [String: Any] else { return nil }
        if let content = message["content"] as? String, !content.hasPrefix("<") {
            return content
        }
        if let content = message["content"] as? [[String: Any]] {
            for item in content {
                guard item["type"] as? String == "text",
                      let text = item["text"] as? String,
                      !text.hasPrefix("<") else { continue }
                return text
            }
        }
        return nil
    }

    /// Shorten model IDs for display: "claude-sonnet-4-6" → "sonnet-4.6", "o3" → "o3", "glm-5.1" → "glm-5.1"
    private static func shortModelName(_ raw: String) -> String {
        if raw.hasPrefix("claude-") {
            let rest = String(raw.dropFirst(7)) // drop "claude-"
            let parts = rest.components(separatedBy: "-")
            if parts.count >= 2 {
                let family = parts[0] // sonnet, opus, haiku
                let version = parts[1...].joined(separator: ".")
                return "\(family)-\(version)"
            }
        }
        // Codex/OpenAI models are already short: "o3", "o4-mini", "gpt-4o", etc.
        return raw
    }
}
