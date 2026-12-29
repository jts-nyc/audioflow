#include "AFCausalDSP.h"

#define ACCELERATE_NEW_LAPACK 1
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// ============================================================================
// Direct Causal Mirrored-Delay FIR
// ============================================================================

bool af_fir_init(AFCausalFIR *fir, uint32_t channels, const float *coeffs,
                 uint32_t taps) {
  if (!fir || !coeffs || channels == 0 || channels > AF_FIR_MAX_CHANNELS ||
      taps == 0 || taps > AF_FIR_MAX_TAPS)
    return false;
  memset(fir, 0, sizeof(*fir));
  fir->taps = taps;
  fir->channels = channels;
  for (uint32_t k = 0; k < taps; k++) {
    fir->coeffsRev[k] = coeffs[taps - 1U - k];
  }
  af_fir_reset(fir);
  return true;
}

void af_fir_reset(AFCausalFIR *fir) {
  if (!fir)
    return;
  fir->writePos = 0;
  memset(fir->history, 0, sizeof(fir->history));
}

void af_fir_process_scalar(AFCausalFIR *fir, const float *in, float *out,
                           uint32_t frames) {
  if (!fir || !in || !out || frames == 0)
    return;
  const uint32_t ch = fir->channels;
  const uint32_t taps = fir->taps;
  const uint32_t mask = AF_FIR_DELAY_CAP - 1U;
  const float *c = fir->coeffsRev;
  uint32_t pos = fir->writePos;

  for (uint32_t f = 0; f < frames; f++) {
    uint32_t w = pos & mask;
    uint32_t endIdx = w + AF_FIR_DELAY_CAP;
    uint32_t startIdx = endIdx - taps + 1U;
    for (uint32_t k = 0; k < ch; k++) {
      float x = in[(size_t)f * ch + k];
      float *h = fir->history[k];
      h[w] = x;
      h[endIdx] = x;
      const float *src = h + startIdx;
      float acc = 0.0f;
      for (uint32_t t = 0; t < taps; t++) {
        acc += src[t] * c[t];
      }
      out[(size_t)f * ch + k] = acc;
    }
    pos = (pos + 1U) & mask;
  }
  fir->writePos = pos;
}

void af_fir_process_neon(AFCausalFIR *fir, const float *in, float *out,
                         uint32_t frames) {
#if !defined(__aarch64__)
  af_fir_process_scalar(fir, in, out, frames);
#else
  if (!fir || !in || !out || frames == 0)
    return;
  const uint32_t ch = fir->channels;
  const uint32_t taps = fir->taps;
  const uint32_t mask = AF_FIR_DELAY_CAP - 1U;
  const float *c = fir->coeffsRev;
  uint32_t pos = fir->writePos;

  for (uint32_t f = 0; f < frames; f++) {
    uint32_t w = pos & mask;
    uint32_t endIdx = w + AF_FIR_DELAY_CAP;
    uint32_t startIdx = endIdx - taps + 1U;
    for (uint32_t k = 0; k < ch; k++) {
      float x = in[(size_t)f * ch + k];
      float *h = fir->history[k];
      h[w] = x;
      h[endIdx] = x;
      const float *src = h + startIdx;

      float32x4_t acc0 = vdupq_n_f32(0.0f);
      float32x4_t acc1 = vdupq_n_f32(0.0f);
      float32x4_t acc2 = vdupq_n_f32(0.0f);
      float32x4_t acc3 = vdupq_n_f32(0.0f);
      uint32_t t = 0;
      for (; t + 16U <= taps; t += 16U) {
        acc0 = vfmaq_f32(acc0, vld1q_f32(src + t), vld1q_f32(c + t));
        acc1 = vfmaq_f32(acc1, vld1q_f32(src + t + 4U), vld1q_f32(c + t + 4U));
        acc2 = vfmaq_f32(acc2, vld1q_f32(src + t + 8U), vld1q_f32(c + t + 8U));
        acc3 =
            vfmaq_f32(acc3, vld1q_f32(src + t + 12U), vld1q_f32(c + t + 12U));
      }
      acc0 = vaddq_f32(vaddq_f32(acc0, acc1), vaddq_f32(acc2, acc3));
      for (; t + 4U <= taps; t += 4U) {
        acc0 = vfmaq_f32(acc0, vld1q_f32(src + t), vld1q_f32(c + t));
      }
      float sum = vaddvq_f32(acc0);
      for (; t < taps; t++) {
        sum += src[t] * c[t];
      }
      out[(size_t)f * ch + k] = sum;
    }
    pos = (pos + 1U) & mask;
  }
  fir->writePos = pos;
#endif
}

void af_fir_process_vdsp(AFCausalFIR *fir, const float *in, float *out,
                         uint32_t frames) {
  if (!fir || !in || !out || frames == 0)
    return;
  const uint32_t ch = fir->channels;
  const uint32_t taps = fir->taps;
  const uint32_t mask = AF_FIR_DELAY_CAP - 1U;
  const float *c = fir->coeffsRev;
  uint32_t pos = fir->writePos;

  for (uint32_t f = 0; f < frames; f++) {
    uint32_t w = pos & mask;
    uint32_t endIdx = w + AF_FIR_DELAY_CAP;
    uint32_t startIdx = endIdx - taps + 1U;
    for (uint32_t k = 0; k < ch; k++) {
      float x = in[(size_t)f * ch + k];
      float *h = fir->history[k];
      h[w] = x;
      h[endIdx] = x;
      float acc = 0.0f;
      vDSP_dotpr(h + startIdx, 1, c, 1, &acc, (vDSP_Length)taps);
      out[(size_t)f * ch + k] = acc;
    }
    pos = (pos + 1U) & mask;
  }
  fir->writePos = pos;
}

// ============================================================================
// 8-Channel, 6-Layer Causal Residual TCN (kernel=3, dilations=1..32, RF=127)
// ============================================================================

static float lcg_uniform(uint32_t *state) {
  *state = 1664525U * (*state) + 1013904223U;
  return (float)((double)(*state) / 4294967296.0 * 2.0 - 1.0);
}

void af_tcn_init(AFCausalTCN *tcn, uint32_t seed) {
  if (!tcn)
    return;
  memset(tcn, 0, sizeof(*tcn));
  const uint32_t dils[AF_TCN_LAYERS] = {1U, 2U, 4U, 8U, 16U, 32U};
  uint32_t rng = seed ? seed : 0xA51F0001U;
  // Glorot-like scale for 24 -> 8 keeping per-layer spectral norm bounded.
  const float scale = 0.20f;
  for (uint32_t l = 0; l < AF_TCN_LAYERS; l++) {
    tcn->dilations[l] = dils[l];
    tcn->resGain[l] = 0.25f;
    for (uint32_t o = 0; o < AF_TCN_CHANNELS; o++) {
      tcn->bias[l][o] = lcg_uniform(&rng) * 0.02f;
      for (uint32_t i = 0; i < AF_TCN_IN_DIM; i++) {
        float w = lcg_uniform(&rng) * scale;
        tcn->weightsRow[l][o][i] = w;
        tcn->weightsCol[l][i][o] = w;
      }
    }
  }
  af_tcn_reset(tcn);
}

void af_tcn_reset(AFCausalTCN *tcn) {
  if (!tcn)
    return;
  memset(tcn->writePos, 0, sizeof(tcn->writePos));
  memset(tcn->history, 0, sizeof(tcn->history));
}

static inline float softsign(float x) { return x / (1.0f + fabsf(x)); }

static void tcn_process_scalar_chunk(AFCausalTCN *tcn, const float *in,
                                     float *out, uint32_t frames) {
  const float *curIn = in;
  float *curOut = tcn->scratchPing;
  const uint32_t mask = AF_TCN_HIST_CAP - 1U;

  for (uint32_t l = 0; l < AF_TCN_LAYERS; l++) {
    if (l == AF_TCN_LAYERS - 1U) {
      curOut = out;
    } else {
      curOut = (l & 1U) == 0 ? tcn->scratchPing : tcn->scratchPong;
    }
    const uint32_t d = tcn->dilations[l];
    const float gain = tcn->resGain[l];
    uint32_t pos = tcn->writePos[l];

    for (uint32_t f = 0; f < frames; f++) {
      const float *x0 = curIn + (size_t)f * AF_TCN_CHANNELS;
      const float *x1 = tcn->history[l][(pos - d) & mask];
      const float *x2 = tcn->history[l][(pos - 2U * d) & mask];
      float u[AF_TCN_IN_DIM];
      memcpy(u, x0, AF_TCN_CHANNELS * sizeof(float));
      memcpy(u + AF_TCN_CHANNELS, x1, AF_TCN_CHANNELS * sizeof(float));
      memcpy(u + 2U * AF_TCN_CHANNELS, x2, AF_TCN_CHANNELS * sizeof(float));

      memcpy(tcn->history[l][pos & mask], x0, AF_TCN_CHANNELS * sizeof(float));
      pos = (pos + 1U) & mask;

      float *y = curOut + (size_t)f * AF_TCN_CHANNELS;
      for (uint32_t o = 0; o < AF_TCN_CHANNELS; o++) {
        float acc = tcn->bias[l][o];
        const float *w = tcn->weightsRow[l][o];
        for (uint32_t i = 0; i < AF_TCN_IN_DIM; i++) {
          acc += w[i] * u[i];
        }
        y[o] = x0[o] + gain * softsign(acc);
      }
    }
    tcn->writePos[l] = pos;
    curIn = curOut;
  }
}

void af_tcn_process_scalar(AFCausalTCN *tcn, const float *in, float *out,
                           uint32_t frames) {
  if (!tcn || !in || !out || frames == 0)
    return;
  uint32_t offset = 0;
  while (offset < frames) {
    uint32_t chunk = frames - offset;
    if (chunk > AF_TCN_MAX_BLOCK)
      chunk = AF_TCN_MAX_BLOCK;
    tcn_process_scalar_chunk(tcn, in + (size_t)offset * AF_TCN_CHANNELS,
                             out + (size_t)offset * AF_TCN_CHANNELS, chunk);
    offset += chunk;
  }
}

static void tcn_process_neon_chunk(AFCausalTCN *tcn, const float *in,
                                   float *out, uint32_t frames) {
#if !defined(__aarch64__)
  tcn_process_scalar_chunk(tcn, in, out, frames);
#else
  const float *curIn = in;
  float *curOut = tcn->scratchPing;
  const uint32_t mask = AF_TCN_HIST_CAP - 1U;
  const float32x4_t ones = vdupq_n_f32(1.0f);

  for (uint32_t l = 0; l < AF_TCN_LAYERS; l++) {
    if (l == AF_TCN_LAYERS - 1U) {
      curOut = out;
    } else {
      curOut = (l & 1U) == 0 ? tcn->scratchPing : tcn->scratchPong;
    }
    const uint32_t d = tcn->dilations[l];
    const float32x4_t vGain = vdupq_n_f32(tcn->resGain[l]);
    const float32x4_t bLo = vld1q_f32(tcn->bias[l]);
    const float32x4_t bHi = vld1q_f32(tcn->bias[l] + 4U);
    uint32_t pos = tcn->writePos[l];

    for (uint32_t f = 0; f < frames; f++) {
      const float *x0 = curIn + (size_t)f * AF_TCN_CHANNELS;
      const float *x1 = tcn->history[l][(pos - d) & mask];
      const float *x2 = tcn->history[l][(pos - 2U * d) & mask];

      float32x4_t x0Lo = vld1q_f32(x0);
      float32x4_t x0Hi = vld1q_f32(x0 + 4U);
      vst1q_f32(tcn->history[l][pos & mask], x0Lo);
      vst1q_f32(tcn->history[l][pos & mask] + 4U, x0Hi);
      pos = (pos + 1U) & mask;

      // Column-wise outer-product accumulation: z[0..7] = b + sum_i u[i]*Wcol[i][0..7]
      // 24 FMAs on 2 NEON registers (8 outputs simultaneously), zero horizontal adds!
      float32x4_t zLo = bLo;
      float32x4_t zHi = bHi;

      const float (*wCol)[AF_TCN_CHANNELS] = tcn->weightsCol[l];
      for (uint32_t i = 0; i < 8U; i++) {
        float32x4_t u0 = vdupq_n_f32(x0[i]);
        zLo = vfmaq_f32(zLo, u0, vld1q_f32(wCol[i]));
        zHi = vfmaq_f32(zHi, u0, vld1q_f32(wCol[i] + 4U));
      }
      for (uint32_t i = 0; i < 8U; i++) {
        float32x4_t u1 = vdupq_n_f32(x1[i]);
        zLo = vfmaq_f32(zLo, u1, vld1q_f32(wCol[8U + i]));
        zHi = vfmaq_f32(zHi, u1, vld1q_f32(wCol[8U + i] + 4U));
      }
      for (uint32_t i = 0; i < 8U; i++) {
        float32x4_t u2 = vdupq_n_f32(x2[i]);
        zLo = vfmaq_f32(zLo, u2, vld1q_f32(wCol[16U + i]));
        zHi = vfmaq_f32(zHi, u2, vld1q_f32(wCol[16U + i] + 4U));
      }

      float32x4_t actLo = vdivq_f32(zLo, vaddq_f32(ones, vabsq_f32(zLo)));
      float32x4_t actHi = vdivq_f32(zHi, vaddq_f32(ones, vabsq_f32(zHi)));
      float *y = curOut + (size_t)f * AF_TCN_CHANNELS;
      vst1q_f32(y, vfmaq_f32(x0Lo, vGain, actLo));
      vst1q_f32(y + 4U, vfmaq_f32(x0Hi, vGain, actHi));
    }
    tcn->writePos[l] = pos;
    curIn = curOut;
  }
#endif
}

void af_tcn_process_neon(AFCausalTCN *tcn, const float *in, float *out,
                         uint32_t frames) {
  if (!tcn || !in || !out || frames == 0)
    return;
  uint32_t offset = 0;
  while (offset < frames) {
    uint32_t chunk = frames - offset;
    if (chunk > AF_TCN_MAX_BLOCK)
      chunk = AF_TCN_MAX_BLOCK;
    tcn_process_neon_chunk(tcn, in + (size_t)offset * AF_TCN_CHANNELS,
                           out + (size_t)offset * AF_TCN_CHANNELS, chunk);
    offset += chunk;
  }
}

static void tcn_process_accelerate_chunk(AFCausalTCN *tcn, const float *in,
                                         float *out, uint32_t frames) {
  const float *curIn = in;
  float *curOut = tcn->scratchPing;
  const uint32_t mask = AF_TCN_HIST_CAP - 1U;

  for (uint32_t l = 0; l < AF_TCN_LAYERS; l++) {
    if (l == AF_TCN_LAYERS - 1U) {
      curOut = out;
    } else {
      curOut = (l & 1U) == 0 ? tcn->scratchPing : tcn->scratchPong;
    }
    const uint32_t d = tcn->dilations[l];
    const float gain = tcn->resGain[l];
    uint32_t pos = tcn->writePos[l];

    // Assemble batched causal input matrix U [frames x 24] without allocations.
    for (uint32_t f = 0; f < frames; f++) {
      const float *x0 = curIn + (size_t)f * AF_TCN_CHANNELS;
      const float *x1 = tcn->history[l][(pos - d) & mask];
      const float *x2 = tcn->history[l][(pos - 2U * d) & mask];
      float *row = tcn->scratchU + (size_t)f * AF_TCN_IN_DIM;
      memcpy(row, x0, AF_TCN_CHANNELS * sizeof(float));
      memcpy(row + AF_TCN_CHANNELS, x1, AF_TCN_CHANNELS * sizeof(float));
      memcpy(row + 2U * AF_TCN_CHANNELS, x2, AF_TCN_CHANNELS * sizeof(float));
      memcpy(tcn->history[l][pos & mask], x0, AF_TCN_CHANNELS * sizeof(float));
      pos = (pos + 1U) & mask;
    }
    tcn->writePos[l] = pos;

    // Z [frames x 8] = U [frames x 24] * weightsCol[l] [24 x 8]
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, (int)frames,
                (int)AF_TCN_CHANNELS, (int)AF_TCN_IN_DIM, 1.0f, tcn->scratchU,
                (int)AF_TCN_IN_DIM, &tcn->weightsCol[l][0][0],
                (int)AF_TCN_CHANNELS, 0.0f, tcn->scratchZ,
                (int)AF_TCN_CHANNELS);

    // Add bias, apply softsign, and accumulate residual skip connection.
    const float *bias = tcn->bias[l];
    for (uint32_t f = 0; f < frames; f++) {
      const float *x0 = curIn + (size_t)f * AF_TCN_CHANNELS;
      const float *z = tcn->scratchZ + (size_t)f * AF_TCN_CHANNELS;
      float *y = curOut + (size_t)f * AF_TCN_CHANNELS;
      for (uint32_t o = 0; o < AF_TCN_CHANNELS; o++) {
        float zv = z[o] + bias[o];
        y[o] = x0[o] + gain * softsign(zv);
      }
    }
    curIn = curOut;
  }
}

void af_tcn_process_accelerate(AFCausalTCN *tcn, const float *in, float *out,
                               uint32_t frames) {
  if (!tcn || !in || !out || frames == 0)
    return;
  uint32_t offset = 0;
  while (offset < frames) {
    uint32_t chunk = frames - offset;
    if (chunk > AF_TCN_MAX_BLOCK)
      chunk = AF_TCN_MAX_BLOCK;
    tcn_process_accelerate_chunk(tcn, in + (size_t)offset * AF_TCN_CHANNELS,
                                 out + (size_t)offset * AF_TCN_CHANNELS, chunk);
    offset += chunk;
  }
}
