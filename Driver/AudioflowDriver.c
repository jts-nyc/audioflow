#include "AudioflowDriver.h"

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define AF_MAX_CLIENTS 64U
#define AF_CONFIG_CHANGE_SAMPLE_RATE 1ULL

static const Float64 kSupportedRates[] = {44100.0, 48000.0, 88200.0, 96000.0,
                                          192000.0};
static const size_t kSupportedRateCount =
    sizeof(kSupportedRates) / sizeof(kSupportedRates[0]);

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

static inline uint64_t double_to_bits(double v) {
  uint64_t bits = 0;
  memcpy(&bits, &v, sizeof(bits));
  return bits;
}

static inline double bits_to_double(uint64_t bits) {
  double v = 0.0;
  memcpy(&v, &bits, sizeof(v));
  return v;
}

static uint64_t default_now_ticks(void *ctx) {
  (void)ctx;
  return mach_absolute_time();
}

static uint64_t driver_now_ticks(const AFDriverInstance *self) {
  AFDriverNowTicksFn fn =
      (AFDriverNowTicksFn)atomic_load_explicit(&self->clockFnPtr,
                                               memory_order_acquire);
  void *ctx = (void *)atomic_load_explicit(&self->clockCtxPtr,
                                           memory_order_acquire);
  return fn ? fn(ctx) : mach_absolute_time();
}

static bool is_supported_rate(Float64 rate) {
  for (size_t i = 0; i < kSupportedRateCount; i++) {
    if (fabs(rate - kSupportedRates[i]) < 0.5)
      return true;
  }
  return false;
}

static AudioStreamBasicDescription make_stream_asbd(Float64 rate,
                                                    UInt32 channels) {
  AudioStreamBasicDescription asbd;
  memset(&asbd, 0, sizeof(asbd));
  asbd.mSampleRate = rate;
  asbd.mFormatID = kAudioFormatLinearPCM;
  asbd.mFormatFlags =
      kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian |
      kAudioFormatFlagIsPacked;
  asbd.mBitsPerChannel = 32;
  asbd.mChannelsPerFrame = channels;
  asbd.mBytesPerFrame = channels * sizeof(float);
  asbd.mFramesPerPacket = 1;
  asbd.mBytesPerPacket = asbd.mBytesPerFrame;
  return asbd;
}

// ============================================================================
// IUnknown
// ============================================================================

static HRESULT STDMETHODCALLTYPE AF_QueryInterface(void *inDriver,
                                                   REFIID inUUID,
                                                   LPVOID *outInterface) {
  if (!inDriver || !outInterface)
    return kAudioHardwareIllegalOperationError;
  *outInterface = NULL;

  CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
  if (!requested)
    return E_NOINTERFACE;

  Boolean match =
      CFEqual(requested, IUnknownUUID) ||
      CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
  CFRelease(requested);

  if (!match)
    return E_NOINTERFACE;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  atomic_fetch_add_explicit(&self->refCount, 1U, memory_order_relaxed);
  *outInterface = inDriver;
  return S_OK;
}

static ULONG STDMETHODCALLTYPE AF_AddRef(void *inDriver) {
  if (!inDriver)
    return 0;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  return atomic_fetch_add_explicit(&self->refCount, 1U, memory_order_relaxed) +
         1U;
}

static ULONG STDMETHODCALLTYPE AF_Release(void *inDriver) {
  if (!inDriver)
    return 0;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  ULONG prev =
      atomic_fetch_sub_explicit(&self->refCount, 1U, memory_order_acq_rel);
  if (prev == 1U) {
    pthread_mutex_lock(&self->stateLock);
    for (size_t i = 0; i < self->clientCount; i++) {
      if (self->clients[i].bundleID) {
        CFRelease(self->clients[i].bundleID);
        self->clients[i].bundleID = NULL;
      }
    }
    self->clientCount = 0;
    pthread_mutex_unlock(&self->stateLock);
    pthread_mutex_destroy(&self->stateLock);
    free(self);
    return 0;
  }
  return prev - 1U;
}

// ============================================================================
// Basic Operations & Client Lifecycle
// ============================================================================

static OSStatus STDMETHODCALLTYPE
AF_Initialize(AudioServerPlugInDriverRef inDriver,
              AudioServerPlugInHostRef inHost) {
  if (!inDriver || !inHost)
    return kAudioHardwareIllegalOperationError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  pthread_mutex_lock(&self->stateLock);
  self->host = inHost;
  if (!self->initialized) {
    uint64_t now = driver_now_ticks(self);
    atomic_store_explicit(&self->originHostTicks, now, memory_order_release);
    atomic_store_explicit(&self->originSample, 0LL, memory_order_release);
    atomic_store_explicit(&self->clockSeed, 1ULL, memory_order_release);
    self->initialized = true;
  }
  pthread_mutex_unlock(&self->stateLock);
  return noErr;
}

static OSStatus STDMETHODCALLTYPE
AF_CreateDevice(AudioServerPlugInDriverRef inDriver,
                CFDictionaryRef inDescription,
                const AudioServerPlugInClientInfo *inClientInfo,
                AudioObjectID *outDeviceObjectID) {
  (void)inDriver;
  (void)inDescription;
  (void)inClientInfo;
  (void)outDeviceObjectID;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE
AF_DestroyDevice(AudioServerPlugInDriverRef inDriver,
                 AudioObjectID inDeviceObjectID) {
  (void)inDriver;
  (void)inDeviceObjectID;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE
AF_AddDeviceClient(AudioServerPlugInDriverRef inDriver,
                   AudioObjectID inDeviceObjectID,
                   const AudioServerPlugInClientInfo *inClientInfo) {
  if (!inDriver || !inClientInfo || inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  pthread_mutex_lock(&self->stateLock);
  for (size_t i = 0; i < self->clientCount; i++) {
    if (self->clients[i].clientID == inClientInfo->mClientID) {
      pthread_mutex_unlock(&self->stateLock);
      return noErr;
    }
  }
  if (self->clientCount >= AF_MAX_CLIENTS) {
    pthread_mutex_unlock(&self->stateLock);
    return kAudioHardwareIllegalOperationError;
  }
  AFClientRecord *rec = &self->clients[self->clientCount++];
  rec->clientID = inClientInfo->mClientID;
  rec->pid = inClientInfo->mProcessID;
  rec->bundleID =
      inClientInfo->mBundleID ? CFRetain(inClientInfo->mBundleID) : NULL;
  rec->ioRunning = false;
  pthread_mutex_unlock(&self->stateLock);
  return noErr;
}

static OSStatus STDMETHODCALLTYPE
AF_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver,
                      AudioObjectID inDeviceObjectID,
                      const AudioServerPlugInClientInfo *inClientInfo) {
  if (!inDriver || !inClientInfo || inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  pthread_mutex_lock(&self->stateLock);
  for (size_t i = 0; i < self->clientCount; i++) {
    if (self->clients[i].clientID == inClientInfo->mClientID) {
      if (self->clients[i].ioRunning && self->ioRunningCount > 0) {
        self->ioRunningCount--;
        atomic_store_explicit(&self->isRunningIO,
                              self->ioRunningCount > 0 ? 1U : 0U,
                              memory_order_release);
      }
      if (self->clients[i].bundleID) {
        CFRelease(self->clients[i].bundleID);
      }
      self->clients[i] = self->clients[self->clientCount - 1U];
      self->clientCount--;
      pthread_mutex_unlock(&self->stateLock);
      return noErr;
    }
  }
  pthread_mutex_unlock(&self->stateLock);
  return kAudioHardwareIllegalOperationError;
}

static OSStatus STDMETHODCALLTYPE AF_PerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction, void *inChangeInfo) {
  if (!inDriver || inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;

  if (inChangeAction == AF_CONFIG_CHANGE_SAMPLE_RATE && inChangeInfo) {
    AFSampleRateChangeBox *box = (AFSampleRateChangeBox *)inChangeInfo;
    Float64 newRate = box->newSampleRate;
    free(box);
    if (!is_supported_rate(newRate))
      return kAudioDeviceUnsupportedFormatError;

    pthread_mutex_lock(&self->stateLock);
    uint64_t now = driver_now_ticks(self);
    atomic_store_explicit(&self->sampleRateBits, double_to_bits(newRate),
                          memory_order_release);
    atomic_store_explicit(&self->originHostTicks, now, memory_order_release);
    atomic_store_explicit(&self->originSample, 0LL, memory_order_release);
    atomic_fetch_add_explicit(&self->clockSeed, 1ULL, memory_order_acq_rel);
    AudioServerPlugInHostRef host = self->host;
    pthread_mutex_unlock(&self->stateLock);

    if (host && host->PropertiesChanged) {
      AudioObjectPropertyAddress changed[2] = {
          {kAudioDevicePropertyNominalSampleRate,
           kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
          {kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal,
           kAudioObjectPropertyElementMain},
      };
      host->PropertiesChanged(host, kAFObjectDevice, 1, &changed[0]);
      host->PropertiesChanged(host, kAFObjectStreamInput, 1, &changed[1]);
      host->PropertiesChanged(host, kAFObjectStreamOutput, 1, &changed[1]);
    }
    return noErr;
  }
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE AF_AbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction, void *inChangeInfo) {
  (void)inDriver;
  if (inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  if (inChangeAction == AF_CONFIG_CHANGE_SAMPLE_RATE && inChangeInfo) {
    free(inChangeInfo);
  }
  return noErr;
}

// ============================================================================
// Property Operations
// ============================================================================

static bool has_plugin_property(const AudioObjectPropertyAddress *addr) {
  switch (addr->mSelector) {
  case kAudioObjectPropertyBaseClass:
  case kAudioObjectPropertyClass:
  case kAudioObjectPropertyOwner:
  case kAudioObjectPropertyManufacturer:
  case kAudioObjectPropertyOwnedObjects:
  case kAudioPlugInPropertyDeviceList:
  case kAudioPlugInPropertyTranslateUIDToDevice:
  case kAudioPlugInPropertyResourceBundle:
    return true;
  default:
    return false;
  }
}

static bool has_device_property(const AudioObjectPropertyAddress *addr) {
  switch (addr->mSelector) {
  case kAudioObjectPropertyBaseClass:
  case kAudioObjectPropertyClass:
  case kAudioObjectPropertyOwner:
  case kAudioObjectPropertyName:
  case kAudioObjectPropertyManufacturer:
  case kAudioObjectPropertyOwnedObjects:
  case kAudioDevicePropertyDeviceUID:
  case kAudioDevicePropertyModelUID:
  case kAudioDevicePropertyTransportType:
  case kAudioDevicePropertyRelatedDevices:
  case kAudioDevicePropertyClockDomain:
  case kAudioDevicePropertyDeviceIsAlive:
  case kAudioDevicePropertyDeviceIsRunning:
  case kAudioDevicePropertyDeviceCanBeDefaultDevice:
  case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
  case kAudioDevicePropertyLatency:
  case kAudioDevicePropertyStreams:
  case kAudioObjectPropertyControlList:
  case kAudioDevicePropertySafetyOffset:
  case kAudioDevicePropertyNominalSampleRate:
  case kAudioDevicePropertyAvailableNominalSampleRates:
  case AF_PROP_BUFFER_FRAME_SIZE_RANGE:
  case kAudioDevicePropertyIsHidden:
  case kAudioDevicePropertyZeroTimeStampPeriod:
  case kAudioDevicePropertyClockAlgorithm:
  case kAudioDevicePropertyClockIsStable:
    return true;
  default:
    return false;
  }
}

static bool has_stream_property(const AudioObjectPropertyAddress *addr) {
  switch (addr->mSelector) {
  case kAudioObjectPropertyBaseClass:
  case kAudioObjectPropertyClass:
  case kAudioObjectPropertyOwner:
  case kAudioStreamPropertyIsActive:
  case kAudioStreamPropertyDirection:
  case kAudioStreamPropertyTerminalType:
  case kAudioStreamPropertyStartingChannel:
  case kAudioStreamPropertyLatency:
  case kAudioStreamPropertyVirtualFormat:
  case kAudioStreamPropertyPhysicalFormat:
  case kAudioStreamPropertyAvailableVirtualFormats:
  case kAudioStreamPropertyAvailablePhysicalFormats:
    return true;
  default:
    return false;
  }
}

static Boolean STDMETHODCALLTYPE AF_HasProperty(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress) {
  (void)inDriver;
  (void)inClientProcessID;
  if (!inAddress)
    return false;
  switch (inObjectID) {
  case kAFObjectPlugIn:
    return has_plugin_property(inAddress);
  case kAFObjectDevice:
    return has_device_property(inAddress);
  case kAFObjectStreamInput:
  case kAFObjectStreamOutput:
    return has_stream_property(inAddress);
  default:
    return false;
  }
}

static OSStatus STDMETHODCALLTYPE AF_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    Boolean *outIsSettable) {
  if (!inDriver || !inAddress || !outIsSettable)
    return kAudioHardwareIllegalOperationError;
  if (!AF_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress))
    return kAudioHardwareUnknownPropertyError;
  *outIsSettable =
      (inObjectID == kAFObjectDevice &&
       inAddress->mSelector == kAudioDevicePropertyNominalSampleRate);
  return noErr;
}

static OSStatus STDMETHODCALLTYPE AF_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData,
    UInt32 *outDataSize) {
  (void)inQualifierDataSize;
  (void)inQualifierData;
  if (!inDriver || !inAddress || !outDataSize)
    return kAudioHardwareIllegalOperationError;
  if (!AF_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress))
    return kAudioHardwareUnknownPropertyError;

  if (inObjectID == kAFObjectPlugIn) {
    switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
      *outDataSize = sizeof(AudioClassID);
      return noErr;
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList:
    case kAudioPlugInPropertyTranslateUIDToDevice:
      *outDataSize = sizeof(AudioObjectID);
      return noErr;
    case kAudioObjectPropertyManufacturer:
    case kAudioPlugInPropertyResourceBundle:
      *outDataSize = sizeof(CFStringRef);
      return noErr;
    default:
      return kAudioHardwareUnknownPropertyError;
    }
  }

  if (inObjectID == kAFObjectDevice) {
    switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
      *outDataSize = sizeof(AudioClassID);
      return noErr;
    case kAudioObjectPropertyOwner:
    case kAudioDevicePropertyRelatedDevices:
      *outDataSize = sizeof(AudioObjectID);
      return noErr;
    case kAudioObjectPropertyOwnedObjects:
      *outDataSize = 2U * sizeof(AudioObjectID);
      return noErr;
    case kAudioDevicePropertyStreams:
      if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
          inAddress->mScope == kAudioObjectPropertyScopeOutput)
        *outDataSize = sizeof(AudioObjectID);
      else
        *outDataSize = 2U * sizeof(AudioObjectID);
      return noErr;
    case kAudioObjectPropertyControlList:
      *outDataSize = 0;
      return noErr;
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
      *outDataSize = sizeof(CFStringRef);
      return noErr;
    case kAudioDevicePropertyNominalSampleRate:
      *outDataSize = sizeof(Float64);
      return noErr;
    case kAudioDevicePropertyAvailableNominalSampleRates:
      *outDataSize = (UInt32)(kSupportedRateCount * sizeof(AudioValueRange));
      return noErr;
    case AF_PROP_BUFFER_FRAME_SIZE_RANGE:
      *outDataSize = sizeof(AudioValueRange);
      return noErr;
    default:
      *outDataSize = sizeof(UInt32);
      return noErr;
    }
  }

  // Streams (input / output)
  switch (inAddress->mSelector) {
  case kAudioObjectPropertyBaseClass:
  case kAudioObjectPropertyClass:
    *outDataSize = sizeof(AudioClassID);
    return noErr;
  case kAudioObjectPropertyOwner:
    *outDataSize = sizeof(AudioObjectID);
    return noErr;
  case kAudioStreamPropertyVirtualFormat:
  case kAudioStreamPropertyPhysicalFormat:
    *outDataSize = sizeof(AudioStreamBasicDescription);
    return noErr;
  case kAudioStreamPropertyAvailableVirtualFormats:
  case kAudioStreamPropertyAvailablePhysicalFormats:
    *outDataSize = (UInt32)(kSupportedRateCount * sizeof(AudioStreamRangedDescription));
    return noErr;
  default:
    *outDataSize = sizeof(UInt32);
    return noErr;
  }
}

static OSStatus STDMETHODCALLTYPE AF_GetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
    UInt32 *outDataSize, void *outData) {
  if (!inDriver || !inAddress || !outDataSize || !outData)
    return kAudioHardwareIllegalOperationError;
  UInt32 needed = 0;
  OSStatus err = AF_GetPropertyDataSize(inDriver, inObjectID, inClientProcessID,
                                        inAddress, inQualifierDataSize,
                                        inQualifierData, &needed);
  if (err != noErr)
    return err;
  if (inDataSize < needed)
    return kAudioHardwareBadPropertySizeError;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  Float64 rate = bits_to_double(
      atomic_load_explicit(&self->sampleRateBits, memory_order_acquire));
  UInt32 ch = atomic_load_explicit(&self->channels, memory_order_acquire);

  if (inObjectID == kAFObjectPlugIn) {
    switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
      *(AudioClassID *)outData = kAudioObjectClassID;
      break;
    case kAudioObjectPropertyClass:
      *(AudioClassID *)outData = kAudioPlugInClassID;
      break;
    case kAudioObjectPropertyOwner:
      *(AudioObjectID *)outData = kAudioObjectUnknown;
      break;
    case kAudioObjectPropertyManufacturer:
      *(CFStringRef *)outData = CFRetain(CFSTR("Audioflow"));
      break;
    case kAudioPlugInPropertyResourceBundle:
      *(CFStringRef *)outData = CFRetain(CFSTR(""));
      break;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList:
      *(AudioObjectID *)outData = kAFObjectDevice;
      break;
    case kAudioPlugInPropertyTranslateUIDToDevice: {
      AudioObjectID match = kAudioObjectUnknown;
      if (inQualifierDataSize == sizeof(CFStringRef) && inQualifierData) {
        CFStringRef uid = *(const CFStringRef *)inQualifierData;
        if (uid &&
            CFEqual(uid, CFSTR("io.github.jts-nyc.Audioflow.HAL.Device"))) {
          match = kAFObjectDevice;
        }
      }
      *(AudioObjectID *)outData = match;
      break;
    }
    default:
      return kAudioHardwareUnknownPropertyError;
    }
    *outDataSize = needed;
    return noErr;
  }

  if (inObjectID == kAFObjectDevice) {
    switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
      *(AudioClassID *)outData = kAudioObjectClassID;
      break;
    case kAudioObjectPropertyClass:
      *(AudioClassID *)outData = kAudioDeviceClassID;
      break;
    case kAudioObjectPropertyOwner:
      *(AudioObjectID *)outData = kAFObjectPlugIn;
      break;
    case kAudioObjectPropertyName:
      *(CFStringRef *)outData = CFRetain(CFSTR("Audioflow HAL Virtual"));
      break;
    case kAudioObjectPropertyManufacturer:
      *(CFStringRef *)outData = CFRetain(CFSTR("Audioflow"));
      break;
    case kAudioDevicePropertyDeviceUID:
      *(CFStringRef *)outData =
          CFRetain(CFSTR("io.github.jts-nyc.Audioflow.HAL.Device"));
      break;
    case kAudioDevicePropertyModelUID:
      *(CFStringRef *)outData =
          CFRetain(CFSTR("io.github.jts-nyc.Audioflow.HAL.Model"));
      break;
    case kAudioDevicePropertyTransportType:
      *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual;
      break;
    case kAudioDevicePropertyRelatedDevices:
      *(AudioObjectID *)outData = kAFObjectDevice;
      break;
    case kAudioDevicePropertyClockDomain:
      *(UInt32 *)outData = 0U;
      break;
    case kAudioDevicePropertyDeviceIsAlive:
      *(UInt32 *)outData = 1U;
      break;
    case kAudioDevicePropertyDeviceIsRunning:
      *(UInt32 *)outData =
          atomic_load_explicit(&self->isRunningIO, memory_order_acquire);
      break;
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyIsHidden:
      *(UInt32 *)outData = 0U;
      break;
    case kAudioDevicePropertyLatency:
      if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
        *(UInt32 *)outData = atomic_load_explicit(&self->outputLatencyFrames,
                                                  memory_order_acquire);
      } else {
        *(UInt32 *)outData = atomic_load_explicit(&self->inputLatencyFrames,
                                                  memory_order_acquire);
      }
      break;
    case kAudioDevicePropertySafetyOffset:
      *(UInt32 *)outData = atomic_load_explicit(&self->safetyOffsetFrames,
                                                memory_order_acquire);
      break;
    case kAudioObjectPropertyOwnedObjects: {
      AudioObjectID *ids = (AudioObjectID *)outData;
      ids[0] = kAFObjectStreamInput;
      ids[1] = kAFObjectStreamOutput;
      break;
    }
    case kAudioDevicePropertyStreams:
      if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
        *(AudioObjectID *)outData = kAFObjectStreamInput;
      } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
        *(AudioObjectID *)outData = kAFObjectStreamOutput;
      } else {
        AudioObjectID *ids = (AudioObjectID *)outData;
        ids[0] = kAFObjectStreamInput;
        ids[1] = kAFObjectStreamOutput;
      }
      break;
    case kAudioObjectPropertyControlList:
      break;
    case kAudioDevicePropertyNominalSampleRate:
      *(Float64 *)outData = rate;
      break;
    case kAudioDevicePropertyAvailableNominalSampleRates: {
      AudioValueRange *ranges = (AudioValueRange *)outData;
      for (size_t i = 0; i < kSupportedRateCount; i++) {
        ranges[i].mMinimum = kSupportedRates[i];
        ranges[i].mMaximum = kSupportedRates[i];
      }
      break;
    }
    case AF_PROP_BUFFER_FRAME_SIZE_RANGE: {
      AudioValueRange *range = (AudioValueRange *)outData;
      range->mMinimum = (Float64)AF_DRIVER_MIN_BUFFER_FRAMES;
      range->mMaximum = (Float64)AF_DRIVER_MAX_BUFFER_FRAMES;
      break;
    }
    case kAudioDevicePropertyZeroTimeStampPeriod:
      *(UInt32 *)outData = AF_DRIVER_ZERO_TIMESTAMP_PERIOD;
      break;
    case kAudioDevicePropertyClockAlgorithm:
      *(UInt32 *)outData = kAudioDeviceClockAlgorithmRaw;
      break;
    case kAudioDevicePropertyClockIsStable:
      *(UInt32 *)outData = 1U;
      break;
    default:
      return kAudioHardwareUnknownPropertyError;
    }
    *outDataSize = needed;
    return noErr;
  }

  // Stream properties
  bool isInput = (inObjectID == kAFObjectStreamInput);
  switch (inAddress->mSelector) {
  case kAudioObjectPropertyBaseClass:
    *(AudioClassID *)outData = kAudioObjectClassID;
    break;
  case kAudioObjectPropertyClass:
    *(AudioClassID *)outData = kAudioStreamClassID;
    break;
  case kAudioObjectPropertyOwner:
    *(AudioObjectID *)outData = kAFObjectDevice;
    break;
  case kAudioStreamPropertyIsActive:
    *(UInt32 *)outData = 1U;
    break;
  case kAudioStreamPropertyDirection:
    *(UInt32 *)outData = isInput ? 1U : 0U; // 1 = input, 0 = output
    break;
  case kAudioStreamPropertyTerminalType:
    *(UInt32 *)outData =
        isInput ? kAudioStreamTerminalTypeMicrophone
                : kAudioStreamTerminalTypeSpeaker;
    break;
  case kAudioStreamPropertyStartingChannel:
    *(UInt32 *)outData = 1U;
    break;
  case kAudioStreamPropertyLatency:
    *(UInt32 *)outData = 0U;
    break;
  case kAudioStreamPropertyVirtualFormat:
  case kAudioStreamPropertyPhysicalFormat:
    *(AudioStreamBasicDescription *)outData = make_stream_asbd(rate, ch);
    break;
  case kAudioStreamPropertyAvailableVirtualFormats:
  case kAudioStreamPropertyAvailablePhysicalFormats: {
    AudioStreamRangedDescription *desc =
        (AudioStreamRangedDescription *)outData;
    for (size_t i = 0; i < kSupportedRateCount; i++) {
      desc[i].mFormat = make_stream_asbd(kSupportedRates[i], ch);
      desc[i].mSampleRateRange.mMinimum = kSupportedRates[i];
      desc[i].mSampleRateRange.mMaximum = kSupportedRates[i];
    }
    break;
  }
  default:
    return kAudioHardwareUnknownPropertyError;
  }
  *outDataSize = needed;
  return noErr;
}

static OSStatus STDMETHODCALLTYPE AF_SetPropertyData(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
    const void *inData) {
  (void)inClientProcessID;
  (void)inQualifierDataSize;
  (void)inQualifierData;
  if (!inDriver || !inAddress || !inData)
    return kAudioHardwareIllegalOperationError;
  if (inObjectID != kAFObjectDevice ||
      inAddress->mSelector != kAudioDevicePropertyNominalSampleRate)
    return kAudioHardwareUnsupportedOperationError;
  if (inDataSize != sizeof(Float64))
    return kAudioHardwareBadPropertySizeError;

  Float64 requested = *(const Float64 *)inData;
  if (!is_supported_rate(requested))
    return kAudioDeviceUnsupportedFormatError;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  Float64 current = bits_to_double(
      atomic_load_explicit(&self->sampleRateBits, memory_order_acquire));
  if (fabs(requested - current) < 0.5)
    return noErr;

  pthread_mutex_lock(&self->stateLock);
  AudioServerPlugInHostRef host = self->host;
  pthread_mutex_unlock(&self->stateLock);
  if (!host || !host->RequestDeviceConfigurationChange)
    return kAudioHardwareIllegalOperationError;

  AFSampleRateChangeBox *box =
      (AFSampleRateChangeBox *)calloc(1, sizeof(AFSampleRateChangeBox));
  if (!box)
    return kAudioHardwareUnspecifiedError;
  box->newSampleRate = requested;

  OSStatus err = host->RequestDeviceConfigurationChange(
      host, kAFObjectDevice, AF_CONFIG_CHANGE_SAMPLE_RATE, box);
  if (err != noErr) {
    free(box);
  }
  return err;
}

// ============================================================================
// IO Operations (Realtime-safe: zero locks, zero allocations, zero ObjC/CF)
// ============================================================================

static OSStatus STDMETHODCALLTYPE AF_StartIO(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt32 inClientID) {
  if (!inDriver || inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  pthread_mutex_lock(&self->stateLock);
  for (size_t i = 0; i < self->clientCount; i++) {
    if (self->clients[i].clientID == inClientID) {
      if (!self->clients[i].ioRunning) {
        self->clients[i].ioRunning = true;
        self->ioRunningCount++;
        // Preserve persistent epoch & clockSeed across ordinary start/stop so
        // reopening a client produces zero random sample-offset jump.
        atomic_store_explicit(&self->isRunningIO, 1U, memory_order_release);
      }
      pthread_mutex_unlock(&self->stateLock);
      return noErr;
    }
  }
  pthread_mutex_unlock(&self->stateLock);
  return kAudioHardwareIllegalOperationError;
}

static OSStatus STDMETHODCALLTYPE AF_StopIO(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID) {
  if (!inDriver || inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;
  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  pthread_mutex_lock(&self->stateLock);
  for (size_t i = 0; i < self->clientCount; i++) {
    if (self->clients[i].clientID == inClientID) {
      if (!self->clients[i].ioRunning) {
        pthread_mutex_unlock(&self->stateLock);
        return kAudioHardwareIllegalOperationError;
      }
      self->clients[i].ioRunning = false;
      if (self->ioRunningCount > 0)
        self->ioRunningCount--;
      atomic_store_explicit(&self->isRunningIO,
                            self->ioRunningCount > 0 ? 1U : 0U,
                            memory_order_release);
      pthread_mutex_unlock(&self->stateLock);
      return noErr;
    }
  }
  pthread_mutex_unlock(&self->stateLock);
  return kAudioHardwareIllegalOperationError;
}

static OSStatus STDMETHODCALLTYPE AF_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime,
    UInt64 *outSeed) {
  (void)inClientID;
  if (!inDriver || !outSampleTime || !outHostTime || !outSeed)
    return kAudioHardwareIllegalOperationError;
  if (inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  uint64_t seed = atomic_load_explicit(&self->clockSeed, memory_order_acquire);
  uint64_t originTicks =
      atomic_load_explicit(&self->originHostTicks, memory_order_acquire);
  int64_t originSample =
      atomic_load_explicit(&self->originSample, memory_order_acquire);
  double rate = bits_to_double(
      atomic_load_explicit(&self->sampleRateBits, memory_order_acquire));
  uint64_t numer =
      atomic_load_explicit(&self->timebaseNumer, memory_order_acquire);
  uint64_t denom =
      atomic_load_explicit(&self->timebaseDenom, memory_order_acquire);
  if (numer == 0 || denom == 0 || rate <= 0.0)
    return kAudioHardwareNotRunningError;

  uint64_t now = driver_now_ticks(self);
  uint64_t elapsedTicks = now >= originTicks ? (now - originTicks) : 0ULL;

  // Rational integer arithmetic from absolute anchor to avoid floating drift.
  // elapsedSamples = floor(elapsedTicks * numer * rate / (denom * 1e9))
  unsigned __int128 rateInt = (unsigned __int128)llround(rate);
  unsigned __int128 elapsedNs =
      ((unsigned __int128)elapsedTicks * (unsigned __int128)numer) /
      (unsigned __int128)denom;
  unsigned __int128 elapsedSamples =
      (elapsedNs * rateInt) / (unsigned __int128)1000000000ULL;

  unsigned __int128 period = (unsigned __int128)AF_DRIVER_ZERO_TIMESTAMP_PERIOD;
  unsigned __int128 cycles = elapsedSamples / period;
  unsigned __int128 ztsSamples = cycles * period;

  // Exact host tick for ztsSamples from originTicks:
  // ticks = floor(ztsSamples * 1e9 * denom / (rateInt * numer))
  unsigned __int128 ztsTicks =
      (ztsSamples * (unsigned __int128)1000000000ULL *
       (unsigned __int128)denom) /
      (rateInt * (unsigned __int128)numer);

  *outSampleTime = (Float64)((int64_t)ztsSamples + originSample);
  *outHostTime = originTicks + (uint64_t)ztsTicks;
  *outSeed = seed;
  return noErr;
}

static OSStatus STDMETHODCALLTYPE AF_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo,
    Boolean *outWillDoInPlace) {
  (void)inDriver;
  (void)inClientID;
  if (!outWillDo || !outWillDoInPlace)
    return kAudioHardwareIllegalOperationError;
  if (inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;

  switch (inOperationID) {
  case kAudioServerPlugInIOOperationReadInput:
  case kAudioServerPlugInIOOperationWriteMix:
    *outWillDo = true;
    *outWillDoInPlace = true;
    break;
  default:
    *outWillDo = false;
    *outWillDoInPlace = true;
    break;
  }
  return noErr;
}

static OSStatus STDMETHODCALLTYPE AF_BeginIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
  (void)inDriver;
  (void)inClientID;
  (void)inOperationID;
  (void)inIOBufferFrameSize;
  (void)inIOCycleInfo;
  return inDeviceObjectID == kAFObjectDevice ? noErr
                                             : kAudioHardwareBadObjectError;
}

static OSStatus STDMETHODCALLTYPE AF_DoIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer,
    void *ioSecondaryBuffer) {
  (void)inClientID;
  (void)ioSecondaryBuffer;
  if (!inDriver || !inIOCycleInfo || !ioMainBuffer)
    return kAudioHardwareIllegalOperationError;
  if (inDeviceObjectID != kAFObjectDevice)
    return kAudioHardwareBadObjectError;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  uint32_t ch = atomic_load_explicit(&self->channels, memory_order_acquire);

  if (inOperationID == kAudioServerPlugInIOOperationReadInput &&
      inStreamObjectID == kAFObjectStreamInput) {
    AFTransportHeader *inHdr = (AFTransportHeader *)atomic_load_explicit(
        &self->inputTransportPtr, memory_order_acquire);
    int64_t sampleStart = (int64_t)llround(inIOCycleInfo->mInputTime.mSampleTime);
    if (!inHdr || inHdr->channels != ch) {
      memset(ioMainBuffer, 0,
             (size_t)inIOBufferFrameSize * ch * sizeof(float));
      return noErr;
    }
    af_transport_read(inHdr, sampleStart, inIOBufferFrameSize, 0ULL, false,
                      (float *)ioMainBuffer, NULL);
    return noErr;
  }

  if (inOperationID == kAudioServerPlugInIOOperationWriteMix &&
      inStreamObjectID == kAFObjectStreamOutput) {
    AFTransportHeader *outHdr = (AFTransportHeader *)atomic_load_explicit(
        &self->outputTransportPtr, memory_order_acquire);
    if (outHdr && outHdr->channels == ch) {
      int64_t sampleStart =
          (int64_t)llround(inIOCycleInfo->mOutputTime.mSampleTime);
      af_transport_write(outHdr, sampleStart,
                         inIOCycleInfo->mOutputTime.mHostTime,
                         (const float *)ioMainBuffer, inIOBufferFrameSize);
    }
    return noErr;
  }

  return noErr;
}

static OSStatus STDMETHODCALLTYPE AF_EndIOOperation(
    AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
  (void)inDriver;
  (void)inClientID;
  (void)inOperationID;
  (void)inIOBufferFrameSize;
  (void)inIOCycleInfo;
  return inDeviceObjectID == kAFObjectDevice ? noErr
                                             : kAudioHardwareBadObjectError;
}

static const AudioServerPlugInDriverInterface gAFDriverVTable = {
    ._reserved = NULL,
    .QueryInterface = AF_QueryInterface,
    .AddRef = AF_AddRef,
    .Release = AF_Release,
    .Initialize = AF_Initialize,
    .CreateDevice = AF_CreateDevice,
    .DestroyDevice = AF_DestroyDevice,
    .AddDeviceClient = AF_AddDeviceClient,
    .RemoveDeviceClient = AF_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = AF_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange = AF_AbortDeviceConfigurationChange,
    .HasProperty = AF_HasProperty,
    .IsPropertySettable = AF_IsPropertySettable,
    .GetPropertyDataSize = AF_GetPropertyDataSize,
    .GetPropertyData = AF_GetPropertyData,
    .SetPropertyData = AF_SetPropertyData,
    .StartIO = AF_StartIO,
    .StopIO = AF_StopIO,
    .GetZeroTimeStamp = AF_GetZeroTimeStamp,
    .WillDoIOOperation = AF_WillDoIOOperation,
    .BeginIOOperation = AF_BeginIOOperation,
    .DoIOOperation = AF_DoIOOperation,
    .EndIOOperation = AF_EndIOOperation,
};

void *AudioflowDriverCreate(CFAllocatorRef allocator,
                            CFUUIDRef requestedTypeUUID) {
  (void)allocator;
  if (!requestedTypeUUID ||
      !CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) {
    return NULL;
  }
  AFDriverInstance *self =
      (AFDriverInstance *)calloc(1, sizeof(AFDriverInstance));
  if (!self)
    return NULL;

  self->vtbl = &gAFDriverVTable;
  atomic_init(&self->refCount, 1U);
  pthread_mutex_init(&self->stateLock, NULL);

  mach_timebase_info_data_t tb = {1, 1};
  mach_timebase_info(&tb);

  atomic_init(&self->sampleRateBits, double_to_bits(48000.0));
  atomic_init(&self->originHostTicks, mach_absolute_time());
  atomic_init(&self->originSample, 0LL);
  atomic_init(&self->clockSeed, 1ULL);
  atomic_init(&self->channels, AF_DRIVER_DEFAULT_CHANNELS);
  atomic_init(&self->inputLatencyFrames, 0U);
  atomic_init(&self->outputLatencyFrames, 0U);
  atomic_init(&self->safetyOffsetFrames, AF_DRIVER_SAFETY_OFFSET);
  atomic_init(&self->isRunningIO, 0U);

  atomic_init(&self->clockFnPtr, (uintptr_t)default_now_ticks);
  atomic_init(&self->clockCtxPtr, (uintptr_t)NULL);
  atomic_init(&self->timebaseNumer, tb.numer);
  atomic_init(&self->timebaseDenom, tb.denom);
  atomic_init(&self->inputTransportPtr, (uintptr_t)NULL);
  atomic_init(&self->outputTransportPtr, (uintptr_t)NULL);

  return (void *)self;
}

void af_driver_attach_transports(AudioServerPlugInDriverRef driver,
                                 AFTransportHeader *inputTransport,
                                 AFTransportHeader *outputTransport) {
  if (!driver)
    return;
  AFDriverInstance *self = (AFDriverInstance *)driver;
  atomic_store_explicit(&self->inputTransportPtr, (uintptr_t)inputTransport,
                        memory_order_release);
  atomic_store_explicit(&self->outputTransportPtr, (uintptr_t)outputTransport,
                        memory_order_release);
}

void af_driver_set_clock_provider(AudioServerPlugInDriverRef driver,
                                  AFDriverNowTicksFn nowFn, uint32_t numer,
                                  uint32_t denom, void *ctx) {
  if (!driver || numer == 0 || denom == 0)
    return;
  AFDriverInstance *self = (AFDriverInstance *)driver;
  atomic_store_explicit(&self->clockFnPtr,
                        (uintptr_t)(nowFn ? nowFn : default_now_ticks),
                        memory_order_release);
  atomic_store_explicit(&self->clockCtxPtr, (uintptr_t)ctx,
                        memory_order_release);
  atomic_store_explicit(&self->timebaseNumer, numer, memory_order_release);
  atomic_store_explicit(&self->timebaseDenom, denom, memory_order_release);
  uint64_t now = driver_now_ticks(self);
  atomic_store_explicit(&self->originHostTicks, now, memory_order_release);
  atomic_store_explicit(&self->originSample, 0LL, memory_order_release);
}

void af_driver_set_reported_latency(AudioServerPlugInDriverRef driver,
                                    uint32_t inputLatencyFrames,
                                    uint32_t outputLatencyFrames) {
  if (!driver)
    return;
  AFDriverInstance *self = (AFDriverInstance *)driver;
  atomic_store_explicit(&self->inputLatencyFrames, inputLatencyFrames,
                        memory_order_release);
  atomic_store_explicit(&self->outputLatencyFrames, outputLatencyFrames,
                        memory_order_release);
}
