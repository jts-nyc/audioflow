#include "Ring.h"
#include <libproc.h>
#include <os/workgroup.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2,
               "Audioflow requires always lock-free 64-bit atomics.");

// One HAL writer and one non-realtime reader. All counters are in frames.
// Separate producer-hot and consumer-hot atomics by 128 bytes (Apple Silicon
// cache line size) to eliminate false sharing at 14-32 frame callbacks.
struct AFRing {
  uint32_t channels, capacity, sourceChannels, indices[32];
  uint32_t stampCapacity;
  size_t totalBytes;
  size_t stampBytes;
  bool mlocked;
  AFStamp *stamps;

  _Alignas(128) _Atomic uint64_t head;
  _Atomic uint64_t dropped;
  _Atomic uint64_t origin;
  _Atomic uint64_t stampHead;
  _Atomic uint64_t lostStamps;

  _Alignas(128) _Atomic uint64_t tail;
  _Atomic uint64_t stampTail;

  _Alignas(128) float data[];
};

static void prefault_pages(void *ptr, size_t bytes) {
  if (!ptr || !bytes)
    return;
  long page = sysconf(_SC_PAGESIZE);
  size_t step = page > 0 ? (size_t)page : 4096;
  volatile uint8_t *p = (volatile uint8_t *)ptr;
  for (size_t i = 0; i < bytes; i += step)
    p[i] = 0;
  p[bytes - 1] = 0;
}

AFRing *af_create_sized(uint32_t channels, uint32_t capacity,
                        uint32_t stampCapacity) {
  if (!channels || channels > 32 || !capacity || !stampCapacity)
    return NULL;
  size_t pcmBytes = (size_t)capacity * channels * sizeof(float);
  size_t totalBytes = sizeof(AFRing) + pcmBytes;
  size_t stampBytes = (size_t)stampCapacity * sizeof(AFStamp);
  AFRing *r = NULL;
  if (posix_memalign((void **)&r, 128, totalBytes) != 0 || !r)
    return NULL;
  memset(r, 0, totalBytes);
  AFStamp *stamps = NULL;
  if (posix_memalign((void **)&stamps, 128, stampBytes) != 0 || !stamps) {
    free(r);
    return NULL;
  }
  memset(stamps, 0, stampBytes);
  r->channels = channels;
  r->capacity = capacity;
  r->stampCapacity = stampCapacity;
  r->totalBytes = totalBytes;
  r->stampBytes = stampBytes;
  r->stamps = stamps;
  // Pre-fault pages before entering the HAL thread; best-effort mlock only on
  // bounded ring buffers (never large rolling histories).
  prefault_pages(r->data, pcmBytes);
  prefault_pages(r->stamps, stampBytes);
  bool lockedData = (mlock(r, totalBytes) == 0);
  bool lockedStamps = (mlock(r->stamps, stampBytes) == 0);
  r->mlocked = lockedData && lockedStamps;
  if (lockedData && !lockedStamps)
    munlock(r, totalBytes);
  else if (!lockedData && lockedStamps)
    munlock(r->stamps, stampBytes);
  return r;
}

AFRing *af_create(uint32_t channels, uint32_t capacity) {
  // Preserve historical capacity/16 sizing for small test rings; production
  // captures use af_create_sized with headroom for 14-frame callbacks.
  return af_create_sized(channels, capacity, 64 + capacity / 16);
}

bool af_ring_mlocked(const AFRing *r) { return r ? r->mlocked : false; }

void af_select(AFRing *r, uint32_t sourceChannels, const uint32_t *indices) {
  if (!r || !indices || !sourceChannels || sourceChannels > 4096)
    return;
  for (uint32_t k = 0; k < r->channels; k++) {
    if (indices[k] >= sourceChannels)
      return;
  }
  r->sourceChannels = sourceChannels;
  memcpy(r->indices, indices, r->channels * sizeof(uint32_t));
}

void af_destroy(AFRing *r) {
  if (!r)
    return;
  if (r->mlocked) {
    munlock(r->stamps, r->stampBytes);
    munlock(r, r->totalBytes);
  }
  free(r->stamps);
  free(r);
}

uint64_t af_lost_stamps(AFRing *r) {
  return atomic_load_explicit(&r->lostStamps, memory_order_relaxed);
}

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
  uint64_t pcm = atomic_load_explicit(&r->tail, memory_order_relaxed);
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

uint64_t af_drops(AFRing *r) {
  return atomic_load_explicit(&r->dropped, memory_order_relaxed);
}

uint64_t af_origin(AFRing *r) {
  return atomic_load_explicit(&r->origin, memory_order_acquire);
}

OSStatus af_input(AudioDeviceID device, const AudioTimeStamp *now,
                  const AudioBufferList *input, const AudioTimeStamp *time,
                  AudioBufferList *output, const AudioTimeStamp *outTime,
                  void *context) {
  (void)device;
  (void)now;
  (void)output;
  (void)outTime;
  AFRing *r = context;
  if (!input || !input->mNumberBuffers)
    return noErr;
  const AudioBuffer *b = input->mBuffers;
  if (!b->mNumberChannels)
    return noErr;
  const uint32_t firstStride = (uint32_t)(sizeof(float) * b->mNumberChannels);
  if (b->mDataByteSize % firstStride != 0)
    return noErr;
  uint32_t n = b->mDataByteSize / firstStride;
  if (!n)
    return noErr;
  uint32_t channels = 0;
  for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
    const AudioBuffer *v = b + j;
    if (!v->mData || !v->mNumberChannels)
      goto drop;
    uint32_t stride = (uint32_t)(sizeof(float) * v->mNumberChannels);
    if (v->mDataByteSize % stride != 0 || v->mDataByteSize / stride != n)
      goto drop;
    channels += v->mNumberChannels;
  }
  uint64_t head = atomic_load_explicit(&r->head, memory_order_relaxed);
  uint64_t tail = atomic_load_explicit(&r->tail, memory_order_acquire);
  if (head - tail + n > r->capacity)
    goto drop;
  if (channels != (r->sourceChannels ? r->sourceChannels : r->channels))
    goto drop;
  if (!head && time && (time->mFlags & kAudioTimeStampHostTimeValid))
    atomic_store_explicit(&r->origin, time->mHostTime, memory_order_release);
  stamp(r, head, n, time);
  // Common interleaved fast path. Copy directly with at most one wrap.
  if (!r->sourceChannels && input->mNumberBuffers == 1) {
    uint32_t offset = (uint32_t)(head % r->capacity);
    uint32_t first = n < r->capacity - offset ? n : r->capacity - offset;
    size_t stride = channels * sizeof(float);
    memcpy(r->data + (size_t)offset * channels, b->mData, first * stride);
    if (first < n)
      memcpy(r->data, (const char *)b->mData + first * stride,
             (n - first) * stride);
    atomic_store_explicit(&r->head, head + n, memory_order_release);
    return noErr;
  }
  // Single interleaved source buffer with explicit channel selection fast path.
  if (r->sourceChannels && input->mNumberBuffers == 1) {
    const float *src = (const float *)b->mData;
    const uint32_t srcCh = b->mNumberChannels;
    const uint32_t dstCh = r->channels;
    for (uint32_t i = 0; i < n; i++) {
      float *dst = r->data + ((head + i) % r->capacity) * dstCh;
      const float *frame = src + (size_t)i * srcCh;
      for (uint32_t k = 0; k < dstCh; k++)
        dst[k] = frame[r->indices[k]];
    }
    atomic_store_explicit(&r->head, head + n, memory_order_release);
    return noErr;
  }
  // General multi-buffer / non-interleaved fallback.
  for (uint32_t i = 0; i < n; i++) {
    float *dst = r->data + ((head + i) % r->capacity) * r->channels;
    if (r->sourceChannels) {
      for (uint32_t k = 0; k < r->channels; k++) {
        uint32_t index = r->indices[k];
        for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
          uint32_t c = b[j].mNumberChannels;
          if (index < c) {
            dst[k] = ((const float *)b[j].mData)[(size_t)i * c + index];
            break;
          }
          index -= c;
        }
      }
      continue;
    }
    for (uint32_t j = 0; j < input->mNumberBuffers; j++) {
      uint32_t c = b[j].mNumberChannels;
      memcpy(dst, (const float *)b[j].mData + (size_t)i * c, c * sizeof(float));
      dst += c;
    }
  }
  atomic_store_explicit(&r->head, head + n, memory_order_release);
  return noErr;
drop:
  atomic_fetch_add_explicit(&r->dropped, n, memory_order_relaxed);
  return noErr;
}

uint32_t af_read(AFRing *r, float *dst, uint32_t frames) {
  uint64_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
  uint64_t head = atomic_load_explicit(&r->head, memory_order_acquire);
  uint64_t available = head - tail;
  if (frames > available)
    frames = (uint32_t)available;
  if (!frames)
    return 0;
  uint32_t offset = (uint32_t)(tail % r->capacity);
  uint32_t first =
      frames < r->capacity - offset ? frames : r->capacity - offset;
  size_t stride = r->channels * sizeof(float);
  memcpy(dst, r->data + (size_t)offset * r->channels, stride * first);
  if (frames > first)
    memcpy(dst + (size_t)first * r->channels, r->data,
           stride * (frames - first));
  atomic_store_explicit(&r->tail, tail + frames, memory_order_release);
  return frames;
}

OSStatus af_attach(AudioDeviceID device, AFRing *ring,
                   AudioDeviceIOProcID *out) {
  return AudioDeviceCreateIOProcID(device, af_input, ring, out);
}

struct AFWorkgroupLease {
  os_workgroup_t group;
  os_workgroup_join_token_s token;
};

AFWorkgroupLease *af_workgroup_join(AudioDeviceID device) {
  AudioObjectPropertyAddress addr = {kAudioDevicePropertyIOThreadOSWorkgroup,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  os_workgroup_t group = NULL;
  UInt32 size = sizeof(group);
  if (AudioObjectGetPropertyData(device, &addr, 0, NULL, &size, &group) !=
          noErr ||
      !group)
    return NULL;
  AFWorkgroupLease *lease = calloc(1, sizeof(AFWorkgroupLease));
  if (!lease) {
    os_release(group);
    return NULL;
  }
  if (os_workgroup_join(group, &lease->token) != 0) {
    os_release(group);
    free(lease);
    return NULL;
  }
  lease->group = group;
  return lease;
}

void af_workgroup_leave(AFWorkgroupLease *lease) {
  if (!lease)
    return;
  os_workgroup_leave(lease->group, &lease->token);
  os_release(lease->group);
  free(lease);
}

// AudioObjectIDs are local to a HAL client. Carry the OS process identity
// across IPC.
uint64_t af_birth(int32_t pid) {
  struct proc_bsdinfo info;
  int bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info));
  if (bytes != sizeof(info))
    return 0;
  return info.pbi_start_tvsec * 1000000ull + info.pbi_start_tvusec;
}
