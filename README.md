<img src="plugins/audioflow/.claude-plugin/icon.png" alt="" width="72" align="right">

# Audioflow

Record selected Mac apps, save the moment you just heard, or turn an app into a stereo input for a DAW. Use the command line or ask a local AI agent. Capture runs on your Mac and keeps working when you close the chat.

**0.1.0 · Source preview · MIT**
Native Swift and Core Audio. No external audio driver, recording app, hosted service or AI account required.

## Get started

Build with Xcode 26 or newer, or matching Command Line Tools. The engine targets macOS 15+. Local speech recognition requires macOS 26+, supported hardware and an installed language model. Live audio has been tested on an Apple silicon Mac running macOS 27.

```sh
git clone https://github.com/jts-nyc/audioflow.git
cd audioflow
./scripts/install.sh
export PATH="$HOME/.local/bin:$PATH"
audioflow doctor
audioflow sources
```

The installer builds and locally signs the app in `~/Applications` and creates a launcher at `~/.local/bin/audioflow`. It leaves shell profiles and agent settings alone. Launch sessions from the CLI or a connected agent. The app supplies a menu-bar control while armed. It has no standalone editor window.

**Nothing is armed on install or connection.** Start playback to find the right process ID (PID). Replace the example numbers below with IDs from `sources`. Some browsers and DAWs send several tabs or tracks to the same audio process. A PID selects that process's mix.

## Keep the last five minutes

```sh
audioflow start --pid 1234 --seconds 3600 --buffer 300
audioflow active
```

Save from the menu bar or use the session UUID that `start` returned.

```sh
audioflow save SESSION_ID
audioflow stop SESSION_ID
```

**Save** writes the available window to a new take and returns its own UUID. The original session keeps buffering. Save as often as needed. **Stop** or timeout discards the remaining unsaved audio. Audioflow cannot recover anything heard before arming.

The buffer holds uncompressed samples in memory. Five minutes of stereo at 48 kHz uses about 115 MB per source, plus bookkeeping and any blocks still being saved. `status` shows the target sample storage in `bufferBytes`. No transcription or model runs while buffering.

## Record separate tracks

```sh
# One app, headphones unchanged
audioflow start --pid 1234 --seconds 30

# Call audio and the default input, after participant consent
audioflow start --pid 1234 --mic --seconds 1800

# Two apps and just channels 3 and 4 of one interface
audioflow devices
audioflow start --pid 1234 --pid 5678 --input "Interface name" --channel 3 --channel 4 --seconds 600
```

Each app gets its own stereo Float32 WAV. Selected hardware channels share one additional WAV in the requested order. The Mac asks you to confirm hardware capture. A device with more than two inputs requires explicit channel selection. If an input disconnects, Audioflow stops instead of switching to another microphone.

Use `audioflow status SESSION_ID` to check the phase, output folder, timing offsets and per-channel quality report. `audioflow stop SESSION_ID` ends a normal recording early and finalizes its files. Check an existing audio file with `audioflow check /path/to/take.wav`.

## Expose an app as a DAW input

```sh
audioflow route --pid 1234 --seconds 900
audioflow switch SESSION_ID --pid 5678
audioflow stop SESSION_ID
```

Select **Audioflow Input** in the receiving app. It is a public, temporary stereo device available to other apps on the Mac. Switch changes the source behind the same input. Keep output on your audio interface or headphones. Disable duplicate monitoring if you hear an echo. Audioflow leaves system defaults and DAW tracks alone.

## Transcribe and summarize

```sh
audioflow install-model en-US
audioflow meeting TAKE_ID --locale en-US
audioflow transcribe /path/to/interview.wav --locale en-US
```

These commands use Apple's on-device speech framework. The first command can download a language model. The others write timestamped text, WebVTT and JSON locally. For a rolling save, use the saved take ID. The agent skill can turn approved transcript text into a summary with decisions, owners, deadlines and timestamps. Labels identify tracks. Several people on one call track share a label. Automatic voice identification and calendar lookup are outside this release.

## Connect an agent

Run the Mac installer first. Choose one setup path per client.

| Client | Setup |
| --- | --- |
| Codex | Run `codex plugin marketplace add jts-nyc/audioflow`, then `codex plugin add audioflow@audioflow-tools`. |
| Claude Code | Run `/plugin install audioflow --marketplace jts-nyc/audioflow` inside Claude Code. |
| Claude Desktop | Open the locally built `dist/audioflow.mcpb` and review the extension permissions. This installs tools only. |
| Other local MCP clients | Set the stdio command to the absolute path of `~/.local/bin/audioflow` and pass `mcp` as the only argument. |

Restart the client or start a new session. Try “List the apps playing audio” or “Keep a five-minute rolling buffer of the editor for the next hour. Leave the microphone off.” The GitHub marketplaces are self-distributed. No public directory approval is implied.

## Privacy and limits

- macOS may request system audio recording permission on first use. Hardware capture also requires microphone permission. Locally signing a new build may trigger new prompts.
- Record only with permission. The agent tools can start, save and stop sessions. Keep them enabled only in clients you trust. Local audio stays on disk or in the armed buffer. Asking an agent to read a transcript shares that text with the agent and potentially its model provider.
- Files and session metadata live under `~/Library/Application Support/Audioflow`. They remain until you remove them. Running sessions continue independently of the chat until stopped or timed out.
- Up to four app PIDs and one hardware device per recording, up to eight selected hardware channels, two hours per session and 600 seconds of history. File and memory limits also apply. Test protected content, audio helpers and your interface before a critical take.

[Commands and limitations](docs/commands.md) · [Development and tests](CONTRIBUTING.md) · [MIT license](LICENSE)
