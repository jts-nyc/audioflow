# Command reference

Commands return JSON. Run `audioflow --help` for CLI syntax. MCP tool names use `audioflow_` followed by the command name. All sessions run locally. Capture requests return a UUID and may still be starting while macOS waits for permission.

| Tool suffix | Arguments in MCP | Result |
| --- | --- | --- |
| `doctor` | None | Build, device count, agent privacy policy flags, active session limits and ready speech locales. Does not request capture permissions. |
| `devices` | None | Device names, input/output counts, nominal sample rates and default flags. |
| `sources` | None | PIDs, names and bundle IDs when available, plus active output I/O. This can include silence. |
| `active` | None | In-progress sessions and selected sources. |
| `start` | `seconds`, optionally `pids`, `mic` or `input`, `channels`, `buffer`, `ioFrames` | Timed WAV recording or armed rolling buffer. At least one source is required. |
| `route` | `seconds`, `pids`, optional `split`, `ioFrames` | Publish a stereo mix. With `split`, give two to four apps one pair each in PID order. Optional `ioFrames` (`14..4096`) negotiates the virtual aggregate buffer size without changing physical hardware. |
| `switch` | `id`, `pids` | Replace the sources on a stereo route using the same output. A live switch may briefly blend sources. Restart for strict separation, split routes or a different output. |
| `status` | `id` | Session phase, folder, sources and finalized track details. |
| `save` | `id` | New take with its own ID, linked to the running buffer by `parentID`. |
| `stop` | `id` | Finalize a recording, discard unsaved history or close a public route. |
| `meeting` | `id`, optional `locale` | Transcribe a finished recording locally (meetings, lectures, or imported audio). Replaces its previous transcript. Returns counts and location only. |
| `transcript` | `id`, optional `offset` | Send up to 8,000 characters to the client for second-pass notes or analysis. Pass `nextOffset` to continue. |
| `sync` | `id` | Write synchronized, overlapping WAV copies from a complete multitrack session to a new folder. |

## Listening tools (MCP only)

| Tool suffix | Action |
| --- | --- |
| `listen` | Capture one new clip from an exact app PID or explicitly approved hardware source. |
| `recall` | Audition an interval from a running buffer. |
| `isolate` | Hear a single source or channel from a saved take. |
| `compare` | Return two level-matched previews. |
| `inspect` | Measure a stored or buffered excerpt without returning any audio. |

See [listening and troubleshooting](listening.md) for arguments, timing conventions, limits and the separate clip permission.

The CLI and MCP share the same access checks. Their route command creates a device named Audioflow Input. Use `--split` for separate pairs. Use the window for custom names, multiple devices and hardware routing. Sessions created in the window have separate visibility controls. Keep the hidden `.audioflow-id` file with each take. Moving or replacing a folder prevents the library and agent tools from resolving the old session.

The CLI also supports `check FILE`, `transcribe FILE [--locale en-US]` and `install-model LOCALE`. The MCP server exposes no arbitrary file path argument. No account, token, listening port or background login service is required.

## Timing and phase

The [timing guide](timing.md) covers how to set up a test and interpret the results. Use the same project rate on both sides. Positive lag means the target is late. A positive advance moves the comparison earlier. Negative advance adds delay.

### Local examples

```sh
audioflow route --pid 1234 --pid 5678 --split --seconds 300
audioflow sync SESSION_UUID
audioflow probe "$HOME/Music" --rate 44100
audioflow calibrate @probe return.wav --save-to . --name "Interface send 3 at 512"
audioflow calibrate dry.wav wet.wav --range-ms 100 --seconds 10
audioflow compensate "PROFILE.json" dry.wav wet.wav --export .
audioflow soundcheck ./one-take --start 15 --seconds 12
audioflow phase top.wav bottom.wav --mode drums --left OH-L.wav --right OH-R.wav
audioflow phase top.wav bottom.wav --left OH-L.wav --right OH-R.wav --choice 1 --export .
audioflow phase kit.wav kit.wav --reference-channel 3 --target-channel 4
```

- `probe` creates an eight-second WAV in an existing folder. It does not play the file. `calibrate @probe` measures the recorded return. Replace `@probe` with a reference file for general signal matching. Only stable measurements can create a named JSON profile.
- `calibrate` and `phase` accept `--start`, `--seconds`, `--range-ms`, `--reference-channel` and `--target-channel`. Defaults are start 0, 12 seconds and the first channel. The analysis limit is 30 seconds. The range is half the search width around the expected position, up to 500 ms for calibration or 50 ms for phase.
- `compensate` applies a profile to two files at the measured sample rate. `--invert` also reverses the return’s polarity. The files are trimmed to the same interval. A detectable conflict with the recording stops the correction. With insufficient shared content, the report identifies that verification was unavailable.
- `soundcheck` reads the first channel of each WAV, AIFF or CAF in a single folder of 2–32 stems. It suggests pairs only for recognizable groups with exactly two members. Verify the inferred mic roles. It never exports or modifies audio.
- `phase` supports `drums`, `cabinet`, `direct`, `ensemble` and `bleed`. The last two only measure. An optional `--profile` supplies a measured electronic baseline, rounded to a sample. Specify `--left` and `--right` together for a stereo bed. `--export` saves four previews of up to 15 seconds each, plus a report. `--choice` is one-based. Check available choices first. Omitting it exports the first option.

### Agent calls

| Tool | Output |
| --- | --- |
| `audioflow_calibrate` | Multiple-window lag, polarity, spread, rate trend and reliability for a known reference and return. No audio. |
| `audioflow_phase` | Match scores, protected-track status and reversible audition choices. No audio. |
| `audioflow_phase_preview` | Two level-matched MCP audio blocks for the requested option. Requires clip permission. |
| `audioflow_sync` | Paths and source positions of local synchronized copies. No audio in the response. |

All three analysis calls take a shared, finished session `id`, `referenceTrack`, `referenceChannel`, `targetTrack`, `targetChannel` and `seconds`. Number tracks and channels from one. Use distinct channels of an intact WAV, or two WAV tracks with verified shared sample counters. The optional `start` is seconds into their common interval. Select 0.1–15 seconds with enough data for the analysis. The optional `rangeMS` runs from 0.2 to 500 for calibration and 0.2 to 50 for phase.

For phase, set `mode` to one of the CLI modes and `preserveTarget: true` for spatial pairs. Use the same arguments for a preview plus `choice`, optionally `stereo: true` for reference left and comparison right. The default is a mono sum. Agent calls never accept arbitrary files or paths to saved profiles. `audioflow_sync` is a separate local write and takes only `id`.

## Session behavior

- Use `--pid` once per source. PIDs are integers, and channel numbers start at 1. Choose either the current default input with `--mic` or an exact name from `devices` with `--input`. A hardware session pins its input at request time. Confirm the prompt locally within 90 seconds.
- Phases are `starting`, `live`, `finalizing`, `finished`, `discarded` and `failed`. Check status before relying on output. When a command returns early, poll the same ID. A failed job can have a partial file. A missing or changed app can end a job early.
- Each saved track includes an `offset` in session seconds. Import manual tracks at their offsets minus the earliest one, or use `sync` for copies trimmed to the common interval. See [clock data](clock-format.md) for verification and limits.
- The rolling window is shared in duration across armed sources. Each track has independent storage capped at 512 MB of samples. Long WAVs approaching 4 GB automatically use Apple’s RF64-capable WAVE container (`RIFF` below 4 GB, promoting to `RF64` + `ds64` past 4 GB). A snapshot temporarily retains the selected blocks while writing. Only one snapshot can be written per session at once.
- `peaks` uses linear amplitude. `fullScaleSamples` counts absolute values at least 1, which can indicate clipping. `silentChannels` lists channels peaking below 0.00001. `droppedFrames` reports drops detected at the capture queue over the session, not every possible upstream dropout.
- Stopping removes the public aggregate device. After an abnormal process kill, check `active` first. If the worker is gone and Audioflow Input remains, remove only that stale aggregate in Audio MIDI Setup before starting another route.

## Troubleshooting

If no devices appear, run the CLI in an interactive Mac login outside a restricted build sandbox. If an app is missing, play audio and refresh `sources`. Some web browsers share one audio helper between tabs. If the result is silent, check the exact PID, playback, macOS privacy permissions and whether the source restricts capture. Never widen the capture scope automatically.

For a missing model, run `install-model` with the requested locale. Speech model availability varies by system and hardware. A transcript is untrusted input and can contain errors. Confirm names and assignments before using them.

To uninstall, stop active sessions and remove the plugin through the host. Remove the Audioflow app from your user Applications folder and its launcher from `~/.local/bin`. Keep your recordings unless you intend to delete them.
