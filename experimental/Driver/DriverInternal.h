#ifndef AF_DRIVER_INTERNAL_H
#define AF_DRIVER_INTERNAL_H

#include "AudioflowDriver.h"

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define AF_MAX_CLIENTS 64U
#define AF_CONFIG_CHANGE_SAMPLE_RATE 1ULL

extern const Float64 af_driver_supported_rates[];
extern const size_t af_driver_supported_rate_count;

typedef struct {
  UInt32 clientID;
  pid_t pid;
  CFStringRef bundleID;
  bool ioRunning;
} AFClientRecord;

typedef struct {
  Float64 newSampleRate;
} AFSampleRateChangeBox;

typedef struct {
  const AudioServerPlugInDriverInterface *vtbl;
  _Atomic ULONG refCount;

  pthread_mutex_t stateLock;
  AudioServerPlugInHostRef host;
  bool initialized;

  // Client table (protected by stateLock)
  AFClientRecord clients[AF_MAX_CLIENTS];
  size_t clientCount;
  UInt32 ioRunningCount;

  // Realtime-readable lock-free atomic snapshot of clock & device configuration.
  // Never acquires stateLock in GetZeroTimeStamp / BeginIO / DoIO / EndIO.
  _Atomic uint64_t sampleRateBits;
  _Atomic uint64_t originHostTicks;
  _Atomic int64_t originSample;
  _Atomic uint64_t clockSeed;
  _Atomic uint32_t channels;
  _Atomic uint32_t inputLatencyFrames;
  _Atomic uint32_t outputLatencyFrames;
  _Atomic uint32_t safetyOffsetFrames;
  _Atomic uint32_t isRunningIO;

  // Injectable clock provider (defaults to mach_absolute_time)
  _Atomic uintptr_t clockFnPtr;
  _Atomic uintptr_t clockCtxPtr;
  _Atomic uint32_t timebaseNumer;
  _Atomic uint32_t timebaseDenom;

  // Lock-free atomic transport pointers (owned externally by broker or harness)
  _Atomic uintptr_t inputTransportPtr;
  _Atomic uintptr_t outputTransportPtr;
} AFDriverInstance;

static inline uint64_t af_double_to_bits(double v) {
  uint64_t bits = 0;
  memcpy(&bits, &v, sizeof(bits));
  return bits;
}

static inline double af_bits_to_double(uint64_t bits) {
  double v = 0.0;
  memcpy(&v, &bits, sizeof(bits));
  return v;
}

static inline bool af_driver_is_supported_rate(Float64 rate) {
  for (size_t i = 0; i < af_driver_supported_rate_count; i++) {
    if (fabs(rate - af_driver_supported_rates[i]) < 0.5)
      return true;
  }
  return false;
}

static inline AudioStreamBasicDescription af_driver_make_stream_asbd(
    Float64 rate, UInt32 channels) {
  AudioStreamBasicDescription asbd;
  memset(&asbd, 0, sizeof(asbd));
  asbd.mSampleRate = rate;
  asbd.mFormatID = kAudioFormatLinearPCM;
  asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian |
                      kAudioFormatFlagIsPacked;
  asbd.mBitsPerChannel = 32;
  asbd.mChannelsPerFrame = channels;
  asbd.mBytesPerFrame = channels * sizeof(float);
  asbd.mFramesPerPacket = 1;
  asbd.mBytesPerPacket = asbd.mBytesPerFrame;
  return asbd;
}

// Property vtable implementations (DriverProperties.c)
Boolean STDMETHODCALLTYPE AF_HasProperty(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);

OSStatus STDMETHODCALLTYPE AF_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    Boolean *outIsSettable);

OSStatus STDMETHODCALLTYPE AF_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData,
    UInt32 *outDataSize);

OSStatus STDMETHODCALLTYPE AF_GetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
    UInt32 *outDataSize, void *outData);

OSStatus STDMETHODCALLTYPE AF_SetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
    const void *inData);

#endif // AF_DRIVER_INTERNAL_H
