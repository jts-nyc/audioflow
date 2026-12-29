#ifndef AUDIOFLOW_CAUSAL_DSP_H
#define AUDIOFLOW_CAUSAL_DSP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Zero-allocation realtime-safe causal DSP kernels targeting Apple silicon.
// Both kernels have 0 future lookahead samples (strictly causal) and operate
// directly on host-delivered I/O blocks with zero additional staging delay.

#define AF_FIR_MAX_TAPS 256U
#define AF_FIR_MAX_CHANNELS 8U
#define AF_FIR_DELAY_CAP 512U // Power of 2 >= AF_FIR_MAX_TAPS

typedef struct {
  uint32_t taps;
  uint32_t channels;
  uint32_t writePos;
  // Reversed impulse response: coeffsRev[k] = h[taps - 1 - k] for contiguous dot.
  _Alignas(64) float coeffsRev[AF_FIR_MAX_TAPS];
  // Mirrored circular delay line per channel: writes at [pos] and [pos + cap]
  // so [pos - taps + 1 .. pos] is always contiguous in memory without wrap branches.
  _Alignas(64) float history[AF_FIR_MAX_CHANNELS][2U * AF_FIR_DELAY_CAP];
} AFCausalFIR;

bool af_fir_init(AFCausalFIR *fir, uint32_t channels, const float *coeffs,
                 uint32_t taps);
void af_fir_reset(AFCausalFIR *fir);

// All three backends share exact state layout and produce numerically equivalent
// outputs across arbitrary block splits. Input/output are interleaved float32.
void af_fir_process_scalar(AFCausalFIR *fir, const float *in, float *out,
                           uint32_t frames);
void af_fir_process_neon(AFCausalFIR *fir, const float *in, float *out,
                         uint32_t frames);
void af_fir_process_vdsp(AFCausalFIR *fir, const float *in, float *out,
                         uint32_t frames);

// 8-channel, 6-layer causal residual Temporal Convolutional Network (TCN).
// Kernel size = 3, dilations = {1, 2, 4, 8, 16, 32}.
// Receptive field = 1 + 2*(1+2+4+8+16+32) = 127 samples, 0 future lookahead.
#define AF_TCN_CHANNELS 8U
#define AF_TCN_LAYERS 6U
#define AF_TCN_KERNEL 3U
#define AF_TCN_IN_DIM (AF_TCN_KERNEL * AF_TCN_CHANNELS) // 24
#define AF_TCN_HIST_CAP 128U // Power of 2 > 2 * max_dilation (64)
#define AF_TCN_MAX_BLOCK 512U

typedef struct {
  uint32_t dilations[AF_TCN_LAYERS];
  float resGain[AF_TCN_LAYERS];
  // Row-major weights [layer][outCh][inFeat(24)] for scalar & NEON dot products.
  _Alignas(64) float weightsRow[AF_TCN_LAYERS][AF_TCN_CHANNELS][AF_TCN_IN_DIM];
  // Col-major/transposed weights [layer][inFeat(24)][outCh(8)] for cblas_sgemm.
  _Alignas(64) float weightsCol[AF_TCN_LAYERS][AF_TCN_IN_DIM][AF_TCN_CHANNELS];
  _Alignas(64) float bias[AF_TCN_LAYERS][AF_TCN_CHANNELS];

  // Persistent per-layer causal history [layer][HIST_CAP][CHANNELS]
  uint32_t writePos[AF_TCN_LAYERS];
  _Alignas(64) float history[AF_TCN_LAYERS][AF_TCN_HIST_CAP][AF_TCN_CHANNELS];

  // Preallocated zero-allocation scratch buffers for batched block execution.
  _Alignas(64) float scratchPing[AF_TCN_MAX_BLOCK * AF_TCN_CHANNELS];
  _Alignas(64) float scratchPong[AF_TCN_MAX_BLOCK * AF_TCN_CHANNELS];
  _Alignas(64) float scratchU[AF_TCN_MAX_BLOCK * AF_TCN_IN_DIM];
  _Alignas(64) float scratchZ[AF_TCN_MAX_BLOCK * AF_TCN_CHANNELS];
} AFCausalTCN;

// Initializes deterministic well-conditioned weights and zeroes history.
void af_tcn_init(AFCausalTCN *tcn, uint32_t seed);
void af_tcn_reset(AFCausalTCN *tcn);

// Processes interleaved 8-channel Float32 frames with 0 allocations.
void af_tcn_process_scalar(AFCausalTCN *tcn, const float *in, float *out,
                           uint32_t frames);
void af_tcn_process_neon(AFCausalTCN *tcn, const float *in, float *out,
                         uint32_t frames);
void af_tcn_process_accelerate(AFCausalTCN *tcn, const float *in, float *out,
                               uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_CAUSAL_DSP_H
