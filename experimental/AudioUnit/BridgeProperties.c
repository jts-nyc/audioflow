#include "BridgeInternal.h"

AudioStreamBasicDescription af_bridge_default_stereo_asbd(Float64 rate) {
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

// Control-plane ONLY (never called from Render / SetParameter / ScheduleParameters).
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

OSStatus af_bridge_au_get_property_info(void *self, AudioUnitPropertyID inID,
                                        AudioUnitScope inScope,
                                        AudioUnitElement inElement,
                                        UInt32 *outDataSize,
                                        Boolean *outWritable) {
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

OSStatus af_bridge_au_get_property(void *self, AudioUnitPropertyID inID,
                                   AudioUnitScope inScope,
                                   AudioUnitElement inElement, void *outData,
                                   UInt32 *ioDataSize) {
  if (!ioDataSize)
    return kAudio_ParamError;
  AFBridgeAU *au = (AFBridgeAU *)self;
  UInt32 needed = 0;
  OSStatus err = af_bridge_au_get_property_info(self, inID, inScope, inElement,
                                                &needed, NULL);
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

OSStatus af_bridge_au_set_property(void *self, AudioUnitPropertyID inID,
                                   AudioUnitScope inScope,
                                   AudioUnitElement inElement,
                                   const void *inData, UInt32 inDataSize) {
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
    uint32_t prev =
        atomic_exchange_explicit(&au->bypass, bp, memory_order_acq_rel);
    if (bp == 1U && prev == 0U) {
      atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
      for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
        af_bridge_slot_retire_owner(af_bridge_pool_slot(s), au->endpointID);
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

OSStatus af_bridge_au_add_property_listener(
    void *self, AudioUnitPropertyID inID, AudioUnitPropertyListenerProc inProc,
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

OSStatus af_bridge_au_remove_property_listener(
    void *self, AudioUnitPropertyID inID,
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

OSStatus af_bridge_au_remove_property_listener_with_user_data(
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

OSStatus af_bridge_au_add_render_notify(void *self, AURenderCallback inProc,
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

OSStatus af_bridge_au_remove_render_notify(void *self, AURenderCallback inProc,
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
