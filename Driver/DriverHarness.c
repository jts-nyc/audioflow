// In-process fake AudioServerPlugInHostInterface verification harness.
// Links the exact AudioflowDriver.c COM vtable plus AFTransport, AFSwitch,
// and AFPLL. Designed to run cleanly under both ASan/UBSan and TSan without
// privileged /Library/Audio/Plug-Ins/HAL installation.

#include "AFPLL.h"
#include "AFSwitch.h"
#include "AFTransport.h"
#include "AudioflowDriver.h"

#include <CoreFoundation/CoreFoundation.h>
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

// ============================================================================
// Fake Host & Injectable Monotonic Clock
// ============================================================================

typedef struct {
  _Atomic uint64_t ticks;
} FakeClock;

static uint64_t fake_clock_now(void *ctx) {
  FakeClock *fc = (FakeClock *)ctx;
  return atomic_load_explicit(&fc->ticks, memory_order_acquire);
}

typedef struct {
  AudioServerPlugInHostInterface iface;
  AudioServerPlugInDriverRef driver;
  bool autoAbortNextChange;
  _Atomic uint32_t propertiesChangedCount;
  _Atomic uint32_t configRequestCount;
} FakeHost;

static OSStatus fake_properties_changed(AudioServerPlugInHostRef inHost,
                                        AudioObjectID inObjectID,
                                        UInt32 inNumberAddresses,
                                        const AudioObjectPropertyAddress *inAddresses) {
  (void)inObjectID;
  (void)inNumberAddresses;
  (void)inAddresses;
  FakeHost *fh = (FakeHost *)inHost;
  atomic_fetch_add_explicit(&fh->propertiesChangedCount, 1U, memory_order_relaxed);
  return noErr;
}

static OSStatus fake_copy_from_storage(AudioServerPlugInHostRef inHost,
                                       CFStringRef inKey,
                                       CFPropertyListRef *outData) {
  (void)inHost;
  (void)inKey;
  if (outData)
    *outData = NULL;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus fake_write_to_storage(AudioServerPlugInHostRef inHost,
                                      CFStringRef inKey,
                                      CFPropertyListRef inData) {
  (void)inHost;
  (void)inKey;
  (void)inData;
  return noErr;
}

static OSStatus fake_delete_from_storage(AudioServerPlugInHostRef inHost,
                                         CFStringRef inKey) {
  (void)inHost;
  (void)inKey;
  return noErr;
}

static OSStatus fake_request_config_change(AudioServerPlugInHostRef inHost,
                                           AudioObjectID inDeviceObjectID,
                                           UInt64 inChangeAction,
                                           void *inChangeInfo) {
  FakeHost *fh = (FakeHost *)inHost;
  atomic_fetch_add_explicit(&fh->configRequestCount, 1U, memory_order_relaxed);
  if (fh->autoAbortNextChange) {
    fh->autoAbortNextChange = false;
    return (*fh->driver)->AbortDeviceConfigurationChange(
        fh->driver, inDeviceObjectID, inChangeAction, inChangeInfo);
  }
  return (*fh->driver)->PerformDeviceConfigurationChange(
      fh->driver, inDeviceObjectID, inChangeAction, inChangeInfo);
}

// ============================================================================
// Concurrent TSan / ASan Stress Worker
// ============================================================================

typedef struct {
  AudioServerPlugInDriverRef driver;
  AFTransportHeader *transport;
  uint32_t channels;
  uint32_t blockFrames;
  uint32_t totalBlocks;
  _Atomic bool writerDone;
  _Atomic uint64_t verifiedBlocks;
  _Atomic uint64_t writeFailures;
  _Atomic uint64_t zeroFills;
  _Atomic uint64_t errors;
} StressCtx;

static float pattern_sample(int64_t sampleIdx, uint32_t ch) {
  // Deterministic non-zero sample uniquely encoding sample index and channel.
  uint64_t s = (uint64_t)sampleIdx * 2654435761ULL + (uint64_t)(ch + 1U) * 40503ULL;
  return 0.01f + (float)((s & 0xFFFFU) / 65536.0) * 0.5f;
}

static void *stress_writer_thread(void *arg) {
  StressCtx *ctx = (StressCtx *)arg;
  float *buf = (float *)calloc(ctx->blockFrames * ctx->channels, sizeof(float));
  CHECK(buf != NULL, "writer calloc");

  for (uint32_t b = 0; b < ctx->totalBlocks; b++) {
    int64_t start = (int64_t)b * (int64_t)ctx->blockFrames;
    for (uint32_t f = 0; f < ctx->blockFrames; f++) {
      for (uint32_t c = 0; c < ctx->channels; c++) {
        buf[(size_t)f * ctx->channels + c] = pattern_sample(start + f, c);
      }
    }
    if (!af_transport_write(ctx->transport, start, (uint64_t)b * 1000ULL, buf,
                            ctx->blockFrames)) {
      atomic_fetch_add_explicit(&ctx->writeFailures, 1ULL, memory_order_relaxed);
    }
    if ((b & 63U) == 0) {
      sched_yield();
    }
  }
  atomic_store_explicit(&ctx->writerDone, true, memory_order_release);
  free(buf);
  return NULL;
}

static void *stress_reader_thread(void *arg) {
  StressCtx *ctx = (StressCtx *)arg;
  float *buf = (float *)calloc(ctx->blockFrames * ctx->channels, sizeof(float));
  CHECK(buf != NULL, "reader calloc");

  for (uint32_t iter = 0; iter < ctx->totalBlocks; iter++) {
    uint64_t pub = atomic_load_explicit(&ctx->transport->writeSlotIndex,
                                        memory_order_acquire);
    if (pub < 2ULL) {
      sched_yield();
      continue;
    }
    // Read one block behind head so the slot is guaranteed published.
    uint64_t targetSlot = pub - 2ULL;
    int64_t start = (int64_t)targetSlot * (int64_t)ctx->blockFrames;

    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mIOCycleCounter = iter + 1ULL;
    cycle.mNominalIOBufferFrameSize = ctx->blockFrames;
    cycle.mInputTime.mSampleTime = (Float64)start;
    cycle.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;

    OSStatus err = (*ctx->driver)->DoIOOperation(
        ctx->driver, kAFObjectDevice, kAFObjectStreamInput, 1U,
        kAudioServerPlugInIOOperationReadInput, ctx->blockFrames, &cycle, buf,
        NULL);
    if (err != noErr) {
      atomic_fetch_add_explicit(&ctx->errors, 1ULL, memory_order_relaxed);
      continue;
    }

    // Strict accounting: must be EITHER 100% exact zero-fill (only if writer
    // wrapped past) OR 100% exact expected pattern across EVERY frame & channel.
    // Partial zero-fills or mixed samples count as errors!
    bool allZero = true;
    for (uint32_t i = 0; i < ctx->blockFrames * ctx->channels; i++) {
      if (buf[i] != 0.0f) {
        allZero = false;
        break;
      }
    }
    if (allZero) {
      atomic_fetch_add_explicit(&ctx->zeroFills, 1ULL, memory_order_relaxed);
    } else {
      bool blockOk = true;
      for (uint32_t f = 0; f < ctx->blockFrames; f++) {
        for (uint32_t c = 0; c < ctx->channels; c++) {
          float got = buf[(size_t)f * ctx->channels + c];
          float exp = pattern_sample(start + f, c);
          if (fabsf(got - exp) > 1e-6f) {
            blockOk = false;
            atomic_fetch_add_explicit(&ctx->errors, 1ULL, memory_order_relaxed);
          }
        }
      }
      if (blockOk) {
        atomic_fetch_add_explicit(&ctx->verifiedBlocks, 1ULL,
                                  memory_order_relaxed);
      }
    }
  }
  free(buf);
  return NULL;
}

// ============================================================================
// Test Suites
// ============================================================================

typedef struct {
  AFTransportHeader *hdr;
  _Atomic bool stop;
} ResetRaceCtx;

static void *concurrent_reset_thread(void *arg) {
  ResetRaceCtx *ctx = (ResetRaceCtx *)arg;
  while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
    atomic_fetch_add_explicit(&ctx->hdr->generation, 1ULL, memory_order_acq_rel);
    sched_yield();
  }
  return NULL;
}

static void test_driver_lifecycle_properties_and_clock(void) {
  // Wrong UUID rejected
  CFUUIDRef badUUID = CFUUIDGetConstantUUIDWithBytes(
      NULL, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16);
  CHECK(AudioflowDriverCreate(NULL, badUUID) == NULL, "reject wrong type UUID");

  AudioServerPlugInDriverRef drv =
      (AudioServerPlugInDriverRef)AudioflowDriverCreate(
          NULL, kAudioServerPlugInTypeUUID);
  CHECK(drv != NULL, "create driver");

  // QueryInterface + AddRef + Release
  void *qi = NULL;
  CHECK((*drv)->QueryInterface(drv, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &qi) == S_OK && qi == drv,
        "QI driver interface");
  CHECK((*drv)->Release(drv) == 1U, "release QI ref");
  CHECK((*drv)->QueryInterface(drv, CFUUIDGetUUIDBytes(badUUID), &qi) == E_NOINTERFACE,
        "reject unknown interface UUID");

  FakeClock clock = {0};
  atomic_init(&clock.ticks, 1000000000ULL); // 1.0s initial tick (1:1 ns)
  af_driver_set_clock_provider(drv, fake_clock_now, 1U, 1U, &clock);

  FakeHost host;
  memset(&host, 0, sizeof(host));
  host.iface.PropertiesChanged = fake_properties_changed;
  host.iface.CopyFromStorage = fake_copy_from_storage;
  host.iface.WriteToStorage = fake_write_to_storage;
  host.iface.DeleteFromStorage = fake_delete_from_storage;
  host.iface.RequestDeviceConfigurationChange = fake_request_config_change;
  host.driver = drv;

  CHECK((*drv)->Initialize(drv, &host.iface) == noErr, "Initialize");

  // Verify ZeroTimeStampPeriod >= 10923 SDK minimum (we report 16384)
  AudioObjectPropertyAddress addr = {kAudioDevicePropertyZeroTimeStampPeriod,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  UInt32 sz = 0, ztsPeriod = 0;
  CHECK((*drv)->HasProperty(drv, kAFObjectDevice, 0, &addr), "has ZTS period");
  CHECK((*drv)->GetPropertyDataSize(drv, kAFObjectDevice, 0, &addr, 0, NULL, &sz) == noErr && sz == sizeof(UInt32),
        "ZTS size");
  CHECK((*drv)->GetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sz, &sz, &ztsPeriod) == noErr,
        "ZTS read");
  CHECK(ztsPeriod == 16384U && ztsPeriod >= 10923U, "ZTS >= 10923");

  // Bad buffer size rejected
  CHECK((*drv)->GetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, 2, &sz, &ztsPeriod) == kAudioHardwareBadPropertySizeError,
        "reject undersized buffer");

  // Invalid object ID rejected
  CHECK(!(*drv)->HasProperty(drv, 999U, 0, &addr), "reject invalid object");

  // BufferFrameSizeRange = 14..4096
  addr.mSelector = AF_PROP_BUFFER_FRAME_SIZE_RANGE;
  AudioValueRange bRange = {0, 0};
  sz = sizeof(bRange);
  CHECK((*drv)->GetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sz, &sz, &bRange) == noErr,
        "buffer range");
  CHECK(bRange.mMinimum == 14.0 && bRange.mMaximum == 4096.0, "14..4096 range");

  // UID translation
  addr.mSelector = kAudioPlugInPropertyTranslateUIDToDevice;
  CFStringRef uid = CFSTR("io.github.jts-nyc.Audioflow.HAL.Device");
  AudioObjectID foundID = kAudioObjectUnknown;
  sz = sizeof(foundID);
  CHECK((*drv)->GetPropertyData(drv, kAFObjectPlugIn, 0, &addr, sizeof(uid), &uid, sz, &sz, &foundID) == noErr &&
            foundID == kAFObjectDevice,
        "translate UID");

  // Multi-client StartIO / StopIO + persistent clock seed across restart
  AudioServerPlugInClientInfo c1 = {101U, 1234, true, CFSTR("com.test.c1")};
  AudioServerPlugInClientInfo c2 = {102U, 1235, true, CFSTR("com.test.c2")};
  CHECK((*drv)->AddDeviceClient(drv, kAFObjectDevice, &c1) == noErr, "add c1");
  CHECK((*drv)->AddDeviceClient(drv, kAFObjectDevice, &c2) == noErr, "add c2");
  CHECK((*drv)->StartIO(drv, kAFObjectDevice, 101U) == noErr, "start c1");
  CHECK((*drv)->StartIO(drv, kAFObjectDevice, 102U) == noErr, "start c2");

  // Advance clock by 2.5 seconds @ 48 kHz = 120,000 samples -> floor(120000/16384)*16384 = 7*16384 = 114688
  atomic_store_explicit(&clock.ticks, 3500000000ULL, memory_order_release);
  Float64 s1 = 0;
  UInt64 h1 = 0, seed1 = 0;
  CHECK((*drv)->GetZeroTimeStamp(drv, kAFObjectDevice, 101U, &s1, &h1, &seed1) == noErr,
        "ZTS 1");
  CHECK(s1 == 114688.0 && seed1 == 1ULL, "ZTS 1 exact multiple of 16384");

  // Stop both clients, advance time, restart client 1 -> seed preserved (deterministic epoch!)
  CHECK((*drv)->StopIO(drv, kAFObjectDevice, 101U) == noErr, "stop c1");
  CHECK((*drv)->StopIO(drv, kAFObjectDevice, 102U) == noErr, "stop c2");
  CHECK((*drv)->StopIO(drv, kAFObjectDevice, 102U) != noErr, "double stop rejected");

  atomic_store_explicit(&clock.ticks, 5000000000ULL, memory_order_release); // 4.0s = 192000 samples -> 11*16384 = 180224
  CHECK((*drv)->StartIO(drv, kAFObjectDevice, 101U) == noErr, "restart c1");
  Float64 s2 = 0;
  UInt64 h2 = 0, seed2 = 0;
  CHECK((*drv)->GetZeroTimeStamp(drv, kAFObjectDevice, 101U, &s2, &h2, &seed2) == noErr,
        "ZTS 2 after restart");
  CHECK(s2 == 180224.0 && seed2 == seed1, "seed preserved across restart (0 random offset)");

  // Configuration change: 48 kHz -> 96 kHz (performed)
  addr.mSelector = kAudioDevicePropertyNominalSampleRate;
  Float64 rate96 = 96000.0;
  CHECK((*drv)->SetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sizeof(rate96), &rate96) == noErr,
        "request 96 kHz");
  Float64 readRate = 0;
  sz = sizeof(readRate);
  CHECK((*drv)->GetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sz, &sz, &readRate) == noErr &&
            readRate == 96000.0,
        "96 kHz applied");
  CHECK(atomic_load(&host.propertiesChangedCount) >= 3U, "PropertiesChanged notified");

  // Verify clockSeed incremented on real rate change
  CHECK((*drv)->GetZeroTimeStamp(drv, kAFObjectDevice, 101U, &s2, &h2, &seed2) == noErr &&
            seed2 == seed1 + 1ULL,
        "clockSeed bumped on rate change");

  // Configuration change: 96 kHz -> 44.1 kHz (aborted -> remains 96 kHz, no leak!)
  host.autoAbortNextChange = true;
  Float64 rate44 = 44100.0;
  CHECK((*drv)->SetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sizeof(rate44), &rate44) == noErr,
        "abort 44.1 kHz");
  CHECK((*drv)->GetPropertyData(drv, kAFObjectDevice, 0, &addr, 0, NULL, sz, &sz, &readRate) == noErr &&
            readRate == 96000.0,
        "aborted change left 96 kHz intact");

  // Duplicate reads & WriteMix -> ReadInput duplex check
  AFTransportMapping inMap, outMap;
  CHECK(af_transport_create_heap(&inMap, 8U, 64U, 256U, 96000.0, 0ULL, 0LL), "inMap");
  CHECK(af_transport_create_heap(&outMap, 8U, 64U, 256U, 96000.0, 0ULL, 0LL), "outMap");
  AFTransportHeader *inHdr = (AFTransportHeader *)inMap.base;
  AFTransportHeader *outHdr = (AFTransportHeader *)outMap.base;
  af_transport_writer_attach(inHdr, 1ULL, 0ULL, 0LL, false);
  af_transport_writer_attach(outHdr, 1ULL, 0ULL, 0LL, false);
  af_driver_attach_transports(drv, inHdr, outHdr);

  float tx[32 * 8], rxA[32 * 8], rxB[32 * 8];
  for (uint32_t f = 0; f < 32U; f++) {
    for (uint32_t c = 0; c < 8U; c++) {
      tx[f * 8U + c] = pattern_sample(1000 + f, c);
    }
  }
  CHECK(af_transport_write(inHdr, 1000LL, 5555ULL, tx, 32U), "write slot");

  AudioServerPlugInIOCycleInfo cycle;
  memset(&cycle, 0, sizeof(cycle));
  cycle.mNominalIOBufferFrameSize = 32U;
  cycle.mInputTime.mSampleTime = 1000.0;
  cycle.mOutputTime.mSampleTime = 1000.0;
  cycle.mOutputTime.mHostTime = 5555ULL;

  // Read same interval twice -> bit-for-bit identical PCM!
  CHECK((*drv)->DoIOOperation(drv, kAFObjectDevice, kAFObjectStreamInput, 101U,
                              kAudioServerPlugInIOOperationReadInput, 32U, &cycle, rxA, NULL) == noErr,
        "ReadInput A");
  CHECK((*drv)->DoIOOperation(drv, kAFObjectDevice, kAFObjectStreamInput, 102U,
                              kAudioServerPlugInIOOperationReadInput, 32U, &cycle, rxB, NULL) == noErr,
        "ReadInput B");
  CHECK(memcmp(rxA, tx, sizeof(tx)) == 0 && memcmp(rxA, rxB, sizeof(tx)) == 0,
        "duplicate reads bit-for-bit identical");

  // WriteMix -> verify outHdr captured exact frames
  CHECK((*drv)->DoIOOperation(drv, kAFObjectDevice, kAFObjectStreamOutput, 101U,
                              kAudioServerPlugInIOOperationWriteMix, 32U, &cycle, tx, NULL) == noErr,
        "WriteMix");
  memset(rxB, 0, sizeof(rxB));
  CHECK(af_transport_read(outHdr, 1000LL, 32U, 0ULL, false, rxB, NULL) == 32U &&
            memcmp(rxB, tx, sizeof(tx)) == 0,
        "WriteMix round-trip exact");

  // Writer detach -> ReadInput must fill exact zeros (never stale replay!)
  af_transport_writer_detach(inHdr);
  memset(rxA, 0x55, sizeof(rxA));
  CHECK((*drv)->DoIOOperation(drv, kAFObjectDevice, kAFObjectStreamInput, 101U,
                              kAudioServerPlugInIOOperationReadInput, 32U, &cycle, rxA, NULL) == noErr,
        "ReadInput detached");
  for (size_t i = 0; i < 32U * 8U; i++) {
    CHECK(rxA[i] == 0.0f, "detached writer yields exact zeros");
  }

  // Concurrent TSan/ASan stress: 1 writer + 2 concurrent HAL readers at 16 frames
  AFTransportMapping stressMap;
  CHECK(af_transport_create_heap(&stressMap, 8U, 16U, 1024U, 48000.0, 0ULL, 0LL),
        "stressMap");
  AFTransportHeader *stressHdr = (AFTransportHeader *)stressMap.base;
  af_transport_writer_attach(stressHdr, 2ULL, 0ULL, 0LL, false);
  af_driver_attach_transports(drv, stressHdr, NULL);

  StressCtx sctx = {.driver = drv,
                    .transport = stressHdr,
                    .channels = 8U,
                    .blockFrames = 16U,
                    .totalBlocks = 6000U};
  atomic_init(&sctx.writerDone, false);
  atomic_init(&sctx.verifiedBlocks, 0ULL);
  atomic_init(&sctx.writeFailures, 0ULL);
  atomic_init(&sctx.zeroFills, 0ULL);
  atomic_init(&sctx.errors, 0ULL);

  pthread_t tw, tr1, tr2;
  CHECK(pthread_create(&tw, NULL, stress_writer_thread, &sctx) == 0, "spawn writer");
  CHECK(pthread_create(&tr1, NULL, stress_reader_thread, &sctx) == 0, "spawn r1");
  CHECK(pthread_create(&tr2, NULL, stress_reader_thread, &sctx) == 0, "spawn r2");
  pthread_join(tw, NULL);
  pthread_join(tr1, NULL);
  pthread_join(tr2, NULL);
  CHECK(atomic_load(&sctx.errors) == 0ULL, "zero concurrent transport errors");
  CHECK(atomic_load(&sctx.writeFailures) == 0ULL, "zero writer lease failures");
  CHECK(atomic_load(&sctx.verifiedBlocks) >= 1000ULL, "readers verified >= 1000 exact blocks");

  // Variable-sized block lookup: 256-frame slots written with 32-frame blocks,
  // reading 12 blocks behind newest (would fail under uniform slotFrames estimate!).
  AFTransportMapping varMap;
  CHECK(af_transport_create_heap(&varMap, 2U, 256U, 128U, 48000.0, 0ULL, 0LL), "varMap");
  AFTransportHeader *varHdr = (AFTransportHeader *)varMap.base;
  af_transport_writer_attach(varHdr, 3ULL, 0ULL, 0LL, false);
  float shortTx[32 * 2], shortRx[32 * 2];
  for (int blk = 0; blk < 20; blk++) {
    int64_t s0 = (int64_t)blk * 32LL;
    for (int f = 0; f < 32; f++) {
      shortTx[f * 2] = pattern_sample(s0 + f, 0);
      shortTx[f * 2 + 1] = pattern_sample(s0 + f, 1);
    }
    CHECK(af_transport_write(varHdr, s0, (uint64_t)blk, shortTx, 32U), "short write into 256-slot");
  }
  // Read block 4 (16 slots behind newest) and an unaligned span across blocks 7 & 8!
  CHECK(af_transport_read(varHdr, 4LL * 32LL, 32U, 0ULL, false, shortRx, NULL) == 32U,
        "binary search finds short block 16 slots back");
  for (int f = 0; f < 32; f++) {
    CHECK(fabsf(shortRx[f * 2] - pattern_sample(4 * 32 + f, 0)) < 1e-6f, "short block exact");
  }
  CHECK(af_transport_read(varHdr, 7LL * 32LL + 16LL, 32U, 0ULL, false, shortRx, NULL) == 32U,
        "unaligned read spanning two short slots");
  for (int f = 0; f < 32; f++) {
    CHECK(fabsf(shortRx[f * 2] - pattern_sample(7 * 32 + 16 + f, 0)) < 1e-6f, "unaligned exact");
  }
  // Repeated sample-0 write (backward seek): second write must advance generation
  // and win on read (never replaying the first stale block at sample 0!).
  float blkA[32 * 2], blkB[32 * 2];
  for (int i = 0; i < 64; i++) {
    blkA[i] = 0.25f;
    blkB[i] = -0.75f;
  }
  uint64_t genBefore = atomic_load(&varHdr->generation);
  CHECK(af_transport_write(varHdr, 0LL, 1000ULL, blkA, 32U), "write blkA at 0");
  uint64_t genAfterA = atomic_load(&varHdr->generation);
  CHECK(genAfterA > genBefore, "backward seek to 0 advanced generation");
  CHECK(af_transport_write(varHdr, 0LL, 2000ULL, blkB, 32U), "write blkB at 0");
  uint64_t genAfterB = atomic_load(&varHdr->generation);
  CHECK(genAfterB > genAfterA, "repeated write at 0 advanced generation");
  CHECK(af_transport_read(varHdr, 0LL, 32U, 0ULL, false, shortRx, NULL) == 32U,
        "read sample 0 after overwrite");
  for (int i = 0; i < 64; i++) {
    CHECK(fabsf(shortRx[i] - (-0.75f)) < 1e-6f, "newest write at sample 0 wins (no stale replay)");
  }

  // P1 #3 regression: Checked backward write MUST NOT cross a concurrent reset!
  // Write valid block at sample 0 with pinnedGen, simulate concurrent reset
  // advancing hdr->generation, then attempt checked backward write at sample 0
  // with stale pinnedGen: MUST return false, MUST NOT advance generation past
  // resetGen, and reader MUST receive silence (zero stale PCM).
  uint64_t pinnedGen = atomic_load_explicit(&varHdr->generation, memory_order_acquire);
  CHECK(af_transport_write_checked(varHdr, 0LL, 3000ULL, blkA, 32U, &pinnedGen),
        "checked backward write with live gen succeeds and updates pinnedGen");
  CHECK(pinnedGen == atomic_load_explicit(&varHdr->generation, memory_order_acquire),
        "pinnedGen updated after self-bump");
  uint64_t staleGen = pinnedGen;
  uint64_t resetGen =
      atomic_fetch_add_explicit(&varHdr->generation, 1ULL, memory_order_acq_rel) + 1ULL;
  CHECK(!af_transport_write_checked(varHdr, 0LL, 4000ULL, blkB, 32U, &staleGen),
        "checked backward write rejects stale generation across reset");
  CHECK(atomic_load_explicit(&varHdr->generation, memory_order_acquire) == resetGen,
        "stale checked backward write did NOT double-advance generation past reset");
  CHECK(af_transport_read(varHdr, 0LL, 32U, 0ULL, false, shortRx, NULL) == 0U,
        "reader gets 0 frames (silence) after reset, no stale PCM published");
  for (int i = 0; i < 64; i++) {
    CHECK(shortRx[i] == 0.0f, "silence after reset");
  }

  // Concurrent TSan stress: writer repeatedly performs checked backward writes
  // at sample 0 while a concurrent reset thread bumps hdr->generation.
  ResetRaceCtx rrCtx = {.hdr = varHdr};
  atomic_init(&rrCtx.stop, false);
  pthread_t rrThread;
  CHECK(pthread_create(&rrThread, NULL, concurrent_reset_thread, &rrCtx) == 0,
        "spawn concurrent reset thread");
  for (int iter = 0; iter < 4000; iter++) {
    uint64_t g = atomic_load_explicit(&varHdr->generation, memory_order_acquire);
    uint64_t gCopy = g;
    bool ok = af_transport_write_checked(varHdr, 0LL, (uint64_t)iter, blkA, 32U,
                                         &gCopy);
    if (ok) {
      CHECK(gCopy >= g && gCopy <= g + 1ULL,
            "checked backward write advanced generation by at most 1");
    }
  }
  atomic_store_explicit(&rrCtx.stop, true, memory_order_release);
  pthread_join(rrThread, NULL);
  af_transport_close(&varMap, false);

  // Clean teardown
  af_driver_attach_transports(drv, NULL, NULL);
  CHECK((*drv)->RemoveDeviceClient(drv, kAFObjectDevice, &c1) == noErr, "remove c1");
  CHECK((*drv)->RemoveDeviceClient(drv, kAFObjectDevice, &c2) == noErr, "remove c2");
  CHECK((*drv)->Release(drv) == 0U, "final driver release");

  af_transport_close(&inMap, false);
  af_transport_close(&outMap, false);
  af_transport_close(&stressMap, false);

  // Verify POSIX SHM create/open/unlink with owner-only short name (<= 30 chars)
  char shmName[32];
  snprintf(shmName, sizeof(shmName), "/af_h_%d", (int)getpid() % 100000);
  AFTransportMapping shmWriter, shmReader;
  CHECK(af_transport_shm_create(&shmWriter, shmName, 2U, 32U, 64U, 48000.0, 0ULL, 0LL),
        "shm create");
  CHECK(af_transport_shm_open(&shmReader, shmName), "shm open");
  af_transport_writer_attach((AFTransportHeader *)shmWriter.base, 99ULL, 0ULL, 0LL, false);
  float pairIn[64], pairOut[64];
  for (int i = 0; i < 64; i++) pairIn[i] = (float)(i + 1) * 0.01f;
  CHECK(af_transport_write((AFTransportHeader *)shmWriter.base, 0LL, 100ULL, pairIn, 32U),
        "shm write");
  CHECK(af_transport_read((AFTransportHeader *)shmReader.base, 0LL, 32U, 0ULL, false, pairOut, NULL) == 32U &&
            memcmp(pairIn, pairOut, sizeof(pairIn)) == 0,
        "shm read exact");
  af_transport_close(&shmReader, false);
  af_transport_close(&shmWriter, true);

  printf("[PASS] HAL driver COM/properties/clock/config/concurrent-stress/SHM\n");
}

static void switch_flush_cb(void *ctx) {
  int *flushed = (int *)ctx;
  (*flushed)++;
}

static void test_privacy_safe_switch(void) {
  const uint32_t blockSizes[] = {14U, 16U, 32U, 64U, 512U};
  for (size_t bi = 0; bi < sizeof(blockSizes) / sizeof(blockSizes[0]); bi++) {
    uint32_t blk = blockSizes[bi];
    int flushed = 0;
    AFSwitchState sw;
    af_switch_init(&sw, 2U, 96U, 32U, 1ULL, switch_flush_cb, &flushed);

    // Distinct constant signatures: A = +0.5, B = -0.25.
    // Because A > 0 and B < 0, any output > 0 is strictly A, < 0 is strictly B,
    // and any sample combining A and B or leaping from >0 to <0 without >=32 exact
    // zero samples violates the privacy boundary!
    float *inA = (float *)calloc(blk * 2U, sizeof(float));
    float *inB = (float *)calloc(blk * 2U, sizeof(float));
    float *out = (float *)calloc(blk * 2U, sizeof(float));
    for (uint32_t i = 0; i < blk * 2U; i++) {
      inA[i] = 0.5f;
      inB[i] = -0.25f;
    }

    int64_t pos = 0;
    int zeroRunBetween = 0;
    bool seenB = false;
    bool inGap = false;
    float prev = 0.5f;
    float maxJump = 0.0f;

    for (uint32_t step = 0; step < 80U; step++) {
      if (step == 3U) {
        CHECK(af_switch_request(&sw, 2ULL, pos), "switch request");
      }
      if (sw.privacyBoundaryCommitted) {
        af_switch_set_source_b_status(&sw, true, false);
      }
      af_switch_process(&sw, pos, inA, inB, out, blk);
      for (uint32_t f = 0; f < blk; f++) {
        float v = out[f * 2U];
        float jump = fabsf(v - prev);
        if (jump > maxJump)
          maxJump = jump;
        prev = v;

        if (v > 0.0f) {
          CHECK(!seenB && !inGap, "A never appears after zero barrier or B");
        } else if (v == 0.0f) {
          if (!seenB) {
            inGap = true;
            zeroRunBetween++;
          }
        } else {
          CHECK(inGap && zeroRunBetween >= 32, "at least 32 exact zero samples before B");
          CHECK(flushed == 1, "state flushed before B enters");
          seenB = true;
        }
      }
      pos += blk;
    }
    CHECK(seenB && sw.phase == AF_SWITCH_B_ACTIVE, "switch reached B active");
    CHECK(sw.mixedSamples == 0ULL && sw.flushCount == 1ULL, "zero mixed samples");
    // Raised cosine of 96 samples with peak 0.5 has max step ~0.5*pi/96 ~= 0.0164
    CHECK(maxJump < 0.025f, "click-free raised-cosine transition");
    free(inA);
    free(inB);
    free(out);
  }

  // Verify failure of B after retirement stays strictly silent (never returns to A!)
  int flushedFail = 0;
  AFSwitchState swFail;
  af_switch_init(&swFail, 2U, 64U, 32U, 10ULL, switch_flush_cb, &flushedFail);
  float aBlk[128 * 2], bBlk[128 * 2], outBlk[128 * 2];
  for (int i = 0; i < 256; i++) {
    aBlk[i] = 0.8f;
    bBlk[i] = -0.8f;
  }
  af_switch_request(&swFail, 11ULL, 0LL);
  af_switch_set_source_b_status(&swFail, false, true);
  af_switch_process(&swFail, 0LL, aBlk, bBlk, outBlk, 128U);
  af_switch_process(&swFail, 128LL, aBlk, bBlk, outBlk, 128U);
  CHECK(swFail.phase == AF_SWITCH_SILENT_FAIL && flushedFail == 1, "entered silent fail");
  for (int i = 0; i < 256; i++) {
    CHECK(outBlk[i] == 0.0f, "failed B stays strictly silent");
  }

  printf("[PASS] Privacy-safe source switching (0 mixed frames, click-free, fail-silent)\n");
}

static void test_live_pll_asrc(void) {
  // 1. Common-clock bypass -> bit-for-bit exact pass-through, 0 latency
  AFPLL bypass;
  af_pll_init(&bypass, 2U, 48000.0, 48000.0, 0.0, true);
  float in[64], out[64];
  for (int i = 0; i < 64; i++) in[i] = sinf((float)i * 0.17f);
  CHECK(af_pll_push(&bypass, in, 32U), "bypass push");
  CHECK(af_pll_pull(&bypass, out, 32U) == 32U, "bypass pull");
  CHECK(memcmp(in, out, sizeof(in)) == 0, "bypass bit-for-bit exact");

  // 2. Sustained 30-second (45,000 blocks @ 32 frames / 48 kHz) independent-clock
  // tests covering:
  //   - +50 ppm & -50 ppm with feedforward (targetFill=48)
  //   - sinusoidal +-40 ppm thermal drift without feedforward (targetFill=48)
  //   - extreme -500 ppm & +500 ppm at minimum 24-frame target WITHOUT feedforward!
  const struct {
    double ppm;
    double targetFill;
    bool sinusoidal;
    bool useFeedforward;
  } pllCases[5] = {
      {50.0, 48.0, false, true},
      {-50.0, 48.0, false, true},
      {40.0, 48.0, true, false},
      {-500.0, 24.0, false, false},
      {500.0, 24.0, false, false},
  };
  double finalFillLast = 0.0;
  for (int ci = 0; ci < 5; ci++) {
    AFPLL pll;
    double target = pllCases[ci].targetFill;
    af_pll_init(&pll, 2U, 48000.0, 48000.0, target, false);
    if (pllCases[ci].useFeedforward) {
      af_pll_update_feedforward(&pll, 1.0 + pllCases[ci].ppm * 1e-6);
    }

    double prodPhase = 0.0;
    int64_t prodSamples = 0;
    const double freq = 1000.0;
    float tx[128 * 2], rx[32 * 2];

    // Prime so even at -500 ppm (31 frames pushed on block 0), writeFrame >= target + 32 + 8.
    int prime = (int)target + 9;
    for (int i = 0; i < prime; i++) {
      float s = (float)sin(2.0 * M_PI * freq * (double)prodSamples / 48000.0);
      tx[i * 2] = s;
      tx[i * 2 + 1] = -s;
      prodSamples++;
    }
    af_pll_push(&pll, tx, (uint32_t)prime);

    double maxSymErr = 0.0;
    double minFill = 1e9, maxFill = -1e9;
    const int totalBlocks = 45000; // 30.0 seconds @ 48 kHz / 32 frames
    for (int blk = 0; blk < totalBlocks; blk++) {
      double ppm = pllCases[ci].sinusoidal
                       ? (pllCases[ci].ppm * sin(2.0 * M_PI * (double)blk / 15000.0))
                       : pllCases[ci].ppm;
      double trueRatio = 1.0 + ppm * 1e-6;
      prodPhase += 32.0 * trueRatio;
      uint32_t toPush = (uint32_t)floor(prodPhase);
      prodPhase -= (double)toPush;
      for (uint32_t i = 0; i < toPush; i++) {
        float s = (float)sin(2.0 * M_PI * freq * (double)prodSamples / (48000.0 * trueRatio));
        tx[i * 2] = s;
        tx[i * 2 + 1] = -s;
        prodSamples++;
      }
      af_pll_push(&pll, tx, toPush);
      uint32_t got = af_pll_pull(&pll, rx, 32U);
      CHECK(got == 32U, "PLL sustained 30s zero underflows");
      double postFill = af_pll_fill_frames(&pll);
      if (blk > 1500) {
        if (postFill < minFill) minFill = postFill;
        if (postFill > maxFill) maxFill = postFill;
        for (uint32_t i = 0; i < 32U; i++) {
          double symErr = fabs((double)rx[i * 2] + (double)rx[i * 2 + 1]);
          if (symErr > maxSymErr) maxSymErr = symErr;
          CHECK(fabsf(rx[i * 2]) <= 1.005f, "PLL amplitude bounded");
        }
      }
    }
    finalFillLast = af_pll_fill_frames(&pll);
    CHECK(pll.underflows == 0ULL && pll.overruns == 0ULL, "PLL 30s 0 underflows/overruns");
    CHECK(minFill >= target - 6.0 && maxFill <= target + 6.0,
          "PLL post-pull fill stays tightly locked around target");
    CHECK(maxSymErr < 1e-5, "PLL stereo phase coherent");
  }

  printf("[PASS] Live fractional-delay PLL ASRC (bypass exact; 5x30s +50/-50/sinusoidal/-500/+500 ppm @ 24-48f locked fill=%.2f, 0 drops)\n",
         finalFillLast);
}

int main(void) {
  test_driver_lifecycle_properties_and_clock();
  test_privacy_safe_switch();
  test_live_pll_asrc();
  printf("ALL DRIVER HARNESS CHECKS PASSED.\n");
  return 0;
}
