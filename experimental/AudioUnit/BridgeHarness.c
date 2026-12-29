// Direct AudioComponent host harness for AudioflowBridge AUv2.
// Validates registration, Send -> Receive across 64/512/1024/4096-frame slices,
// caller buffer bounds & malformed buffer rejection, sender retirement & reset
// (zero stale replay), exact PDC active+bypass, live endpoint-group cycle guard,
// live off-render-thread feedback latch, and concurrent render + parameter
// automation stress under both ASan/UBSan and TSan.

#include "AudioflowBridge.h"

#include <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(cond, msg)                                                       \
  do {                                                                         \
    if (!(cond)) {                                                             \
      fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);          \
      exit(1);                                                                 \
    }                                                                          \
  } while (0)

typedef struct {
  int64_t sampleCursor;
  bool impulse;
  bool noise;
  uint32_t rng;
  float freq;
  double rate;
  const float *customBuf;
  uint32_t customLen;
} SourceState;

static OSStatus source_cb(void *inRefCon,
                          AudioUnitRenderActionFlags *ioActionFlags,
                          const AudioTimeStamp *inTimeStamp,
                          UInt32 inBusNumber, UInt32 inNumberFrames,
                          AudioBufferList *ioData) {
  (void)ioActionFlags;
  (void)inBusNumber;
  SourceState *st = (SourceState *)inRefCon;
  int64_t start = (inTimeStamp &&
                   (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid))
                      ? (int64_t)llround(inTimeStamp->mSampleTime)
                      : st->sampleCursor;
  for (UInt32 f = 0; f < inNumberFrames; f++) {
    float v = 0.0f;
    if (st->customBuf && st->customLen > 0) {
      int64_t idx = start + f;
      if (idx >= 0 && (uint64_t)idx < st->customLen)
        v = st->customBuf[idx];
    } else if (st->impulse) {
      v = (start + f == 10) ? 1.0f : 0.0f;
    } else if (st->noise) {
      st->rng = 1664525U * st->rng + 1013904223U;
      v = ((float)((double)st->rng / 4294967296.0) - 0.5f) * 0.4f;
    } else {
      v = 0.5f * sinf((float)(2.0 * M_PI * st->freq * (double)(start + f) / st->rate));
    }
    ((float *)ioData->mBuffers[0].mData)[f] = v;
    if (ioData->mNumberBuffers > 1)
      ((float *)ioData->mBuffers[1].mData)[f] = -v;
  }
  st->sampleCursor = start + inNumberFrames;
  return noErr;
}

static AudioUnit open_bridge(AudioComponent comp) {
  AudioUnit au = NULL;
  CHECK(AudioComponentInstanceNew(comp, &au) == noErr && au != NULL,
        "AudioComponentInstanceNew");
  return au;
}

typedef struct {
  AudioUnit sendAU;
  AudioUnit recvAU;
  _Atomic bool stop;
  _Atomic uint64_t renderErrors;
} ConcurrencyCtx;

typedef struct {
  pthread_mutex_t mu;
  pthread_cond_t cv;
  bool filled;
  bool release;
  float value;
  const float *customBuf;
  uint32_t customLen;
  AudioUnit sendAU;
  float *bufL;
  float *bufR;
  UInt32 frames;
  Float64 sampleTime;
  OSStatus err;
} BlockedPullCtx;

static OSStatus blocked_pull_cb(void *inRefCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber, UInt32 inNumberFrames,
                                AudioBufferList *ioData) {
  (void)ioActionFlags;
  (void)inBusNumber;
  BlockedPullCtx *ctx = (BlockedPullCtx *)inRefCon;
  int64_t start = (inTimeStamp &&
                   (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid))
                      ? (int64_t)llround(inTimeStamp->mSampleTime)
                      : 0LL;
  for (UInt32 f = 0; f < inNumberFrames; f++) {
    float v = ctx->value;
    if (ctx->customBuf && ctx->customLen > 0) {
      int64_t idx = start + (int64_t)f;
      v = (idx >= 0 && (uint64_t)idx < ctx->customLen) ? ctx->customBuf[idx] : 0.0f;
    }
    ((float *)ioData->mBuffers[0].mData)[f] = v;
    if (ioData->mNumberBuffers > 1)
      ((float *)ioData->mBuffers[1].mData)[f] = v;
  }
  pthread_mutex_lock(&ctx->mu);
  ctx->filled = true;
  pthread_cond_broadcast(&ctx->cv);
  while (!ctx->release) {
    pthread_cond_wait(&ctx->cv, &ctx->mu);
  }
  pthread_mutex_unlock(&ctx->mu);
  return noErr;
}

static void *blocked_send_render_thread(void *arg) {
  BlockedPullCtx *ctx = (BlockedPullCtx *)arg;
  struct {
    UInt32 mNumberBuffers;
    AudioBuffer mBuffers[2];
  } abl;
  abl.mNumberBuffers = 2;
  abl.mBuffers[0] = (AudioBuffer){1, ctx->frames * sizeof(float), ctx->bufL};
  abl.mBuffers[1] = (AudioBuffer){1, ctx->frames * sizeof(float), ctx->bufR};
  AudioTimeStamp ts;
  memset(&ts, 0, sizeof(ts));
  ts.mFlags = kAudioTimeStampSampleTimeValid;
  ts.mSampleTime = ctx->sampleTime;
  AudioUnitRenderActionFlags flags = 0;
  ctx->err = AudioUnitRender(ctx->sendAU, &flags, &ts, 0, ctx->frames,
                             (AudioBufferList *)&abl);
  return NULL;
}

typedef struct {
  float value;
} ConstSource;

static OSStatus const_source_cb(void *inRefCon,
                                AudioUnitRenderActionFlags *ioActionFlags,
                                const AudioTimeStamp *inTimeStamp,
                                UInt32 inBusNumber, UInt32 inNumberFrames,
                                AudioBufferList *ioData) {
  (void)ioActionFlags;
  (void)inTimeStamp;
  (void)inBusNumber;
  float v = ((const ConstSource *)inRefCon)->value;
  for (UInt32 f = 0; f < inNumberFrames; f++) {
    ((float *)ioData->mBuffers[0].mData)[f] = v;
    if (ioData->mNumberBuffers > 1)
      ((float *)ioData->mBuffers[1].mData)[f] = v;
  }
  return noErr;
}

typedef struct {
  AudioUnit sendA;
  _Atomic bool stop;
} HandoffStressCtx;

static void *handoff_retirer_thread(void *arg) {
  HandoffStressCtx *ctx = (HandoffStressCtx *)arg;
  float tmpL[128], tmpR[128];
  struct {
    UInt32 mNumberBuffers;
    AudioBuffer mBuffers[2];
  } abl;
  abl.mNumberBuffers = 2;
  AudioTimeStamp ts;
  memset(&ts, 0, sizeof(ts));
  ts.mFlags = kAudioTimeStampSampleTimeValid;
  for (int i = 0; i < 60 && !atomic_load_explicit(&ctx->stop, memory_order_acquire); i++) {
    AudioUnitSetParameter(ctx->sendA, kAFBridgeParam_Mode, kAudioUnitScope_Global,
                          0, (Float32)kAFBridgeMode_Inactive, 0);
    abl.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), tmpL};
    abl.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), tmpR};
    ts.mSampleTime = (Float64)(i * 128);
    AudioUnitRenderActionFlags flags = 0;
    AudioUnitRender(ctx->sendA, &flags, &ts, 0, 128, (AudioBufferList *)&abl);
    AudioUnitReset(ctx->sendA, kAudioUnitScope_Global, 0);
  }
  // Uninitialize sendA CONCURRENTLY while sendB is actively rendering!
  AudioUnitUninitialize(ctx->sendA);
  return NULL;
}

static void *param_automation_thread(void *arg) {
  ConcurrencyCtx *ctx = (ConcurrencyCtx *)arg;
  for (int i = 0; i < 1200; i++) {
    Float32 slot = (Float32)(i % 8);
    Float32 mode = (i % 5 == 0) ? (Float32)kAFBridgeMode_Inactive
                                : (Float32)kAFBridgeMode_Send;
    AudioUnitParameterEvent evs[2] = {
        {.scope = kAudioUnitScope_Global,
         .element = 0,
         .parameter = kAFBridgeParam_StreamSlot,
         .eventType = kParameterEvent_Immediate,
         .eventValues.immediate = {.bufferOffset = 0, .value = slot}},
        {.scope = kAudioUnitScope_Global,
         .element = 0,
         .parameter = kAFBridgeParam_Mode,
         .eventType = kParameterEvent_Immediate,
         .eventValues.immediate = {.bufferOffset = 0, .value = mode}},
    };
    AudioUnitScheduleParameters(ctx->sendAU, evs, 2);
    AudioUnitSetParameter(ctx->recvAU, kAFBridgeParam_StreamSlot,
                          kAudioUnitScope_Global, 0, slot, 0);
    AudioUnitSetParameter(ctx->recvAU, kAFBridgeParam_EndpointGroup,
                          kAudioUnitScope_Global, 0, (Float32)(i % 4), 0);
    if ((i % 25) == 0) {
      AudioUnitSetParameter(ctx->recvAU, kAFBridgeParam_ResetLatch,
                            kAudioUnitScope_Global, 0, 1.0f, 0);
      AudioUnitSetParameter(ctx->recvAU, kAFBridgeParam_ResetLatch,
                            kAudioUnitScope_Global, 0, 0.0f, 0);
      AudioUnitReset(ctx->sendAU, kAudioUnitScope_Global, 0);
      AudioUnitReset(ctx->recvAU, kAudioUnitScope_Global, 0);
    }
    sched_yield();
  }
  atomic_store_explicit(&ctx->stop, true, memory_order_release);
  return NULL;
}

int main(void) {
  AudioComponentDescription desc = {
      .componentType = AF_BRIDGE_TYPE,
      .componentSubType = AF_BRIDGE_SUBTYPE,
      .componentManufacturer = AF_BRIDGE_MANUFACTURER,
      .componentFlags = 0,
      .componentFlagsMask = 0,
  };
  AudioComponent comp = AudioComponentRegister(
      &desc, CFSTR("Audioflow: Bridge"), 0x00000500U,
      (AudioComponentFactoryFunction)AudioflowBridgeFactory);
  CHECK(comp != NULL, "AudioComponentRegister");

  // 1. Send -> Receive across 64, 512, 1024, and 4096-frame slices
  AudioUnit sendAU = open_bridge(comp);
  AudioUnit recvAU = open_bridge(comp);
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_Send, 0) == noErr, "set Send");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_Receive, 0) == noErr, "set Receive");

  SourceState src = {.sampleCursor = 0, .freq = 1000.0f, .rate = 48000.0};
  AURenderCallbackStruct cb = {source_cb, &src};
  CHECK(AudioUnitSetProperty(sendAU, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb)) == noErr, "set cb");
  CHECK(AudioUnitInitialize(sendAU) == noErr, "init sendAU");
  CHECK(AudioUnitInitialize(recvAU) == noErr, "init recvAU");

  Float64 lat = -1.0;
  UInt32 sz = sizeof(lat);
  CHECK(AudioUnitGetProperty(sendAU, kAudioUnitProperty_Latency,
                             kAudioUnitScope_Global, 0, &lat, &sz) == noErr && lat == 0.0,
        "Send reports 0.0s latency");

  const UInt32 sliceSizes[] = {64U, 512U, 1024U, 4096U};
  float *sendL = (float *)calloc(4096U, sizeof(float));
  float *sendR = (float *)calloc(4096U, sizeof(float));
  float *recvL = (float *)calloc(4096U, sizeof(float));
  float *recvR = (float *)calloc(4096U, sizeof(float));
  struct {
    UInt32 mNumberBuffers;
    AudioBuffer mBuffers[2];
  } sendABL, recvABL;
  sendABL.mNumberBuffers = 2;
  recvABL.mNumberBuffers = 2;

  AudioTimeStamp ts;
  memset(&ts, 0, sizeof(ts));
  ts.mFlags = kAudioTimeStampSampleTimeValid;
  int64_t pos = 0;
  for (size_t si = 0; si < sizeof(sliceSizes) / sizeof(sliceSizes[0]); si++) {
    UInt32 n = sliceSizes[si];
    sendABL.mBuffers[0] = (AudioBuffer){1, n * sizeof(float), sendL};
    sendABL.mBuffers[1] = (AudioBuffer){1, n * sizeof(float), sendR};
    recvABL.mBuffers[0] = (AudioBuffer){1, n * sizeof(float), recvL};
    recvABL.mBuffers[1] = (AudioBuffer){1, n * sizeof(float), recvR};
    ts.mSampleTime = (Float64)pos;
    AudioUnitRenderActionFlags flags = 0;
    CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, n, (AudioBufferList *)&sendABL) == noErr,
          "render send slice");
    flags = 0;
    CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, n, (AudioBufferList *)&recvABL) == noErr,
          "render recv slice");
    for (UInt32 f = 0; f < n; f++) {
      CHECK(fabsf(sendL[f] - recvL[f]) < 1e-6f && fabsf(sendR[f] - recvR[f]) < 1e-6f,
            "Send -> Receive bit-exact stereo match across large slices");
    }
    pos += n;
  }

  // 2a. P0 #1: Non-global ParameterList must report 0 bytes and NOT overwrite caller memory!
  uint32_t paramCanary[8];
  for (int i = 0; i < 8; i++) paramCanary[i] = 0xDEADBEEFU;
  AudioUnitScope nonGlobalScopes[2] = {kAudioUnitScope_Input, kAudioUnitScope_Output};
  for (int si = 0; si < 2; si++) {
    UInt32 pInfoSz = 999U;
    Boolean pWr = true;
    CHECK(AudioUnitGetPropertyInfo(sendAU, kAudioUnitProperty_ParameterList,
                                   nonGlobalScopes[si], 0, &pInfoSz, &pWr) == noErr &&
              pInfoSz == 0U && !pWr,
          "non-global ParameterList reports 0 size");
    UInt32 outSz = 4U; // Only 4 bytes supplied; old bug wrote 28 bytes!
    CHECK(AudioUnitGetProperty(sendAU, kAudioUnitProperty_ParameterList,
                               nonGlobalScopes[si], 0, paramCanary, &outSz) == noErr &&
              outSz == 0U,
          "non-global ParameterList returns 0 bytes");
    for (int i = 0; i < 8; i++) {
      CHECK(paramCanary[i] == 0xDEADBEEFU, "non-global ParameterList did not touch caller buffer");
    }
  }

  // 2b. P0 #3: Undersized caller buffers & malformed channel count must be rejected
  // WITHOUT touching canary bytes!
  float guardBuf[16];
  for (int i = 0; i < 16; i++) guardBuf[i] = 123.456f;
  recvABL.mBuffers[0] = (AudioBuffer){1, 8 * sizeof(float), guardBuf}; // Only 8 frames, asking 64!
  recvABL.mBuffers[1] = (AudioBuffer){1, 64 * sizeof(float), recvR};
  AudioUnitRenderActionFlags flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == kAudio_ParamError,
        "reject undersized caller buffer");
  for (int i = 0; i < 16; i++) {
    CHECK(guardBuf[i] == 123.456f, "undersized caller buffer completely untouched");
  }
  // Malformed channel count (2 channels on non-interleaved buffer)
  recvABL.mBuffers[0] = (AudioBuffer){2, 64 * sizeof(float), recvL};
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == kAudio_ParamError,
        "reject malformed mNumberChannels != 1");
  // NULL mData succeeds using AU-owned pullStorage
  recvABL.mBuffers[0] = (AudioBuffer){1, 0, NULL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 0, NULL};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr &&
            recvABL.mBuffers[0].mData != NULL && recvABL.mBuffers[1].mData != NULL,
        "NULL mData filled via AU pull storage");

  // 3. P1: Sender retirement & AU_Reset invalidate stale audio (0 stale replay!)
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_Inactive, 0) == noErr,
        "retire sender");
  recvABL.mBuffers[0] = (AudioBuffer){1, 64 * sizeof(float), recvL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 64 * sizeof(float), recvR};
  ts.mSampleTime = 0.0; // Seek back to previously published sample 0!
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr,
        "render recv after sender retirement");
  for (int i = 0; i < 64; i++) {
    CHECK(recvL[i] == 0.0f && recvR[i] == 0.0f, "retired sender yields exact zeros (no stale replay)");
  }

  // Re-enable sender, render sample 0, then AU_Reset sender -> seek 0 must NOT replay!
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_Send, 0) == noErr, "re-enable Send");
  sendABL.mBuffers[0] = (AudioBuffer){1, 64 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 64 * sizeof(float), sendR};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, 64, (AudioBufferList *)&sendABL) == noErr,
        "publish before reset");
  CHECK(AudioUnitReset(sendAU, kAudioUnitScope_Global, 0) == noErr, "reset sender");
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr,
        "recv after sender reset");
  for (int i = 0; i < 64; i++) {
    CHECK(recvL[i] == 0.0f && recvR[i] == 0.0f, "reset sender bumps generation (no stale replay)");
  }

  // 3b. P1: Stopped retired sender releases slot immediately for a new sender (no render needed on old sender!)
  AudioUnit sendAU2 = open_bridge(comp);
  CHECK(AudioUnitSetParameter(sendAU2, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_Send, 0) == noErr, "sendAU2 Send");
  CHECK(AudioUnitSetParameter(sendAU2, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0,
                              2.0f, 0) == noErr, "sendAU2 slot 2");
  SourceState src2 = {.sampleCursor = 0, .freq = 440.0f, .rate = 48000.0};
  AURenderCallbackStruct cb2 = {source_cb, &src2};
  CHECK(AudioUnitSetProperty(sendAU2, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb2, sizeof(cb2)) == noErr, "sendAU2 cb");
  CHECK(AudioUnitInitialize(sendAU2) == noErr, "init sendAU2");

  // Put sendAU on slot 2, publish once, then retire sendAU WITHOUT rendering it again!
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 2.0f, 0) == noErr, "sendAU slot 2");
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "sendAU Send slot 2");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 2.0f, 0) == noErr, "recvAU slot 2");
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, 64, (AudioBufferList *)&sendABL) == noErr, "sendAU publish slot 2");
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Inactive, 0) == noErr, "retire sendAU without extra render");

  // sendAU2 immediately claims slot 2 and publishes distinct 440 Hz PCM!
  flags = 0;
  CHECK(AudioUnitRender(sendAU2, &flags, &ts, 0, 64, (AudioBufferList *)&sendABL) == noErr, "sendAU2 takes over retired slot 2");
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr, "recvAU reads sendAU2");
  for (int i = 0; i < 64; i++) {
    CHECK(fabsf(sendL[i] - recvL[i]) < 1e-6f && fabsf(sendR[i] - recvR[i]) < 1e-6f,
          "new sender cleanly took over stopped retired sender's slot");
  }
  AudioUnitUninitialize(sendAU2);
  AudioComponentInstanceDispose(sendAU2);
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "restore sendAU Send");

  // 4. P1: Live Endpoint-Group cycle guard (same slot + same nonzero group => immediate latch)
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 1.0f, 0) == noErr, "send slot 1");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 1.0f, 0) == noErr, "recv slot 1");
  CHECK(AudioUnitSetParameter(sendAU, kAFBridgeParam_EndpointGroup, kAudioUnitScope_Global, 0, 7.0f, 0) == noErr, "send group 7");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_EndpointGroup, kAudioUnitScope_Global, 0, 7.0f, 0) == noErr, "recv group 7");
  ts.mSampleTime = 100.0;
  flags = 0;
  CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, 64, (AudioBufferList *)&sendABL) == noErr, "send on group 7");
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr, "recv on group 7");
  Float32 latchedVal = 0.0f;
  CHECK(AudioUnitGetParameter(recvAU, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &latchedVal) == noErr &&
            latchedVal == 1.0f,
        "same EndpointGroup immediately latches feedback mute");
  for (int i = 0; i < 64; i++) {
    CHECK(recvL[i] == 0.0f && recvR[i] == 0.0f, "cycle guard outputs exact silence");
  }
  // Move Receive to group 8 and clear latch -> resumes cleanly
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_EndpointGroup, kAudioUnitScope_Global, 0, 8.0f, 0) == noErr, "recv group 8");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_ResetLatch, kAudioUnitScope_Global, 0, 1.0f, 0) == noErr, "reset latch 1");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_ResetLatch, kAudioUnitScope_Global, 0, 0.0f, 0) == noErr, "reset latch 0");
  flags = 0;
  CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 64, (AudioBufferList *)&recvABL) == noErr, "recv group 8 resumed");
  CHECK(fabsf(sendL[10] - recvL[10]) < 1e-6f, "different EndpointGroup passes audio cleanly");

  // 5. Live off-render-thread feedback worker test inside running AU!
  float loopSig[4096], delayedLoopSig[4096];
  uint32_t rng = 999U;
  for (int i = 0; i < 4096; i++) {
    rng = 1664525U * rng + 1013904223U;
    loopSig[i] = ((float)((double)rng / 4294967296.0) - 0.5f) * 0.5f;
    delayedLoopSig[i] = (i >= 48) ? 0.9f * loopSig[i - 48] : 0.0f;
  }
  SourceState fbSendSrc = {.customBuf = delayedLoopSig, .customLen = 4096};
  SourceState fbLocalSrc = {.customBuf = loopSig, .customLen = 4096};
  AURenderCallbackStruct cbSendFB = {source_cb, &fbSendSrc};
  AURenderCallbackStruct cbLocalFB = {source_cb, &fbLocalSrc};
  CHECK(AudioUnitSetProperty(sendAU, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cbSendFB, sizeof(cbSendFB)) == noErr, "fb send cb");
  CHECK(AudioUnitSetProperty(recvAU, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cbLocalFB, sizeof(cbLocalFB)) == noErr, "fb recv local cb");
  for (int blk = 0; blk < 16; blk++) {
    ts.mSampleTime = (Float64)(blk * 256);
    sendABL.mBuffers[0] = (AudioBuffer){1, 256 * sizeof(float), sendL};
    sendABL.mBuffers[1] = (AudioBuffer){1, 256 * sizeof(float), sendR};
    recvABL.mBuffers[0] = (AudioBuffer){1, 256 * sizeof(float), recvL};
    recvABL.mBuffers[1] = (AudioBuffer){1, 256 * sizeof(float), recvR};
    flags = 0;
    CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, 256, (AudioBufferList *)&sendABL) == noErr, "fb send");
    flags = 0;
    CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 256, (AudioBufferList *)&recvABL) == noErr, "fb recv");
  }
  // Wait briefly for off-render-thread worker to confirm 3 windows and latch!
  latchedVal = 0.0f;
  for (int wait = 0; wait < 100; wait++) {
    AudioUnitGetParameter(recvAU, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &latchedVal);
    if (latchedVal == 1.0f) break;
    usleep(5000);
  }
  CHECK(latchedVal == 1.0f, "live background worker latched correlated feedback loop");

  // 5b. P0 #2: Delayed reset across a full ring wrap (> 8192 frames) & reset during analysis
  // must NEVER rewind fbReadIdx or allow stale pre-reset analysis to relatch!
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_ResetLatch, kAudioUnitScope_Global, 0, 1.0f, 0) == noErr, "reset latch wrap 1");
  CHECK(AudioUnitSetParameter(recvAU, kAFBridgeParam_ResetLatch, kAudioUnitScope_Global, 0, 0.0f, 0) == noErr, "reset latch wrap 0");
  // Switch to clean uncorrelated silence/distinct tone and push > 12,288 frames (> full 8192 ring wrap)
  CHECK(AudioUnitSetProperty(sendAU, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb)) == noErr, "uncorr send cb");
  AURenderCallbackStruct nullCB = {NULL, NULL};
  CHECK(AudioUnitSetProperty(recvAU, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &nullCB, sizeof(nullCB)) == noErr, "silent local cb");
  for (int blk = 0; blk < 48; blk++) {
    ts.mSampleTime = (Float64)(blk * 256);
    sendABL.mBuffers[0] = (AudioBuffer){1, 256 * sizeof(float), sendL};
    sendABL.mBuffers[1] = (AudioBuffer){1, 256 * sizeof(float), sendR};
    recvABL.mBuffers[0] = (AudioBuffer){1, 256 * sizeof(float), recvL};
    recvABL.mBuffers[1] = (AudioBuffer){1, 256 * sizeof(float), recvR};
    flags = 0;
    CHECK(AudioUnitRender(sendAU, &flags, &ts, 0, 256, (AudioBufferList *)&sendABL) == noErr, "wrap send");
    flags = 0;
    CHECK(AudioUnitRender(recvAU, &flags, &ts, 0, 256, (AudioBufferList *)&recvABL) == noErr, "wrap recv");
    if (blk == 12 || blk == 36) {
      AudioUnitReset(recvAU, kAudioUnitScope_Global, 0);
    }
  }
  usleep(20000);
  AudioUnitGetParameter(recvAU, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &latchedVal);
  CHECK(latchedVal == 0.0f, "post-reset epoch never relatches from stale analysis across full ring wrap");

  // 6. FixedInsert exact PDC latency active AND bypassed
  AudioUnit insAU = open_bridge(comp);
  CHECK(AudioUnitSetParameter(insAU, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0,
                              (Float32)kAFBridgeMode_FixedInsert, 0) == noErr, "set FixedInsert");
  CHECK(AudioUnitSetParameter(insAU, kAFBridgeParam_FixedDelayFrames,
                              kAudioUnitScope_Global, 0, 64.0f, 0) == noErr, "set 64 frames delay");
  SourceState impSrc = {.sampleCursor = 0, .impulse = true, .rate = 48000.0};
  AURenderCallbackStruct impCB = {source_cb, &impSrc};
  CHECK(AudioUnitSetProperty(insAU, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &impCB, sizeof(impCB)) == noErr, "set imp cb");
  CHECK(AudioUnitInitialize(insAU) == noErr, "init insAU");
  sz = sizeof(lat);
  CHECK(AudioUnitGetProperty(insAU, kAudioUnitProperty_Latency,
                             kAudioUnitScope_Global, 0, &lat, &sz) == noErr &&
            fabs(lat - 64.0 / 48000.0) < 1e-9,
        "FixedInsert reports exact 64/48000s latency");
  sendABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), sendR};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(insAU, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "ins active");
  for (int i = 0; i < 128; i++) {
    CHECK(fabsf(sendL[i] - ((i == 74) ? 1.0f : 0.0f)) < 1e-6f, "FixedInsert active impulse at 74");
  }
  UInt32 bypassOn = 1U;
  CHECK(AudioUnitSetProperty(insAU, kAudioUnitProperty_BypassEffect,
                             kAudioUnitScope_Global, 0, &bypassOn, sizeof(bypassOn)) == noErr, "bypass");
  CHECK(AudioUnitReset(insAU, kAudioUnitScope_Global, 0) == noErr, "reset ins");
  impSrc.sampleCursor = 0;
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(insAU, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "ins bypass");
  for (int i = 0; i < 128; i++) {
    CHECK(fabsf(sendL[i] - ((i == 74) ? 1.0f : 0.0f)) < 1e-6f, "FixedInsert bypassed impulse stays at 74");
  }

  // 7. Concurrent render + parameter automation + reset stress (ASan + TSan!)
  CHECK(AudioUnitSetProperty(sendAU, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb)) == noErr, "restore cb");
  ConcurrencyCtx cctx = {.sendAU = sendAU, .recvAU = recvAU};
  atomic_init(&cctx.stop, false);
  atomic_init(&cctx.renderErrors, 0ULL);
  pthread_t paramThread;
  CHECK(pthread_create(&paramThread, NULL, param_automation_thread, &cctx) == 0, "spawn param thread");
  int64_t rPos = 0;
  uint64_t checkedRenderBlocks = 0;
  while (!atomic_load_explicit(&cctx.stop, memory_order_acquire)) {
    sendABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), sendL};
    sendABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), sendR};
    recvABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), recvL};
    recvABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), recvR};
    ts.mSampleTime = (Float64)rPos;
    flags = 0;
    if (AudioUnitRender(sendAU, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) != noErr)
      atomic_fetch_add(&cctx.renderErrors, 1ULL);
    flags = 0;
    if (AudioUnitRender(recvAU, &flags, &ts, 0, 128, (AudioBufferList *)&recvABL) != noErr)
      atomic_fetch_add(&cctx.renderErrors, 1ULL);
    // Validate output PCM finiteness/bounds & legal latch states during automation!
    for (int f = 0; f < 128; f++) {
      if (!isfinite(recvL[f]) || !isfinite(recvR[f]) ||
          fabsf(recvL[f]) > 1.0f || fabsf(recvR[f]) > 1.0f) {
        atomic_fetch_add(&cctx.renderErrors, 1ULL);
        break;
      }
    }
    Float32 lState = -1.0f;
    AudioUnitGetParameter(recvAU, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &lState);
    if (lState != 0.0f && lState != 1.0f) {
      atomic_fetch_add(&cctx.renderErrors, 1ULL);
    }
    checkedRenderBlocks++;
    rPos += 128;
  }
  pthread_join(paramThread, NULL);
  CHECK(atomic_load(&cctx.renderErrors) == 0ULL && checkedRenderBlocks > 0ULL,
        "zero errors and valid PCM/latch state during concurrent render + automation");

  // 8. P1 #1 regression: Blocked-upstream mid-render reset MUST NOT publish stale PCM!
  AudioUnit rSend = open_bridge(comp);
  AudioUnit rRecv = open_bridge(comp);
  CHECK(AudioUnitSetParameter(rSend, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "rSend mode");
  CHECK(AudioUnitSetParameter(rSend, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 5.0f, 0) == noErr, "rSend slot 5");
  CHECK(AudioUnitSetParameter(rRecv, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Receive, 0) == noErr, "rRecv mode");
  CHECK(AudioUnitSetParameter(rRecv, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 5.0f, 0) == noErr, "rRecv slot 5");
  BlockedPullCtx bpCtx;
  memset(&bpCtx, 0, sizeof(bpCtx));
  pthread_mutex_init(&bpCtx.mu, NULL);
  pthread_cond_init(&bpCtx.cv, NULL);
  bpCtx.value = 0.375f;
  bpCtx.sendAU = rSend;
  bpCtx.bufL = sendL;
  bpCtx.bufR = sendR;
  bpCtx.frames = 512;
  bpCtx.sampleTime = 4096.0;
  AURenderCallbackStruct bpCB = {blocked_pull_cb, &bpCtx};
  CHECK(AudioUnitSetProperty(rSend, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &bpCB, sizeof(bpCB)) == noErr, "bp cb");
  CHECK(AudioUnitInitialize(rSend) == noErr && AudioUnitInitialize(rRecv) == noErr, "init rSend/rRecv");

  // First establish slot ownership cleanly with a brief render? Even if unowned
  // or already owned, mid-render reset MUST block stale 0.375f publication!
  pthread_t bpThread;
  CHECK(pthread_create(&bpThread, NULL, blocked_send_render_thread, &bpCtx) == 0, "spawn blocked send");
  pthread_mutex_lock(&bpCtx.mu);
  while (!bpCtx.filled) {
    pthread_cond_wait(&bpCtx.cv, &bpCtx.mu);
  }
  pthread_mutex_unlock(&bpCtx.mu);
  // Upstream callback already filled 512 frames of 0.375f; NOW reset sender!
  CHECK(AudioUnitReset(rSend, kAudioUnitScope_Global, 0) == noErr, "mid-render reset");
  pthread_mutex_lock(&bpCtx.mu);
  bpCtx.release = true;
  pthread_cond_broadcast(&bpCtx.cv);
  pthread_mutex_unlock(&bpCtx.mu);
  pthread_join(bpThread, NULL);
  CHECK(bpCtx.err == noErr, "blocked send returned cleanly");

  recvABL.mBuffers[0] = (AudioBuffer){1, 512 * sizeof(float), recvL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 512 * sizeof(float), recvR};
  ts.mSampleTime = 4096.0;
  flags = 0;
  CHECK(AudioUnitRender(rRecv, &flags, &ts, 0, 512, (AudioBufferList *)&recvABL) == noErr, "rRecv after mid-render reset");
  for (int i = 0; i < 512; i++) {
    CHECK(recvL[i] == 0.0f && recvR[i] == 0.0f, "zero stale 0.375f frames leaked after mid-render reset");
  }
  // Verify fresh post-reset audio DOES publish and arrive cleanly!
  ConstSource freshSrc = {.value = 0.25f};
  AURenderCallbackStruct freshCB = {const_source_cb, &freshSrc};
  CHECK(AudioUnitSetProperty(rSend, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &freshCB, sizeof(freshCB)) == noErr, "fresh cb");
  sendABL.mBuffers[0] = (AudioBuffer){1, 512 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 512 * sizeof(float), sendR};
  ts.mSampleTime = 8192.0;
  flags = 0;
  CHECK(AudioUnitRender(rSend, &flags, &ts, 0, 512, (AudioBufferList *)&sendABL) == noErr, "post-reset send");
  flags = 0;
  CHECK(AudioUnitRender(rRecv, &flags, &ts, 0, 512, (AudioBufferList *)&recvABL) == noErr, "post-reset recv");
  for (int i = 0; i < 512; i++) {
    CHECK(fabsf(recvL[i] - 0.25f) < 1e-6f && fabsf(recvR[i] - 0.25f) < 1e-6f, "post-reset fresh audio arrives cleanly");
  }
  pthread_cond_destroy(&bpCtx.cv);
  pthread_mutex_destroy(&bpCtx.mu);
  AudioUnitUninitialize(rSend);
  AudioUnitUninitialize(rRecv);
  AudioComponentInstanceDispose(rSend);
  AudioComponentInstanceDispose(rRecv);

  // 9. P1 #2 regression: Sender handoff MUST NEVER detach or silence replacement!
  AudioUnit sendA = open_bridge(comp);
  AudioUnit sendB = open_bridge(comp);
  AudioUnit hRecv = open_bridge(comp);
  ConstSource srcA = {.value = 0.25f};
  ConstSource srcB = {.value = -0.5f};
  AURenderCallbackStruct cbA = {const_source_cb, &srcA};
  AURenderCallbackStruct cbB = {const_source_cb, &srcB};
  CHECK(AudioUnitSetParameter(sendA, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "sendA mode");
  CHECK(AudioUnitSetParameter(sendA, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 6.0f, 0) == noErr, "sendA slot 6");
  CHECK(AudioUnitSetParameter(sendB, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "sendB mode");
  CHECK(AudioUnitSetParameter(sendB, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 6.0f, 0) == noErr, "sendB slot 6");
  CHECK(AudioUnitSetParameter(hRecv, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Receive, 0) == noErr, "hRecv mode");
  CHECK(AudioUnitSetParameter(hRecv, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 6.0f, 0) == noErr, "hRecv slot 6");
  CHECK(AudioUnitSetProperty(sendA, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cbA, sizeof(cbA)) == noErr, "cbA");
  CHECK(AudioUnitSetProperty(sendB, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cbB, sizeof(cbB)) == noErr, "cbB");
  CHECK(AudioUnitInitialize(sendA) == noErr && AudioUnitInitialize(sendB) == noErr && AudioUnitInitialize(hRecv) == noErr, "init handoff AUs");

  // Step A: sendA owns slot 6 and publishes +0.25f
  sendABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), sendR};
  recvABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), recvL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), recvR};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(sendA, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "sendA render 0");
  flags = 0;
  CHECK(AudioUnitRender(hRecv, &flags, &ts, 0, 128, (AudioBufferList *)&recvABL) == noErr, "hRecv render 0");
  CHECK(fabsf(recvL[0] - 0.25f) < 1e-6f, "sendA active");

  // Step B: retire sendA, let sendB immediately take over BEFORE sendA cleans up!
  CHECK(AudioUnitSetParameter(sendA, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Inactive, 0) == noErr, "retire sendA");
  ts.mSampleTime = 128.0;
  flags = 0;
  CHECK(AudioUnitRender(sendB, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "sendB takeover render");
  flags = 0;
  CHECK(AudioUnitRender(hRecv, &flags, &ts, 0, 128, (AudioBufferList *)&recvABL) == noErr, "hRecv takeover");
  for (int i = 0; i < 128; i++) {
    CHECK(fabsf(recvL[i] - (-0.5f)) < 1e-6f, "sendB took over cleanly");
  }

  // Step C: old sendA runs concurrent Inactive renders + Reset + Uninitialize while sendB writes!
  HandoffStressCtx hctx = {.sendA = sendA};
  atomic_init(&hctx.stop, false);
  pthread_t hThread;
  CHECK(pthread_create(&hThread, NULL, handoff_retirer_thread, &hctx) == 0, "spawn handoff retirer");
  for (int blk = 2; blk < 200; blk++) {
    ts.mSampleTime = (Float64)(blk * 128);
    sendABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), sendL};
    sendABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), sendR};
    recvABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), recvL};
    recvABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), recvR};
    flags = 0;
    CHECK(AudioUnitRender(sendB, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "sendB steady render");
    flags = 0;
    CHECK(AudioUnitRender(hRecv, &flags, &ts, 0, 128, (AudioBufferList *)&recvABL) == noErr, "hRecv steady render");
    for (int i = 0; i < 128; i++) {
      CHECK(fabsf(recvL[i] - (-0.5f)) < 1e-6f, "sendB NEVER silenced by concurrent sendA cleanup/uninit");
    }
  }
  atomic_store_explicit(&hctx.stop, true, memory_order_release);
  pthread_join(hThread, NULL);
  // One final post-Uninitialize check: sendB MUST still be 100% live!
  ts.mSampleTime = 40000.0;
  sendABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), sendR};
  recvABL.mBuffers[0] = (AudioBuffer){1, 128 * sizeof(float), recvL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 128 * sizeof(float), recvR};
  flags = 0;
  CHECK(AudioUnitRender(sendB, &flags, &ts, 0, 128, (AudioBufferList *)&sendABL) == noErr, "sendB post-uninit render");
  flags = 0;
  CHECK(AudioUnitRender(hRecv, &flags, &ts, 0, 128, (AudioBufferList *)&recvABL) == noErr, "hRecv post-uninit render");
  for (int i = 0; i < 128; i++) {
    CHECK(fabsf(recvL[i] - (-0.5f)) < 1e-6f, "sendB stays live after concurrent sendA Uninitialize");
  }
  AudioUnitUninitialize(sendB);
  AudioUnitUninitialize(hRecv);
  AudioComponentInstanceDispose(sendA);
  AudioComponentInstanceDispose(sendB);
  AudioComponentInstanceDispose(hRecv);

  // 10. Deterministic mid-render feedback reset regression (2048-frame render =
  // 4 consecutive 512-frame windows, enough to latch 3-hit detector!):
  // Pause fRecv inside its upstream pull callback AFTER filling 2048 correlated
  // frames and BEFORE publishing to the feedback ring; call AudioUnitReset(fRecv)
  // AND ResetLatch; release fRecv so it completes; assert worker NEVER latches
  // on those pre-reset frames, then verify genuine post-reset feedback DOES latch!
  AudioUnit fSend = open_bridge(comp);
  AudioUnit fRecv = open_bridge(comp);
  CHECK(AudioUnitSetParameter(fSend, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Send, 0) == noErr, "fSend mode");
  CHECK(AudioUnitSetParameter(fSend, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 7.0f, 0) == noErr, "fSend slot 7");
  CHECK(AudioUnitSetParameter(fRecv, kAFBridgeParam_Mode, kAudioUnitScope_Global, 0, (Float32)kAFBridgeMode_Receive, 0) == noErr, "fRecv mode");
  CHECK(AudioUnitSetParameter(fRecv, kAFBridgeParam_StreamSlot, kAudioUnitScope_Global, 0, 7.0f, 0) == noErr, "fRecv slot 7");
  CHECK(AudioUnitSetParameter(fRecv, kAFBridgeParam_FeedbackGuard, kAudioUnitScope_Global, 0, 1.0f, 0) == noErr, "fRecv guard");
  SourceState fbS = {.customBuf = delayedLoopSig, .customLen = 4096};
  AURenderCallbackStruct fbSCB = {source_cb, &fbS};
  BlockedPullCtx fbBP;
  memset(&fbBP, 0, sizeof(fbBP));
  pthread_mutex_init(&fbBP.mu, NULL);
  pthread_cond_init(&fbBP.cv, NULL);
  fbBP.customBuf = loopSig;
  fbBP.customLen = 4096;
  fbBP.sendAU = fRecv;
  fbBP.bufL = recvL;
  fbBP.bufR = recvR;
  fbBP.frames = 2048;
  fbBP.sampleTime = 0.0;
  AURenderCallbackStruct fbBPCB = {blocked_pull_cb, &fbBP};
  CHECK(AudioUnitSetProperty(fSend, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &fbSCB, sizeof(fbSCB)) == noErr, "fSend cb");
  CHECK(AudioUnitSetProperty(fRecv, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &fbBPCB, sizeof(fbBPCB)) == noErr, "fRecv blocked cb");
  CHECK(AudioUnitInitialize(fSend) == noErr && AudioUnitInitialize(fRecv) == noErr, "init fSend/fRecv");

  // Publish 2048 frames of correlated delayedLoopSig into slot 7 first
  sendABL.mBuffers[0] = (AudioBuffer){1, 2048 * sizeof(float), sendL};
  sendABL.mBuffers[1] = (AudioBuffer){1, 2048 * sizeof(float), sendR};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(fSend, &flags, &ts, 0, 2048, (AudioBufferList *)&sendABL) == noErr, "fSend 2048");

  // Start fRecv on worker thread, wait until it has filled 2048 correlated frames
  pthread_t fbBPThread;
  CHECK(pthread_create(&fbBPThread, NULL, blocked_send_render_thread, &fbBP) == 0, "spawn blocked fRecv");
  pthread_mutex_lock(&fbBP.mu);
  while (!fbBP.filled) {
    pthread_cond_wait(&fbBP.cv, &fbBP.mu);
  }
  pthread_mutex_unlock(&fbBP.mu);

  // Trigger reset BEFORE fRecv publishes those 2048 pre-reset frames!
  CHECK(AudioUnitReset(fRecv, kAudioUnitScope_Global, 0) == noErr, "mid-render fRecv reset");
  pthread_mutex_lock(&fbBP.mu);
  fbBP.release = true;
  pthread_cond_broadcast(&fbBP.cv);
  pthread_mutex_unlock(&fbBP.mu);
  pthread_join(fbBPThread, NULL);
  CHECK(fbBP.err == noErr, "blocked fRecv returned cleanly");

  // Give feedback worker ample time to drain any ring frames; epoch tags MUST reject them!
  usleep(40000);
  latchedVal = -1.0f;
  AudioUnitGetParameter(fRecv, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &latchedVal);
  CHECK(latchedVal == 0.0f, "epoch-tagged feedback ring rejects 2048 pre-reset samples published across reset");

  // Now feed genuine POST-reset correlated 2048 frames (without reset) and prove
  // the worker is alive and DOES latch on real post-reset feedback!
  SourceState fbRPost = {.customBuf = loopSig, .customLen = 4096};
  AURenderCallbackStruct fbRPostCB = {source_cb, &fbRPost};
  CHECK(AudioUnitSetProperty(fRecv, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &fbRPostCB, sizeof(fbRPostCB)) == noErr, "fRecv post-reset cb");
  recvABL.mBuffers[0] = (AudioBuffer){1, 2048 * sizeof(float), recvL};
  recvABL.mBuffers[1] = (AudioBuffer){1, 2048 * sizeof(float), recvR};
  ts.mSampleTime = 0.0;
  flags = 0;
  CHECK(AudioUnitRender(fRecv, &flags, &ts, 0, 2048, (AudioBufferList *)&recvABL) == noErr, "fRecv post-reset 2048");
  latchedVal = 0.0f;
  for (int wait = 0; wait < 100; wait++) {
    AudioUnitGetParameter(fRecv, kAFBridgeParam_FeedbackLatched, kAudioUnitScope_Global, 0, &latchedVal);
    if (latchedVal == 1.0f) break;
    usleep(5000);
  }
  CHECK(latchedVal == 1.0f, "post-reset genuine correlated 2048-frame feedback still latches cleanly");

  pthread_cond_destroy(&fbBP.cv);
  pthread_mutex_destroy(&fbBP.mu);
  AudioUnitUninitialize(fSend);
  AudioUnitUninitialize(fRecv);
  AudioComponentInstanceDispose(fSend);
  AudioComponentInstanceDispose(fRecv);

  AudioUnitUninitialize(sendAU);
  AudioUnitUninitialize(recvAU);
  AudioUnitUninitialize(insAU);
  AudioComponentInstanceDispose(sendAU);
  AudioComponentInstanceDispose(recvAU);
  AudioComponentInstanceDispose(insAU);
  free(sendL);
  free(sendR);
  free(recvL);
  free(recvR);

  printf("[PASS] AUv2 AudioflowBridge (64..4096 slices, bounds/canary, mid-render reset, sender handoff, cycle guard, live feedback worker, concurrent automation stress)\n");
  return 0;
}
