// Test-only direct HAL control. Never read the default input or a microphone.
// Supports optional requested buffer size as argv[1] and capture seconds as argv[2].
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
enum { BLOCKS = 131072, FRAMES = 4000000 };
typedef struct {
  uint64_t time;
  uint64_t tick;
  uint32_t first, n;
  double sample;
} Block;
static float pcm[FRAMES];
static Block blocks[BLOCKS];
static uint32_t n, used;
static _Atomic int failed;
static OSStatus input(AudioDeviceID id, const AudioTimeStamp *now,
                      const AudioBufferList *list, const AudioTimeStamp *t,
                      AudioBufferList *out, const AudioTimeStamp *unused,
                      void *ctx) {
  const uint64_t tick = mach_absolute_time();
  const uint64_t wall = clock_gettime_nsec_np(CLOCK_REALTIME);
  if (!list || !t || !(t->mFlags & kAudioTimeStampSampleTimeValid) ||
      list->mNumberBuffers != 1 || !list->mBuffers[0].mData ||
      list->mBuffers[0].mNumberChannels != 2) {
    atomic_store(&failed, 1);
    return 0;
  }
  const AudioBuffer *b = list->mBuffers;
  uint32_t count = b->mDataByteSize / sizeof(float) / 2;
  if (!count || used + count > FRAMES || n == BLOCKS) {
    atomic_store(&failed, 2);
    return 0;
  }
  if (n && fabs(t->mSampleTime - blocks[n - 1].sample - blocks[n - 1].n) > 0.5)
    atomic_store(&failed, 3);
  blocks[n++] = (Block){wall, tick, used, count, t->mSampleTime};
  const float *src = b->mData;
  for (uint32_t i = 0; i < count; i++)
    pcm[used++] = src[2 * i];
  return 0;
}
int main(int argc, char **argv) {
  UInt32 reqFrames = argc >= 2 ? (UInt32)atoi(argv[1]) : 0;
  int tenths = argc >= 3 ? atoi(argv[2]) * 100 : 1600;
  if (tenths < 100 || tenths > 6000)
    tenths = 1600;
  CFStringRef uid = CFSTR("io.github.jts-nyc.Audioflow.Input");
  AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslateUIDToDevice,
                                  kAudioObjectPropertyScopeGlobal, 0};
  AudioDeviceID device = 0;
  UInt32 size = sizeof(device);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(uid),
                                 &uid, &size, &device) ||
      !device)
    return 1;
  if (reqFrames > 0) {
    a = (AudioObjectPropertyAddress){kAudioDevicePropertyBufferFrameSize,
                                     kAudioObjectPropertyScopeGlobal, 0};
    AudioObjectSetPropertyData(device, &a, 0, NULL, sizeof(reqFrames),
                               &reqFrames);
  }
  AudioStreamBasicDescription f = {0};
  size = sizeof(f);
  a = (AudioObjectPropertyAddress){kAudioDevicePropertyStreamFormat,
                                   kAudioDevicePropertyScopeInput, 0};
  if (AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &f) ||
      !(f.mFormatFlags & kAudioFormatFlagIsFloat) || f.mBitsPerChannel != 32 ||
      f.mChannelsPerFrame != 2 || f.mSampleRate < 8000 ||
      f.mSampleRate > 192000)
    return 2;
  AudioDeviceIOProcID callback;
  if (AudioDeviceCreateIOProcID(device, input, NULL, &callback) ||
      AudioDeviceStart(device, callback))
    return 3;
  for (int i = 0; i < tenths && !atomic_load(&failed); i++)
    usleep(10000);
  AudioDeviceStop(device, callback);
  AudioDeviceDestroyIOProcID(device, callback);
  printf("direct frames %u blocks %u status %d\n", used, n,
         atomic_load(&failed));
  if (!used || atomic_load(&failed))
    return 4;
  FILE *raw = fopen("frames.f32", "wbx");
  if (!raw || fwrite(pcm, sizeof(float), used, raw) != used || fclose(raw))
    return 5;
  mach_timebase_info_data_t base;
  mach_timebase_info(&base);
  FILE *log = fopen("events.csv", "wx");
  if (!log)
    return 6;
  for (uint32_t i = 0; i < n; i++)
    fprintf(log, "%u,%.9f,%u,0,0,%.0f,%llu,%u,%u\n", blocks[i].first,
            blocks[i].time * 1e-9, blocks[i].n, f.mSampleRate,
            (unsigned long long)blocks[i].tick, base.numer, base.denom);
  return fclose(log) != 0;
}
