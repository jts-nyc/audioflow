# Audioflow for local agents

Install the Mac engine by running `./scripts/install.sh` in the [Audioflow repository](https://github.com/jts-nyc/audioflow) before enabling this plugin. The plugin starts a local stdio MCP server (`launch.sh` → `Audioflow.app`) and supplies one shared workflow skill (`skills/audioflow/SKILL.md`). Connecting does not record anything. Approve hardware input on the Mac. Reading a transcript shares its text with your agent.

Use the [timing tools](https://github.com/jts-nyc/audioflow/blob/main/docs/timing.md) to check clock warnings, measure a return, export synchronized copies or compare close microphones. A phase report returns measurements only. A/B audio requires explicit clip sharing.

This directory supports **Claude Code**, **Codex**, **Antigravity**, **Grok Build**, and local macOS **OpenHands** directly (reusing the same skill and local engine). **OpenCode** uses [`integrations/opencode/opencode.json`](../../integrations/opencode/opencode.json) with the same installed binary and skill. All integrations are repository-distributed and run locally over stdio.

In Claude Code, install from the repository marketplace:

```
/plugin install audioflow --marketplace jts-nyc/audioflow
```

See [`docs/agents.md`](../../docs/agents.md) for Codex, Antigravity, Grok Build, OpenCode, and OpenHands install and verification commands.
