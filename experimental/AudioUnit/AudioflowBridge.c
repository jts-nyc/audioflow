#include "BridgeInternal.h"

static _Atomic uint32_t gNextEndpointID = 1U;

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
// Lifecycle & Reset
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
    if (pthread_create(&au->fbThread, NULL, af_bridge_feedback_worker_thread,
                       au) == 0) {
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
  af_bridge_release_all_owned_slots(au);
  free_buffers(au);
  au->initialized = false;
  return noErr;
}

static OSStatus AU_Reset(void *self, AudioUnitScope inScope,
                         AudioUnitElement inElement) {
  (void)inScope;
  (void)inElement;
  AFBridgeAU *au = (AFBridgeAU *)self;
  atomic_fetch_add_explicit(&au->configEpoch, 1ULL, memory_order_acq_rel);
  atomic_fetch_add_explicit(&au->renderResetEpoch, 1ULL, memory_order_acq_rel);
  af_bridge_trigger_reset_latch(au);
  for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
    af_bridge_slot_bump_generation_if_owned(af_bridge_pool_slot(s),
                                            au->endpointID);
  }
  return noErr;
}

// ============================================================================
// Parameters (Strictly lock-free, allocation-free, callback-free)
// ============================================================================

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
    *outValue = af_bridge_au_is_latched(au) ? 1.0f : 0.0f;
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
          af_bridge_slot_retire_owner(af_bridge_pool_slot(s), au->endpointID);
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
      af_bridge_slot_retire_owner(af_bridge_pool_slot(prev), au->endpointID);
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
      af_bridge_trigger_reset_latch(au);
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

// ============================================================================
// Realtime Render Callback
// ============================================================================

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

  // Snapshot configEpoch AND fbResetEpoch BEFORE pulling upstream audio.
  uint64_t myEpoch =
      atomic_load_explicit(&au->configEpoch, memory_order_acquire);
  uint64_t myFbEpoch =
      atomic_load_explicit(&au->fbResetEpoch, memory_order_acquire);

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

  AudioUnitRenderActionFlags preFlags = kAudioUnitRenderAction_PreRender;
  for (size_t i = 0; i < au->notifyCount; i++) {
    au->notifies[i].proc(au->notifies[i].userData, &preFlags, inTimeStamp,
                         inOutputBusNumber, inNumberFrames, ioData);
  }

  for (UInt32 c = 0; c < ch; c++) {
    if (!ioData->mBuffers[c].mData) {
      ioData->mBuffers[c].mData = au->pullStorage[c];
      ioData->mBuffers[c].mNumberChannels = 1U;
    }
    ioData->mBuffers[c].mDataByteSize = reqBytes;
  }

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
  bool latched = af_bridge_au_is_latched(au);

  if (au->renderOwnedSendSlot >= 0 &&
      (bypass || mode != kAFBridgeMode_Send ||
       au->renderOwnedSendSlot != slotIdx)) {
    af_bridge_slot_release_quiescent(
        af_bridge_pool_slot(au->renderOwnedSendSlot), au->endpointID);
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
    AFBridgeSlot *slot = af_bridge_pool_slot(slotIdx);
    uint64_t pinnedGen = 0ULL;
    if (slot && slot->hdr && au->interleavedScratch &&
        af_bridge_slot_begin_write(slot, au->endpointID, group,
                                   &au->configEpoch, myEpoch, &pinnedGen)) {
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
      af_bridge_slot_end_write(slot, au->endpointID);
    }
    au->sampleCursor += inNumberFrames;
  } else if (!bypass && mode == kAFBridgeMode_Receive) {
    AFBridgeSlot *slot = af_bridge_pool_slot(slotIdx);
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
    return (AudioComponentMethod)af_bridge_au_get_property_info;
  case kAudioUnitGetPropertySelect:
    return (AudioComponentMethod)af_bridge_au_get_property;
  case kAudioUnitSetPropertySelect:
    return (AudioComponentMethod)af_bridge_au_set_property;
  case kAudioUnitAddPropertyListenerSelect:
    return (AudioComponentMethod)af_bridge_au_add_property_listener;
  case kAudioUnitRemovePropertyListenerSelect:
    return (AudioComponentMethod)af_bridge_au_remove_property_listener;
  case kAudioUnitRemovePropertyListenerWithUserDataSelect:
    return (AudioComponentMethod)
        af_bridge_au_remove_property_listener_with_user_data;
  case kAudioUnitAddRenderNotifySelect:
    return (AudioComponentMethod)af_bridge_au_add_render_notify;
  case kAudioUnitRemoveRenderNotifySelect:
    return (AudioComponentMethod)af_bridge_au_remove_render_notify;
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
  af_bridge_pool_ensure_init();
  AFBridgeAU *au = (AFBridgeAU *)self;
  au->instance = inInstance;
  return noErr;
}

static OSStatus AFBridge_Close(void *self) {
  AFBridgeAU *au = (AFBridgeAU *)self;
  if (au->initialized) {
    AU_Uninitialize(au);
  }
  af_bridge_release_all_owned_slots(au);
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
  af_bridge_pool_ensure_init();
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
  au->inFormat = af_bridge_default_stereo_asbd(48000.0);
  au->outFormat = af_bridge_default_stereo_asbd(48000.0);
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
