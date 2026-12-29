#include "AudioflowBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define AF_BRIDGE_MAX_SLOTS 8U
#define AF_BRIDGE_MAX_GROUP 64U
#define AF_BRIDGE_MAX_DELAY 2048U
#define AF_BRIDGE_DEFAULT_MAX_FRAMES 4096U
#define AF_BRIDGE_SLOT_FRAMES 256U
#define AF_BRIDGE_SLOT_COUNT 1024U
#define AF_BRIDGE_FB_RING_SIZE 8192U // Power of 2
#define AF_BRIDGE_FB_WINDOW 512U

// ============================================================================
// Off-Render-Thread Lagged Normalized-Correlation Feedback Detector
// ============================================================================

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

// ============================================================================
// Process-Wide Preallocated Immutable Transport Pool
// ============================================================================
// All 8 logical transport slots are allocated once via pthread_once and stay
// mapped for process lifetime (zero unmap during render).
//
// Single-writer & retirement ownership protocol:
//   - Each slot has a 64-bit atomic `writerStateWord`:
//       - bit 63: WRITING (a render callback is currently inside write)
//       - bit 62: RETIRED (control thread retired current owner)
//       - bits 0..31: owner endpointID (0 = unowned)
//   - Only a render callback can set WRITING (via CAS from !WRITING && !RETIRED
//     with matching ownerToken and live configEpoch).
//   - A control thread retiring a sender sets RETIRED and advances generation;
//     it NEVER clears WRITING or hands ownership to another writer while
//     WRITING == 1.
//   - If a retired sender stops rendering (WRITING == 0 && RETIRED == 1), a new
//     sender can cleanly take ownership via CAS (retiring old owner, bumping
//     generation, and setting WRITING=1 for itself) without waiting for the
//     stopped sender to render again!

#define AF_OWNER_WRITING (1ULL << 63)
#define AF_OWNER_RETIRED (1ULL << 62)
#define AF_OWNER_GROUP_SHIFT 48U
#define AF_OWNER_GROUP_MASK (0x3FFFULL << AF_OWNER_GROUP_SHIFT)
#define AF_OWNER_ID_MASK 0xFFFFFFFFULL

typedef struct {
  AFTransportMapping mapping;
  AFTransportHeader *hdr;
  // Packed atomic ownership state:
  //   bit 63     : WRITING (exclusive write / cleanup lease)
  //   bit 62     : RETIRED (retired or unowned)
  //   bits 61..48: EndpointGroup (0..1024), atomically consistent with owner
  //   bits 31..0 : endpointID (0 when unowned)
  _Atomic uint64_t ownerWord;
} AFBridgeSlot;

typedef struct {
  AFBridgeSlot slots[AF_BRIDGE_MAX_SLOTS];
} AFBridgePool;

static AFBridgePool gBridgePool;
static pthread_once_t gBridgePoolOnce = PTHREAD_ONCE_INIT;

static void bridge_pool_init_once(void) {
  for (uint32_t s = 0; s < AF_BRIDGE_MAX_SLOTS; s++) {
    AFBridgeSlot *slot = &gBridgePool.slots[s];
    atomic_init(&slot->ownerWord, AF_OWNER_RETIRED);
    if (af_transport_create_heap(&slot->mapping, 2U, AF_BRIDGE_SLOT_FRAMES,
                                 AF_BRIDGE_SLOT_COUNT, 48000.0, 0ULL, 0LL)) {
      slot->hdr = (AFTransportHeader *)slot->mapping.base;
      af_transport_writer_detach(slot->hdr);
    } else {
      slot->hdr = NULL;
    }
  }
}

static AFBridgeSlot *bridge_pool_slot(int32_t idx) {
  if (idx < 0 || idx >= (int32_t)AF_BRIDGE_MAX_SLOTS)
    return NULL;
  return &gBridgePool.slots[idx];
}

// Acquires exclusive non-blocking write lease on `slot` for (endpointID, myEpoch).
// Guarantees:
//   - Fails immediately if `auEpochPtr` changed since render began (cannot undo
//     a concurrent retirement or reset!).
//   - Fails immediately if another writer or quiescent cleanup holds WRITING.
//   - Allows a replacement sender to cleanly reclaim a slot whose previous
//     sender retired and stopped rendering (WRITING == 0 && RETIRED == 1).
// Returns generation pinned for this write in *outGen.
static bool slot_begin_write(AFBridgeSlot *slot, uint32_t endpointID,
                             int32_t group, const _Atomic uint64_t *auEpochPtr,
                             uint64_t myEpoch, uint64_t *outGen) {
  if (!slot || !slot->hdr || endpointID == 0U || !auEpochPtr || !outGen)
    return false;
  if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch)
    return false;
  if (group < 0)
    group = 0;
  if (group > (int32_t)AF_BRIDGE_MAX_GROUP)
    group = (int32_t)AF_BRIDGE_MAX_GROUP;

  for (int attempt = 0; attempt < 4; attempt++) {
    uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur & AF_OWNER_WRITING) != 0ULL)
      return false; // Another write or cleanup is in flight.

    uint32_t curID = (uint32_t)(cur & AF_OWNER_ID_MASK);
    bool curRetired = (cur & AF_OWNER_RETIRED) != 0ULL;
    bool takingOver = false;

    if (curID == endpointID) {
      if (curRetired) {
        // Re-check our epoch before reclaiming our own retired slot; only a
        // render started AFTER re-enabling Send (matching current configEpoch)
        // can pass this check and the post-CAS check below.
        if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch)
          return false;
        takingOver = true;
      }
    } else if (curID == 0U || curRetired) {
      // Unowned or stopped retired owner (WRITING == 0): safe to take over!
      takingOver = true;
    } else {
      // Actively owned by another live sender.
      return false;
    }

    uint64_t desired = AF_OWNER_WRITING |
                       (((uint64_t)(uint32_t)group) << AF_OWNER_GROUP_SHIFT) |
                       (uint64_t)endpointID;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_acq_rel,
            memory_order_acquire)) {
      // Double-check our config epoch AFTER claiming exclusive WRITING so a
      // retirement or reset racing before CAS can NEVER be undone!
      if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch) {
        af_transport_writer_detach(slot->hdr);
        atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                  memory_order_acq_rel);
        atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                              memory_order_release);
        return false;
      }
      if (takingOver ||
          atomic_load_explicit(&slot->hdr->writerState, memory_order_acquire) !=
              (uint64_t)AF_WRITER_ACTIVE) {
        af_transport_writer_attach(slot->hdr, (uint64_t)getpid(), 0ULL, 0LL,
                                   true);
      }
      *outGen =
          atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
      return true;
    }
  }
  return false;
}

static void slot_end_write(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_WRITING) != 0ULL) {
    if ((cur & AF_OWNER_RETIRED) != 0ULL) {
      // Control retired us while we held exclusive WRITING; finish transport
      // detach and generation bump BEFORE releasing ownership to unowned!
      if (slot->hdr) {
        af_transport_writer_detach(slot->hdr);
        atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                  memory_order_acq_rel);
      }
      atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                            memory_order_release);
      return;
    }
    uint64_t desired = cur & ~AF_OWNER_WRITING;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_release,
            memory_order_acquire)) {
      return;
    }
  }
}

// Control-thread safe retirement: sets RETIRED and clears packed group bits
// atomically without clearing WRITING. If WRITING == 1, slot_end_write finishes
// transport detach under exclusive WRITING; if WRITING == 0, the slot becomes
// immediately reclaimable by a replacement sender while CAS-bumping generation
// against genBefore so a replacement sender's generation is NEVER disturbed.
static void slot_retire_owner(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_RETIRED) == 0ULL) {
    uint64_t genBefore =
        atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
    uint64_t desired = (cur | AF_OWNER_RETIRED) & ~AF_OWNER_GROUP_MASK;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_acq_rel,
            memory_order_acquire)) {
      uint64_t expectedGen = genBefore;
      atomic_compare_exchange_strong_explicit(
          &slot->hdr->generation, &expectedGen, genBefore + 1ULL,
          memory_order_acq_rel, memory_order_relaxed);
      return;
    }
  }
}

// Quiescent / render-thread cleanup: acquires exclusive WRITING ownership FIRST
// so NO replacement sender can claim or attach while we detach and bump
// generation, then releases ownerWord to unowned AF_OWNER_RETIRED!
static void slot_release_quiescent(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_WRITING) == 0ULL) {
    uint64_t cleaning =
        AF_OWNER_WRITING | AF_OWNER_RETIRED | (uint64_t)endpointID;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, cleaning, memory_order_acq_rel,
            memory_order_acquire)) {
      af_transport_writer_detach(slot->hdr);
      atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                memory_order_acq_rel);
      atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                            memory_order_release);
      return;
    }
  }
}

static void slot_bump_generation_if_owned(AFBridgeSlot *slot,
                                          uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  for (int attempt = 0; attempt < 8; attempt++) {
    uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur & AF_OWNER_ID_MASK) != (uint64_t)endpointID ||
        (cur & AF_OWNER_RETIRED) != 0ULL) {
      return;
    }
    uint64_t genBefore =
        atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
    uint64_t cur2 =
        atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur2 & AF_OWNER_ID_MASK) != (uint64_t)endpointID ||
        (cur2 & AF_OWNER_RETIRED) != 0ULL) {
      return;
    }
    uint64_t expectedGen = genBefore;
    if (atomic_compare_exchange_strong_explicit(
            &slot->hdr->generation, &expectedGen, genBefore + 1ULL,
            memory_order_acq_rel, memory_order_relaxed)) {
      return;
    }
  }
}

// ============================================================================
// AUv2 AudioComponent Implementation (AudioComponentPlugInInterface)
// ============================================================================

typedef struct {
  AudioUnitPropertyListenerProc proc;
  void *userData;
  AudioUnitPropertyID propID;
} AFPropListener;

typedef struct {
  AURenderCallback proc;
  void *userData;
} AFRenderNotify;

typedef struct {
  AudioComponentPlugInInterface plugIn; // Must be first field for AU host
  AudioComponentInstance instance;

  bool initialized;
  _Atomic uint32_t bypass;
  UInt32 maxFramesPerSlice;
  UInt32 renderQuality;
  _Atomic OSStatus lastRenderError;

  AudioStreamBasicDescription inFormat;
  AudioStreamBasicDescription outFormat;

  AURenderCallbackStruct inputCallback;
  AudioUnitConnection inputConnection;
  bool hasInputConnection;

  // Atomic parameters (100% lock-free, allocation-free, callback-free)
  _Atomic int32_t paramMode;
  _Atomic int32_t paramStreamSlot;
  _Atomic int32_t paramFixedDelayFrames;
  _Atomic int32_t paramFeedbackGuard;
  _Atomic int32_t paramResetLatch;
  _Atomic int32_t paramEndpointGroup;
  _Atomic uint64_t configEpoch; // Monotonically incremented on mode/slot/reset
  uint32_t endpointID;

  // Epoch-tagged feedback latch: latched iff feedbackLatchEpoch == fbResetEpoch.
  // Eliminates stale-analysis relatching after reset by mathematical invariant!
  _Atomic uint64_t fbResetEpoch;       // Starts at 1, incremented on reset
  _Atomic uint64_t feedbackLatchEpoch; // 0 = unlatched; == fbResetEpoch => latched

  // Render-thread-owned state
  int32_t renderOwnedSendSlot;
  int64_t sampleCursor;

  // Preallocated realtime scratch & fixed-delay buffers (allocated only in Initialize)
  float *interleavedScratch;
  float *pullStorage[2];
  float *delayLine[2];
  uint32_t delayCap;
  uint32_t delayWritePos;

  // Monotonic capacity-checked SPSC ring feeding off-render-thread feedback detector.
  // Uses 64-bit monotonic frame counters AND per-frame fbResetEpoch tags so:
  //   - consumer NEVER rewinds on delayed reset, AND
  //   - pre-reset samples published concurrently with a reset are mathematically
  //     guaranteed to carry an older epoch tag and be discarded without analysis!
  float fbSendRing[AF_BRIDGE_FB_RING_SIZE];
  float fbRecvRing[AF_BRIDGE_FB_RING_SIZE];
  uint64_t fbEpochRing[AF_BRIDGE_FB_RING_SIZE];
  _Atomic uint64_t fbWriteIdx;
  _Atomic uint64_t fbReadIdx;
  _Atomic uint64_t fbResetCutIdx; // Monotonic cut target; consumer advances max(r, cut)
  _Atomic uint64_t renderResetEpoch;
  uint64_t localRenderResetEpoch;
  _Atomic bool fbThreadStop;
  bool fbThreadStarted;
  pthread_t fbThread;

  // Synchronized control-plane listeners & render notifications
  pthread_mutex_t listenerLock;
  AFPropListener listeners[16];
  size_t listenerCount;
  AFRenderNotify notifies[8];
  size_t notifyCount;
  AUPreset presentPreset;
} AFBridgeAU;

static _Atomic uint32_t gNextEndpointID = 1U;

static inline bool au_is_latched(const AFBridgeAU *au) {
  uint64_t epoch =
      atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);
  uint64_t latchedAt =
      atomic_load_explicit(&au->feedbackLatchEpoch, memory_order_acquire);
  return latchedAt == epoch && epoch > 0ULL;
}

static inline void au_trigger_reset_latch(AFBridgeAU *au) {
  uint64_t cut = atomic_load_explicit(&au->fbWriteIdx, memory_order_acquire);
  // Monotonically advance fbResetCutIdx (never rewind an earlier reset cut).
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

static AudioStreamBasicDescription default_stereo_asbd(Float64 rate) {
  AudioStreamBasicDescription f;
  memset(&f, 0, sizeof(f));
  f.mSampleRate = rate;
  f.mFormatID = kAudioFormatLinearPCM;
  f.mFormatFlags = kAudioFormatFlagsNativeFloatPacked |
                   kAudioFormatFlagIsNonInterleaved;
  f.mBytesPerPacket = sizeof(float);
  f.mFramesPerPacket = 1;
  f.mBytesPerFrame = sizeof(float);
  f.mChannelsPerFrame = 2;
  f.mBitsPerChannel = 32;
  return f;
}

static bool valid_au_format(const AudioStreamBasicDescription *f) {
  if (!f || f->mFormatID != kAudioFormatLinearPCM)
    return false;
  if (f->mSampleRate < 8000.0 || f->mSampleRate > 768000.0)
    return false;
  if (f->mChannelsPerFrame < 1 || f->mChannelsPerFrame > 2)
    return false;
  if (f->mBitsPerChannel != 32 || !(f->mFormatFlags & kAudioFormatFlagIsFloat))
    return false;
  if (!(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved))
    return false;
  return true;
}

// Control-plane ONLY (called from AU_SetProperty, NEVER from Render/SetParameter/ScheduleParameters).
static void notify_property_control_plane(AFBridgeAU *au,
                                          AudioUnitPropertyID propID,
                                          AudioUnitScope scope,
                                          AudioUnitElement elem) {
  AFPropListener snapshot[16];
  size_t count = 0;
  pthread_mutex_lock(&au->listenerLock);
  for (size_t i = 0; i < au->listenerCount; i++) {
    if (au->listeners[i].propID == propID && au->listeners[i].proc) {
      snapshot[count++] = au->listeners[i];
    }
  }
  pthread_mutex_unlock(&au->listenerLock);
  for (size_t i = 0; i < count; i++) {
    snapshot[i].proc(snapshot[i].userData, au->instance, propID, scope, elem);
  }
}

static void release_all_owned_slots_quiescent(AFBridgeAU *au) {
  for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
    slot_release_quiescent(bridge_pool_slot(s), au->endpointID);
  }
  au->renderOwnedSendSlot = -1;
}

// Worker thread has EXCLUSIVE ownership of its local AFFeedbackDetector state.
// Uses strictly monotonic 64-bit fbReadIdx (NEVER rewinds!) and epoch-tagged
// feedbackLatchEpoch (stale analysis can NEVER relatch a newer reset epoch!).
static void *feedback_worker_thread(void *arg) {
  AFBridgeAU *au = (AFBridgeAU *)arg;
  AFFeedbackDetector det;
  af_feedback_detector_init(&det);
  // Sentinel 0 forces the first loop iteration to synchronize with fbResetEpoch
  // and apply any pending fbResetCutIdx recorded before the worker first ran!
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
      // Strictly monotonic advance: NEVER rewind r behind current r, and
      // never advance past observed wNow!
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

    // Discard any pre-reset samples whose epoch tag < localEpoch (even if
    // published concurrently after a reset captured fbResetCutIdx!).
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
          // A newer reset epoch is already in the ring; loop back so
          // curEpoch != localEpoch advances localEpoch without dropping newer frames.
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
      // Release slot ownership back to producer immediately after copying window.
      atomic_store_explicit(&au->fbReadIdx, r + AF_BRIDGE_FB_WINDOW,
                            memory_order_release);

      if (atomic_load_explicit(&au->paramFeedbackGuard, memory_order_acquire) !=
          0) {
        if (af_feedback_detector_analyze(&det, sendWin, recvWin,
                                         AF_BRIDGE_FB_WINDOW, 16U, 256U)) {
          // Only latch if reset epoch has NOT advanced during analysis!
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

static void free_buffers(AFBridgeAU *au) {
  free(au->interleavedScratch);
  au->interleavedScratch = NULL;
  for (int c = 0; c < 2; c++) {
    free(au->pullStorage[c]);
    au->pullStorage[c] = NULL;
    free(au->delayLine[c]);
    au->delayLine[c] = NULL;
  }
  au->delayCap = 0;
}

static OSStatus alloc_buffers(AFBridgeAU *au) {
  free_buffers(au);
  uint32_t maxF = au->maxFramesPerSlice > 0 ? au->maxFramesPerSlice
                                            : AF_BRIDGE_DEFAULT_MAX_FRAMES;
  au->interleavedScratch =
      (float *)calloc((size_t)AF_BRIDGE_SLOT_FRAMES * 2U, sizeof(float));
  au->delayCap = AF_BRIDGE_MAX_DELAY + maxF + 64U;
  for (int c = 0; c < 2; c++) {
    au->pullStorage[c] = (float *)calloc(maxF, sizeof(float));
    au->delayLine[c] = (float *)calloc(au->delayCap, sizeof(float));
    if (!au->pullStorage[c] || !au->delayLine[c]) {
      free_buffers(au);
      return kAudio_MemFullError;
    }
  }
  if (!au->interleavedScratch) {
    free_buffers(au);
    return kAudio_MemFullError;
  }
  au->delayWritePos = 0;
  return noErr;
}

// ============================================================================
// AudioUnit Method Implementations
// ============================================================================

static OSStatus AU_Initialize(void *self) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (au->inFormat.mChannelsPerFrame != au->outFormat.mChannelsPerFrame ||
      fabs(au->inFormat.mSampleRate - au->outFormat.mSampleRate) > 0.5) {
    return kAudioUnitErr_FormatNotSupported;
  }
  OSStatus err = alloc_buffers(au);
  if (err != noErr)
    return err;

  au->sampleCursor = 0;
  au->delayWritePos = 0;
  au->renderOwnedSendSlot = -1;
  au->localRenderResetEpoch =
      atomic_load_explicit(&au->renderResetEpoch, memory_order_acquire);
  atomic_store_explicit(&au->fbWriteIdx, 0ULL, memory_order_release);
  atomic_store_explicit(&au->fbReadIdx, 0ULL, memory_order_release);
  atomic_store_explicit(&au->fbResetCutIdx, 0ULL, memory_order_release);
  atomic_store_explicit(&au->feedbackLatchEpoch, 0ULL, memory_order_release);
  atomic_fetch_add_explicit(&au->fbResetEpoch, 1ULL, memory_order_acq_rel);
  atomic_store_explicit(&au->fbThreadStop, false, memory_order_release);
  if (!au->fbThreadStarted) {
    if (pthread_create(&au->fbThread, NULL, feedback_worker_thread, au) == 0) {
      au->fbThreadStarted = true;
    }
  }
  au->initialized = true;
  return noErr;
}

static OSStatus AU_Uninitialize(void *self) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (au->fbThreadStarted) {
    atomic_store_explicit(&au->fbThreadStop, true, memory_order_release);
    pthread_join(au->fbThread, NULL);
    au->fbThreadStarted = false;
  }
  release_all_owned_slots_quiescent(au);
  free_buffers(au);
  au->initialized = false;
  return noErr;
}

static OSStatus AU_Reset(void *self, AudioUnitScope inScope,
                         AudioUnitElement inElement) {
  (void)inScope;
  (void)inElement;
  AFBridgeAU *au = (AFBridgeAU *)self;
  // Advance configEpoch FIRST so any in-flight Send render aborts stale chunks,
  // then advance renderResetEpoch, bump sender generation, and reset feedback epoch.
  atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
  atomic_fetch_add_explicit(&au->renderResetEpoch, 1ULL, memory_order_acq_rel);
  au_trigger_reset_latch(au);
  for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
    slot_bump_generation_if_owned(bridge_pool_slot(s), au->endpointID);
  }
  return noErr;
}

static OSStatus AU_GetPropertyInfo(void *self, AudioUnitPropertyID inID,
                                   AudioUnitScope inScope,
                                   AudioUnitElement inElement,
                                   UInt32 *outDataSize, Boolean *outWritable) {
  (void)self;
  UInt32 sz = 0;
  Boolean wr = false;
  OSStatus err = noErr;

  switch (inID) {
  case kAudioUnitProperty_ElementCount:
    if (inScope == kAudioUnitScope_Input || inScope == kAudioUnitScope_Output ||
        inScope == kAudioUnitScope_Global) {
      sz = sizeof(UInt32);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_StreamFormat:
    if ((inScope == kAudioUnitScope_Input ||
         inScope == kAudioUnitScope_Output) &&
        inElement == 0) {
      sz = sizeof(AudioStreamBasicDescription);
      wr = true;
    } else {
      err = inElement != 0 ? kAudioUnitErr_InvalidElement
                           : kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_SampleRate:
    if (inScope == kAudioUnitScope_Global || inScope == kAudioUnitScope_Input ||
        inScope == kAudioUnitScope_Output) {
      sz = sizeof(Float64);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_MaximumFramesPerSlice:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(UInt32);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_Latency:
  case kAudioUnitProperty_TailTime:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(Float64);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_BypassEffect:
  case kAudioUnitProperty_InPlaceProcessing:
  case kAudioUnitProperty_RenderQuality:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(UInt32);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_SupportedNumChannels:
    if (inScope == kAudioUnitScope_Global) {
      sz = 2U * sizeof(AUChannelInfo);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_ParameterList:
    if (inScope == kAudioUnitScope_Global) {
      sz = kAFBridgeParam_Count * sizeof(AudioUnitParameterID);
      wr = false;
    } else if (inScope == kAudioUnitScope_Input ||
               inScope == kAudioUnitScope_Output) {
      sz = 0;
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_ParameterInfo:
    if (inScope == kAudioUnitScope_Global &&
        inElement < kAFBridgeParam_Count) {
      sz = sizeof(AudioUnitParameterInfo);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidParameter;
    }
    break;
  case kAudioUnitProperty_ParameterValueStrings:
    if (inScope == kAudioUnitScope_Global && inElement == kAFBridgeParam_Mode) {
      sz = sizeof(CFArrayRef);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidProperty;
    }
    break;
  case kAudioUnitProperty_SetRenderCallback:
    if (inScope == kAudioUnitScope_Input && inElement == 0) {
      sz = sizeof(AURenderCallbackStruct);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_MakeConnection:
    if (inScope == kAudioUnitScope_Input && inElement == 0) {
      sz = sizeof(AudioUnitConnection);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_ClassInfo:
  case kAudioUnitProperty_ClassInfoFromDocument:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(CFPropertyListRef);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_PresentPreset:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(AUPreset);
      wr = true;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_FactoryPresets:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(CFArrayRef);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_CPULoad:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(Float64);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  case kAudioUnitProperty_LastRenderError:
    if (inScope == kAudioUnitScope_Global) {
      sz = sizeof(OSStatus);
      wr = false;
    } else {
      err = kAudioUnitErr_InvalidScope;
    }
    break;
  default:
    err = kAudioUnitErr_InvalidProperty;
    break;
  }

  if (err == noErr) {
    if (outDataSize)
      *outDataSize = sz;
    if (outWritable)
      *outWritable = wr;
  }
  return err;
}

static void fill_param_info(AudioUnitParameterID pid,
                            AudioUnitParameterInfo *info) {
  memset(info, 0, sizeof(*info));
  info->flags = kAudioUnitParameterFlag_IsReadable |
                kAudioUnitParameterFlag_IsWritable |
                kAudioUnitParameterFlag_HasCFNameString;
  switch (pid) {
  case kAFBridgeParam_Mode:
    strncpy(info->name, "Mode", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Mode");
    info->unit = kAudioUnitParameterUnit_Indexed;
    info->minValue = 0.0f;
    info->maxValue = 3.0f;
    info->defaultValue = 0.0f;
    break;
  case kAFBridgeParam_StreamSlot:
    strncpy(info->name, "Stream Slot", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Stream Slot");
    info->unit = kAudioUnitParameterUnit_Indexed;
    info->minValue = 0.0f;
    info->maxValue = (Float32)(AF_BRIDGE_MAX_SLOTS - 1U);
    info->defaultValue = 0.0f;
    break;
  case kAFBridgeParam_FixedDelayFrames:
    strncpy(info->name, "Fixed Insert Delay", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Fixed Insert Delay");
    info->unit = kAudioUnitParameterUnit_SampleFrames;
    info->minValue = 0.0f;
    info->maxValue = (Float32)AF_BRIDGE_MAX_DELAY;
    info->defaultValue = 64.0f;
    break;
  case kAFBridgeParam_FeedbackGuard:
    strncpy(info->name, "Feedback Guard", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Feedback Guard");
    info->unit = kAudioUnitParameterUnit_Boolean;
    info->minValue = 0.0f;
    info->maxValue = 1.0f;
    info->defaultValue = 1.0f;
    break;
  case kAFBridgeParam_FeedbackLatched:
    strncpy(info->name, "Feedback Latched", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Feedback Latched");
    info->unit = kAudioUnitParameterUnit_Boolean;
    info->minValue = 0.0f;
    info->maxValue = 1.0f;
    info->defaultValue = 0.0f;
    info->flags = kAudioUnitParameterFlag_IsReadable |
                  kAudioUnitParameterFlag_HasCFNameString;
    break;
  case kAFBridgeParam_ResetLatch:
    strncpy(info->name, "Reset Latch", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Reset Latch");
    info->unit = kAudioUnitParameterUnit_Boolean;
    info->minValue = 0.0f;
    info->maxValue = 1.0f;
    info->defaultValue = 0.0f;
    break;
  case kAFBridgeParam_EndpointGroup:
    strncpy(info->name, "Endpoint Group", sizeof(info->name) - 1);
    info->cfNameString = CFSTR("Endpoint Group");
    info->unit = kAudioUnitParameterUnit_Indexed;
    info->minValue = 0.0f;
    info->maxValue = (Float32)AF_BRIDGE_MAX_GROUP;
    info->defaultValue = 0.0f;
    break;
  default:
    break;
  }
}

static OSStatus AU_GetProperty(void *self, AudioUnitPropertyID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement, void *outData,
                               UInt32 *ioDataSize) {
  if (!ioDataSize)
    return kAudio_ParamError;
  AFBridgeAU *au = (AFBridgeAU *)self;
  UInt32 needed = 0;
  OSStatus err =
      AU_GetPropertyInfo(self, inID, inScope, inElement, &needed, NULL);
  if (err != noErr)
    return err;
  if (needed > 0 && !outData)
    return kAudio_ParamError;
  if (*ioDataSize < needed)
    return kAudioUnitErr_InvalidPropertyValue;

  switch (inID) {
  case kAudioUnitProperty_ElementCount:
    *(UInt32 *)outData = 1U;
    break;
  case kAudioUnitProperty_StreamFormat:
    *(AudioStreamBasicDescription *)outData =
        (inScope == kAudioUnitScope_Input) ? au->inFormat : au->outFormat;
    break;
  case kAudioUnitProperty_SampleRate:
    *(Float64 *)outData = (inScope == kAudioUnitScope_Input)
                              ? au->inFormat.mSampleRate
                              : au->outFormat.mSampleRate;
    break;
  case kAudioUnitProperty_MaximumFramesPerSlice:
    *(UInt32 *)outData = au->maxFramesPerSlice;
    break;
  case kAudioUnitProperty_Latency: {
    int32_t mode = atomic_load_explicit(&au->paramMode, memory_order_acquire);
    int32_t delayF =
        atomic_load_explicit(&au->paramFixedDelayFrames, memory_order_acquire);
    Float64 lat = 0.0;
    if (mode == kAFBridgeMode_FixedInsert && delayF > 0 &&
        au->outFormat.mSampleRate > 0.0) {
      lat = (Float64)delayF / au->outFormat.mSampleRate;
    }
    *(Float64 *)outData = lat;
    break;
  }
  case kAudioUnitProperty_TailTime:
    *(Float64 *)outData = 0.0;
    break;
  case kAudioUnitProperty_BypassEffect:
    *(UInt32 *)outData =
        atomic_load_explicit(&au->bypass, memory_order_acquire) ? 1U : 0U;
    break;
  case kAudioUnitProperty_InPlaceProcessing:
    *(UInt32 *)outData = 1U;
    break;
  case kAudioUnitProperty_SupportedNumChannels: {
    AUChannelInfo *ci = (AUChannelInfo *)outData;
    ci[0].inChannels = 2;
    ci[0].outChannels = 2;
    ci[1].inChannels = 1;
    ci[1].outChannels = 1;
    break;
  }
  case kAudioUnitProperty_ParameterList: {
    // P0 #1: Never write into caller memory for non-global scopes (needed == 0).
    if (inScope == kAudioUnitScope_Global && needed > 0) {
      AudioUnitParameterID *list = (AudioUnitParameterID *)outData;
      for (UInt32 i = 0; i < kAFBridgeParam_Count; i++)
        list[i] = i;
    }
    break;
  }
  case kAudioUnitProperty_ParameterInfo:
    fill_param_info(inElement, (AudioUnitParameterInfo *)outData);
    break;
  case kAudioUnitProperty_ParameterValueStrings: {
    CFStringRef vals[4] = {CFSTR("Inactive"), CFSTR("Send"), CFSTR("Receive"),
                           CFSTR("Fixed Insert")};
    *(CFArrayRef *)outData = CFArrayCreate(
        kCFAllocatorDefault, (const void **)vals, 4, &kCFTypeArrayCallBacks);
    break;
  }
  case kAudioUnitProperty_SetRenderCallback:
    *(AURenderCallbackStruct *)outData = au->inputCallback;
    break;
  case kAudioUnitProperty_MakeConnection:
    *(AudioUnitConnection *)outData = au->inputConnection;
    break;
  case kAudioUnitProperty_ClassInfo:
  case kAudioUnitProperty_ClassInfoFromDocument: {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 8, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    SInt32 vType = AF_BRIDGE_TYPE, vSub = AF_BRIDGE_SUBTYPE,
           vManu = AF_BRIDGE_MANUFACTURER, vVer = 1;
    CFNumberRef nType = CFNumberCreate(NULL, kCFNumberSInt32Type, &vType);
    CFNumberRef nSub = CFNumberCreate(NULL, kCFNumberSInt32Type, &vSub);
    CFNumberRef nManu = CFNumberCreate(NULL, kCFNumberSInt32Type, &vManu);
    CFNumberRef nVer = CFNumberCreate(NULL, kCFNumberSInt32Type, &vVer);
    CFDictionarySetValue(dict, CFSTR(kAUPresetTypeKey), nType);
    CFDictionarySetValue(dict, CFSTR(kAUPresetSubtypeKey), nSub);
    CFDictionarySetValue(dict, CFSTR(kAUPresetManufacturerKey), nManu);
    CFDictionarySetValue(dict, CFSTR(kAUPresetVersionKey), nVer);
    CFDictionarySetValue(dict, CFSTR(kAUPresetNameKey),
                         au->presentPreset.presetName
                             ? au->presentPreset.presetName
                             : CFSTR("Default"));
    CFRelease(nType);
    CFRelease(nSub);
    CFRelease(nManu);
    CFRelease(nVer);
    *(CFPropertyListRef *)outData = dict;
    break;
  }
  case kAudioUnitProperty_PresentPreset: {
    AUPreset p = au->presentPreset;
    if (p.presetName)
      CFRetain(p.presetName);
    *(AUPreset *)outData = p;
    break;
  }
  case kAudioUnitProperty_FactoryPresets:
    *(CFArrayRef *)outData =
        CFArrayCreate(kCFAllocatorDefault, NULL, 0, NULL);
    break;
  case kAudioUnitProperty_RenderQuality:
    *(UInt32 *)outData = au->renderQuality;
    break;
  case kAudioUnitProperty_CPULoad:
    *(Float64 *)outData = 0.01;
    break;
  case kAudioUnitProperty_LastRenderError:
    *(OSStatus *)outData =
        atomic_load_explicit(&au->lastRenderError, memory_order_acquire);
    break;
  default:
    return kAudioUnitErr_InvalidProperty;
  }

  *ioDataSize = needed;
  return noErr;
}

static OSStatus AU_SetProperty(void *self, AudioUnitPropertyID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement, const void *inData,
                               UInt32 inDataSize) {
  if (!inData)
    return kAudio_ParamError;
  AFBridgeAU *au = (AFBridgeAU *)self;

  switch (inID) {
  case kAudioUnitProperty_StreamFormat: {
    if (au->initialized)
      return kAudioUnitErr_Initialized;
    if (inDataSize != sizeof(AudioStreamBasicDescription) || inElement != 0)
      return kAudioUnitErr_InvalidPropertyValue;
    const AudioStreamBasicDescription *f =
        (const AudioStreamBasicDescription *)inData;
    if (!valid_au_format(f))
      return kAudioUnitErr_FormatNotSupported;
    if (inScope == kAudioUnitScope_Input) {
      au->inFormat = *f;
    } else if (inScope == kAudioUnitScope_Output) {
      au->outFormat = *f;
    } else {
      return kAudioUnitErr_InvalidScope;
    }
    notify_property_control_plane(au, kAudioUnitProperty_StreamFormat, inScope,
                                  inElement);
    return noErr;
  }
  case kAudioUnitProperty_SampleRate: {
    if (au->initialized)
      return kAudioUnitErr_Initialized;
    if (inDataSize != sizeof(Float64))
      return kAudioUnitErr_InvalidPropertyValue;
    Float64 rate = *(const Float64 *)inData;
    if (rate < 8000.0 || rate > 768000.0)
      return kAudioUnitErr_FormatNotSupported;
    au->inFormat.mSampleRate = rate;
    au->outFormat.mSampleRate = rate;
    notify_property_control_plane(au, kAudioUnitProperty_SampleRate, inScope,
                                  inElement);
    return noErr;
  }
  case kAudioUnitProperty_MaximumFramesPerSlice: {
    if (au->initialized)
      return kAudioUnitErr_Initialized;
    if (inDataSize != sizeof(UInt32))
      return kAudioUnitErr_InvalidPropertyValue;
    UInt32 maxF = *(const UInt32 *)inData;
    if (maxF == 0 || maxF > 65536U)
      return kAudioUnitErr_InvalidPropertyValue;
    au->maxFramesPerSlice = maxF;
    notify_property_control_plane(au, kAudioUnitProperty_MaximumFramesPerSlice,
                                  kAudioUnitScope_Global, 0);
    return noErr;
  }
  case kAudioUnitProperty_BypassEffect: {
    if (inDataSize != sizeof(UInt32))
      return kAudioUnitErr_InvalidPropertyValue;
    uint32_t bp = (*(const UInt32 *)inData) != 0 ? 1U : 0U;
    uint32_t prev = atomic_exchange_explicit(&au->bypass, bp, memory_order_acq_rel);
    if (bp == 1U && prev == 0U) {
      atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
      for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
        slot_retire_owner(bridge_pool_slot(s), au->endpointID);
      }
    } else if (bp == 0U && prev == 1U) {
      atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
    }
    return noErr;
  }
  case kAudioUnitProperty_InPlaceProcessing:
    if (inDataSize != sizeof(UInt32))
      return kAudioUnitErr_InvalidPropertyValue;
    return noErr;
  case kAudioUnitProperty_SetRenderCallback:
    if (inScope != kAudioUnitScope_Input || inElement != 0 ||
        inDataSize != sizeof(AURenderCallbackStruct))
      return kAudioUnitErr_InvalidPropertyValue;
    au->inputCallback = *(const AURenderCallbackStruct *)inData;
    au->hasInputConnection = false;
    return noErr;
  case kAudioUnitProperty_MakeConnection:
    if (inScope != kAudioUnitScope_Input || inElement != 0 ||
        inDataSize != sizeof(AudioUnitConnection))
      return kAudioUnitErr_InvalidPropertyValue;
    au->inputConnection = *(const AudioUnitConnection *)inData;
    au->hasInputConnection = (au->inputConnection.sourceAudioUnit != NULL);
    return noErr;
  case kAudioUnitProperty_ClassInfo:
  case kAudioUnitProperty_ClassInfoFromDocument: {
    if (inDataSize != sizeof(CFPropertyListRef))
      return kAudioUnitErr_InvalidPropertyValue;
    CFPropertyListRef plist = *(const CFPropertyListRef *)inData;
    if (plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
      CFTypeRef nameVal =
          CFDictionaryGetValue((CFDictionaryRef)plist, CFSTR(kAUPresetNameKey));
      if (nameVal && CFGetTypeID(nameVal) == CFStringGetTypeID()) {
        if (au->presentPreset.presetName)
          CFRelease(au->presentPreset.presetName);
        au->presentPreset.presetName = CFRetain((CFStringRef)nameVal);
      }
    }
    notify_property_control_plane(au, kAudioUnitProperty_PresentPreset,
                                  kAudioUnitScope_Global, 0);
    return noErr;
  }
  case kAudioUnitProperty_PresentPreset:
    if (inDataSize != sizeof(AUPreset))
      return kAudioUnitErr_InvalidPropertyValue;
    if (au->presentPreset.presetName)
      CFRelease(au->presentPreset.presetName);
    au->presentPreset = *(const AUPreset *)inData;
    if (au->presentPreset.presetName)
      CFRetain(au->presentPreset.presetName);
    return noErr;
  case kAudioUnitProperty_RenderQuality:
    if (inDataSize != sizeof(UInt32))
      return kAudioUnitErr_InvalidPropertyValue;
    au->renderQuality = *(const UInt32 *)inData;
    return noErr;
  default:
    return kAudioUnitErr_InvalidProperty;
  }
}

static OSStatus AU_AddPropertyListener(void *self, AudioUnitPropertyID inID,
                                       AudioUnitPropertyListenerProc inProc,
                                       void *inProcUserData) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (!inProc)
    return kAudio_ParamError;
  pthread_mutex_lock(&au->listenerLock);
  if (au->listenerCount >= 16U) {
    pthread_mutex_unlock(&au->listenerLock);
    return kAudio_MemFullError;
  }
  au->listeners[au->listenerCount++] =
      (AFPropListener){inProc, inProcUserData, inID};
  pthread_mutex_unlock(&au->listenerLock);
  return noErr;
}

static OSStatus AU_RemovePropertyListener(void *self, AudioUnitPropertyID inID,
                                          AudioUnitPropertyListenerProc inProc) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  pthread_mutex_lock(&au->listenerLock);
  for (size_t i = 0; i < au->listenerCount; i++) {
    if (au->listeners[i].propID == inID && au->listeners[i].proc == inProc) {
      au->listeners[i] = au->listeners[au->listenerCount - 1U];
      au->listenerCount--;
      break;
    }
  }
  pthread_mutex_unlock(&au->listenerLock);
  return noErr;
}

static OSStatus AU_RemovePropertyListenerWithUserData(
    void *self, AudioUnitPropertyID inID, AudioUnitPropertyListenerProc inProc,
    void *inProcUserData) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  pthread_mutex_lock(&au->listenerLock);
  for (size_t i = 0; i < au->listenerCount; i++) {
    if (au->listeners[i].propID == inID && au->listeners[i].proc == inProc &&
        au->listeners[i].userData == inProcUserData) {
      au->listeners[i] = au->listeners[au->listenerCount - 1U];
      au->listenerCount--;
      break;
    }
  }
  pthread_mutex_unlock(&au->listenerLock);
  return noErr;
}

static OSStatus AU_AddRenderNotify(void *self, AURenderCallback inProc,
                                   void *inProcUserData) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (!inProc)
    return kAudio_ParamError;
  pthread_mutex_lock(&au->listenerLock);
  if (au->notifyCount >= 8U) {
    pthread_mutex_unlock(&au->listenerLock);
    return kAudio_MemFullError;
  }
  au->notifies[au->notifyCount++] = (AFRenderNotify){inProc, inProcUserData};
  pthread_mutex_unlock(&au->listenerLock);
  return noErr;
}

static OSStatus AU_RemoveRenderNotify(void *self, AURenderCallback inProc,
                                      void *inProcUserData) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  pthread_mutex_lock(&au->listenerLock);
  for (size_t i = 0; i < au->notifyCount; i++) {
    if (au->notifies[i].proc == inProc &&
        au->notifies[i].userData == inProcUserData) {
      au->notifies[i] = au->notifies[au->notifyCount - 1U];
      au->notifyCount--;
      break;
    }
  }
  pthread_mutex_unlock(&au->listenerLock);
  return noErr;
}

static OSStatus AU_GetParameter(void *self, AudioUnitParameterID inID,
                                AudioUnitScope inScope,
                                AudioUnitElement inElement,
                                AudioUnitParameterValue *outValue) {
  if (!outValue)
    return kAudio_ParamError;
  if (inScope != kAudioUnitScope_Global || inElement != 0)
    return kAudioUnitErr_InvalidScope;
  AFBridgeAU *au = (AFBridgeAU *)self;
  switch (inID) {
  case kAFBridgeParam_Mode:
    *outValue =
        (Float32)atomic_load_explicit(&au->paramMode, memory_order_acquire);
    return noErr;
  case kAFBridgeParam_StreamSlot:
    *outValue = (Float32)atomic_load_explicit(&au->paramStreamSlot,
                                              memory_order_acquire);
    return noErr;
  case kAFBridgeParam_FixedDelayFrames:
    *outValue = (Float32)atomic_load_explicit(&au->paramFixedDelayFrames,
                                              memory_order_acquire);
    return noErr;
  case kAFBridgeParam_FeedbackGuard:
    *outValue = (Float32)atomic_load_explicit(&au->paramFeedbackGuard,
                                              memory_order_acquire);
    return noErr;
  case kAFBridgeParam_FeedbackLatched:
    *outValue = au_is_latched(au) ? 1.0f : 0.0f;
    return noErr;
  case kAFBridgeParam_ResetLatch:
    *outValue = (Float32)atomic_load_explicit(&au->paramResetLatch,
                                              memory_order_acquire);
    return noErr;
  case kAFBridgeParam_EndpointGroup:
    *outValue = (Float32)atomic_load_explicit(&au->paramEndpointGroup,
                                              memory_order_acquire);
    return noErr;
  default:
    return kAudioUnitErr_InvalidParameter;
  }
}

// Strictly realtime-safe, lock-free, allocation-free, callback-free setter.
static OSStatus set_parameter_lockfree(AFBridgeAU *au,
                                       AudioUnitParameterID inID,
                                       AudioUnitParameterValue inValue) {
  switch (inID) {
  case kAFBridgeParam_Mode: {
    int32_t m = (int32_t)lroundf(inValue);
    if (m < 0)
      m = 0;
    if (m > 3)
      m = 3;
    int32_t prev =
        atomic_exchange_explicit(&au->paramMode, m, memory_order_acq_rel);
    if (prev != m) {
      atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
      if (prev == kAFBridgeMode_Send) {
        for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
          slot_retire_owner(bridge_pool_slot(s), au->endpointID);
        }
      }
    }
    return noErr;
  }
  case kAFBridgeParam_StreamSlot: {
    int32_t s = (int32_t)lroundf(inValue);
    if (s < 0)
      s = 0;
    if (s >= (int32_t)AF_BRIDGE_MAX_SLOTS)
      s = (int32_t)AF_BRIDGE_MAX_SLOTS - 1;
    int32_t prev =
        atomic_exchange_explicit(&au->paramStreamSlot, s, memory_order_acq_rel);
    if (prev != s) {
      atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
      slot_retire_owner(bridge_pool_slot(prev), au->endpointID);
    }
    return noErr;
  }
  case kAFBridgeParam_FixedDelayFrames: {
    int32_t d = (int32_t)lroundf(inValue);
    if (d < 0)
      d = 0;
    if (d > (int32_t)AF_BRIDGE_MAX_DELAY)
      d = (int32_t)AF_BRIDGE_MAX_DELAY;
    atomic_store_explicit(&au->paramFixedDelayFrames, d, memory_order_release);
    return noErr;
  }
  case kAFBridgeParam_FeedbackGuard:
    atomic_store_explicit(&au->paramFeedbackGuard, inValue >= 0.5f ? 1 : 0,
                          memory_order_release);
    return noErr;
  case kAFBridgeParam_ResetLatch: {
    int32_t v = inValue >= 0.5f ? 1 : 0;
    int32_t prev =
        atomic_exchange_explicit(&au->paramResetLatch, v, memory_order_acq_rel);
    if (v == 1 && prev == 0) {
      au_trigger_reset_latch(au);
    }
    return noErr;
  }
  case kAFBridgeParam_EndpointGroup: {
    int32_t g = (int32_t)lroundf(inValue);
    if (g < 0)
      g = 0;
    if (g > (int32_t)AF_BRIDGE_MAX_GROUP)
      g = (int32_t)AF_BRIDGE_MAX_GROUP;
    atomic_store_explicit(&au->paramEndpointGroup, g, memory_order_release);
    return noErr;
  }
  case kAFBridgeParam_FeedbackLatched:
    return noErr;
  default:
    return kAudioUnitErr_InvalidParameter;
  }
}

static OSStatus AU_SetParameter(void *self, AudioUnitParameterID inID,
                                AudioUnitScope inScope,
                                AudioUnitElement inElement,
                                AudioUnitParameterValue inValue,
                                UInt32 inBufferOffsetInFrames) {
  (void)inBufferOffsetInFrames;
  if (inScope != kAudioUnitScope_Global || inElement != 0)
    return kAudioUnitErr_InvalidScope;
  return set_parameter_lockfree((AFBridgeAU *)self, inID, inValue);
}

static OSStatus AU_ScheduleParameters(void *self,
                                      const AudioUnitParameterEvent *inEventList,
                                      UInt32 inNumParamEvents) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  for (UInt32 i = 0; i < inNumParamEvents; i++) {
    const AudioUnitParameterEvent *ev = &inEventList[i];
    if (ev->eventType == kParameterEvent_Immediate &&
        ev->scope == kAudioUnitScope_Global && ev->element == 0) {
      set_parameter_lockfree(au, ev->parameter,
                             ev->eventValues.immediate.value);
    }
  }
  return noErr;
}

static OSStatus AU_Render(void *self, AudioUnitRenderActionFlags *ioActionFlags,
                          const AudioTimeStamp *inTimeStamp,
                          UInt32 inOutputBusNumber, UInt32 inNumberFrames,
                          AudioBufferList *ioData) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (!au->initialized) {
    atomic_store_explicit(&au->lastRenderError, kAudioUnitErr_Uninitialized,
                          memory_order_release);
    return kAudioUnitErr_Uninitialized;
  }
  if (inOutputBusNumber != 0 || !ioData ||
      inNumberFrames > au->maxFramesPerSlice) {
    atomic_store_explicit(&au->lastRenderError,
                          kAudioUnitErr_TooManyFramesToProcess,
                          memory_order_release);
    return kAudioUnitErr_TooManyFramesToProcess;
  }

  UInt32 ch = au->outFormat.mChannelsPerFrame;
  if (ioData->mNumberBuffers < ch) {
    atomic_store_explicit(&au->lastRenderError, kAudio_ParamError,
                          memory_order_release);
    return kAudio_ParamError;
  }

  // Validate every caller-supplied buffer capacity & channel count BEFORE
  // modifying mDataByteSize or writing a single byte.
  UInt32 reqBytes = inNumberFrames * (UInt32)sizeof(float);
  for (UInt32 c = 0; c < ch; c++) {
    if (ioData->mBuffers[c].mData != NULL) {
      if (ioData->mBuffers[c].mNumberChannels != 1U ||
          ioData->mBuffers[c].mDataByteSize < reqBytes) {
        atomic_store_explicit(&au->lastRenderError, kAudio_ParamError,
                              memory_order_release);
        return kAudio_ParamError;
      }
    }
  }

  // Snapshot configEpoch AND fbResetEpoch BEFORE pulling upstream audio so any
  // concurrent AudioUnitReset, mode/slot switch, bypass, or ResetLatch arriving
  // while upstream input renders immediately invalidates stale publication!
  uint64_t myEpoch =
      atomic_load_explicit(&au->configEpoch, memory_order_acquire);
  uint64_t myFbEpoch =
      atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);

  // Handle pending render-thread reset cleanly on the render thread.
  uint64_t curReset =
      atomic_load_explicit(&au->renderResetEpoch, memory_order_acquire);
  if (curReset != au->localRenderResetEpoch) {
    au->localRenderResetEpoch = curReset;
    if (au->delayCap > 0) {
      for (int c = 0; c < 2; c++) {
        if (au->delayLine[c])
          memset(au->delayLine[c], 0, (size_t)au->delayCap * sizeof(float));
      }
    }
    au->delayWritePos = 0;
    au->sampleCursor = 0;
  }

  // Invoke pre-render notifications (registered prior to rendering)
  AudioUnitRenderActionFlags preFlags = kAudioUnitRenderAction_PreRender;
  for (size_t i = 0; i < au->notifyCount; i++) {
    au->notifies[i].proc(au->notifies[i].userData, &preFlags, inTimeStamp,
                         inOutputBusNumber, inNumberFrames, ioData);
  }

  // Bind AU-owned storage only for NULL mData buffers; preserve validated caller buffers.
  for (UInt32 c = 0; c < ch; c++) {
    if (!ioData->mBuffers[c].mData) {
      ioData->mBuffers[c].mData = au->pullStorage[c];
      ioData->mBuffers[c].mNumberChannels = 1U;
    }
    ioData->mBuffers[c].mDataByteSize = reqBytes;
  }

  // Pull upstream input when connected
  OSStatus pullErr = noErr;
  if (au->hasInputConnection && au->inputConnection.sourceAudioUnit) {
    AudioUnitRenderActionFlags pullFlags = 0;
    pullErr = AudioUnitRender(au->inputConnection.sourceAudioUnit, &pullFlags,
                              inTimeStamp,
                              au->inputConnection.sourceOutputNumber,
                              inNumberFrames, ioData);
  } else if (au->inputCallback.inputProc) {
    AudioUnitRenderActionFlags pullFlags = 0;
    pullErr = au->inputCallback.inputProc(au->inputCallback.inputProcRefCon,
                                          &pullFlags, inTimeStamp, 0,
                                          inNumberFrames, ioData);
  } else {
    for (UInt32 c = 0; c < ch; c++) {
      memset(ioData->mBuffers[c].mData, 0, reqBytes);
    }
  }
  if (pullErr != noErr) {
    atomic_store_explicit(&au->lastRenderError, pullErr, memory_order_release);
    return pullErr;
  }

  int32_t mode = atomic_load_explicit(&au->paramMode, memory_order_acquire);
  int32_t slotIdx =
      atomic_load_explicit(&au->paramStreamSlot, memory_order_acquire);
  int32_t delayF =
      atomic_load_explicit(&au->paramFixedDelayFrames, memory_order_acquire);
  int32_t group =
      atomic_load_explicit(&au->paramEndpointGroup, memory_order_acquire);
  bool guardOn =
      atomic_load_explicit(&au->paramFeedbackGuard, memory_order_acquire) != 0;
  bool bypass = atomic_load_explicit(&au->bypass, memory_order_acquire) != 0;
  bool latched = au_is_latched(au);

  if (au->renderOwnedSendSlot >= 0 &&
      (bypass || mode != kAFBridgeMode_Send ||
       au->renderOwnedSendSlot != slotIdx)) {
    slot_release_quiescent(bridge_pool_slot(au->renderOwnedSendSlot),
                           au->endpointID);
    au->renderOwnedSendSlot = -1;
  }

  if (mode == kAFBridgeMode_FixedInsert && delayF > 0 && au->delayCap > 0) {
    uint32_t w = au->delayWritePos;
    uint32_t cap = au->delayCap;
    for (UInt32 c = 0; c < ch; c++) {
      float *buf = (float *)ioData->mBuffers[c].mData;
      float *dl = au->delayLine[c];
      for (UInt32 f = 0; f < inNumberFrames; f++) {
        uint32_t wp = (w + f) % cap;
        uint32_t rp = (w + f + cap - (uint32_t)delayF) % cap;
        float x = buf[f];
        dl[wp] = x;
        buf[f] = (guardOn && latched && !bypass) ? 0.0f : dl[rp];
      }
    }
    au->delayWritePos = (w + inNumberFrames) % cap;
    au->sampleCursor += inNumberFrames;
  } else if (!bypass && mode == kAFBridgeMode_Send) {
    AFBridgeSlot *slot = bridge_pool_slot(slotIdx);
    uint64_t pinnedGen = 0ULL;
    if (slot && slot->hdr && au->interleavedScratch &&
        slot_begin_write(slot, au->endpointID, group, &au->configEpoch, myEpoch,
                         &pinnedGen)) {
      au->renderOwnedSendSlot = slotIdx;
      const float *ch0 = (const float *)ioData->mBuffers[0].mData;
      const float *ch1 =
          ch > 1 ? (const float *)ioData->mBuffers[1].mData : ch0;
      int64_t baseSample =
          (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid))
              ? (int64_t)llround(inTimeStamp->mSampleTime)
              : au->sampleCursor;
      uint64_t hostTicks =
          (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid))
              ? inTimeStamp->mHostTime
              : 0ULL;
      uint32_t maxChunk = slot->hdr->slotFrames;
      for (UInt32 off = 0; off < inNumberFrames; off += maxChunk) {
        // Re-check configEpoch before every chunk so a mid-render reset or
        // retirement aborts remaining pre-reset chunks!
        if (atomic_load_explicit(&au->configEpoch, memory_order_acquire) !=
            myEpoch) {
          break;
        }
        UInt32 n = inNumberFrames - off;
        if (n > maxChunk)
          n = maxChunk;
        for (UInt32 f = 0; f < n; f++) {
          au->interleavedScratch[f * 2U] = ch0[off + f];
          au->interleavedScratch[f * 2U + 1U] = ch1[off + f];
        }
        if (!af_transport_write_checked(slot->hdr, baseSample + (int64_t)off,
                                        hostTicks, au->interleavedScratch, n,
                                        &pinnedGen)) {
          break;
        }
      }
      slot_end_write(slot, au->endpointID);
    }
    au->sampleCursor += inNumberFrames;
  } else if (!bypass && mode == kAFBridgeMode_Receive) {
    AFBridgeSlot *slot = bridge_pool_slot(slotIdx);
    uint64_t ow =
        (slot && slot->hdr)
            ? atomic_load_explicit(&slot->ownerWord, memory_order_acquire)
            : AF_OWNER_RETIRED;
    bool slotLive = slot && slot->hdr && (ow & AF_OWNER_RETIRED) == 0ULL &&
                    (ow & AF_OWNER_ID_MASK) != 0ULL;

    bool cycleDetected = false;
    if (guardOn && group != 0 && slotLive) {
      int32_t sGroup =
          (int32_t)((ow & AF_OWNER_GROUP_MASK) >> AF_OWNER_GROUP_SHIFT);
      if (sGroup == group) {
        cycleDetected = true;
        uint64_t curFbEpoch =
            atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);
        atomic_store_explicit(&au->feedbackLatchEpoch, curFbEpoch,
                              memory_order_release);
      }
    }

    if (guardOn && (latched || cycleDetected)) {
      for (UInt32 c = 0; c < ch; c++) {
        memset(ioData->mBuffers[c].mData, 0, reqBytes);
      }
    } else {
      // Strictly monotonic capacity-checked, epoch-tagged SPSC push:
      // every written sample carries myFbEpoch snapshotted BEFORE pulling input,
      // and we also re-verify fbResetEpoch before publishing fbWriteIdx.
      bool epochUnchanged =
          atomic_load_explicit(&au->configEpoch, memory_order_acquire) ==
              myEpoch &&
          atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire) ==
              myFbEpoch;
      uint64_t fbW = atomic_load_explicit(&au->fbWriteIdx, memory_order_relaxed);
      uint64_t fbR = atomic_load_explicit(&au->fbReadIdx, memory_order_acquire);
      bool canPushFB =
          guardOn && epochUnchanged && (fbW >= fbR) &&
          ((fbW - fbR) + (uint64_t)inNumberFrames <= AF_BRIDGE_FB_RING_SIZE);
      if (canPushFB) {
        const float *localIn = (const float *)ioData->mBuffers[0].mData;
        for (UInt32 f = 0; f < inNumberFrames; f++) {
          uint32_t idx =
              (uint32_t)((fbW + f) & (AF_BRIDGE_FB_RING_SIZE - 1U));
          au->fbSendRing[idx] = localIn[f];
          au->fbEpochRing[idx] = myFbEpoch;
        }
      }

      float *ptrs[2] = {(float *)ioData->mBuffers[0].mData,
                        ch > 1 ? (float *)ioData->mBuffers[1].mData : NULL};
      if (slotLive) {
        int64_t sampleStart =
            (inTimeStamp &&
             (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid))
                ? (int64_t)llround(inTimeStamp->mSampleTime)
                : au->sampleCursor;
        af_transport_read_noninterleaved(slot->hdr, sampleStart, inNumberFrames,
                                         0ULL, false, ptrs, ch, NULL);
      } else {
        for (UInt32 c = 0; c < ch; c++) {
          memset(ioData->mBuffers[c].mData, 0, reqBytes);
        }
      }

      if (canPushFB &&
          atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire) ==
              myFbEpoch) {
        const float *rxOut = (const float *)ioData->mBuffers[0].mData;
        for (UInt32 f = 0; f < inNumberFrames; f++) {
          uint32_t idx =
              (uint32_t)((fbW + f) & (AF_BRIDGE_FB_RING_SIZE - 1U));
          au->fbRecvRing[idx] = rxOut[f];
        }
        atomic_store_explicit(&au->fbWriteIdx, fbW + (uint64_t)inNumberFrames,
                              memory_order_release);
      }
    }
    au->sampleCursor += inNumberFrames;
  } else {
    au->sampleCursor += inNumberFrames;
  }

  AudioUnitRenderActionFlags postFlags = kAudioUnitRenderAction_PostRender;
  for (size_t i = 0; i < au->notifyCount; i++) {
    au->notifies[i].proc(au->notifies[i].userData, &postFlags, inTimeStamp,
                         inOutputBusNumber, inNumberFrames, ioData);
  }
  if (ioActionFlags) {
    *ioActionFlags &= ~kAudioUnitRenderAction_OutputIsSilence;
  }
  atomic_store_explicit(&au->lastRenderError, noErr, memory_order_release);
  return noErr;
}

// ============================================================================
// AudioComponentPlugInInterface Open / Close / Lookup
// ============================================================================

static AudioComponentMethod AFBridge_Lookup(SInt16 selector) {
  switch (selector) {
  case kAudioUnitInitializeSelect:
    return (AudioComponentMethod)AU_Initialize;
  case kAudioUnitUninitializeSelect:
    return (AudioComponentMethod)AU_Uninitialize;
  case kAudioUnitGetPropertyInfoSelect:
    return (AudioComponentMethod)AU_GetPropertyInfo;
  case kAudioUnitGetPropertySelect:
    return (AudioComponentMethod)AU_GetProperty;
  case kAudioUnitSetPropertySelect:
    return (AudioComponentMethod)AU_SetProperty;
  case kAudioUnitAddPropertyListenerSelect:
    return (AudioComponentMethod)AU_AddPropertyListener;
  case kAudioUnitRemovePropertyListenerSelect:
    return (AudioComponentMethod)AU_RemovePropertyListener;
  case kAudioUnitRemovePropertyListenerWithUserDataSelect:
    return (AudioComponentMethod)AU_RemovePropertyListenerWithUserData;
  case kAudioUnitAddRenderNotifySelect:
    return (AudioComponentMethod)AU_AddRenderNotify;
  case kAudioUnitRemoveRenderNotifySelect:
    return (AudioComponentMethod)AU_RemoveRenderNotify;
  case kAudioUnitGetParameterSelect:
    return (AudioComponentMethod)AU_GetParameter;
  case kAudioUnitSetParameterSelect:
    return (AudioComponentMethod)AU_SetParameter;
  case kAudioUnitScheduleParametersSelect:
    return (AudioComponentMethod)AU_ScheduleParameters;
  case kAudioUnitRenderSelect:
    return (AudioComponentMethod)AU_Render;
  case kAudioUnitResetSelect:
    return (AudioComponentMethod)AU_Reset;
  default:
    return NULL;
  }
}

static OSStatus AFBridge_Open(void *self, AudioComponentInstance inInstance) {
  pthread_once(&gBridgePoolOnce, bridge_pool_init_once);
  AFBridgeAU *au = (AFBridgeAU *)self;
  au->instance = inInstance;
  return noErr;
}

static OSStatus AFBridge_Close(void *self) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (au->initialized) {
    AU_Uninitialize(au);
  }
  release_all_owned_slots_quiescent(au);
  if (au->presentPreset.presetName) {
    CFRelease(au->presentPreset.presetName);
    au->presentPreset.presetName = NULL;
  }
  pthread_mutex_destroy(&au->listenerLock);
  free(au);
  return noErr;
}

void *AudioflowBridgeFactory(const AudioComponentDescription *inDesc) {
  (void)inDesc;
  pthread_once(&gBridgePoolOnce, bridge_pool_init_once);
  AFBridgeAU *au = (AFBridgeAU *)calloc(1, sizeof(AFBridgeAU));
  if (!au)
    return NULL;
  au->plugIn.Open = AFBridge_Open;
  au->plugIn.Close = AFBridge_Close;
  au->plugIn.Lookup = AFBridge_Lookup;
  au->plugIn.reserved = NULL;

  pthread_mutex_init(&au->listenerLock, NULL);
  au->maxFramesPerSlice = AF_BRIDGE_DEFAULT_MAX_FRAMES;
  au->renderQuality = 127U;
  au->inFormat = default_stereo_asbd(48000.0);
  au->outFormat = default_stereo_asbd(48000.0);
  au->renderOwnedSendSlot = -1;
  au->presentPreset.presetNumber = 0;
  au->presentPreset.presetName = CFRetain(CFSTR("Default"));

  atomic_init(&au->bypass, 0U);
  atomic_init(&au->lastRenderError, noErr);
  atomic_init(&au->paramMode, kAFBridgeMode_Inactive);
  atomic_init(&au->paramStreamSlot, 0);
  atomic_init(&au->paramFixedDelayFrames, 64);
  atomic_init(&au->paramFeedbackGuard, 1);
  atomic_init(&au->paramResetLatch, 0);
  atomic_init(&au->paramEndpointGroup, 0);
  atomic_init(&au->configEpoch, 1ULL);
  au->endpointID =
      atomic_fetch_add_explicit(&gNextEndpointID, 1U, memory_order_relaxed);

  atomic_init(&au->fbResetEpoch, 1ULL);
  atomic_init(&au->feedbackLatchEpoch, 0ULL);
  atomic_init(&au->fbWriteIdx, 0ULL);
  atomic_init(&au->fbReadIdx, 0ULL);
  atomic_init(&au->fbResetCutIdx, 0ULL);
  atomic_init(&au->renderResetEpoch, 0ULL);
  atomic_init(&au->fbThreadStop, false);

  return &au->plugIn;
}
