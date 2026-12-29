#ifndef AUDIOFLOW_DRIVER_H
#define AUDIOFLOW_DRIVER_H

#include "AFTransport.h"
#include <CoreAudio/AudioServerPlugIn.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Core Audio AudioServerPlugIn factory exported by AudioflowDriver.driver.
// Bundle UUID: A1F0D210-7C4E-4B9E-8F20-00AF00000001
void *AudioflowDriverCreate(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID);

// Object IDs exposed by the plug-in.
enum AFDriverObjectID {
  kAFObjectPlugIn = kAudioObjectPlugInObject, // 1
  kAFObjectDevice = 2,
  kAFObjectStreamInput = 3,
  kAFObjectStreamOutput = 4,
};

// Constants matching macOS 27.3 SDK requirements.
#define AF_DRIVER_ZERO_TIMESTAMP_PERIOD 16384U // >= 10923 SDK minimum
#define AF_DRIVER_MIN_BUFFER_FRAMES 14U
#define AF_DRIVER_MAX_BUFFER_FRAMES 4096U
#define AF_DRIVER_DEFAULT_CHANNELS 8U
#define AF_DRIVER_SAFETY_OFFSET 16U
#define AF_PROP_BUFFER_FRAME_SIZE_RANGE ((AudioObjectPropertySelector)'fsz#')

typedef uint64_t (*AFDriverNowTicksFn)(void *ctx);

// Harness / integration hooks for attaching shared-memory transports and an
// injectable monotonic clock without privileged coreaudiod installation.
void af_driver_attach_transports(AudioServerPlugInDriverRef driver,
                                 AFTransportHeader *inputTransport,
                                 AFTransportHeader *outputTransport);
void af_driver_set_clock_provider(AudioServerPlugInDriverRef driver,
                                  AFDriverNowTicksFn nowFn, uint32_t numer,
                                  uint32_t denom, void *ctx);
void af_driver_set_reported_latency(AudioServerPlugInDriverRef driver,
                                    uint32_t inputLatencyFrames,
                                    uint32_t outputLatencyFrames);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_DRIVER_H
