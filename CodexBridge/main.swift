// CodexBridge — called by OpenAI Codex CLI hooks.
// Codex writes the hook event JSON to stdin; this binary
// forwards it to ClawIsland over a Unix domain socket.
// For PermissionRequest, it blocks and waits for the allow/deny decision.
//
// Socket protocol: [4-byte big-endian length][JSON bytes]

import Foundation

let socketPath = "/tmp/claw-island.sock"

// 1. Read all stdin
var inputData = FileHandle.standardInput.readDataToEndOfFile()

guard !inputData.isEmpty,
      var json = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any],
      let eventName = json["hook_event_name"] as? String
else { exit(0) }

// Inject agent type so SessionManager can distinguish source
json["agent"] = "codex"
json["pid"] = Int(getppid())

// Inject tty via sysctl kp_eproc.e_tdev
var kinfo = kinfo_proc()
var kinfoSize = MemoryLayout<kinfo_proc>.size
var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
if sysctl(&mib, 4, &kinfo, &kinfoSize, nil, 0) == 0 {
    let dev = kinfo.kp_eproc.e_tdev
    if dev != 0 && dev != -1, let ptr = devname(dev, S_IFCHR) {
        json["tty"] = "/dev/" + String(cString: ptr)
    }
}

let isCLI = isCodexCLITranscript(json)
let preToolUseApproval = isCodexPreToolUseApproval(json) && !isCLI

if eventName == "PermissionRequest" || eventName == "PreToolUse" {
    let toolName = json["tool_name"] as? String ?? "?"
    let sessionId = json["session_id"] as? String ?? "?"
    let transcriptPath = json["transcript_path"] as? String ?? "?"
    let approvalHint = isCodexPreToolUseApproval(json) ? ", approvalHint=true" : ""
    let cliHint = isCLI ? ", cli=true" : ""
    writeLog("codex-bridge: invoked event=\(eventName), tool=\(toolName), session=\(sessionId), transcript=\(transcriptPath)\(approvalHint)\(cliHint)")
}

if preToolUseApproval {
    json["_codex_original_hook_event_name"] = eventName
    json["hook_event_name"] = "PermissionRequest"
    writeLog("codex-bridge: routing PreToolUse approval through PermissionRequest UI")
}
if let modified = try? JSONSerialization.data(withJSONObject: json) { inputData = modified }

// 2. Connect to ClawIsland socket
let sock = socket(AF_UNIX, SOCK_STREAM, 0)
guard sock >= 0 else { exit(0) }

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    socketPath.withCString { cstr in
        UnsafeMutableRawPointer(ptr).copyMemory(from: cstr, byteCount: strlen(cstr) + 1)
    }
}

let connectResult = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connectResult == 0 else {
    close(sock)
    exit(0)
}

// 3. Send length-prefixed payload
guard sendData(sock: sock, data: inputData) else { close(sock); exit(0) }

// 4. For blocking approval events, wait for decision and write Codex hook output.
let waitsForDecision = eventName == "PermissionRequest" || preToolUseApproval
if waitsForDecision {
    if let responseData = receiveData(sock: sock),
       let response = try? JSONDecoder().decode(BridgeResponse.self, from: responseData) {
        let raw = String(data: responseData, encoding: .utf8) ?? "?"
        writeLog("codex-bridge: received response: \(raw), decision=\(response.decision)")
        close(sock)

        let stdoutObj = hookOutput(eventName: eventName, response: response)

        if let stdoutData = try? JSONSerialization.data(withJSONObject: stdoutObj) {
            let stdoutStr = String(data: stdoutData, encoding: .utf8) ?? "?"
            writeLog("codex-bridge: writing to stdout: \(stdoutStr)")
            FileHandle.standardOutput.write(stdoutData)
        }
        exit(0)
    }

    // ClawIsland is unavailable or disconnected. Let Codex continue rather
    // than leaving the hook process stuck forever. For PreToolUse this means
    // Codex falls back to its own approval prompt.
    writeLog("codex-bridge: ERROR — no response received")
    close(sock)
    exit(0)
}

close(sock)
exit(0)

// MARK: - Logging

func isCodexPreToolUseApproval(_ json: [String: Any]) -> Bool {
    guard (json["hook_event_name"] as? String) == "PreToolUse",
          let input = (json["tool_input"] as? [String: Any])
            ?? (json["toolInput"] as? [String: Any]) else {
        return false
    }

    if (input["sandbox_permissions"] as? String) == "require_escalated" {
        return true
    }
    if (input["sandboxPermissions"] as? String) == "require_escalated" {
        return true
    }
    if (input["with_escalated_permissions"] as? Bool) == true {
        return true
    }
    if (input["withEscalatedPermissions"] as? Bool) == true {
        return true
    }
    return false
}

func isCodexCLITranscript(_ json: [String: Any]) -> Bool {
    if (json["source"] as? String) == "cli" { return true }
    guard let path = json["transcript_path"] as? String else { return false }
    guard let line = firstLine(atPath: path),
          let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let payload = obj["payload"] as? [String: Any] else {
        return false
    }

    let source = payload["source"] as? String
    let originator = (payload["originator"] as? String)?.lowercased()
    return source == "cli" || originator == "codex-tui"
}

func firstLine(atPath path: String) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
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

func hookOutput(eventName: String, response: BridgeResponse) -> [String: Any] {
    if eventName == "PreToolUse" {
        let decision = response.decision == "allow" ? "allow" : "deny"
        var hookSpecific: [String: Any] = [
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
        ]
        if decision == "deny" {
            hookSpecific["permissionDecisionReason"] = response.reason ?? "Denied by user"
        }
        return ["hookSpecificOutput": hookSpecific]
    }

    let behavior = response.decision == "allow" ? "allow" : "deny"
    var decisionObj: [String: Any] = ["behavior": behavior]
    if behavior == "deny" {
        decisionObj["message"] = response.reason ?? "Denied by user"
    }
    if let perms = response.updatedPermissions?.value {
        decisionObj["updatedPermissions"] = perms
    }
    if let answers = response.answers {
        decisionObj["answers"] = answers
    }

    return [
        "hookSpecificOutput": [
            "hookEventName": "PermissionRequest",
            "decision": decisionObj,
        ]
    ]
}

func writeLog(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    let url = URL(fileURLWithPath: "/tmp/codex-bridge.log")
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
    } else {
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - I/O helpers

func sendData(sock: Int32, data: Data) -> Bool {
    var length = UInt32(data.count).bigEndian
    var payload = Data(bytes: &length, count: 4)
    payload.append(data)
    var sent = 0
    let result = payload.withUnsafeBytes { ptr -> Bool in
        while sent < payload.count {
            let n = write(sock, ptr.baseAddress! + sent, payload.count - sent)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
    return result
}

func receiveData(sock: Int32) -> Data? {
    var lenBuf = [UInt8](repeating: 0, count: 4)
    guard readExact(sock: sock, buf: &lenBuf, count: 4) else { return nil }
    let length = Int(UInt32(bigEndian: lenBuf.withUnsafeBytes { $0.load(as: UInt32.self) }))
    guard length > 0, length < 10_000_000 else { return nil }
    var buf = [UInt8](repeating: 0, count: length)
    guard readExact(sock: sock, buf: &buf, count: length) else { return nil }
    return Data(buf)
}

func readExact(sock: Int32, buf: inout [UInt8], count: Int) -> Bool {
    var received = 0
    while received < count {
        let n = buf.withUnsafeMutableBytes { ptr in
            read(sock, ptr.baseAddress! + received, count - received)
        }
        if n <= 0 { return false }
        received += n
    }
    return true
}

struct BridgeResponse: Decodable {
    let decision: String
    let reason: String?
    let updatedPermissions: AnyJSON?
    let answers: [String: String]?
}

struct AnyJSON: Decodable {
    let value: Any
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = NSNull() }
        else if let v = try? c.decode(Bool.self) { value = v }
        else if let v = try? c.decode(Int.self) { value = v }
        else if let v = try? c.decode(Double.self) { value = v }
        else if let v = try? c.decode(String.self) { value = v }
        else if let v = try? c.decode([AnyJSON].self) { value = v.map(\.value) }
        else if let v = try? c.decode([String: AnyJSON].self) { value = v.mapValues(\.value) }
        else { value = NSNull() }
    }
}
