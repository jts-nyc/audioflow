// Offline, normalized sliding cross-correlation for calibration and soundcheck.
// This function allocates and must never be called from the HAL callback.
#include "Ring.h"
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdlib.h>

int af_correlation(const float *reference, uint32_t count, const float *search,
                   uint32_t searchCount, double *scores) {
  if (!reference || !search || !scores || count < 8 || searchCount < count ||
      searchCount > 524288)
    return -1;
  unsigned power = 3;
  while ((1u << power) < searchCount + count)
    power++;
  const uint32_t size = 1u << power;
  FFTSetupD plan = vDSP_create_fftsetupD(power, kFFTRadix2);
  if (!plan)
    return -1;
  double *work = calloc(4 * size, sizeof(double));
  if (!work) {
    vDSP_destroy_fftsetupD(plan);
    return -1;
  }
  DSPDoubleSplitComplex a = {work, work + size};
  DSPDoubleSplitComplex b = {work + size * 2, work + size * 3};
  double mean = 0, norm = 0, sum = 0, squares = 0;
  for (uint32_t i = 0; i < count; ++i)
    mean += reference[i];
  mean /= count;
  for (uint32_t i = 0; i < count; ++i) {
    double v = reference[i] - mean;
    a.realp[i] = v;
    norm += v * v;
    sum += search[i];
    squares += (double)search[i] * search[i];
  }
  for (uint32_t i = 0; i < searchCount; ++i)
    b.realp[i] = search[i];
  vDSP_fft_zipD(plan, &a, 1, power, FFT_FORWARD);
  vDSP_fft_zipD(plan, &b, 1, power, FFT_FORWARD);
  // Conjugate the reference. Positive lag denotes a later arrival.
  for (uint32_t i = 0; i < size; ++i) {
    double x = a.realp[i], y = a.imagp[i];
    a.realp[i] = x * b.realp[i] + y * b.imagp[i];
    a.imagp[i] = x * b.imagp[i] - y * b.realp[i];
  }
  vDSP_fft_zipD(plan, &a, 1, power, FFT_INVERSE);
  for (uint32_t i = 0; i <= searchCount - count; ++i) {
    double energy = squares - sum * sum / count;
    double v = energy > count * 1e-16 && norm > count * 1e-16
                   ? a.realp[i] / (size * sqrt(norm * energy))
                   : 0;
    scores[i] = fmin(1, fmax(-1, v));
    if (i < searchCount - count) {
      double leave = search[i], enter = search[i + count];
      sum += enter - leave;
      squares += enter * enter - leave * leave;
    }
  }
  free(work);
  vDSP_destroy_fftsetupD(plan);
  return 0;
}
