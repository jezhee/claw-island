#!/usr/bin/env python3
"""Send a length-prefixed JSON event to the Claw Island Unix socket."""
import socket, struct, sys, json, time

SOCK = "/tmp/claw-island.sock"

CMD = sys.argv[1] if len(sys.argv) > 1 else ""
AGENT = sys.argv[2] if len(sys.argv) > 2 else "claude"
if AGENT not in {"claude", "codex"}:
    print("agent must be claude or codex")
    sys.exit(2)

SID = f"test-{AGENT}-session-001"
TPATH = "/tmp/test-transcript"

def send(data: dict):
    data["agent"] = AGENT
    payload = json.dumps(data).encode()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(SOCK)
        s.sendall(struct.pack(">I", len(payload)) + payload)
        # For PermissionRequest, wait for response
        if data.get("hook_event_name") == "PermissionRequest":
            hdr = b""
            while len(hdr) < 4:
                hdr += s.recv(4 - len(hdr))
            length = struct.unpack(">I", hdr)[0]
            body = b""
            while len(body) < length:
                body += s.recv(length - len(body))
            print(f"Response: {body.decode()}")
            return body.decode()
        else:
            # Small delay to let server process
            time.sleep(0.1)
            return None

match CMD:
    case "start":
        send({"hook_event_name": "SessionStart", "session_id": SID, "transcript_path": TPATH, "source": "startup", "model": "test-model"})
        print("Sent SessionStart")
    case "perm":
        send({"hook_event_name": "PermissionRequest", "session_id": SID, "transcript_path": TPATH,
              "tool_name": "Bash", "tool_input": {"command": "rm -rf /"}, "permission_suggestions": None})
        print("Sent PermissionRequest (waiting for response...)")
    case "subperm":
        stamp = int(time.time() * 1000)
        parent_id = f"test-{AGENT}-parent-{stamp}"
        subagent_id = f"test-{AGENT}-subagent-{stamp}"
        transcript = f"/tmp/claw-subagent-{stamp}.jsonl"
        send({"hook_event_name": "SessionStart", "session_id": parent_id, "transcript_path": transcript,
              "source": "startup", "model": "test-model", "cwd": "/Users/zhoujianghua/Projects/tools/claw-island"})
        send({"hook_event_name": "UserPromptSubmit", "session_id": parent_id, "transcript_path": transcript,
              "prompt": "Subagent approval queue test", "cwd": "/Users/zhoujianghua/Projects/tools/claw-island"})
        send({"hook_event_name": "SubagentStart", "session_id": parent_id, "transcript_path": transcript,
              "agent_id": subagent_id, "agent_type": "general-purpose"})
        print(f"Sent SubagentStart parent={parent_id} subagent={subagent_id}")
        response = send({"hook_event_name": "PermissionRequest", "session_id": subagent_id, "transcript_path": transcript,
                         "tool_name": "Bash",
                         "tool_input": {"command": "echo subagent approval test",
                                        "description": "Subagent approval test request from synthetic child agent"},
                         "permission_suggestions": None})
        send({"hook_event_name": "SubagentStop", "session_id": parent_id, "transcript_path": transcript,
              "agent_id": subagent_id})
        send({"hook_event_name": "Stop", "session_id": parent_id, "transcript_path": transcript})
        print(f"Sent subagent PermissionRequest; final response={response}")
    case "pret":
        send({"hook_event_name": "PreToolUse", "session_id": SID, "transcript_path": TPATH,
              "tool_name": "Read", "tool_input": {"file_path": "/etc/hosts"}})
        print("Sent PreToolUse")
    case "stop":
        send({"hook_event_name": "Stop", "session_id": SID, "transcript_path": TPATH})
        print("Sent Stop")
    case "end":
        send({"hook_event_name": "SessionEnd", "session_id": SID, "transcript_path": TPATH})
        print("Sent SessionEnd")
    case _:
        print(f"Usage: {sys.argv[0]} <start|perm|subperm|pret|stop|end> [claude|codex]")
        print("  start  - Create session")
        print("  perm   - Send permission request (blocks until response)")
        print("  subperm - Send subagent permission request (blocks until response)")
        print("  pret   - Send PreToolUse (should clear stale approval)")
        print("  stop   - Send Stop")
        print("  end    - Remove session")
