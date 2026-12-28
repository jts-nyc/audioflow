#include "Ring.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// One HAL writer and one non-realtime reader. All counters are in frames.
struct AFRing {
  uint32_t channels, capacity, sourceChannels, indices[32];
  _Atomic uint64_t head, tail, dropped, origin;
  uint32_t stampCapacity;
  AFStamp *stamps;
  _Atomic uint64_t stampHead, stampTail, lostStamps;
  float data[];
};

AFRing *af_create(uint32_t channels, uint32_t capacity) {
  if (!channels || channels > 32 || !capacity)
    return NULL;
  AFRing *r =
      calloc(1, sizeof(AFRing) + (size_t)capacity * channels * sizeof(float));
  if (r) {
    r->channels = channels;
    r->capacity = capacity;
    // Independent SPSC queue. Even if a driver emits tiny blocks, missing
    // timing records must never block the producer or cause lost audio.
    r->stampCapacity = 64 + capacity / 16;
    r->stamps = calloc(r->stampCapacity, sizeof(AFStamp));
    if (!r->stamps) {
      free(r);
      return NULL;
    }
  }
  return r;
}
void af_select(AFRing *r, uint32_t sourceChannels, const uint32_t *indices) {
  r->sourceChannels = sourceChannels;
  memcpy(r->indices, indices, r->channels * sizeof(uint32_t));
}
void af_destroy(AFRing *r) {
  if (r)
    free(r->stamps);
  free(r);
}
uint64_t af_lost_stamps(AFRing *r) { return atomic_load(&r->lostStamps); }

static void stamp(AFRing *r, uint64_t frame, uint32_t frames,
                  const AudioTimeStamp *time) {
  if (!frames)
    return;
  uint64_t head = atomic_load_explicit(&r->stampHead, memory_order_relaxed);
  if (head - atomic_load_explicit(&r->stampTail, memory_order_acquire) >=
      r->stampCapacity) {
    atomic_fetch_add_explicit(&r->lostStamps, 1, memory_order_relaxed);
    return;
  }
  uint32_t flags = time ? time->mFlags : 0;
  uint64_t host = (flags & kAudioTimeStampHostTimeValid) ? time->mHostTime : 0;
  double sample =
      (flags & kAudioTimeStampSampleTimeValid) ? time->mSampleTime : 0;
  r->stamps[head % r->stampCapacity] =
      (AFStamp){frame, host, sample, frames, flags};
  atomic_store_explicit(&r->stampHead, head + 1, memory_order_release);
}

uint32_t af_read_stamps(AFRing *r, AFStamp *dst, uint32_t count) {
  uint64_t tail = atomic_load_explicit(&r->stampTail, memory_order_relaxed);
  uint64_t head = atomic_load_explicit(&r->stampHead, memory_order_acquire);
  uint64_t pcm = atomic_load(&r->tail);
  uint32_t n = 0;
  while (tail < head && n < count) {
    const AFStamp *v = &r->stamps[tail % r->stampCapacity];
    if (v->frame >= pcm)
      break;
    dst[n++] = *v;
    tail++;
  }
  atomic_store_explicit(&r->stampTail, tail, memory_order_release);
  return n;
}
uint64_t af_drops(AFRing *r) { return atomic_load(&r->dropped); }
uint64_t af_origin(AFRing *r) { return atomic_load(&r->origin); }

OSStatus af_input(AudioDeviceID device, const AudioTimeStamp *now,
                  const AudioBufferList *input, const AudioTimeStamp *time,
                  AudioBufferList *output, const AudioTimeStamp *outTime,
                  void *context) {
  AFRing *r = context;
  if (!input || !input->mNumberBuffers)
    return noErr;
  const AudioBuffer *b = input->mBuffers;
  if (!b->mNumberChannels)
    return noErr;
  uint32_t n = b->mDataByteSize / sizeof(float) / b->mNumberChannels;
  uint32_t channels = 0;
  for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
    const AudioBuffer *v = b + j;
    if (!v->mData || !v->mNumberChannels ||
        v->mDataByteSize / sizeof(float) / v->mNumberChannels != n)
      goto drop;
    channels += v->mNumberChannels;
  }
  uint64_t head = atomic_load(&r->head);
  if (head + n - atomic_load(&r->tail) > r->capacity)
    goto drop;
  if (channels != (r->sourceChannels ? r->sourceChannels : r->channels))
    goto drop;
  if (!head && n && time && (time->mFlags & kAudioTimeStampHostTimeValid))
    atomic_store(&r->origin, time->mHostTime);
  stamp(r, head, n, time);
  // Common interleaved case. Copy directly, with at most one wrap.
  if (!r->sourceChannels && input->mNumberBuffers == 1) {
    uint32_t offset = head % r->capacity;
    uint32_t first = n < r->capacity - offset ? n : r->capacity - offset;
    size_t stride = channels * sizeof(float);
    memcpy(r->data + offset * channels, b->mData, first * stride);
    if (first < n)
      memcpy(r->data, (const char *)b->mData + first * stride,
             (n - first) * stride);
    atomic_store(&r->head, head + n);
    return noErr;
  }
  for (uint32_t i = 0; i < n; i++) {
    float *dst = r->data + ((head + i) % r->capacity) * r->channels;
    if (r->sourceChannels) {
      for (uint32_t k = 0; k < r->channels; k++) {
        uint32_t index = r->indices[k];
        for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
          uint32_t c = b[j].mNumberChannels;
          if (index < c) {
            dst[k] = ((float *)b[j].mData)[i * c + index];
            break;
          }
          index -= c;
        }
      }
      continue;
    }
    for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
      uint32_t c = b[j].mNumberChannels;
      memcpy(dst, (float *)b[j].mData + i * c, c * sizeof(float));
      dst += c;
    }
  }
  atomic_store(&r->head, head + n);
  return noErr;
drop:
  atomic_fetch_add(&r->dropped, n);
  return noErr;
}

uint32_t af_read(AFRing *r, float *dst, uint32_t frames) {
  uint64_t tail = atomic_load(&r->tail),
           available = atomic_load(&r->head) - tail;
  if (frames > available)
    frames = (uint32_t)available;
  uint32_t offset = tail % r->capacity;
  uint32_t first =
      frames < r->capacity - offset ? frames : r->capacity - offset;
  size_t stride = r->channels * sizeof(float);
  memcpy(dst, r->data + offset * r->channels, stride * first);
  memcpy(dst + first * r->channels, r->data, stride * (frames - first));
  atomic_store(&r->tail, tail + frames);
  return frames;
}

OSStatus af_attach(AudioDeviceID device, AFRing *ring,
                   AudioDeviceIOProcID *out) {
  return AudioDeviceCreateIOProcID(device, af_input, ring, out);
}

#include <libproc.h>

// AudioObjectIDs are local to a HAL client. Carry the OS process identity
// across IPC.
uint64_t af_birth(int32_t pid) {
  struct proc_bsdinfo info;
  int bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info));
  if (bytes != sizeof(info))
    return 0;
  return info.pbi_start_tvsec * 1000000ull + info.pbi_start_tvusec;
}
