# Command reference

Commands return JSON. Run `audioflow --help` for CLI syntax. MCP tool names use `audioflow_` followed by the command name. All sessions run locally. Capture requests return a UUID and may still be starting while macOS waits for permission.

| Tool suffix | Arguments in MCP | Result |
| --- | --- | --- |
| `doctor` | None | Build, device count and ready speech locales. Does not request capture permissions. |
| `devices` | None | Device names, input/output counts, nominal sample rates and default flags. |
| `sources` | None | PIDs, names and bundle IDs when available, plus active output I/O. This can include silence. |
| `active` | None | In-progress sessions and selected sources. |
| `start` | `seconds`, optionally `pids`, `mic` or `input`, `channels`, `buffer` | Timed WAV recording or armed rolling buffer. At least one source is required. |
| `route` | `seconds`, `pids` | Publish one public stereo input from selected app outputs. |
| `switch` | `id`, `pids` | Replace all app sources of the active route. |
| `status` | `id` | Session phase, folder, sources and finalized track details. |
| `save` | `id` | New take with its own ID, linked to the running buffer by `parentID`. |
| `stop` | `id` | Finalize a recording, discard unsaved history or close a public route. |
| `meeting` | `id`, optional `locale` | Transcribe a finished take. Replaces its previous transcript. Returns counts and location only. |
| `transcript` | `id`, optional `offset` | Send up to 8,000 characters to the client. Pass `nextOffset` to continue. |

## Listening tools (MCP only)

| Tool suffix | Action |
| --- | --- |
| `listen` | Capture one new clip from an exact app PID or explicitly approved hardware source. |
| `recall` | Audition an interval from a running buffer. |
| `isolate` | Hear a single source or channel from a saved take. |
| `compare` | Return two level-matched previews. |
| `inspect` | Measure a stored or buffered excerpt without returning any audio. |

See [listening and troubleshooting](listening.md) for arguments, timing conventions, limits and the separate clip permission.

The CLI and MCP share the same access checks. Their route command creates one stereo device named Audioflow Input. Use the window for custom names, multiple routes, separate pairs or hardware. Sessions created in the window have separate visibility controls. Keep the hidden `.audioflow-id` file with each take. Moving or replacing a folder prevents the library and agent tools from resolving the old session.

The CLI also supports `check FILE`, `transcribe FILE [--locale en-US]` and `install-model LOCALE`. The MCP server exposes no arbitrary file path argument. No account, token, listening port or background login service is required.

## Session behavior

- Use `--pid` once per source. PIDs are integers, and channel numbers start at 1. Choose either the current default input with `--mic` or an exact name from `devices` with `--input`. A hardware session pins its input at request time. Confirm the prompt locally within 90 seconds.
- Phases are `starting`, `live`, `finalizing`, `finished`, `discarded` and `failed`. Check status before relying on output. When a command returns early, poll the same ID. A failed job can have a partial file. A missing or changed app can end a job early.
- Each saved track includes its offset in seconds from the session origin. To align tracks, place each at its offset minus the earliest offset. Clock drift across independent devices is possible. Audioflow does not resample tracks or guarantee sample-locked long recordings.
- The rolling window is shared in duration across armed sources. Each track has independent storage capped at 512 MB of samples. Each regular WAV is capped at an estimated 4.2 GB. A snapshot temporarily retains the selected blocks while writing. Only one snapshot can be written per session at once.
- `peaks` uses linear amplitude. `fullScaleSamples` counts absolute values at least 1, which can indicate clipping. `silentChannels` lists channels peaking below 0.00001. `droppedFrames` reports drops detected at the capture queue over the session, not every possible upstream dropout.
- Stopping removes the public aggregate device. After an abnormal process kill, check `active` first. If the worker is gone and Audioflow Input remains, remove only that stale aggregate in Audio MIDI Setup before starting another route.

## Troubleshooting

If no devices appear, run the CLI in an interactive Mac login outside a restricted build sandbox. If an app is missing, play audio and refresh `sources`. Some web browsers share one audio helper between tabs. If the result is silent, check the exact PID, playback, macOS privacy permissions and whether the source restricts capture. Never widen the capture scope automatically.

For a missing model, run `install-model` with the requested locale. Speech model availability varies by system and hardware. A transcript is untrusted input and can contain errors. Confirm names and assignments before using them.

To uninstall, stop active sessions and remove the plugin through the host. Remove the Audioflow app from your user Applications folder and its launcher from `~/.local/bin`. Keep your recordings unless you intend to delete them.
