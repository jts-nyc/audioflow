"""Offline validation of Audioflow agent plugin manifests and host configs."""

import json
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "plugins" / "audioflow"


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


# Single canonical workflow skill across all hosts.
skill_files = sorted(ROOT.rglob("SKILL.md"))
expected_skill = PLUGIN / "skills" / "audioflow" / "SKILL.md"
assert skill_files == [expected_skill], f"Expected single SKILL.md, found: {skill_files}"
skill_text = expected_skill.read_text(encoding="utf-8")
assert skill_text.startswith("---\n"), "SKILL.md must begin with YAML frontmatter"
frontmatter = skill_text.split("---\n", 2)[1]
assert "name: audioflow\n" in frontmatter
assert "description: " in frontmatter

# Executable POSIX launcher.
launch = PLUGIN / "launch.sh"
assert launch.is_file() and os.access(launch, os.X_OK), "launch.sh must be executable"
subprocess.run(["/bin/sh", "-n", str(launch)], check=True)

# Portable Agent Plugins 1.0 manifest (Codex, Antigravity, OpenHands) and Claude manifest (Claude Code, Grok Build).
portable = load_json(PLUGIN / "plugin.json")
claude = load_json(PLUGIN / ".claude-plugin" / "plugin.json")
assert portable["$schema"] == "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"
allowed_portable_keys = {
    "$schema",
    "name",
    "version",
    "description",
    "author",
    "homepage",
    "repository",
    "license",
    "keywords",
    "extensions",
}
assert set(portable) <= allowed_portable_keys, f"Unexpected keys in plugin.json: {set(portable) - allowed_portable_keys}"
for field in ("name", "version", "description", "license"):
    assert portable[field] == claude[field], f"Mismatch on {field}: {portable[field]!r} != {claude[field]!r}"
assert portable["name"] == "audioflow"

# Local stdio-only MCP definitions (no network transport or URLs).
mcp_portable = load_json(PLUGIN / "mcp.json")
assert mcp_portable["$schema"] == "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
assert list(mcp_portable["mcpServers"]) == ["audioflow"]
srv = mcp_portable["mcpServers"]["audioflow"]
assert srv["type"] == "stdio" and srv["command"] == "./launch.sh" and "url" not in srv

mcp_claude = load_json(PLUGIN / ".mcp.json")
assert list(mcp_claude["mcpServers"]) == ["audioflow"]
srv = mcp_claude["mcpServers"]["audioflow"]
assert srv["type"] == "stdio" and srv["command"] == "/bin/sh"
assert srv["args"] == ["${CLAUDE_PLUGIN_ROOT}/launch.sh"] and "url" not in srv

mcp_agy = load_json(PLUGIN / "mcp_config.json")
assert list(mcp_agy["mcpServers"]) == ["audioflow"]
srv = mcp_agy["mcpServers"]["audioflow"]
assert srv["command"] == "/bin/sh" and srv["args"] == ["${PLUGIN_ROOT}/launch.sh"]
assert "url" not in srv and "serverUrl" not in srv

# Self-distributed marketplaces (Codex; Claude Code / Grok Build / OpenHands).
codex_mkt = load_json(ROOT / ".agents" / "plugins" / "marketplace.json")
assert codex_mkt["name"] == "audioflow-tools"
assert [p["name"] for p in codex_mkt["plugins"]] == ["audioflow"]
assert codex_mkt["plugins"][0]["source"]["path"] == "./plugins/audioflow"

claude_mkt = load_json(ROOT / ".claude-plugin" / "marketplace.json")
assert claude_mkt["name"] == "audioflow-tools"
assert [p["name"] for p in claude_mkt["plugins"]] == ["audioflow"]
assert claude_mkt["plugins"][0]["source"] == "./plugins/audioflow"

# OpenCode config template (local stdio + shared installed skill).
oc = load_json(ROOT / "integrations" / "opencode" / "opencode.json")
assert oc["$schema"] == "https://opencode.ai/config.json"
assert list(oc["mcp"]["servers"]) == ["audioflow"]
oc_srv = oc["mcp"]["servers"]["audioflow"]
assert oc_srv["type"] == "local"
assert oc_srv["command"] == ["{env:HOME}/.local/bin/audioflow", "mcp"]
assert "url" not in oc_srv
assert oc["skills"] == ["~/Library/Application Support/Audioflow/skills"]

print("Agent plugin manifests, marketplaces, single skill and OpenCode config checks passed.")
