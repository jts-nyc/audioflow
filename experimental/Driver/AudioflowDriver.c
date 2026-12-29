#include "DriverInternal.h"

const Float64 af_driver_supported_rates[] = {44100.0, 48000.0, 88200.0, 96000.0,
                                             192000.0};
const size_t af_driver_supported_rate_count =
    sizeof(af_driver_supported_rates) / sizeof(af_driver_supported_rates[0]);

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
    if (!af_driver_is_supported_rate(newRate))
      return kAudioDeviceUnsupportedFormatError;

    pthread_mutex_lock(&self->stateLock);
    uint64_t now = driver_now_ticks(self);
    atomic_store_explicit(&self->sampleRateBits, af_double_to_bits(newRate),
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
  double rate = af_bits_to_double(
      atomic_load_explicit(&self->sampleRateBits, memory_order_acquire));
  uint64_t numer =
      atomic_load_explicit(&self->timebaseNumer, memory_order_acquire);
  uint64_t denom =
      atomic_load_explicit(&self->timebaseDenom, memory_order_acquire);
  if (numer == 0 || denom == 0 || rate <= 0.0)
    return kAudioHardwareNotRunningError;

  uint64_t now = driver_now_ticks(self);
  uint64_t elapsedTicks = now >= originTicks ? (now - originTicks) : 0ULL;

  unsigned __int128 rateInt = (unsigned __int128)llround(rate);
  unsigned __int128 elapsedNs =
      ((unsigned __int128)elapsedTicks * (unsigned __int128)numer) /
      (unsigned __int128)denom;
  unsigned __int128 elapsedSamples =
      (elapsedNs * rateInt) / (unsigned __int128)1000000000ULL;

  unsigned __int128 period = (unsigned __int128)AF_DRIVER_ZERO_TIMESTAMP_PERIOD;
  unsigned __int128 cycles = elapsedSamples / period;
  unsigned __int128 ztsSamples = cycles * period;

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

  atomic_init(&self->sampleRateBits, af_double_to_bits(48000.0));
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
