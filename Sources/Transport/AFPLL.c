#include "AFPLL.h"

#include <math.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static double clamp_d(double v, double lo, double hi) {
  if (v < lo)
    return lo;
  if (v > hi)
    return hi;
  return v;
}

static void build_kernel(AFPLL *pll, double cutoffScale) {
  // 16-tap Blackman-windowed sinc centered at tap index HALF_TAPS - 1 + frac.
  const double half = (double)AF_PLL_HALF_TAPS;
  for (uint32_t p = 0; p <= AF_PLL_PHASES; p++) {
    double frac = (double)p / (double)AF_PLL_PHASES;
    double sum = 0.0;
    double raw[AF_PLL_TAPS];
    for (uint32_t t = 0; t < AF_PLL_TAPS; t++) {
      // Sample offset relative to floor(readPos): k = t - (HALF_TAPS - 1)
      double k = (double)((int32_t)t - (int32_t)(AF_PLL_HALF_TAPS - 1U));
      double x = k - frac;
      double sinc;
      double arg = M_PI * x * cutoffScale;
      if (fabs(arg) < 1e-12) {
        sinc = cutoffScale;
      } else {
        sinc = sin(arg) / (M_PI * x);
      }
      // Blackman window over [-half, +half]
      double u = (x + half) / (2.0 * half);
      double win = 0.0;
      if (u >= 0.0 && u <= 1.0) {
        win = 0.42 - 0.5 * cos(2.0 * M_PI * u) + 0.08 * cos(4.0 * M_PI * u);
      }
      raw[t] = sinc * win;
      sum += raw[t];
    }
    double inv = fabs(sum) > 1e-12 ? 1.0 / sum : 1.0;
    for (uint32_t t = 0; t < AF_PLL_TAPS; t++) {
      pll->kernel[p][t] = (float)(raw[t] * inv);
    }
  }
}

void af_pll_init(AFPLL *pll, uint32_t channels, double sourceRate,
                 double targetRate, double targetFillFrames,
                 bool sameClockBypass) {
  if (!pll)
    return;
  memset(pll, 0, sizeof(*pll));
  pll->channels =
      channels < 1U ? 1U : (channels > AF_PLL_MAX_CHANNELS ? AF_PLL_MAX_CHANNELS : channels);
  if (sourceRate < 8000.0)
    sourceRate = 48000.0;
  if (targetRate < 8000.0)
    targetRate = 48000.0;
  pll->nominalRatio = sourceRate / targetRate;
  pll->sourceSampleRate = sourceRate;
  pll->targetSampleRate = targetRate;
  pll->maxDriftPPM = 500.0;
  pll->maxSlewPPMPerSec = 2000.0;
  pll->sameClockBypass = sameClockBypass;

  // Target post-pull headroom strictly above the 8-sample sinc lookahead.
  double minTarget = sameClockBypass ? 0.0 : (double)(AF_PLL_HALF_TAPS + 16U);
  pll->targetFillFrames = targetFillFrames < minTarget ? minTarget : targetFillFrames;
  if (pll->targetFillFrames > (double)(AF_PLL_FIFO_FRAMES / 2U))
    pll->targetFillFrames = (double)(AF_PLL_FIFO_FRAMES / 2U);

  // Overdamped 2nd-order PI controller in time-domain units (omega=6 rad/s,
  // zeta=1.2 => zero overshoot and fast enough pull-in to handle full +-500 ppm
  // without feedforward even at the minimum 24-frame target headroom).
  const double omega = 6.0;
  const double zeta = 1.2;
  pll->kp = 2.0 * zeta * omega; // s^-1 applied to fill error in source seconds
  pll->ki = omega * omega;      // s^-2 applied to integrated fill error (s^2)

  double cutoff = pll->nominalRatio > 1.0 ? 0.94 / pll->nominalRatio : 0.94;
  build_kernel(pll, cutoff);
  af_pll_reset(pll);
}

void af_pll_reset(AFPLL *pll) {
  if (!pll)
    return;
  pll->feedforwardRatio = pll->nominalRatio;
  pll->currentRatio = pll->nominalRatio;
  pll->integralError = 0.0;
  pll->writeFrame = 0ULL;
  pll->readPos = 0.0;
  pll->primed = false;
  pll->underflows = 0ULL;
  pll->overruns = 0ULL;
  memset(pll->fifo, 0, sizeof(pll->fifo));
}

void af_pll_update_feedforward(AFPLL *pll, double observedRatio) {
  if (!pll || !isfinite(observedRatio) || observedRatio <= 0.0)
    return;
  double maxRel = pll->maxDriftPPM * 1e-6;
  double lo = pll->nominalRatio * (1.0 - maxRel);
  double hi = pll->nominalRatio * (1.0 + maxRel);
  pll->feedforwardRatio = clamp_d(observedRatio, lo, hi);
}

double af_pll_fill_frames(const AFPLL *pll) {
  if (!pll)
    return 0.0;
  return (double)pll->writeFrame - pll->readPos;
}

bool af_pll_push(AFPLL *pll, const float *interleavedIn, uint32_t inFrames) {
  if (!pll || !interleavedIn || inFrames == 0)
    return false;
  uint32_t ch = pll->channels;
  double available = (double)pll->writeFrame - pll->readPos;
  if (available + (double)inFrames >= (double)(AF_PLL_FIFO_FRAMES - AF_PLL_TAPS)) {
    pll->overruns++;
    // Advance readPos to preserve freshest audio without corrupting unread history.
    double excess = available + (double)inFrames -
                    (double)(AF_PLL_FIFO_FRAMES - AF_PLL_TAPS - 16U);
    if (excess > 0.0)
      pll->readPos += excess;
  }

  for (uint32_t f = 0; f < inFrames; f++) {
    uint32_t idx = (uint32_t)((pll->writeFrame + f) & (AF_PLL_FIFO_FRAMES - 1U));
    memcpy(pll->fifo + (size_t)idx * ch, interleavedIn + (size_t)f * ch,
           (size_t)ch * sizeof(float));
  }
  pll->writeFrame += inFrames;
  return true;
}

uint32_t af_pll_pull(AFPLL *pll, float *interleavedOut, uint32_t outFrames) {
  if (!pll || !interleavedOut || outFrames == 0)
    return 0;
  uint32_t ch = pll->channels;
  memset(interleavedOut, 0, (size_t)outFrames * ch * sizeof(float));

  if (pll->sameClockBypass) {
    uint64_t rIdx = (uint64_t)llround(pll->readPos);
    uint64_t avail = pll->writeFrame > rIdx ? pll->writeFrame - rIdx : 0ULL;
    uint32_t take = avail < outFrames ? (uint32_t)avail : outFrames;
    for (uint32_t f = 0; f < take; f++) {
      uint32_t slot = (uint32_t)((rIdx + f) & (AF_PLL_FIFO_FRAMES - 1U));
      memcpy(interleavedOut + (size_t)f * ch, pll->fifo + (size_t)slot * ch,
             (size_t)ch * sizeof(float));
    }
    pll->readPos = (double)(rIdx + take);
    if (take < outFrames)
      pll->underflows++;
    return take;
  }

  // Wait until FIFO has post-pull target headroom + one output block + sinc lookahead.
  double fill = (double)pll->writeFrame - pll->readPos;
  if (!pll->primed) {
    double needed = pll->targetFillFrames + (double)outFrames * pll->nominalRatio +
                    (double)AF_PLL_HALF_TAPS;
    if (fill < needed) {
      pll->underflows++;
      return 0;
    }
    // Start at AF_PLL_HALF_TAPS so negative taps [-7..0] are valid in-range history.
    if (pll->readPos < (double)AF_PLL_HALF_TAPS)
      pll->readPos = (double)AF_PLL_HALF_TAPS;
    pll->primed = true;
    fill = (double)pll->writeFrame - pll->readPos;
  }

  // Compare expected POST-PULL fill (in source frames) against targetFillFrames,
  // converted to seconds using sourceSampleRate.
  double postFillEst = fill - (double)outFrames * pll->currentRatio;
  double errSec = (postFillEst - pll->targetFillFrames) / pll->sourceSampleRate;
  double blockSec = (double)outFrames / pll->targetSampleRate;
  double maxRel = pll->maxDriftPPM * 1e-6;
  double integLimit = maxRel / pll->ki;
  pll->integralError =
      clamp_d(pll->integralError + errSec * blockSec, -integLimit, integLimit);

  double adjust =
      1.0 + clamp_d(pll->kp * errSec + pll->ki * pll->integralError, -maxRel,
                    maxRel);
  double desiredRatio = pll->feedforwardRatio * adjust;
  double lo = pll->nominalRatio * (1.0 - maxRel);
  double hi = pll->nominalRatio * (1.0 + maxRel);
  desiredRatio = clamp_d(desiredRatio, lo, hi);

  double maxDelta =
      pll->nominalRatio * (pll->maxSlewPPMPerSec * 1e-6) * blockSec;
  double delta = desiredRatio - pll->currentRatio;
  if (delta > maxDelta)
    delta = maxDelta;
  if (delta < -maxDelta)
    delta = -maxDelta;
  pll->currentRatio += delta;

  uint32_t produced = 0;
  for (uint32_t f = 0; f < outFrames; f++) {
    int64_t base = (int64_t)floor(pll->readPos);
    int64_t maxNeed = base + (int64_t)AF_PLL_HALF_TAPS;
    int64_t minNeed = base - (int64_t)(AF_PLL_HALF_TAPS - 1U);
    if (maxNeed >= (int64_t)pll->writeFrame || minNeed < 0) {
      pll->underflows++;
      break;
    }

    double frac = pll->readPos - (double)base;
    double pScaled = frac * (double)AF_PLL_PHASES;
    uint32_t p0 = (uint32_t)pScaled;
    if (p0 >= AF_PLL_PHASES)
      p0 = AF_PLL_PHASES - 1U;
    float alpha = (float)(pScaled - (double)p0);
    const float *k0 = pll->kernel[p0];
    const float *k1 = pll->kernel[p0 + 1U];

    float acc[AF_PLL_MAX_CHANNELS] = {0};
    for (uint32_t t = 0; t < AF_PLL_TAPS; t++) {
      float w = k0[t] + alpha * (k1[t] - k0[t]);
      int64_t sIdx = base + (int64_t)t - (int64_t)(AF_PLL_HALF_TAPS - 1U);
      uint32_t slot = (uint32_t)((uint64_t)sIdx & (AF_PLL_FIFO_FRAMES - 1U));
      const float *src = pll->fifo + (size_t)slot * ch;
      for (uint32_t c = 0; c < ch; c++) {
        acc[c] += w * src[c];
      }
    }
    memcpy(interleavedOut + (size_t)f * ch, acc, (size_t)ch * sizeof(float));
    pll->readPos += pll->currentRatio;
    produced++;
  }
  return produced;
}
