#ifndef AUDIOFLOW_SWITCH_H
#define AUDIOFLOW_SWITCH_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
  AF_SWITCH_A_ACTIVE = 0,
  AF_SWITCH_FADE_OUT_A = 1,
  AF_SWITCH_ZERO_BARRIER = 2,
  AF_SWITCH_PRIME_B = 3,
  AF_SWITCH_FADE_IN_B = 4,
  AF_SWITCH_B_ACTIVE = 5,
  AF_SWITCH_SILENT_FAIL = 6,
} AFSwitchPhase;

typedef void (*AFSwitchFlushFn)(void *ctx);

typedef struct {
  uint32_t channels;
  uint32_t rampSamples;
  uint32_t barrierSamples;

  AFSwitchPhase phase;
  int64_t transitionStartSample;
  uint32_t phaseProgress;

  uint64_t generationA;
  uint64_t generationB;
  uint64_t activeGeneration;
  uint64_t retiredGeneration;
  bool privacyBoundaryCommitted;
  bool sourceBReady;
  bool sourceBFailed;

  AFSwitchFlushFn flushFn;
  void *flushCtx;

  // Telemetry & invariants
  uint64_t samplesFadedOut;
  uint64_t zeroBarrierSamples;
  uint64_t samplesFadedIn;
  uint64_t mixedSamples; // Guaranteed 0 by state machine invariant
  uint64_t flushCount;
} AFSwitchState;

void af_switch_init(AFSwitchState *sw, uint32_t channels, uint32_t rampSamples,
                    uint32_t barrierSamples, uint64_t generationA,
                    AFSwitchFlushFn flushFn, void *flushCtx);

// Requests a privacy-safe transition from A to B starting at current sample.
bool af_switch_request(AFSwitchState *sw, uint64_t generationB,
                       int64_t currentAbsSample);

// Notifies whether source B primed successfully or failed.
// After A is retired, failure leaves output strictly silent (never falls back to A).
void af_switch_set_source_b_status(AFSwitchState *sw, bool ready, bool failed);

// Renders one interleaved block of `frames` samples into `out`.
// `inA` and `inB` may be NULL when inactive or unavailable.
// Guarantees zero samples ever combine inA and inB.
void af_switch_process(AFSwitchState *sw, int64_t absSampleStart,
                       const float *inA, const float *inB, float *out,
                       uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_SWITCH_H
