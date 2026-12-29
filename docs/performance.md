# Checking the audio path

The target is no added continuous monitoring latency. The acceptance limit is 0.1 ms of **additional** delay over the original path, with at most one transition shorter than 500 ms when arming or reconfiguring. With stable settings the target is no audible interruptions, including during saves, recall and analysis. These are test criteria, not guarantees.

## What the numbers mean

These tests separate four questions. Does an existing path change when recording starts? How long until another app receives a block? Where does the DAW place the recording? Do simultaneous channels line up? Compensation can move a file on the timeline. It cannot shorten a delay already heard.

**28 December 2026 · Audioflow 0.4.0 baseline & 0.5.0-dev Tier 1/Tier 2 updates · Apple M1 Max · 10 cores · 64 GiB · macOS 27.3.1 · REAPER 7.85 arm64.** The output was a muted pair of built-in speakers (`44,100 Hz`, `512` frames). All sources were deterministic software fixtures. No microphone, acoustic return or private session material went into the benchmark. No Live or Logic measurements are claimed.

We ran each of the six [main tests](../scripts/benchmarks/README.md) three times on fresh routes or captures at the 512-frame baseline ([macos-0.4.json](benchmarks/macos-0.4.json)), then verified low-buffer `--io-frames` delivery (`32`, `16`, and `14` frames), off-main capture stress, RF64 > 4 GB promotion, and Tier 2 C/HAL/AU/DSP benchmarks ([macos-lowbuffer-0.5.json](benchmarks/macos-lowbuffer-0.5.json)). All timings below are in milliseconds unless otherwise stated.

### Low-buffer virtual delivery (`--io-frames`, driverless)

Requesting `--io-frames N` on `audioflow route` negotiates `kAudioDevicePropertyBufferFrameSize` **only on Audioflow’s own virtual aggregate device**, never directly calling hardware property setters. For REAPER `--io-frames` trials, `scripts/benchmarks/run.py` also passes `coreaudiobs=N` / `coreaudiobsuse=1` in REAPER’s disposable configuration; `ClockSource --check` verifies the built-in speaker endpoint is `44,100 Hz / 512` frames muted before and after each run (which confirms endpoint state, though it cannot rule out transient internal Core Audio adjustments while REAPER holds the output open).

| Path (`44.1 kHz`, speakers verified `44.1 kHz / 512` before & after) | `--io-frames` | Scheduled first frame to receiver, median | `p99` | `max` | Errors / Skew / Underruns |
| --- | ---: | ---: | ---: | ---: | --- |
| Direct Core Audio receiver | 32 | **0.694 ms** | 0.719 ms | 0.747 ms | 0 / 0 / n/a |
| Direct Core Audio receiver | 16 | **0.330 ms** | 0.354 ms | 0.401 ms | 0 / 0 / n/a |
| Direct Core Audio receiver | 14 | **0.284 ms** | 0.292 ms | 0.345 ms | 0 / 0 / n/a |
| REAPER stereo track FX | 32 | **0.699 ms** | 0.719 ms | 0.816 ms | 0 / 0 / 0 |
| REAPER 8-channel split track FX (all 4 pairs) | 32 | **0.702 ms** | 0.721 ms | 1.075 ms | 0 / 0 / 0 |
| REAPER stereo track FX | 16 | **0.335 ms** | 0.355 ms | 0.424 ms | 0 / 0 / 0 |
| REAPER 8-channel split track FX (all 4 pairs) | 16 | **0.339 ms** | 0.349 ms | 0.448 ms | 0 / 0 / 0 |

All seven low-buffer trials beat both the 2 ms initial goal and the 1 ms preferred virtual-input delivery target on median and `p99` (`0.284–0.702 ms` medians, `0.292–0.721 ms` `p99`; `16`- and `14`-frame worst-case maxima stayed within `0.345–0.448 ms`, while the `32`-frame 8-channel REAPER run had one `1.075 ms` outlier block). **Mixed-buffer duplex caveat:** in a separate REAPER duplex playback+record placement test combining a 32-frame virtual input with the 512-frame speaker output, REAPER stepped output latency by `+32` frames mid-take 1 (`810 → 842` reported frames); Audioflow’s calibration validator detected the shift (`spreadSamples = 32`, `stable = false`) and refused to certify the profile. Take 2 after settling locked at `−762.0` samples (`spreadSamples = 0`, `driftPPM = 0`, `subNineMicrosecond = true`). Keep playback and capture buffers matched for same-DAW duplex recording, and always verify with a calibration pass.

### Tier 2 user-space verification (HAL prototype, AUv2, Causal DSP, RF64, Dataset Runner)

All experimental Tier 2 artifacts live under `experimental/` and build, sign, and verify in user space without `sudo` via `./experimental/scripts/build-tier2.sh`.

- **Core Audio HAL integration prototype (`dist/AudioflowDriver.driver`, fake-host harness):** Full `AudioServerPlugInDriverInterface` COM vtable (`ZeroTimeStampPeriod = 16384`, buffer range `14..4096`, deterministic `mSampleTime` epoch preserved across client start/stop, config change + abort, lock-free slot-leased `AFTransport`). Standalone C modules `AFSwitch` (zero-mixed-frame raised-cosine privacy barrier) and `AFPLL` (live fractional ASRC verified over 3×30-second `+50 / −50 / ±40 ppm` runs with 0 underflows) are verified alongside the driver in the fake-host harness under both **ASan+UBSan** and **TSan** (`0` races, `0` write failures, `0` errors across 6,000 concurrent 16-frame 8-channel cycles). *Scope boundary:* `AudioflowDriver.driver` currently links only `AFTransport.c` (not `AFSwitch`/`AFPLL`), and no sandboxed `coreaudiod` Mach-service broker is wired yet; installing the prototype bundle via `experimental/scripts/install-driver.sh` leaves its input silent and output discarded until broker IPC is added.
- **AUv2 effect (`dist/AudioflowBridge.component`):** Stereo/mono `aufx` (`afbr` / `AFlw`) with `Inactive`, `Send` (0 s latency, chunked up to 4096-frame slices), `Receive`, and `FixedInsert` (exact `fixedDelayFrames / sampleRate` PDC preserved across bypass), preallocated immutable slot pool (zero unmap/allocation on parameter automation), strict caller buffer bounds validation, sender retirement & reset generation invalidation (zero stale replay), reachable `EndpointGroup` cycle guard, and race-free off-render-thread lagged normalized-correlation feedback latch. Passed both **ASan+UBSan** and **TSan** direct `AudioComponent` harnesses (including concurrent render + parameter automation stress) and Apple’s `/usr/bin/auval -v aufx afbr AFlw` with **0 errors and 0 warnings**.
- **Causal SIMD/Accelerate DSP (`experimental/benchmarks/CausalDSPBench.c`):** 10,000 iterations per configuration on M1 Max, `0` future lookahead samples, `0` bytes observed net live heap growth after warmup (note: `malloc_zone_statistics` checks net heap delta rather than intercepting transient malloc/free pairs), and `0` iterations exceeding the `44.1`, `48`, or `96 kHz` block budgets (`166.7 µs` at 16 frames / 96 kHz, checked against the same kernel timing samples):
  - Mirrored-delay 64-tap stereo FIR (NEON): **0.167 µs** p50 (`0.292 µs` max) at 16 frames; **0.333 µs** p50 (`0.542 µs` max) at 32 frames.
  - Mirrored-delay 128-tap stereo FIR (NEON): **0.250 µs** p50 (`0.500 µs` max) at 16 frames; **0.542 µs** p50 (`0.708 µs` max) at 32 frames (`2.98e-8` max abs diff vs scalar on the 128-tap equivalence fixture).
  - 8-channel, 6-layer causal residual TCN (`kernel = 3`, dilations `1..32`, 127-sample causal receptive field, 0 future leak): NEON **1.083 µs** p50 / **1.083 µs** p99 at 16 frames (`0.0` diff vs scalar) and **2.083 µs** p50 / **2.167 µs** p99 at 32 frames.
- **RF64 > 4 GB promotion:** Verified directly on a `4.32 GB` 8-channel Float32 WAV (`135,000,000` frames): short files stay standard `RIFF`, files past 4 GB promote cleanly to `RF64` + `ds64` with exact 64-bit `dataSize`/`sampleCount`, exact final-frame seek/readback in `AVAudioFile`, and `mmap` read in SciPy.
- **Offline streaming ML dataset runner (`experimental/dataset-runner.py`):** Memory-mapped bounded-window paired Float32 NAM/IR/AEC dataset exporter with chunked 64-tap Blackman-sinc streaming, no implicit normalization, strict silence/boundary/sidelobe/Audioflow-agreement validation, deterministic splits, and honest `estimatedEchoDelaySamples` provenance.

**Physical hardware boundary:** Digital delivery, capture-queue stability, HAL/AU/DSP logic, and sub-9 µs offline alignment are verified on this Mac. End-to-end acoustic/analog musician monitoring latency (`≤ 0.5 ms` ceiling / `< 0.1 ms` goal) depends on ADC/DAC converter latency and hardware direct monitoring, and remains untested without a physical audio interface loopback.

### Continuous buffering and transitions (512-frame baseline and Tier 1 off-main queue)

The control was an already-running eight-channel virtual route to REAPER with no passive capture worker. We then armed four stereo app taps, inspected buffered audio through MCP, saved a four-second window, exported synchronized copies and stopped passive capture. Each 47-second trial included three cycles. A JSFX recorder checked one channel of each pair at the first track effect. The eight-channel test below checked both sides.

| Trial | Buffer off, median | Armed, median | Largest absolute change across pairs | Entire trial, min–max |
| --- | ---: | ---: | ---: | ---: |
| 1 | 11.693 | 11.670 | 0.0234 | 11.614–11.765 |
| 2 | 11.657 | 11.656 | 0.0010 | 11.619–11.763 |
| 3 | 11.688 | 11.680 | 0.0073 | 11.630–11.829 |

The two median columns show pair 1. The extrema include all pairs and transitions. Armed medians were slightly lower, consistent with run-to-run variability. **No timing improvement is inferred.** No source-sequence errors or reported REAPER underruns occurred in 6,220,288 frames per checked channel. All nine exports started on the same source frame across four files. The largest absolute median shift was below the 0.1 ms added-delay budget. The individual callback spread was larger, so this is not a worst-case bound.

Four-app setup took 0.778–0.839 seconds from the test command to its reply. The existing digital stream continued throughout. Setup time measures when the buffer is ready. The separate limit of one interruption shorter than 500 ms applies to an audible break during arming or reconfiguration. Physical audibility remains untested.

### Changing the active source

An additional [switch test](../scripts/benchmarks/switch.py) used two deterministic sources with the same hardware sample counter. A direct receiver held one public stereo input open across six changes. We repeated this on six fresh routes, including three exploratory runs and three runs with the packaged fixture. All used the installed 0.4.0 build, muted output and the same 512-frame format.

| Measurement across 36 switches | Observed range |
| --- | ---: |
| Command start to acknowledgment | 225.85–293.11 ms |
| Command start to the first callback containing the new signal alone | 206.56–266.19 ms |
| Silence or overlap at the transition | 0–476 frames, up to 10.79 ms |

The old signal continued while the command was taking effect. Acknowledgment includes CLI launch and status polling. Six switches had no intermediate samples. The others showed either silence or the sum of both sources. Every frame outside those transitions matched the expected single-source sequence. All six receiver clocks remained continuous. These digital results are below the 500 ms one-time allowance. They cannot establish the interruption heard from a physical output.

**A live switch can briefly pass both sources to a receiving app.** For a strict privacy boundary, stop the previous route before opening a new one. [Individual switch observations](benchmarks/switch-0.4.json)

### Delivery to an input

One block at 44.1 kHz lasts 512 / 44,100 seconds, or 11.610 ms. The primary measurement starts at the output timestamp **scheduled for the first sample of the received block**. It ends when the independent HAL callback or REAPER’s first track effect runs. The other measurement starts when the producer first enters the callback containing that sample. It includes render-ahead and varies with the alignment of producer and receiver blocks.

| Receiver | Scheduled first frame to receiver, median range | Producer callback entry to receiver, median range |
| --- | ---: | ---: |
| Direct client of Audioflow Input | 11.619–11.658 | 28.608–36.460 |
| REAPER stereo track | 11.639–11.679 | 27.048–33.058 |
| REAPER eight-channel track | 11.667–11.682 | 26.923–36.151 |

The direct control uses the same virtual input without a DAW. These are independent runs. Subtracting the medians would not isolate an exact software cost. The 2 ms first-frame delivery target is missed in all three configurations. The speaker DAC, microphone ADC, headphones, Bluetooth path and a monitored return are outside this measurement. Clock correlation uses host timestamps and local wall time. Noise, thread scheduling and clock adjustment can affect the last digits.

### Alignment and stability

- **Saved recordings.** Four deterministic stereo processes addressed one built-in output clock. In 12-, 75- and 300-second recordings, the native sync export produced equal-length files with zero observed inter-track skew. All 17,052,008 common frames per source matched within 1e−10 linear amplitude. This checks relative alignment against a shared sample counter. Independent clock domains and longer sessions require their own evidence.
- **Virtual device.** Four apps supplied eight input channels to REAPER. Two trials used different sequences per app, with an identical-sequence trial in between. All three measured zero skew. The last run began with 512 silent frames on all channels. After initial signal arrival, every retained sample matched within the same threshold. The host reported no underruns.
- **Why the clock matters.** A development control with four independently drift-corrected taps on one stereo stream produced a 48-frame separation between pairs in two repeated runs. Four trials without that redundant correction had zero observed separation. Audioflow now pins eligible taps to their actual output stream and avoids independent drift correction when the source clock is already shared. It retains drift correction for the general mixdown and mixed hardware paths.
- **Scope.** A device counter can remain coherent while host timestamps vary and the physical device drifts against wall time. Audioflow preserves valid time records, warns on discontinuity and checks independent-clock fits before resampling. See the [clock format](clock-format.md). The tests do not establish that unrelated hardware clocks stay aligned.

### Where the DAW placed the recording

A disposable project sent a diagnostic file out of REAPER, through a public Audioflow input and back to an unmonitored record track with its main send disabled. The item position and take offset were both zero in every take. The test used seven early bursts to estimate one correction on the first take only. Seven later bursts were shifted by a third of a second and polarity-reversed in the source file. They were excluded from the estimate. The same profile was applied to both takes on that open route.

| Fresh route | First take, frames | Second take, frames | Largest residual on 14 held-back markers |
| --- | ---: | ---: | ---: |
| 1 | −522 | −522 | 0 |
| 2 | −510 | −510 | 0 |
| 3 | −474 | −474 | 0 |

Negative means the recorded return was early. The results are integer-sample peaks independently checked using SciPy. This is placement after the host’s compensation, not the round-trip monitoring time. A saved correction from a previous activation could have missed by 48 samples here. **Remeasure after opening the route.** Never assume a DAW’s reported latency is the offset of the recorded audio.

### Worker overhead

Two 43-second runs per version. Four stereo apps fed a 30-second RAM history. CPU is average percent of one core from the two-second reading to the 43-second reading. Memory is worker RSS at the end of each run. These numbers exclude the sending apps, system audio services, GUI, DAW and client.

| Worker | Capture rate | CPU, two runs | RSS, two runs |
| --- | ---: | ---: | ---: |
| [0.3.0](https://github.com/jts-nyc/audioflow/commit/497696723918a1d78be32ff6851fd115a4d083b8) | 48 kHz | 1.90%, 1.90% | 106.73, 106.62 MiB |
| 0.4.0 | 44.1 kHz | 1.54%, 1.51% | 101.03, 98.05 MiB |

The sender configuration was the same. The newer worker adopted the output’s native rate, which reduced retained samples by 8.125%. This comparison cannot attribute the difference to code optimization alone. CPU and RSS vary with system activity. Run the [worker benchmark](../scripts/buffer-benchmark.py) on the intended machine.

### Earlier control and external references

The [earlier Relay control](benchmarks/relay-passive-timing.csv) used the native Relay engine with software inputs at 44.1 kHz and a 512-frame callback. The pre-output digital path stayed at 768 frames (17.415 ms) both disarmed and during three passive capture cycles. There were no mismatched samples after alignment. Stock Relay could not open the duplex configuration. [Exploratory duplex returns](benchmarks/relay-channel-timing.csv) used an adapted, unshipped device adapter and included monitoring. They are not comparable to the REAPER input-only measurement.

The 0.1 ms, 500 ms, 2 ms and one-sample limits are project engineering targets. They are not universal thresholds for human perception. [Lester and Boley’s live-monitoring study](https://boseperformer.com/images/7/7b/AES_Latency.pdf) gives performance context. [Apple’s monitoring guide](https://support.apple.com/en-us/105040) describes the buffer trade-off. [Ableton’s recording guide](https://help.ableton.com/hc/en-us/articles/19450890686876-Recordings-are-out-of-sync) explains monitoring and recording offsets. [Neural Amp Modeler](https://neural-amp-modeler.readthedocs.io/en/latest/tutorials/gui.html) illustrates why stable timing matters when matching dry and reamped audio.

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
