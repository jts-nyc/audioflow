# Audioflow Experimental Tier 2 R&D

This directory holds standalone Tier 2 prototypes and ML/DSP research tooling that are **not yet wired into the shipping `Audioflow.app`**. They are separated from the shipping driverless Swift app so the main repository stays focused and auditable, while keeping all C11 modules, sanitizer harnesses, and benchmarks building and verified in CI.

## Contents

- **`Transport/`** — User-space C11 lock-free primitives:
  - `AFTransport.{h,c}`: fixed-width ABI, race-free slot leases, variable-block binary search, and generation-checked timeline overwrites.
  - `AFSwitch.{h,c}`: click-free, privacy-safe raised-cosine fade-out → zero barrier + flush → prime → fade-in switching (0 mixed frames).
  - `AFPLL.{h,c}`: 16-tap Blackman-sinc fractional-delay ASRC with exact common-clock bypass and overdamped PI lock (verified 5×30s up to ±500 ppm @ 24–48f).
  - `AFCausalDSP.{h,c}`: 0-lookahead causal 64/128-tap FIR and 8-ch 6-layer dilated residual TCN (scalar, ARM64 NEON, and Accelerate/vDSP).
- **`Driver/`** — Core Audio HAL `AudioServerPlugIn` integration prototype (`AudioflowDriver.driver`) and fake-host ASan/UBSan + TSan harness (`DriverHarness.c`).
  - *Status:* HAL COM/property/clock/stress verified in harness; **not yet wired to a sandboxed `coreaudiod` Mach broker** (`AFSwitch` and `AFPLL` are standalone modules). Installing it today exposes a silent virtual device.
- **`AudioUnit/`** — AUv2 `aufx` bridge (`AudioflowBridge.component`, `afbr`/`AFlw`) with preallocated 8-slot pool, lock-free parameter setters, packed atomic ownership, epoch-tagged feedback ring, direct ASan/UBSan + TSan harness (`BridgeHarness.c`), and Apple `auval` validation (0 errors, 0 warnings).
  - *Status:* Verified in-process and under `auval`; cross-process DAW-to-app transport integration is pending.
- **`benchmarks/CausalDSPBench.c`** — Microbenchmark and causality/equivalence checker for `AFCausalDSP`.
- **`dataset-runner.py`** — Offline memory-mapped streaming Float32 NAM / IR / AEC dataset alignment and split runner (requires `numpy` and `scipy`).
- **`scripts/`** — Opt-in build and install helpers (`build-tier2.sh`, `install-au.sh`, `uninstall-au.sh`, `install-driver.sh`, `uninstall-driver.sh`).

## Build and verify (zero `sudo`)

```bash
./experimental/scripts/build-tier2.sh
./dist/bin/driver-harness-asan
./dist/bin/driver-harness-tsan
./dist/bin/bridge-harness-asan
./dist/bin/bridge-harness-tsan
./dist/bin/causal-dsp-bench
python3 experimental/dataset-runner.py --self-test
```
