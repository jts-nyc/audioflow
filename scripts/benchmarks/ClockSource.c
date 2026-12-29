// A muted-only software timing fixture. Multiple processes address the same
// built-in output sample counter. This is not an acoustic loopback.
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <math.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <string.h>
#include <unistd.h>

typedef struct {
  uint64_t wall, entered, scheduled;
  int64_t sample;
  uint32_t count;
} Event;
static Event *events;
static size_t used, limit;
static volatile sig_atomic_t done;
static void stop(int signum) { done = 1; }
static AudioDeviceID device;
static _Atomic int bad;
static double firstSample, expected;
static uint64_t firstHost;
enum { LENGTH = 262144 };
static float probeData[LENGTH];

static UInt32 property(AudioDeviceID id, UInt32 name, UInt32 scope) {
  AudioObjectPropertyAddress a = {name, scope, 0};
  UInt32 result, size = sizeof(result);
  return AudioObjectGetPropertyData(id, &a, 0, NULL, &size, &result)
             ? UINT32_MAX
             : result;
}

static int allowSeparateDefault = 0;

static int safe(void) {
  AudioDeviceID d = property(1, kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioObjectPropertyScopeGlobal);
  int defaultOk = allowSeparateDefault ||
                  property(d, kAudioDevicePropertyMute,
                           kAudioObjectPropertyScopeOutput) == 1;
  return property(device, kAudioDevicePropertyMute,
                  kAudioObjectPropertyScopeOutput) == 1 &&
         defaultOk &&
         property(1, kAudioHardwarePropertyDefaultSystemOutputDevice,
                  kAudioObjectPropertyScopeGlobal) == device;
}

static OSStatus render(AudioDeviceID id, const AudioTimeStamp *now,
                       const AudioBufferList *in, const AudioTimeStamp *inTime,
                       AudioBufferList *out, const AudioTimeStamp *t,
                       void *context) {
  const uint64_t entered = mach_absolute_time();
  const uint64_t wall = clock_gettime_nsec_np(CLOCK_REALTIME);
  if (atomic_load(&bad))
    return 0;
  if (!t || !(t->mFlags & kAudioTimeStampHostTimeValid) || !out ||
      !out->mNumberBuffers || !(t->mFlags & kAudioTimeStampSampleTimeValid)) {
    atomic_store(&bad, 1);
    return 0;
  }
  if (!firstHost) {
    firstHost = t->mHostTime;
    firstSample = t->mSampleTime;
  } else if (fabs(expected - t->mSampleTime) > 0.5)
    atomic_store(&bad, 2);
  for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
    const AudioBuffer *buf = &out->mBuffers[b];
    if (!buf->mData || !buf->mNumberChannels) {
      atomic_store(&bad, 3);
      return 0;
    }
    UInt32 frames = buf->mDataByteSize / sizeof(float) / buf->mNumberChannels;
    expected = t->mSampleTime + frames;
    for (UInt32 i = 0; i < frames; i++) {
      float value = probeData[((int64_t)t->mSampleTime + i) & (LENGTH - 1)];
      for (UInt32 ch = 0; ch < buf->mNumberChannels; ch++)
        ((float *)buf->mData)[i * buf->mNumberChannels + ch] = value;
    }
  }
  if (events) {
    if (used >= limit) {
      atomic_store(&bad, 6);
      return 0;
    }
    events[used++] =
        (Event){wall, entered, t->mHostTime, (int64_t)t->mSampleTime,
                (uint32_t)(expected - t->mSampleTime)};
  }
  return 0;
}
int main(int argc, char **argv) {
  int argi = 1;
  if (argi < argc && strcmp(argv[argi], "--system-speaker") == 0) {
    allowSeparateDefault = 1;
    argi++;
  }
  int rem = argc - argi;
  if (rem < 1 || rem > 3)
    return 2;
  int verify = strcmp(argv[argi], "--check") == 0;
  int seconds = verify ? 1 : atoi(argv[argi]);
  if (seconds < 1 || seconds > 3600)
    return 2;
  device = property(1, kAudioHardwarePropertyDefaultSystemOutputDevice,
                    kAudioObjectPropertyScopeGlobal);
  if (!safe() || property(device, kAudioDevicePropertyTransportType,
                          kAudioObjectPropertyScopeGlobal) !=
                     kAudioDeviceTransportTypeBuiltIn) {
    fprintf(stderr, "Requires muted built-in alerts device (and muted default "
                    "unless --system-speaker is passed). No settings were changed.\n");
    return 3;
  }
  AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamFormat,
                                  kAudioDevicePropertyScopeOutput, 0};
  AudioStreamBasicDescription f = {0};
  UInt32 size = sizeof(f);
  if (AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &f) ||
      !(f.mFormatFlags & kAudioFormatFlagIsFloat) || f.mBitsPerChannel != 32)
    return 4;
  if (verify) {
    if (!allowSeparateDefault &&
        device != property(1, kAudioHardwarePropertyDefaultOutputDevice,
                           kAudioObjectPropertyScopeGlobal))
      return 9;
    printf("%.0f %u\n", f.mSampleRate,
           property(device, kAudioDevicePropertyBufferFrameSize,
                    kAudioObjectPropertyScopeGlobal));
    return 0;
  }
  // Fixed, broadband diagnostic sequence, smoothed and below -96 dBFS.
  unsigned state = rem == 3 ? (unsigned)atoi(argv[argi + 2]) : 145;
  const char *tracePath = rem >= 2 ? argv[argi + 1] : NULL;
  if (tracePath) {
    limit = 512 + (size_t)(seconds + 2) * 4096;
    events = calloc(limit, sizeof(Event));
    if (!events)
      return 6;
    for (size_t i = 0; i < limit; i += 64)
      events[i].count = 1;
  }
  signal(SIGTERM, stop);
  signal(SIGINT, stop);
  float previous = 0;
  for (int i = 0; i < LENGTH; i++) {
    state = 1664525u * state + 1013904223u;
    float v = (((double)state / 4294967296.0) - 0.5) * 0.00002;
    probeData[i] = (previous + v) * 0.5f;
    previous = v;
  }
  AudioDeviceIOProcID handle;
  if (AudioDeviceCreateIOProcID(device, render, NULL, &handle) != 0 ||
      AudioDeviceStart(device, handle) != 0)
    return 5;
  for (int i = 0; i < seconds * 50; i++) {
    if (!safe()) {
      atomic_store(&bad, 4);
      break;
    }
    usleep(20000);
    if (done || atomic_load(&bad))
      break;
  }
  AudioDeviceStop(device, handle);
  AudioDeviceDestroyIOProcID(device, handle);
  if (events) {
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    FILE *trace = fopen(tracePath, "wx");
    if (!trace)
      return 7;
    fprintf(trace, "sample,frames,callback_s,scheduled_s,tick\n");
    for (size_t i = 0; i < used; i++) {
      const Event *e = &events[i];
      double wall = e->wall * 1e-9;
      double delta = (double)((int64_t)e->scheduled - (int64_t)e->entered) *
                     base.numer / base.denom * 1e-9;
      fprintf(trace, "%lld,%u,%.9f,%.9f,%llu\n", e->sample, e->count, wall,
              wall + delta, e->entered);
    }
    if (fclose(trace))
      return 8;
    free(events);
  }
  printf("%.0f %.0f %llu %d\n", f.mSampleRate, firstSample,
         (unsigned long long)firstHost, atomic_load(&bad));
  return atomic_load(&bad) != 0;
}
