# Digital timing fixture

Run these checks only on a test Mac with ordinary audio work stopped. The **clock**, **direct** and **switch** tests use Core Audio alone. The remaining tests use an installed copy of REAPER at `/Applications/REAPER.app` (system Applications folder). They create a disposable project and configuration. Leave that window alone until it closes. Do not run a second copy at the same time.

## Before running

- Use an Apple silicon Mac, the local command line tools, Python 3 with NumPy and SciPy, and an Audioflow release build. We ran with Python 3.13.9, NumPy 2.3.5 and SciPy 1.16.3.
- Quit other REAPER instances and stop existing Audioflow sessions. Select the built-in stereo speakers for normal output and alerts, set 44.1 kHz, and mute output. The runner checks for a 512-frame buffer before and after testing and refuses incompatible settings. Baseline runs (without `--io-frames`) never request a rate, buffer, volume or default-device change. Passing `--io-frames N` negotiates the virtual aggregate buffer size (and configures `coreaudiobs=N` / `coreaudiobsuse=1` in REAPER’s disposable profile) while re-checking the built-in speaker endpoint afterwards; it cannot guarantee Core Audio did not transiently alter an internal state while REAPER held the output open. Recheck hardware settings after testing.
- The generator is software only, with a peak at or below −100 dBFS. The receiver tests temporarily publish Audioflow Input to other apps. REAPER gets a fresh profile, microphone access blocked, no MIDI or network access and no write permission elsewhere under the home directory. Its input is checked before arming. The placement test sends a probe below −98 dBFS with the return track disconnected from the main bus. The test quits only its own REAPER process. There is no physical loopback.
- Local traces, temporary profiles, WAVs and timestamp files can take significant disk space. The runner prints the trace directory, and clock and stress tests also create normal test takes in the Audioflow library. Keep those files private. Share only reviewed aggregate numbers. Dispose of the generated data after reviewing it.

From the repository root, with NumPy and SciPy installed in your preferred environment, run the checks individually.

```sh
./scripts/build.sh
python3 scripts/benchmarks/run.py clock --seconds 12
python3 scripts/benchmarks/run.py direct
python3 scripts/benchmarks/switch.py
python3 scripts/benchmarks/run.py stereo
python3 scripts/benchmarks/run.py split
python3 scripts/benchmarks/run.py split --identical
python3 scripts/benchmarks/run.py stress
python3 scripts/benchmarks/run.py placement
```

Use `--app /path/to/Audioflow.app` to test a different build with the same CLI, `--io-frames N` (`14..4096`) to benchmark low-buffer virtual aggregate delivery (re-checking built-in speaker settings before and after), and `--system-speaker` to target the muted built-in alerts/speakers device when headphones are the default output. Repeat on fresh routes. `clock` accepts 4–600 seconds. The other modes run for a fixed interval. The runner writes `summary.json` and, for delivery tests, a callback-level `times.csv`. Review error counts, changes in device format and underrun values before interpreting latency.

For preallocated causal SIMD/Accelerate DSP benchmarks (`AFCausalFIR` 64/128-tap and 8-channel 6-layer causal residual TCN across 16/32-frame blocks at 44.1/48/96 kHz), build and run `./experimental/scripts/build-tier2.sh && ./dist/bin/causal-dsp-bench`.

## How it works

1. Independent processes generate deterministic sequences indexed by the built-in output device’s sample counter. The source logs render callback entry time and the scheduled host time of each first output sample. The source and receiver use the same Mac wall clock to relate callback entries. This is a software timestamp comparison. Discard runs with wall-clock steps or unrelated device changes.
2. The clock test saves four stereo stems and invokes `sync`. The delivery tests sample the virtual input directly or at REAPER’s first track effect. The REAPER test uses the standard [ReaScript API](https://www.reaper.fm/sdk/reascript/reascripthelp.html) and [JSFX](https://www.reaper.fm/sdk/js/vars.php). The instrumented track has no main send. Data is collected in memory during the run, then written to the temporary folder.
3. SciPy locates a known sequence with one 8,192-frame correlation. A single start position must predict every later sample, including transitions. The source-switch check below compares against both known sequences. The threshold is 1e-10 linear amplitude. Report initial silent frames separately. `skewFrames` is the difference between recovered source counters on the first receiver block. The seeded split test also verifies channel order. A repeated identical signal alone could hide a swap.
4. For a matching sample `s` in a producer block starting at `b`, scheduled delivery is the receiver callback time minus the producer’s scheduled first-frame timestamp minus `(s − b) / sampleRate`. Report the first frame of each received block. Render-entry delay uses the producer callback’s actual entry instead, including render-ahead. These endpoints answer different questions. No estimate of acoustic latency is made.
5. The 47-second stress test checks one channel of each stereo pair while it adds and removes rolling capture three times. It labels transition, armed and off intervals from command start and acknowledgment times. It inspects, saves, synchronizes and checks each export against the four independent sequences. A median shift is a relative statistic. A callback’s timestamp jitter is different from a missing or repeated audio sample.
6. The placement test opens the virtual input on a guarded test source, switches it to the disposable REAPER process, then records an unmonitored return in that same host. It inspects the item position and take offset, and stops if either is nonzero. It calibrates from seven early bursts on take one. Seven later bursts are polarity-reversed and displaced by one-third second in the stimulus. They never enter the calibration estimate. A second take repeats the test on the same open route. A single first-take profile is applied to both recordings. SciPy independently checks the trimmed files.

7. The switch test keeps a direct receiver open. It alternates two independently seeded signals six times. It measures request and reply times and identifies the first callback carrying the next signal alone. Each intermediate frame is checked against silence and the sum of the two expected signals. The pilot logs report total silent and mixed frames per run. The packaged scorer also breaks them down by transition.

For physical monitoring and low-buffer procedures, see the [performance guide](../../docs/performance.md).
