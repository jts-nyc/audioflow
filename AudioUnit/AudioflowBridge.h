#ifndef AUDIOFLOW_BRIDGE_H
#define AUDIOFLOW_BRIDGE_H

#include "AFTransport.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// AudioComponent FourCC identifiers for AudioflowBridge.component (AUv2 aufx).
#define AF_BRIDGE_TYPE 'aufx'
#define AF_BRIDGE_SUBTYPE 'afbr'
#define AF_BRIDGE_MANUFACTURER 'AFlw'

// Parameters exposed by the AUv2 effect.
enum AFBridgeParamID {
  kAFBridgeParam_Mode = 0,            // 0=Inactive, 1=Send, 2=Receive, 3=FixedInsert
  kAFBridgeParam_StreamSlot = 1,      // 0..7 logical stream slot
  kAFBridgeParam_FixedDelayFrames = 2,// 0..2048 frames (FixedInsert PDC)
  kAFBridgeParam_FeedbackGuard = 3,   // 0=Off, 1=On (default 1)
  kAFBridgeParam_FeedbackLatched = 4, // Read-only 0=Clear, 1=LatchedMute
  kAFBridgeParam_ResetLatch = 5,      // 0..1 rising edge clears latch
  kAFBridgeParam_EndpointGroup = 6,   // 0=None, 1..64 bus/track cycle-guard ID
  kAFBridgeParam_Count = 7,
};

enum AFBridgeMode {
  kAFBridgeMode_Inactive = 0,
  kAFBridgeMode_Send = 1,
  kAFBridgeMode_Receive = 2,
  kAFBridgeMode_FixedInsert = 3,
};

// Exported AudioComponent factory entry point.
void *AudioflowBridgeFactory(const AudioComponentDescription *inDesc);

// Helper API for standalone unit/harness tests (zero-allocation off-thread
// feedback detector verification and direct transport attachment).
typedef struct {
  uint32_t consecutiveHits;
  uint32_t requiredHits;
  float energyGateRMS;
  float correlationThreshold;
  bool latched;
  float lastPeakCorrelation;
  int32_t lastPeakLag;
} AFFeedbackDetector;

void af_feedback_detector_init(AFFeedbackDetector *det);
void af_feedback_detector_reset(AFFeedbackDetector *det);

// Evaluates lagged normalized cross-correlation between outbound send and
// inbound return off the realtime render thread. Returns true once latched.
bool af_feedback_detector_analyze(AFFeedbackDetector *det, const float *sendBuf,
                                  const float *recvBuf, uint32_t frames,
                                  uint32_t minLag, uint32_t maxLag);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_BRIDGE_H
