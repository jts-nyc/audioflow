#include "DriverInternal.h"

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

Boolean STDMETHODCALLTYPE AF_HasProperty(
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

OSStatus STDMETHODCALLTYPE AF_IsPropertySettable(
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

OSStatus STDMETHODCALLTYPE AF_GetPropertyDataSize(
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
      *outDataSize =
          (UInt32)(af_driver_supported_rate_count * sizeof(AudioValueRange));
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
    *outDataSize = (UInt32)(af_driver_supported_rate_count *
                            sizeof(AudioStreamRangedDescription));
    return noErr;
  default:
    *outDataSize = sizeof(UInt32);
    return noErr;
  }
}

OSStatus STDMETHODCALLTYPE AF_GetPropertyData(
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
  Float64 rate = af_bits_to_double(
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
      for (size_t i = 0; i < af_driver_supported_rate_count; i++) {
        ranges[i].mMinimum = af_driver_supported_rates[i];
        ranges[i].mMaximum = af_driver_supported_rates[i];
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
    *(AudioStreamBasicDescription *)outData =
        af_driver_make_stream_asbd(rate, ch);
    break;
  case kAudioStreamPropertyAvailableVirtualFormats:
  case kAudioStreamPropertyAvailablePhysicalFormats: {
    AudioStreamRangedDescription *desc =
        (AudioStreamRangedDescription *)outData;
    for (size_t i = 0; i < af_driver_supported_rate_count; i++) {
      desc[i].mFormat =
          af_driver_make_stream_asbd(af_driver_supported_rates[i], ch);
      desc[i].mSampleRateRange.mMinimum = af_driver_supported_rates[i];
      desc[i].mSampleRateRange.mMaximum = af_driver_supported_rates[i];
    }
    break;
  }
  default:
    return kAudioHardwareUnknownPropertyError;
  }
  *outDataSize = needed;
  return noErr;
}

OSStatus STDMETHODCALLTYPE AF_SetPropertyData(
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
  if (!af_driver_is_supported_rate(requested))
    return kAudioDeviceUnsupportedFormatError;

  AFDriverInstance *self = (AFDriverInstance *)inDriver;
  Float64 current = af_bits_to_double(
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
