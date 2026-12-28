"""Offline stdio contract test. Never starts audio capture."""

import json
from pathlib import Path
import subprocess
import sys

command = sys.argv[1:] or [
    str(Path("dist/Audioflow.app/Contents/MacOS/audioflow")),
    "mcp",
]
requests = [
    (
        "initialize",
        {
            "protocolVersion": "2025-11-25",
            "capabilities": {},
            "clientInfo": {"name": "test", "version": "1"},
        },
    ),
    ("notifications/initialized", {}),
    ("tools/list", {}),
    ("tools/call", {"name": "audioflow_doctor", "arguments": {}}),
    ("tools/call", {"name": "audioflow_start", "arguments": {"seconds": 0}}),
    ("tools/call", {"name": "audioflow_status", "arguments": {"id": "../"}}),
    ("tools/call", {"name": "audioflow_devices", "arguments": {}}),
    ("tools/call", {"name": "audioflow_sources", "arguments": {}}),
    ("tools/call", {"name": "audioflow_active", "arguments": {}}),
]
lines = []
for i, (method, params) in enumerate(requests):
    msg = {"jsonrpc": "2.0", "method": method, "params": params}
    if not method.startswith("notifications/"):
        msg["id"] = i
    lines.append(json.dumps(msg))

output = subprocess.check_output(
    command, text=True, input="\n".join(lines) + "\n", timeout=30
)
responses = {r["id"]: r["result"] for r in map(json.loads, output.splitlines())}
assert len(responses) == len(lines) - 1
assert responses[0]["serverInfo"]["name"] == "audioflow"
tools = responses[2]["tools"]
assert len(tools) == len(set(t["name"] for t in tools)) == 21
assert {t["name"] for t in tools} >= {
    "audioflow_" + name
    for name in [
        "listen",
        "recall",
        "isolate",
        "compare",
        "inspect",
        "sync",
        "phase",
        "phase_preview",
        "calibrate",
    ]
}
doctor = json.loads(responses[3]["content"][0]["text"])
assert isinstance(doctor["agentAudioExcerpts"], bool)
assert doctor["capturePermission"] == "not_checked"
assert doctor["bundled"], (
    "Launch from the app bundle to preserve the macOS usage descriptions"
)
assert responses[4]["isError"] and responses[5]["isError"]
for i in [6, 7, 8]:
    assert isinstance(json.loads(responses[i]["content"][0]["text"]), list)
print("MCP initialization, 21 tools, read-only calls and invalid input checks passed.")
