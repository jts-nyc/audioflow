# Working on Audioflow

Build with macOS SDK 26 or newer. The app and MCP server use only Apple frameworks and the Swift standard library. Python 3 is used for test drivers.

```sh
swift test
./scripts/build.sh
python3 scripts/mcp-test.py
```

The build produces a locally signed app and a Claude Desktop extension pointing at the user-local installation. Run the executable at `dist/Audioflow.app/Contents/MacOS/audioflow`. The plain SwiftPM binary lacks the permission descriptions needed for recording.

## Opt-in hardware check

```sh
python3 scripts/live-test.py
```

This test plays two quiet tones on the current output and creates a temporary public Audioflow Input. A second process measures both frequencies before and after switching sources without reopening the device. It checks cleanup, then saves two snapshots from two armed app sources. It never requests the microphone. The test writes short WAVs and session metadata to the normal Takes folder. Run in an interactive macOS session with no important audio work in progress. Check levels before using headphones.

For speech testing, run `say -o .build/example.aiff "Please send the report on Friday."` then use the app's `transcribe` command. The required speech locale must already be installed.

## Design notes

- The CLI and stdio server share a command catalog and input validators. Keep stdout reserved for JSON. No shell execution or general file-reading tools are exposed to the model.
- A separate menu-bar worker owns each session. Status and control requests use a per-take directory under the current account. Resolve audio object IDs in the process using them. Verify the PID and process start time across process boundaries.
- The Core Audio callback in `Sources/Ring` writes only selected channels to a preallocated single-producer queue. Disk I/O, UI work and analysis run outside the callback. Rolling history retains immutable blocks for asynchronous saves.
- A route is a public aggregate with a stereo process tap. A recording uses private taps. Never fall back to global capture or another device when a source disappears.

Include the OS, toolchain, command and expected result in a bug report. Redact paths, app names, IDs and meeting details. Please use generated fixtures instead of uploading personal recordings or transcripts.
