<p align="center"><img src="plugins/audioflow/.claude-plugin/icon.png" width="96" alt="Audioflow"></p>

<h1 align="center">Audioflow</h1>
<p align="center"><strong>Route sound between Mac apps. Save what you just heard. Transcribe meetings and lectures locally.</strong></p>

<p align="center">
  <a href="#install"><b>Install</b></a> &nbsp; · &nbsp;
  <a href="#transcribe">Transcribe</a> &nbsp; · &nbsp;
  <a href="#rolling-buffer">Rolling buffer</a> &nbsp; · &nbsp;
  <a href="#timing-and-phase">Timing &amp; phase</a> &nbsp; · &nbsp;
  <a href="#latency">Latency</a> &nbsp; · &nbsp;
  <a href="docs/commands.md">CLI</a> &nbsp; · &nbsp;
  <a href="docs/agents.md">Agent plugins</a>
</p>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-292a23?style=flat-square">
  <img alt="Version 0.5.0" src="https://img.shields.io/badge/preview-0.5.0-b5decc?style=flat-square">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-f37420?style=flat-square"></a>
</p>

![Audioflow routing two apps to separate stereo pairs in a named virtual device](docs/images/route.png)

Audioflow is a native Mac app for managing sound. Use it to bring a browser into a recording session, catch an unexpected idea during rehearsal, or turn a lecture into searchable notes. No subscription, meeting bot, coding agent or third-party audio driver is required.

## Install

**This preview builds on your Mac.** Building requires the macOS 26 SDK or newer, included with Xcode 26 or matching Command Line Tools. The built app targets macOS 15 and later. On-device transcription needs a supported Mac running macOS 26 or later. Live audio has been tested on Apple silicon with macOS 27.

1. [Download the source ZIP](https://github.com/jts-nyc/audioflow/archive/refs/heads/main.zip) and unzip it.
2. Open **Install Audioflow.command** in the extracted folder. If you need Apple's developer tools, install them when prompted, then run the installer again.
3. The installer opens **Audioflow**. To reopen it, use Spotlight or Finder → Go → Go to Folder and enter `~/Applications`. Nothing records on launch.

The build is locally signed. There is no Developer ID notarized download yet. If macOS blocks the downloaded command, review the source and use the Terminal build instructions below.

<details>
<summary>Build from GitHub</summary>

```sh
git clone https://github.com/jts-nyc/audioflow.git
cd audioflow
./scripts/install.sh
open ~/Applications/Audioflow.app
```

The installer also puts a launcher at `~/.local/bin/audioflow`. It leaves your shell and agent settings alone. To update, stop your sessions, quit the app, pull the latest source and run the installer again.

</details>

## Virtual devices

Choose **+** next to **Virtual Devices** and give the input a name. Start playback in a source app, choose **Add source**, then **Start routing**. Pick the new name as the microphone or input in the receiving app.

- **Stereo mix** combines app audio on one pair. Switch apps on the same output while the receiver stays connected. The two sources can overlap briefly. Stop and restart the route if separation is essential.
- **Separate pairs** gives each app its own left and right channels. Use this for multitrack work. Start the apps on the same stereo output first.
- **Hardware inputs** occupy separate channels before the app channels. Routing includes every input channel on the selected device, up to eight. To capture just a few, use Recorder, Rolling Buffer or Transcribe instead.

A virtual device is available to other Mac apps only while its route is running. Its setup is saved for next time. Keep playback on your normal output and avoid monitoring the same signal twice. App selection follows audio processes. Browsers may combine tabs, and protected audio may be silent.

## Transcribe

![Transcribe workspace set to capture app and microphone audio without keeping a recording](docs/images/meeting.png)

Audioflow captures and transcribes meetings, class lectures, and imported recordings locally in **Pass 1**, then hands clean timestamped text to on-device summarization or your preferred AI agent for **Pass 2** structured notes.

1. Choose the call, browser, or media app for the audio you hear. Add your microphone if you want your own voice on a separate track. Get participants' permission first.
2. Choose a language. **Download language** appears if Apple Speech needs the on-device model. No separate Whisper installation is required.
3. Leave **Keep recording audio** off for text only, or turn it on for a separate **M4A** per source (keep audio if you plan to run multi-speaker voice diarization later). Choose a folder and naming style, then start transcription.
4. **Stop** and open the saved session in **Library** for timestamped text, WebVTT captions and JSON. Track labels indicate the audio source, not separate speakers on a shared track.

**Summarize on Mac** uses Apple Intelligence where available, running a two-pass map-reduce consolidation on long sessions so multi-chunk lectures and meetings merge into one unified summary. **Copy for agent** puts a structured prompt and the full timestamped transcript on your clipboard—nothing is uploaded by that button. Connected MCP agents can also run the same two-pass workflow directly via `audioflow_meeting` and `audioflow_transcript`. You can also import an existing audio file without playing it aloud.

<details>
<summary>See the transcript and summary in the Library</summary>

![A meeting with a summary and time references in the Audioflow Library](docs/images/library.png)

</details>

## Rolling buffer

![An armed five-minute rolling buffer with two selected sources in dark mode](docs/images/buffer.png)

Choose your sources, select a window from 15 seconds to 10 minutes and click **Arm buffer**. Save the most recent audio from the window or menu bar. Each save makes a new take while the buffer keeps running. Stop or timeout discards only the unsaved history. You cannot recover audio from before arming.

The buffer holds uncompressed audio in memory. At 48 kHz, five minutes of stereo uses about 115 MB per source plus overhead. The limit is 512 MB per source. No speech analysis runs while buffering.

## Recorder and library

**Recorder** writes a Float32 WAV per app plus one WAV for selected hardware channels. Use up to four app processes and one hardware input per session. Choose channels explicitly on multichannel devices. Set a time limit of up to two hours. Long or high-rate WAVs must also fit the per-file size limit.

**Library** opens saved files and shows signal warnings. Each workflow remembers its folder and naming preferences. Audioflow adds a number to duplicate names. The default folder is `~/Music/Audioflow`. Session metadata lives in `~/Library/Application Support/Audioflow`.

## Timing and phase

**Put multiple recordings on one timeline.** In Library, open a completed take and choose **Export synchronized WAVs**. Drop the new files at the same position in your DAW. Audioflow keeps the originals, checks for missing or repeated frames and warns when timing is uncertain.

**Check a drum kit or a signal path.** Compare two close mics across multiple hits. Audition polarity and timing choices in mono or in the original stereo context. Keep the overheads and room timing intact. For a hardware insert or a dry and reamped pair, measure the delay with a local test file and export corrected copies.

![Audioflow Timing and Phase showing a generated pair of transients, polarity and a timing choice](docs/images/timing.png)

[Try a soundcheck or calibrate a path](docs/timing.md) · [Read the clock log format](docs/clock-format.md)

## Latency

**For performers, keep the original monitoring path.** Recording a copy leaves that path in place. Monitoring through a new virtual input includes the receiver’s buffering.

We tested on one M1 Max Mac with muted built-in output (`44.1 kHz / 512` frames), REAPER 7.85, and deterministic software fixtures. Physical analog monitoring latency still requires an external interface loopback test.

| What we measured | Result |
| --- | --- |
| Adding four rolling buffers to an active eight-channel route | Largest absolute change in median delivery time **0.0234 ms** (`−0.0117 ms` with the off-main capture queue). No sample breaks during arm, inspect, save, align and stop cycles. |
| Changing the source on an open stereo input | Longest measured silence or overlap **10.8 ms** in 36 driverless changes (207–266 ms to new signal). Tier 2 `AFSwitch` enforces a click-free raised-cosine zero barrier with **0 mixed samples**. |
| Delivery at 512-frame hardware default | **11.64–11.68 ms** REAPER medians; **11.62–11.66 ms** direct receiver. |
| Delivery with opt-in `--io-frames` (driverless, built-in speakers verified `44.1 kHz / 512` before & after) | **0.694–0.702 ms** median at `32` frames (`p99 0.721 ms`); **0.330–0.339 ms** median at `16` frames (`max 0.448 ms`, stereo & 8-channel REAPER, `0` underruns); **0.284 ms** median at `14` frames direct. |
| Four apps on one stereo output clock | **0 samples of skew** across all four stereo pairs in REAPER at 512, 32 and 16 frames. |
| Recorded placement in REAPER (matched 512-frame path) | Three fresh routes landed **474–522 samples early**. A separate calibration per route left **0 samples** of residual offset on all 42 held-back markers. |
| Causal SIMD DSP (`AFCausalFIR` & 8-ch 6-layer residual TCN, 0 lookahead) | NEON **0.167–0.542 µs** (64/128-tap FIR) and **1.083–2.083 µs** (TCN) p50 at 16–32 frames, `0` net heap growth after warmup, `0` iterations over 44.1/48/96 kHz block budgets. |

Driverless `--io-frames` meets the ≤ 1 ms digital virtual-input target on median and `p99` (`16`- and `14`-frame maxima also stayed `< 0.45 ms`, while the `32`-frame 8-channel REAPER run had one `1.075 ms` outlier block). Keep buffer sizes matched when running same-DAW duplex playback and recording, and **recalibrate whenever a route reopens**. Physical monitoring latency (`≤ 0.5 ms` ceiling) still needs an external hardware measurement.

[Measurements, baselines and limitations](docs/performance.md) · [512-frame baseline](docs/benchmarks/macos-0.4.json) · [Low-buffer & Tier 2 data](docs/benchmarks/macos-lowbuffer-0.5.json) · [Experimental Tier 2 R&D](experimental/README.md) · [Reproduce the tests](scripts/benchmarks/README.md)

## Privacy and control

- macOS may ask for system audio recording or microphone permission. A hardware input also requires confirmation inside Audioflow. Sessions stop if the selected device disconnects.
- The menu bar shows active sessions. Closing the main window leaves those sessions running until stopped or timed out.
- Hardware nicknames apply within Audioflow. Virtual device names appear in other apps. Audioflow leaves system defaults alone. A receiving DAW may change the hardware sample rate. Check it before and after switching devices.
- Local files stay in the folder you select. A cloud-synced folder follows that provider's settings. Desktop sessions are hidden from the bundled agent tools by default, and connected MCP agents cannot start new app captures or receive audio clips unless explicitly enabled in **Settings → Privacy** (with optional per-app confirmation).

Audioflow uses Apple’s [Core Audio process taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) and [on-device speech recognition](https://developer.apple.com/videos/play/wwdc2025/277/). Screenshots show sample sessions.

## Investigate a sound

Heard a buzz about 15 seconds ago? If the relevant sources were armed, an audio-capable agent can retrieve just that moment, then check each track at the same timestamp. The buffer keeps running. The original tracks stay local unless you choose to share clips.

**Audio sharing is off by default.** Local measurements work without it for agent-visible sessions. Enable short clips separately in Settings to let a trusted client receive sound. Each clip is at most 15 seconds. Repeated calls can share additional audio.

[Listening tools and example requests](docs/listening.md) · [Memory, CPU and monitoring latency](docs/performance.md)

## Optional automation

Audioflow includes a JSON [command line](docs/commands.md), a local stdio MCP server, and [repository-distributed agent integrations](docs/agents.md) for **Claude Code**, **Codex**, **Antigravity**, **Grok Build**, **OpenCode**, and local **OpenHands** (plus a Claude Desktop `.mcpb` extension for tools only). Every integration runs locally over stdio and reuses the same Mac capture engine and workflow skill—no remote server or official marketplace approval is implied. Use the app on its own, connect an agent, or do both.

[Contribute and run tests](CONTRIBUTING.md) · [Report a problem](https://github.com/jts-nyc/audioflow/issues) · [MIT license](LICENSE)
