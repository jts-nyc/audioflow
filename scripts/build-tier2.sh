#!/bin/bash
# Builds and ad-hoc signs Tier 2 C artifacts in user-space (zero sudo):
#   - dist/AudioflowDriver.driver     (Core Audio HAL AudioServerPlugIn bundle)
#   - dist/AudioflowBridge.component  (AUv2 aufx AudioComponent bundle)
#   - dist/bin/driver-harness-asan    (Fake HAL host + ASan/UBSan)
#   - dist/bin/driver-harness-tsan    (Fake HAL host + TSan)
#   - dist/bin/bridge-harness-asan    (Direct AUv2 host + ASan/UBSan)
#   - dist/bin/causal-dsp-bench       (Causal FIR & 8ch 6-layer TCN benchmark)
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN_ID="${SIGN_IDENTITY:--}"
COMMON_FLAGS=(-std=c11 -Wall -Wextra -Werror -ISources/Transport/include)
TRANSPORT_SRC=(
  Sources/Transport/AFTransport.c
  Sources/Transport/AFSwitch.c
  Sources/Transport/AFPLL.c
  Sources/Transport/AFCausalDSP.c
)

mkdir -p dist/bin

# 1. Core Audio HAL AudioServerPlugIn bundle (dist/AudioflowDriver.driver)
DRIVER_BUNDLE="$PWD/dist/AudioflowDriver.driver"
rm -rf "$DRIVER_BUNDLE"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"
cp Driver/Info.plist "$DRIVER_BUNDLE/Contents/Info.plist"
clang -O3 -bundle "${COMMON_FLAGS[@]}" -IDriver \
  Driver/AudioflowDriver.c \
  Sources/Transport/AFTransport.c \
  -framework CoreAudio -framework CoreFoundation -lpthread \
  -o "$DRIVER_BUNDLE/Contents/MacOS/AudioflowDriver"
codesign --force --sign "$SIGN_ID" "$DRIVER_BUNDLE"
codesign --verify --strict "$DRIVER_BUNDLE"

# 2. AUv2 aufx Component bundle (dist/AudioflowBridge.component)
AU_BUNDLE="$PWD/dist/AudioflowBridge.component"
rm -rf "$AU_BUNDLE"
mkdir -p "$AU_BUNDLE/Contents/MacOS"
cp AudioUnit/Info.plist "$AU_BUNDLE/Contents/Info.plist"
clang -O3 -bundle "${COMMON_FLAGS[@]}" -IAudioUnit \
  AudioUnit/AudioflowBridge.c \
  Sources/Transport/AFTransport.c \
  -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lpthread \
  -o "$AU_BUNDLE/Contents/MacOS/AudioflowBridge"
codesign --force --sign "$SIGN_ID" "$AU_BUNDLE"
codesign --verify --strict "$AU_BUNDLE"

# 3. Fake HAL host harness (ASan + UBSan)
clang -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
  "${COMMON_FLAGS[@]}" -IDriver \
  Driver/DriverHarness.c Driver/AudioflowDriver.c \
  Sources/Transport/AFTransport.c Sources/Transport/AFSwitch.c Sources/Transport/AFPLL.c \
  -framework CoreAudio -framework CoreFoundation -lpthread -lm \
  -o dist/bin/driver-harness-asan

# 4. Fake HAL host harness (TSan)
clang -O1 -g -fsanitize=thread -fno-omit-frame-pointer \
  "${COMMON_FLAGS[@]}" -IDriver \
  Driver/DriverHarness.c Driver/AudioflowDriver.c \
  Sources/Transport/AFTransport.c Sources/Transport/AFSwitch.c Sources/Transport/AFPLL.c \
  -framework CoreAudio -framework CoreFoundation -lpthread -lm \
  -o dist/bin/driver-harness-tsan

# 5. AUv2 direct host harness (ASan + UBSan)
clang -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
  "${COMMON_FLAGS[@]}" -IAudioUnit \
  AudioUnit/BridgeHarness.c AudioUnit/AudioflowBridge.c \
  Sources/Transport/AFTransport.c \
  -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lpthread -lm \
  -o dist/bin/bridge-harness-asan

# 6. AUv2 direct host harness (TSan)
clang -O1 -g -fsanitize=thread -fno-omit-frame-pointer \
  "${COMMON_FLAGS[@]}" -IAudioUnit \
  AudioUnit/BridgeHarness.c AudioUnit/AudioflowBridge.c \
  Sources/Transport/AFTransport.c \
  -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lpthread -lm \
  -o dist/bin/bridge-harness-tsan

# 7. Causal DSP SIMD / Accelerate benchmark (-O3)
clang -O3 "${COMMON_FLAGS[@]}" \
  scripts/benchmarks/CausalDSPBench.c \
  Sources/Transport/AFCausalDSP.c \
  -framework Accelerate -lm \
  -o dist/bin/causal-dsp-bench

echo "Built Tier 2 artifacts:"
echo "  $DRIVER_BUNDLE"
echo "  $AU_BUNDLE"
echo "  dist/bin/driver-harness-asan"
echo "  dist/bin/driver-harness-tsan"
echo "  dist/bin/bridge-harness-asan"
echo "  dist/bin/bridge-harness-tsan"
echo "  dist/bin/causal-dsp-bench"
