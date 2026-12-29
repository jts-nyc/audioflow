#ifndef AF_BRIDGE_INTERNAL_H
#define AF_BRIDGE_INTERNAL_H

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
  //   bits 61..48: EndpointGroup (0..64), atomically consistent with owner
  //   bits 31..0 : endpointID (0 when unowned)
  _Atomic uint64_t ownerWord;
} AFBridgeSlot;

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

  // Monotonic capacity-checked, epoch-tagged SPSC ring feeding off-render-thread
  // feedback detector.
  float fbSendRing[AF_BRIDGE_FB_RING_SIZE];
  float fbRecvRing[AF_BRIDGE_FB_RING_SIZE];
  uint64_t fbEpochRing[AF_BRIDGE_FB_RING_SIZE];
  _Atomic uint64_t fbWriteIdx;
  _Atomic uint64_t fbReadIdx;
  _Atomic uint64_t fbResetCutIdx;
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

// Slot pool & atomic ownership (BridgeSlots.c)
void af_bridge_pool_ensure_init(void);
AFBridgeSlot *af_bridge_pool_slot(int32_t idx);
bool af_bridge_slot_begin_write(AFBridgeSlot *slot, uint32_t endpointID,
                                int32_t group,
                                const _Atomic uint64_t *auEpochPtr,
                                uint64_t myEpoch, uint64_t *outGen);
void af_bridge_slot_end_write(AFBridgeSlot *slot, uint32_t endpointID);
void af_bridge_slot_retire_owner(AFBridgeSlot *slot, uint32_t endpointID);
void af_bridge_slot_release_quiescent(AFBridgeSlot *slot, uint32_t endpointID);
void af_bridge_slot_bump_generation_if_owned(AFBridgeSlot *slot,
                                             uint32_t endpointID);
void af_bridge_release_all_owned_slots(AFBridgeAU *au);

// Feedback worker & epoch latch (BridgeFeedback.c)
static inline bool af_bridge_au_is_latched(const AFBridgeAU *au) {
  uint64_t epoch =
      atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);
  uint64_t latchedAt =
      atomic_load_explicit(&au->feedbackLatchEpoch, memory_order_acquire);
  return latchedAt == epoch && epoch > 0ULL;
}

void af_bridge_trigger_reset_latch(AFBridgeAU *au);
void *af_bridge_feedback_worker_thread(void *arg);

// Properties, presets, and control-plane listeners (BridgeProperties.c)
AudioStreamBasicDescription af_bridge_default_stereo_asbd(Float64 rate);
OSStatus af_bridge_au_get_property_info(void *self, AudioUnitPropertyID inID,
                                        AudioUnitScope inScope,
                                        AudioUnitElement inElement,
                                        UInt32 *outDataSize,
                                        Boolean *outWritable);
OSStatus af_bridge_au_get_property(void *self, AudioUnitPropertyID inID,
                                   AudioUnitScope inScope,
                                   AudioUnitElement inElement, void *outData,
                                   UInt32 *ioDataSize);
OSStatus af_bridge_au_set_property(void *self, AudioUnitPropertyID inID,
                                   AudioUnitScope inScope,
                                   AudioUnitElement inElement,
                                   const void *inData, UInt32 inDataSize);
OSStatus af_bridge_au_add_property_listener(
    void *self, AudioUnitPropertyID inID, AudioUnitPropertyListenerProc inProc,
    void *inProcUserData);
OSStatus af_bridge_au_remove_property_listener(
    void *self, AudioUnitPropertyID inID, AudioUnitPropertyListenerProc inProc);
OSStatus af_bridge_au_remove_property_listener_with_user_data(
    void *self, AudioUnitPropertyID inID, AudioUnitPropertyListenerProc inProc,
    void *inProcUserData);
OSStatus af_bridge_au_add_render_notify(void *self, AURenderCallback inProc,
                                        void *inProcUserData);
OSStatus af_bridge_au_remove_render_notify(void *self, AURenderCallback inProc,
                                           void *inProcUserData);

#endif // AF_BRIDGE_INTERNAL_H
