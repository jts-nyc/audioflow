#ifndef AUDIOFLOW_PLL_H
#define AUDIOFLOW_PLL_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Low-latency live fractional-delay PLL ASRC.
// Uses a 16-tap Blackman-windowed sinc kernel (8-sample = 0.167 ms @ 48 kHz
// causal lookahead) with a 1024-phase precomputed table, timestamp-derived
// rate feedforward, and a bounded PI FIFO-fill controller. Preserves exact
// zero-latency bypass when producer and consumer share a hardware clock.

#define AF_PLL_TAPS 16U
#define AF_PLL_HALF_TAPS 8U
#define AF_PLL_PHASES 1024U
#define AF_PLL_FIFO_FRAMES 4096U
#define AF_PLL_MAX_CHANNELS 8U

typedef struct {
  uint32_t channels;
  double nominalRatio; // sourceRate / targetRate
  double sourceSampleRate;
  double targetSampleRate;
  double maxDriftPPM;
  double maxSlewPPMPerSec;
  double targetFillFrames;
  double kp;
  double ki;
  bool sameClockBypass;

  // Dynamic state (cleared by af_pll_reset)
  double feedforwardRatio;
  double currentRatio;
  double integralError;
  uint64_t writeFrame;
  double readPos;
  bool primed;
  uint64_t underflows;
  uint64_t overruns;

  // Precomputed normalized Blackman-sinc kernel table [PHASES + 1][TAPS]
  float kernel[AF_PLL_PHASES + 1U][AF_PLL_TAPS];

  // Interleaved circular FIFO [AF_PLL_FIFO_FRAMES * AF_PLL_MAX_CHANNELS]
  float fifo[AF_PLL_FIFO_FRAMES * AF_PLL_MAX_CHANNELS];
} AFPLL;

void af_pll_init(AFPLL *pll, uint32_t channels, double sourceRate,
                 double targetRate, double targetFillFrames,
                 bool sameClockBypass);

// Clears FIFO and controller state. Suitable as AFSwitch zero-barrier callback.
void af_pll_reset(AFPLL *pll);

// Optional timestamp-derived instantaneous rate ratio feedforward (source/target).
void af_pll_update_feedforward(AFPLL *pll, double observedRatio);

// Pushes interleaved input frames into the PLL FIFO.
bool af_pll_push(AFPLL *pll, const float *interleavedIn, uint32_t inFrames);

// Pulls `outFrames` interleaved output frames at the target clock.
// In sameClockBypass mode, copies exact unmodified samples when available.
// On underflow, fills with exact 0.0f and increments pll->underflows.
uint32_t af_pll_pull(AFPLL *pll, float *interleavedOut, uint32_t outFrames);

double af_pll_fill_frames(const AFPLL *pll);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_PLL_H
