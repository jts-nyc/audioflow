# Working on Audioflow

Build with macOS SDK 26 or newer. The app and MCP server use only Apple frameworks and the Swift standard library. Python 3 is used for test drivers.

```sh
swift test
./scripts/build.sh
python3 scripts/plugin-test.py
python3 scripts/mcp-test.py
./experimental/scripts/build-tier2.sh
./dist/bin/driver-harness-asan
./dist/bin/driver-harness-tsan
./dist/bin/bridge-harness-asan
./dist/bin/bridge-harness-tsan
./dist/bin/causal-dsp-bench
```

The main build produces a locally signed app and a Claude Desktop extension pointing at the user-local installation. Run the executable at `dist/Audioflow.app/Contents/MacOS/audioflow`. The plain SwiftPM binary lacks the permission descriptions needed for recording.

`./experimental/scripts/build-tier2.sh` builds and signs the experimental Tier 2 C components under `experimental/` in user space without `sudo`: `dist/AudioflowDriver.driver` (Core Audio `AudioServerPlugIn` integration prototype; currently links `AFTransport` for HAL compliance/harness testing without a live `coreaudiod` Mach broker), `dist/AudioflowBridge.component` (AUv2 `aufx`), ASan/UBSan and TSan harnesses, and the causal SIMD/Accelerate DSP benchmark. Optional installers are strictly opt-in under `experimental/scripts/`: `install-au.sh` (user-local `~/Library/Audio/Plug-Ins/Components/`, verifiable with `auval -v aufx afbr AFlw`) and `install-driver.sh` (requires `sudo` for `/Library/Audio/Plug-Ins/HAL/`). For offline streaming NAM/IR/AEC paired dataset validation (requires NumPy and SciPy), run `python3 experimental/dataset-runner.py --self-test`. See `experimental/README.md` for scope and status.

## Opt-in hardware check

```sh
python3 scripts/live-test.py
```

This test plays two quiet tones on the current output and creates a temporary public Audioflow Input. A second process measures both frequencies before and after switching sources without reopening the device. It checks cleanup, then saves two snapshots from two armed app sources. It never requests the microphone. The test writes short WAVs and session metadata to the normal Takes folder. Run in an interactive macOS session with no important audio work in progress. Check levels before using headphones.

For speech testing, run `say -o .build/example.aiff "Please send the report on Friday."` then use the app's `transcribe` command. The required speech locale must already be installed.

## Design notes

- The CLI and stdio server share a command catalog and input validators. Keep stdout reserved for JSON. No shell execution or general file-reading tools are exposed to the model.
- A separate menu-bar worker owns each session. Status and control requests use a per-take directory under the current account. Resolve audio object IDs in the process using them. Verify the PID and process start time across process boundaries.
- The Core Audio callback in `Sources/Ring` writes selected channels and block timestamps into two preallocated single-producer queues. Keep timing records aligned with the retained PCM frame counter. Disk I/O, UI work and analysis run outside the callback. Rolling history retains immutable blocks for asynchronous saves.
- A route is a public aggregate with one or more stereo process taps and optional hardware input. A recording uses private taps. Never fall back to global capture or another device when a source disappears.

Include the OS, toolchain, command and expected result in a bug report. Redact paths, app names, IDs and meeting details. Please use generated fixtures instead of uploading personal recordings or transcripts.

## Desktop checks

Build a debug copy with `swift build`. Run `.build/debug/audioflow _docs .build/screens` to render native views with sample data. The fixtures use invented content. Copy the reviewed PNGs into `docs/images` when a workflow changes. Never use screenshots containing personal session names or live device identifiers.

For the optional local model tests, generate a short synthetic speech file as described above. Run `AUDIOFLOW_SPEECH_FIXTURE="$PWD/.build/example.aiff" AUDIOFLOW_NOTES_TEST=1 swift test`. These checks may prepare Apple's English language asset and use on-device Apple Intelligence when supported. They do not open a microphone.

The app and plugin use the same [editable vector icon](plugins/audioflow/assets/audioflow.svg). The design uses Turquoise Green, Orange, Salvia Blue and Pale Lemon Yellow from [Sanzo Wada's combination 272](https://wadacolors.com/combinations/272/), with a darker outline for clarity.

For digital timing, see the [muted benchmark runner](scripts/benchmarks/README.md). Keep trace directories, profiles and raw clock logs local. Include the sample rate, buffer, signal path, control, number of runs and the exact two endpoints when reporting latency. The optional timing suite uses NumPy and SciPy.

For opt-in testing of MCP clip delivery, continuous capture under load and the multi-source memory budget, see [Performance checks](docs/performance.md).
