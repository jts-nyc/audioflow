#include "BridgeInternal.h"

void af_feedback_detector_init(AFFeedbackDetector *det) {
  if (!det)
    return;
  det->consecutiveHits = 0;
  det->requiredHits = 3U;
  det->energyGateRMS = 0.00316f; // ~ -50 dBFS
  det->correlationThreshold = 0.90f;
  det->latched = false;
  det->lastPeakCorrelation = 0.0f;
  det->lastPeakLag = 0;
}

void af_feedback_detector_reset(AFFeedbackDetector *det) {
  if (!det)
    return;
  det->consecutiveHits = 0;
  det->latched = false;
  det->lastPeakCorrelation = 0.0f;
  det->lastPeakLag = 0;
}

bool af_feedback_detector_analyze(AFFeedbackDetector *det, const float *sendBuf,
                                  const float *recvBuf, uint32_t frames,
                                  uint32_t minLag, uint32_t maxLag) {
  if (!det || !sendBuf || !recvBuf || frames < 64U)
    return det ? det->latched : false;
  if (det->latched)
    return true;
  if (minLag < 1U)
    minLag = 1U;
  if (maxLag >= frames - 32U)
    maxLag = frames - 32U;
  if (maxLag < minLag)
    return false;

  double sendEnergy = 0.0, recvEnergy = 0.0;
  for (uint32_t i = 0; i < frames; i++) {
    sendEnergy += (double)sendBuf[i] * (double)sendBuf[i];
    recvEnergy += (double)recvBuf[i] * (double)recvBuf[i];
  }
  double sendRMS = sqrt(sendEnergy / (double)frames);
  double recvRMS = sqrt(recvEnergy / (double)frames);
  if (sendRMS < det->energyGateRMS || recvRMS < det->energyGateRMS) {
    det->consecutiveHits = 0;
    det->lastPeakCorrelation = 0.0f;
    return false;
  }

  float bestCorr = 0.0f;
  int32_t bestLag = 0;
  for (uint32_t lag = minLag; lag <= maxLag; lag++) {
    uint32_t n = frames - lag;
    double dot = 0.0, eA = 0.0, eB = 0.0;
    for (uint32_t i = 0; i < n; i++) {
      double a = (double)sendBuf[i];
      double b = (double)recvBuf[i + lag];
      dot += a * b;
      eA += a * a;
      eB += b * b;
    }
    double denom = sqrt(eA * eB);
    if (denom > 1e-12) {
      float corr = (float)(fabs(dot) / denom);
      if (corr > bestCorr) {
        bestCorr = corr;
        bestLag = (int32_t)lag;
      }
    }
  }

  det->lastPeakCorrelation = bestCorr;
  det->lastPeakLag = bestLag;
  if (bestCorr >= det->correlationThreshold) {
    det->consecutiveHits++;
    if (det->consecutiveHits >= det->requiredHits) {
      det->latched = true;
    }
  } else {
    det->consecutiveHits = 0;
  }
  return det->latched;
}

void af_bridge_trigger_reset_latch(AFBridgeAU *au) {
  uint64_t cut = atomic_load_explicit(&au->fbWriteIdx, memory_order_acquire);
  uint64_t prevCut =
      atomic_load_explicit(&au->fbResetCutIdx, memory_order_relaxed);
  while (cut > prevCut) {
    if (atomic_compare_exchange_weak_explicit(&au->fbResetCutIdx, &prevCut, cut,
                                              memory_order_release,
                                              memory_order_relaxed)) {
      break;
    }
  }
  atomic_fetch_add_explicit(&au->fbResetEpoch, 1ULL, memory_order_acq_rel);
}

// Worker thread has EXCLUSIVE ownership of its local AFFeedbackDetector state.
// Uses strictly monotonic 64-bit fbReadIdx and per-frame epoch tags.
void *af_bridge_feedback_worker_thread(void *arg) {
  AFBridgeAU *au = (AFBridgeAU *)arg;
  AFFeedbackDetector det;
  af_feedback_detector_init(&det);
  uint64_t localEpoch = 0ULL;

  float sendWin[AF_BRIDGE_FB_WINDOW];
  float recvWin[AF_BRIDGE_FB_WINDOW];

  while (!atomic_load_explicit(&au->fbThreadStop, memory_order_acquire)) {
    uint64_t curEpoch =
        atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&au->fbReadIdx, memory_order_relaxed);

    if (curEpoch != localEpoch) {
      af_feedback_detector_reset(&det);
      localEpoch = curEpoch;
      uint64_t cut =
          atomic_load_explicit(&au->fbResetCutIdx, memory_order_acquire);
      uint64_t wNow =
          atomic_load_explicit(&au->fbWriteIdx, memory_order_acquire);
      if (cut > r) {
        uint64_t target = cut <= wNow ? cut : wNow;
        atomic_store_explicit(&au->fbReadIdx, target, memory_order_release);
      }
      continue;
    }

    uint64_t w = atomic_load_explicit(&au->fbWriteIdx, memory_order_acquire);
    uint64_t avail = w >= r ? (w - r) : 0ULL;
    if (avail == 0ULL) {
      usleep(2000);
      continue;
    }

    uint64_t drop = 0ULL;
    while (drop < avail) {
      uint32_t idx = (uint32_t)((r + drop) & (AF_BRIDGE_FB_RING_SIZE - 1U));
      if (au->fbEpochRing[idx] < localEpoch) {
        drop++;
      } else {
        break;
      }
    }
    if (drop > 0ULL) {
      af_feedback_detector_reset(&det);
      atomic_store_explicit(&au->fbReadIdx, r + drop, memory_order_release);
      continue;
    }

    if (avail >= AF_BRIDGE_FB_WINDOW) {
      bool allCurrentEpoch = true;
      uint64_t staleThrough = 0ULL;
      for (uint32_t i = 0; i < AF_BRIDGE_FB_WINDOW; i++) {
        uint32_t idx = (uint32_t)((r + i) & (AF_BRIDGE_FB_RING_SIZE - 1U));
        uint64_t tag = au->fbEpochRing[idx];
        if (tag < localEpoch) {
          allCurrentEpoch = false;
          staleThrough = (uint64_t)i + 1ULL;
        } else if (tag > localEpoch) {
          allCurrentEpoch = false;
          break;
        }
        sendWin[i] = au->fbSendRing[idx];
        recvWin[i] = au->fbRecvRing[idx];
      }
      if (!allCurrentEpoch) {
        if (staleThrough > 0ULL) {
          af_feedback_detector_reset(&det);
          atomic_store_explicit(&au->fbReadIdx, r + staleThrough,
                                memory_order_release);
        }
        continue;
      }
      atomic_store_explicit(&au->fbReadIdx, r + AF_BRIDGE_FB_WINDOW,
                            memory_order_release);

      if (atomic_load_explicit(&au->paramFeedbackGuard, memory_order_acquire) !=
          0) {
        if (af_feedback_detector_analyze(&det, sendWin, recvWin,
                                         AF_BRIDGE_FB_WINDOW, 16U, 256U)) {
          if (atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire) ==
              localEpoch) {
            uint64_t prev = atomic_load_explicit(&au->feedbackLatchEpoch,
                                                 memory_order_relaxed);
            while (prev < localEpoch) {
              if (atomic_compare_exchange_weak_explicit(
                      &au->feedbackLatchEpoch, &prev, localEpoch,
                      memory_order_release, memory_order_relaxed)) {
                break;
              }
            }
          }
        }
      }
    } else {
      usleep(2000);
    }
  }
  return NULL;
}
