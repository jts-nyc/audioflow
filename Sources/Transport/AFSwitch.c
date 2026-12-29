#include "AFSwitch.h"

#include <math.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static uint32_t clamp_u32(uint32_t v, uint32_t lo, uint32_t hi) {
  if (v < lo)
    return lo;
  if (v > hi)
    return hi;
  return v;
}

void af_switch_init(AFSwitchState *sw, uint32_t channels, uint32_t rampSamples,
                    uint32_t barrierSamples, uint64_t generationA,
                    AFSwitchFlushFn flushFn, void *flushCtx) {
  if (!sw)
    return;
  memset(sw, 0, sizeof(*sw));
  sw->channels = clamp_u32(channels, 1U, 8U);
  sw->rampSamples = clamp_u32(rampSamples, 64U, 128U);
  sw->barrierSamples = barrierSamples > 0 ? barrierSamples : 32U;
  sw->phase = AF_SWITCH_A_ACTIVE;
  sw->generationA = generationA;
  sw->activeGeneration = generationA;
  sw->flushFn = flushFn;
  sw->flushCtx = flushCtx;
}

bool af_switch_request(AFSwitchState *sw, uint64_t generationB,
                       int64_t currentAbsSample) {
  if (!sw || sw->phase != AF_SWITCH_A_ACTIVE || generationB == sw->generationA)
    return false;
  sw->generationB = generationB;
  sw->transitionStartSample = currentAbsSample;
  sw->phaseProgress = 0;
  sw->privacyBoundaryCommitted = false;
  sw->sourceBReady = false;
  sw->sourceBFailed = false;
  sw->phase = AF_SWITCH_FADE_OUT_A;
  return true;
}

void af_switch_set_source_b_status(AFSwitchState *sw, bool ready, bool failed) {
  if (!sw)
    return;
  sw->sourceBReady = ready && !failed;
  sw->sourceBFailed = failed;
}

static void zero_frame(float *dst, uint32_t channels) {
  for (uint32_t c = 0; c < channels; c++)
    dst[c] = 0.0f;
}

static void copy_scaled_frame(float *dst, const float *src, uint32_t channels,
                              float gain) {
  if (!src || gain == 0.0f) {
    zero_frame(dst, channels);
    return;
  }
  for (uint32_t c = 0; c < channels; c++)
    dst[c] = src[c] * gain;
}

static void commit_retirement(AFSwitchState *sw) {
  if (sw->privacyBoundaryCommitted)
    return;
  if (sw->flushFn) {
    sw->flushFn(sw->flushCtx);
    sw->flushCount++;
  }
  sw->retiredGeneration = sw->generationA;
  sw->activeGeneration = 0ULL;
  sw->privacyBoundaryCommitted = true;
}

void af_switch_process(AFSwitchState *sw, int64_t absSampleStart,
                       const float *inA, const float *inB, float *out,
                       uint32_t frames) {
  (void)absSampleStart;
  if (!sw || !out || frames == 0)
    return;

  uint32_t ch = sw->channels;
  for (uint32_t i = 0; i < frames; i++) {
    const float *frameA = inA ? inA + (size_t)i * ch : NULL;
    const float *frameB = inB ? inB + (size_t)i * ch : NULL;
    float *dst = out + (size_t)i * ch;

    switch (sw->phase) {
    case AF_SWITCH_A_ACTIVE:
      copy_scaled_frame(dst, frameA, ch, 1.0f);
      break;

    case AF_SWITCH_FADE_OUT_A: {
      // Raised cosine from 1 -> 0 over rampSamples. Never reads inB.
      double t = ((double)sw->phaseProgress + 0.5) / (double)sw->rampSamples;
      float gain = (float)(0.5 * (1.0 + cos(M_PI * t)));
      copy_scaled_frame(dst, frameA, ch, gain);
      sw->samplesFadedOut++;
      sw->phaseProgress++;
      if (sw->phaseProgress >= sw->rampSamples) {
        sw->phase = AF_SWITCH_ZERO_BARRIER;
        sw->phaseProgress = 0;
        commit_retirement(sw);
      }
      break;
    }

    case AF_SWITCH_ZERO_BARRIER:
      zero_frame(dst, ch);
      sw->zeroBarrierSamples++;
      sw->phaseProgress++;
      if (sw->phaseProgress >= sw->barrierSamples) {
        sw->phase = AF_SWITCH_PRIME_B;
        sw->phaseProgress = 0;
      }
      break;

    case AF_SWITCH_PRIME_B:
      if (sw->sourceBFailed) {
        sw->phase = AF_SWITCH_SILENT_FAIL;
        sw->activeGeneration = 0ULL;
        zero_frame(dst, ch);
      } else if (sw->sourceBReady) {
        sw->phase = AF_SWITCH_FADE_IN_B;
        sw->activeGeneration = sw->generationB;
        sw->phaseProgress = 0;
        // Render first fade-in sample of B immediately on this sample.
        double t = ((double)sw->phaseProgress + 0.5) / (double)sw->rampSamples;
        float gain = (float)(0.5 * (1.0 - cos(M_PI * t)));
        copy_scaled_frame(dst, frameB, ch, gain);
        sw->samplesFadedIn++;
        sw->phaseProgress++;
        if (sw->phaseProgress >= sw->rampSamples) {
          sw->phase = AF_SWITCH_B_ACTIVE;
          sw->phaseProgress = 0;
        }
      } else {
        // Still waiting for B to prime; hold exact silence (A is retired).
        zero_frame(dst, ch);
        sw->zeroBarrierSamples++;
      }
      break;

    case AF_SWITCH_FADE_IN_B: {
      if (sw->sourceBFailed) {
        sw->phase = AF_SWITCH_SILENT_FAIL;
        sw->activeGeneration = 0ULL;
        zero_frame(dst, ch);
        break;
      }
      double t = ((double)sw->phaseProgress + 0.5) / (double)sw->rampSamples;
      float gain = (float)(0.5 * (1.0 - cos(M_PI * t)));
      copy_scaled_frame(dst, frameB, ch, gain);
      sw->samplesFadedIn++;
      sw->phaseProgress++;
      if (sw->phaseProgress >= sw->rampSamples) {
        sw->phase = AF_SWITCH_B_ACTIVE;
        sw->phaseProgress = 0;
      }
      break;
    }

    case AF_SWITCH_B_ACTIVE:
      if (sw->sourceBFailed) {
        sw->phase = AF_SWITCH_SILENT_FAIL;
        sw->activeGeneration = 0ULL;
        zero_frame(dst, ch);
      } else {
        copy_scaled_frame(dst, frameB, ch, 1.0f);
      }
      break;

    case AF_SWITCH_SILENT_FAIL:
    default:
      zero_frame(dst, ch);
      break;
    }
  }
}
