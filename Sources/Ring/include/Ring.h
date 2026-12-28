#pragma once
#include <CoreAudio/CoreAudio.h>

typedef struct AFRing AFRing;
AFRing *af_create(uint32_t channels, uint32_t capacity);
void af_destroy(AFRing *ring);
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
