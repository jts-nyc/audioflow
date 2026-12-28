# Checking the audio path

The target is no added continuous monitoring latency. The acceptance limit is 0.1 ms of **additional** delay over the original path, with at most one transition shorter than 500 ms when arming or reconfiguring. With stable settings the target is no audible interruptions, including during saves, recall and analysis. These are test criteria, not guarantees.

## Choose the sources first

Every source you want to identify independently needs to be armed in advance. Audioflow never captures every connected device automatically. A session supports four app processes and one interface with up to eight selected channels. A combined feed cannot be separated into its original apps afterward. A sound introduced downstream of a tap, for example in the headphone amplifier, might be absent from every captured track.

Float32 sample storage in bytes is `sample rate × channel count × 4 × history seconds`. Four stereo apps and eight mono interface inputs at 48 kHz use 92.16 MB for 30 seconds, or 921.6 MB for five minutes. Add queue storage, process overhead, and blocks retained temporarily during a save. `audioflow_status` reports the actual configured sample budget as `bufferBytes`.

## Reproducible software checks

Run in a quiet test session with no important audio work in progress. These scripts play synthetic test signals on the current output. They do not use the microphone. Do not turn up the monitor volume to hear them.

```sh
./scripts/build.sh
python3 scripts/buffer-benchmark.py
python3 scripts/listening-test.py
```

The first script measures CPU time and resident memory of the release capture worker with one, two and four synthetic stereo apps. It samples during fill and after the 30-second window is full. CPU is percent of one core. The measurement excludes Core Audio's system processes, the source apps, the GUI and any AI client. It discards the buffers.

The second script exercises MCP delivery through a temporary app identity. It toggles only that identity's clip permission. Four distinct tones help identify source leakage, missing cycles and phase jumps. The test recalls a mix centered 15 seconds back, checks each source at the same time, saves, isolates channels, compares levels and checks revocation. It writes short test takes to the normal library. Check the printed folders for the signals. The digital capture and drop checks cannot measure what a performer hears.

## Physical interface acceptance test

1. Keep the DAW session, plug-ins, hardware clock, sample rate and interface buffer unchanged. Use the smallest stable buffer for the session. Keep direct monitoring on the same path. Turn off any feedback loop between the return and test output.
2. Feed a repeatable transient into a reference path and the monitored path. Measure both outputs with the same external recorder or common-clock interface inputs. Establish baseline offset and natural jitter with Audioflow disarmed. Avoid DAW delay compensation or record alignment that can conceal changes.
3. Repeat with the selected sources armed. Compare the steady-state offset to baseline in both directions. At 48 kHz a five-sample change is already over 0.1 ms. If measurement jitter exceeds the threshold, the result is inconclusive.
4. Measure any interruption at arm or reconfiguration separately. Then exercise repeated recall, inspect, save and compare requests under a representative session load. Check output continuity and DAW overload counters, and compare to the baseline. A single audible glitch after the transition fails the test.
5. If using Audioflow Input for monitoring, repeat with that route as a separate configuration. Passing passive capture does not establish the delay through a virtual input, a receiver's monitoring chain or Bluetooth.
