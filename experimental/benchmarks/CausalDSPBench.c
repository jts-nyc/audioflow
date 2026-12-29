// Reproducible zero-allocation causal DSP benchmark & numerical equivalence
// suite for Audioflow Tier 2.
//
// Evaluates:
//   1. Mirrored-delay causal FIR (64 & 128 taps, stereo) — scalar vs NEON vs vDSP
//   2. 8-channel 6-layer causal residual TCN (k=3, dilations 1..32, RF=127,
//      0 future lookahead) — scalar vs NEON vs Accelerate cblas_sgemm
//
// Reports p50/p95/p99/p99.9/max execution microseconds, deadline misses at
// 16 & 32 frames across 44.1/48/96 kHz, numerical equivalence across backends
// and arbitrary block boundaries, and steady-state zero heap allocations.

#include "AFCausalDSP.h"

#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, msg)                                                       \
  do {                                                                         \
    if (!(cond)) {                                                             \
      fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);          \
      exit(1);                                                                 \
    }                                                                          \
  } while (0)

static int cmp_double(const void *a, const void *b) {
  double da = *(const double *)a, db = *(const double *)b;
  return (da > db) - (da < db);
}

static double percentile(const double *sorted, size_t n, double p) {
  if (n == 0)
    return 0.0;
  double idx = (p / 100.0) * (double)(n - 1);
  size_t lo = (size_t)floor(idx);
  size_t hi = (size_t)ceil(idx);
  if (hi >= n)
    hi = n - 1;
  double frac = idx - (double)lo;
  return sorted[lo] + frac * (sorted[hi] - sorted[lo]);
}

static void fill_signal(float *buf, uint32_t frames, uint32_t ch) {
  uint32_t rng = 0x13572468U;
  for (uint32_t i = 0; i < frames * ch; i++) {
    rng = 1664525U * rng + 1013904223U;
    buf[i] = ((float)((double)rng / 4294967296.0) - 0.5f) * 0.5f;
  }
}

static double max_abs_diff(const float *a, const float *b, size_t n) {
  double m = 0.0;
  for (size_t i = 0; i < n; i++) {
    double d = fabs((double)a[i] - (double)b[i]);
    if (d > m)
      m = d;
  }
  return m;
}

static void *aligned_calloc_64(size_t bytes) {
  void *ptr = NULL;
  if (posix_memalign(&ptr, 64U, bytes) != 0 || !ptr)
    return NULL;
  memset(ptr, 0, bytes);
  return ptr;
}

static void verify_equivalence_and_block_invariance(void) {
  const uint32_t totalFrames = 512U;
  float coeffs128[128];
  for (int i = 0; i < 128; i++) {
    coeffs128[i] = sinf((float)(i + 1) * 0.21f) * 0.02f;
  }

  // 1. FIR equivalence across scalar, NEON, vDSP and arbitrary chunk splits
  float *firIn = (float *)aligned_calloc_64(totalFrames * 2U * sizeof(float));
  float *firScalar = (float *)aligned_calloc_64(totalFrames * 2U * sizeof(float));
  float *firNeon = (float *)aligned_calloc_64(totalFrames * 2U * sizeof(float));
  float *firVdsp = (float *)aligned_calloc_64(totalFrames * 2U * sizeof(float));
  float *firChunked = (float *)aligned_calloc_64(totalFrames * 2U * sizeof(float));
  fill_signal(firIn, totalFrames, 2U);

  AFCausalFIR *f0 = (AFCausalFIR *)aligned_calloc_64(sizeof(AFCausalFIR));
  AFCausalFIR *f1 = (AFCausalFIR *)aligned_calloc_64(sizeof(AFCausalFIR));
  AFCausalFIR *f2 = (AFCausalFIR *)aligned_calloc_64(sizeof(AFCausalFIR));
  AFCausalFIR *f3 = (AFCausalFIR *)aligned_calloc_64(sizeof(AFCausalFIR));
  CHECK(af_fir_init(f0, 2U, coeffs128, 128U), "fir init 0");
  CHECK(af_fir_init(f1, 2U, coeffs128, 128U), "fir init 1");
  CHECK(af_fir_init(f2, 2U, coeffs128, 128U), "fir init 2");
  CHECK(af_fir_init(f3, 2U, coeffs128, 128U), "fir init 3");

  af_fir_process_scalar(f0, firIn, firScalar, totalFrames);
  af_fir_process_neon(f1, firIn, firNeon, totalFrames);
  af_fir_process_vdsp(f2, firIn, firVdsp, totalFrames);

  // Irregular block splits: 1, 14, 16, 32, 7, 64, ...
  const uint32_t splits[] = {1U, 14U, 16U, 32U, 7U, 64U, 19U, 3U};
  uint32_t pos = 0, si = 0;
  while (pos < totalFrames) {
    uint32_t blk = splits[si % 8U];
    if (pos + blk > totalFrames) blk = totalFrames - pos;
    af_fir_process_neon(f3, firIn + pos * 2U, firChunked + pos * 2U, blk);
    pos += blk;
    si++;
  }

  double eFirNeon = max_abs_diff(firScalar, firNeon, totalFrames * 2U);
  double eFirVdsp = max_abs_diff(firScalar, firVdsp, totalFrames * 2U);
  double eFirChunk = max_abs_diff(firScalar, firChunked, totalFrames * 2U);
  CHECK(eFirNeon < 1e-5 && eFirVdsp < 1e-5 && eFirChunk < 1e-5,
        "FIR backend & block-split equivalence");

  // 2. TCN equivalence across scalar, NEON, Accelerate and arbitrary block splits
  float *tcnIn = (float *)aligned_calloc_64(totalFrames * AF_TCN_CHANNELS * sizeof(float));
  float *tcnScalar = (float *)aligned_calloc_64(totalFrames * AF_TCN_CHANNELS * sizeof(float));
  float *tcnNeon = (float *)aligned_calloc_64(totalFrames * AF_TCN_CHANNELS * sizeof(float));
  float *tcnAccel = (float *)aligned_calloc_64(totalFrames * AF_TCN_CHANNELS * sizeof(float));
  float *tcnChunked = (float *)aligned_calloc_64(totalFrames * AF_TCN_CHANNELS * sizeof(float));
  fill_signal(tcnIn, totalFrames, AF_TCN_CHANNELS);

  AFCausalTCN *t0 = (AFCausalTCN *)aligned_calloc_64(sizeof(AFCausalTCN));
  AFCausalTCN *t1 = (AFCausalTCN *)aligned_calloc_64(sizeof(AFCausalTCN));
  AFCausalTCN *t2 = (AFCausalTCN *)aligned_calloc_64(sizeof(AFCausalTCN));
  AFCausalTCN *t3 = (AFCausalTCN *)aligned_calloc_64(sizeof(AFCausalTCN));
  af_tcn_init(t0, 777U);
  af_tcn_init(t1, 777U);
  af_tcn_init(t2, 777U);
  af_tcn_init(t3, 777U);

  af_tcn_process_scalar(t0, tcnIn, tcnScalar, totalFrames);
  af_tcn_process_neon(t1, tcnIn, tcnNeon, totalFrames);
  af_tcn_process_accelerate(t2, tcnIn, tcnAccel, totalFrames);

  pos = 0;
  si = 0;
  while (pos < totalFrames) {
    uint32_t blk = splits[si % 8U];
    if (pos + blk > totalFrames) blk = totalFrames - pos;
    af_tcn_process_accelerate(t3, tcnIn + pos * AF_TCN_CHANNELS,
                              tcnChunked + pos * AF_TCN_CHANNELS, blk);
    pos += blk;
    si++;
  }

  double eTcnNeon = max_abs_diff(tcnScalar, tcnNeon, totalFrames * AF_TCN_CHANNELS);
  double eTcnAccel = max_abs_diff(tcnScalar, tcnAccel, totalFrames * AF_TCN_CHANNELS);
  double eTcnChunk = max_abs_diff(tcnScalar, tcnChunked, totalFrames * AF_TCN_CHANNELS);
  CHECK(eTcnNeon < 1e-5 && eTcnAccel < 1e-5 && eTcnChunk < 1e-5,
        "TCN backend & block-split equivalence");

  // Causality check: perturbing sample 200 must produce ZERO change at samples 0..199!
  af_tcn_reset(t0);
  af_tcn_reset(t1);
  float *tcnPerturbed = (float *)calloc(totalFrames * AF_TCN_CHANNELS, sizeof(float));
  memcpy(tcnPerturbed, tcnIn, totalFrames * AF_TCN_CHANNELS * sizeof(float));
  for (uint32_t c = 0; c < AF_TCN_CHANNELS; c++) {
    tcnPerturbed[200U * AF_TCN_CHANNELS + c] += 10.0f;
  }
  af_tcn_process_neon(t0, tcnIn, tcnScalar, totalFrames);
  af_tcn_process_neon(t1, tcnPerturbed, tcnNeon, totalFrames);
  double futureLeak = max_abs_diff(tcnScalar, tcnNeon, 200U * AF_TCN_CHANNELS);
  double presentResp = max_abs_diff(tcnScalar + 200U * AF_TCN_CHANNELS,
                                    tcnNeon + 200U * AF_TCN_CHANNELS,
                                    AF_TCN_CHANNELS);
  CHECK(futureLeak == 0.0 && presentResp > 1.0, "strictly causal (0 future lookahead)");

  fprintf(stderr,
          "[PASS] Equivalence & causality: FIR(neon=%.2e, vdsp=%.2e, chunk=%.2e) "
          "TCN(neon=%.2e, accel=%.2e, chunk=%.2e, futureLeak=%.1f)\n",
          eFirNeon, eFirVdsp, eFirChunk, eTcnNeon, eTcnAccel, eTcnChunk, futureLeak);

  free(firIn); free(firScalar); free(firNeon); free(firVdsp); free(firChunked);
  free(f0); free(f1); free(f2); free(f3);
  free(tcnIn); free(tcnScalar); free(tcnNeon); free(tcnAccel); free(tcnChunked);
  free(tcnPerturbed); free(t0); free(t1); free(t2); free(t3);
}

static void report_bench(const char *kernel, const char *backend,
                         uint32_t blockFrames, double *samplesUs, size_t iters,
                         size_t allocDeltaBytes, bool *firstJson) {
  qsort(samplesUs, iters, sizeof(double), cmp_double);
  double p50 = percentile(samplesUs, iters, 50.0);
  double p95 = percentile(samplesUs, iters, 95.0);
  double p99 = percentile(samplesUs, iters, 99.0);
  double p999 = percentile(samplesUs, iters, 99.9);
  double mx = samplesUs[iters - 1];

  const double rates[3] = {44100.0, 48000.0, 96000.0};
  size_t misses[3] = {0, 0, 0};
  for (int r = 0; r < 3; r++) {
    double budgetUs = (double)blockFrames / rates[r] * 1e6;
    for (size_t i = 0; i < iters; i++) {
      if (samplesUs[i] > budgetUs) misses[r]++;
    }
  }

  printf("%s    {\n"
         "      \"kernel\": \"%s\",\n"
         "      \"backend\": \"%s\",\n"
         "      \"blockFrames\": %u,\n"
         "      \"algorithmicLookaheadSamples\": 0,\n"
         "      \"iterations\": %zu,\n"
         "      \"netHeapGrowthBytes\": %zu,\n"
         "      \"p50Us\": %.3f,\n"
         "      \"p95Us\": %.3f,\n"
         "      \"p99Us\": %.3f,\n"
         "      \"p999Us\": %.3f,\n"
         "      \"maxUs\": %.3f,\n"
         "      \"overBudget44k1\": %zu,\n"
         "      \"overBudget48k\": %zu,\n"
         "      \"overBudget96k\": %zu\n"
         "    }",
         *firstJson ? "" : ",\n", kernel, backend, blockFrames, iters,
         allocDeltaBytes, p50, p95, p99, p999, mx, misses[0], misses[1],
         misses[2]);
  *firstJson = false;
}

int main(void) {
  verify_equivalence_and_block_invariance();

  mach_timebase_info_data_t tb = {1, 1};
  mach_timebase_info(&tb);
  double tickToUs = (double)tb.numer / (double)tb.denom * 1e-3;

  const size_t warmup = 500;
  const size_t iters = 10000;
  double *timesUs = (double *)calloc(iters, sizeof(double));
  CHECK(timesUs != NULL, "timesUs");

  float coeffs[128];
  for (int i = 0; i < 128; i++) coeffs[i] = sinf((float)(i + 1) * 0.17f) * 0.015f;

  float inBuf[64 * AF_TCN_CHANNELS];
  float outBuf[64 * AF_TCN_CHANNELS];
  fill_signal(inBuf, 64U, AF_TCN_CHANNELS);

  AFCausalFIR *fir = (AFCausalFIR *)aligned_calloc_64(sizeof(AFCausalFIR));
  AFCausalTCN *tcn = (AFCausalTCN *)aligned_calloc_64(sizeof(AFCausalTCN));
  CHECK(fir && tcn, "alloc kernels");

  printf("{\n  \"note\": \"netHeapGrowthBytes checks live heap growth after warmup (does not intercept transient malloc/free pairs). overBudget* compares the same measured kernel samples against each sample-rate block deadline.\",\n  \"benchmarks\": [\n");
  bool first = true;

  const uint32_t blocks[2] = {16U, 32U};

  // Benchmark FIR 64 & 128 taps (stereo)
  const uint32_t tapCounts[2] = {64U, 128U};
  for (int ti = 0; ti < 2; ti++) {
    uint32_t taps = tapCounts[ti];
    char kname[32];
    snprintf(kname, sizeof(kname), "fir%u_stereo", taps);
    const char *backends[3] = {"scalar", "neon", "vdsp"};
    for (int bi = 0; bi < 3; bi++) {
      for (int b = 0; b < 2; b++) {
        uint32_t blk = blocks[b];
        af_fir_init(fir, 2U, coeffs, taps);
        for (size_t w = 0; w < warmup; w++) {
          if (bi == 0) af_fir_process_scalar(fir, inBuf, outBuf, blk);
          else if (bi == 1) af_fir_process_neon(fir, inBuf, outBuf, blk);
          else af_fir_process_vdsp(fir, inBuf, outBuf, blk);
        }
        malloc_statistics_t st0, st1;
        malloc_zone_statistics(NULL, &st0);
        for (size_t i = 0; i < iters; i++) {
          uint64_t t0 = mach_absolute_time();
          if (bi == 0) af_fir_process_scalar(fir, inBuf, outBuf, blk);
          else if (bi == 1) af_fir_process_neon(fir, inBuf, outBuf, blk);
          else af_fir_process_vdsp(fir, inBuf, outBuf, blk);
          uint64_t t1 = mach_absolute_time();
          timesUs[i] = (double)(t1 - t0) * tickToUs;
        }
        malloc_zone_statistics(NULL, &st1);
        size_t allocDelta =
            st1.size_in_use > st0.size_in_use ? st1.size_in_use - st0.size_in_use : 0;
        report_bench(kname, backends[bi], blk, timesUs, iters, allocDelta, &first);
      }
    }
  }

  // Benchmark 8-ch 6-layer Causal Residual TCN
  const char *tcnBackends[3] = {"scalar", "neon", "accelerate"};
  for (int bi = 0; bi < 3; bi++) {
    for (int b = 0; b < 2; b++) {
      uint32_t blk = blocks[b];
      af_tcn_init(tcn, 1234U);
      for (size_t w = 0; w < warmup; w++) {
        if (bi == 0) af_tcn_process_scalar(tcn, inBuf, outBuf, blk);
        else if (bi == 1) af_tcn_process_neon(tcn, inBuf, outBuf, blk);
        else af_tcn_process_accelerate(tcn, inBuf, outBuf, blk);
      }
      malloc_statistics_t st0, st1;
      malloc_zone_statistics(NULL, &st0);
      for (size_t i = 0; i < iters; i++) {
        uint64_t t0 = mach_absolute_time();
        if (bi == 0) af_tcn_process_scalar(tcn, inBuf, outBuf, blk);
        else if (bi == 1) af_tcn_process_neon(tcn, inBuf, outBuf, blk);
        else af_tcn_process_accelerate(tcn, inBuf, outBuf, blk);
        uint64_t t1 = mach_absolute_time();
        timesUs[i] = (double)(t1 - t0) * tickToUs;
      }
      malloc_zone_statistics(NULL, &st1);
      size_t allocDelta =
          st1.size_in_use > st0.size_in_use ? st1.size_in_use - st0.size_in_use : 0;
      report_bench("tcn_8ch_6layer_k3_rf127", tcnBackends[bi], blk, timesUs,
                   iters, allocDelta, &first);
    }
  }

  printf("\n  ]\n}\n");
  free(timesUs);
  free(fir);
  free(tcn);
  return 0;
}
