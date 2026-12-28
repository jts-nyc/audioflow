# Audioflow for local agents

Install the Mac engine by running `./scripts/install.sh` in the [Audioflow repository](https://github.com/jts-nyc/audioflow) before enabling this plugin. The plugin starts a local stdio server and supplies a workflow skill. Ask your agent to list audio sources, save a timed recording or route an app to Audioflow Input. Connecting does not record anything. Approve hardware input on the Mac. Reading a transcript shares its text with your agent.

Use the [timing tools](https://github.com/jts-nyc/audioflow/blob/main/docs/timing.md) to check clock warnings, measure a return, export synchronized copies or compare close microphones. A phase report returns measurements only. A/B audio requires explicit clip sharing.

In Claude Code, install from the project marketplace.

```
/plugin install audioflow --marketplace jts-nyc/audioflow
```
