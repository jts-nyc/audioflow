#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct AFRing AFRing;
// One entry for each accepted Core Audio block. frame counts retained PCM,
// sample is the device's sample position and host is in Mach absolute ticks.
typedef struct {
  uint64_t frame, host;
  double sample;
  uint32_t frames, flags;
} AFStamp;
uint32_t af_read_stamps(AFRing *ring, AFStamp *dst, uint32_t count);
uint64_t af_lost_stamps(AFRing *ring);
AFRing *af_create(uint32_t channels, uint32_t capacity);
AFRing *af_create_sized(uint32_t channels, uint32_t capacity,
                        uint32_t stampCapacity);
void af_destroy(AFRing *ring);
bool af_ring_mlocked(const AFRing *ring);
uint32_t af_read(AFRing *ring, float *dst, uint32_t frames);
uint64_t af_drops(AFRing *ring);
uint64_t af_origin(AFRing *ring);
OSStatus af_input(AudioDeviceID device, const AudioTimeStamp *now,
                  const AudioBufferList *input, const AudioTimeStamp *time,
                  AudioBufferList *output, const AudioTimeStamp *outTime,
                  void *context);
OSStatus af_attach(AudioDeviceID device, AFRing *ring,
                   AudioDeviceIOProcID *out);
uint64_t af_birth(int32_t pid);
void af_select(AFRing *ring, uint32_t sourceChannels, const uint32_t *indices);

// Synchronous auxiliary realtime DSP threads only (never async disk/UI drains).
typedef struct AFWorkgroupLease AFWorkgroupLease;
AFWorkgroupLease *af_workgroup_join(AudioDeviceID device);
void af_workgroup_leave(AFWorkgroupLease *lease);

// Offline analysis only. The output has searchCount - count + 1 entries.
int af_correlation(const float *reference, uint32_t count, const float *search,
                   uint32_t searchCount, double *scores);
