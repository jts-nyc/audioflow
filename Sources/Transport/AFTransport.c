#include "AFTransport.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2,
               "64-bit atomics must be always lock-free");

static bool is_power_of_two(uint32_t x) { return x > 0 && (x & (x - 1U)) == 0; }

static size_t align_up(size_t value, size_t alignment) {
  return (value + alignment - 1U) & ~(alignment - 1U);
}

static size_t header_region_bytes(void) {
  return align_up(sizeof(AFTransportHeader), AF_TRANSPORT_CACHELINE);
}

static size_t compute_slot_stride(uint32_t channels, uint32_t slotFrames) {
  size_t pcmOffset = align_up(sizeof(AFTransportSlotHeader), 64U);
  size_t pcmBytes = (size_t)channels * (size_t)slotFrames * sizeof(float);
  return align_up(pcmOffset + pcmBytes, AF_TRANSPORT_CACHELINE);
}

static AFTransportSlotHeader *slot_at(AFTransportHeader *hdr, uint32_t index) {
  uint8_t *base = (uint8_t *)hdr + hdr->headerBytes;
  return (AFTransportSlotHeader *)(base + (size_t)index * hdr->slotStrideBytes);
}

static float *slot_pcm(AFTransportSlotHeader *slot) {
  size_t pcmOffset = align_up(sizeof(AFTransportSlotHeader), 64U);
  return (float *)((uint8_t *)slot + pcmOffset);
}

size_t af_transport_region_bytes(uint32_t channels, uint32_t slotFrames,
                                 uint32_t slotCount) {
  if (channels == 0 || channels > AF_TRANSPORT_MAX_CHANNELS)
    return 0;
  if (slotFrames == 0 || slotFrames > 8192U)
    return 0;
  if (slotCount < 4U || slotCount > 16384U || !is_power_of_two(slotCount))
    return 0;
  size_t hdrBytes = header_region_bytes();
  size_t stride = compute_slot_stride(channels, slotFrames);
  if (stride > (SIZE_MAX - hdrBytes) / slotCount)
    return 0;
  return hdrBytes + stride * slotCount;
}

bool af_transport_init_in_place(void *memory, size_t bytes, uint32_t channels,
                                uint32_t slotFrames, uint32_t slotCount,
                                double sampleRate, uint64_t originHostTicks,
                                int64_t originSample) {
  if (!memory || sampleRate < 8000.0 || sampleRate > 768000.0)
    return false;
  size_t needed = af_transport_region_bytes(channels, slotFrames, slotCount);
  if (needed == 0 || bytes < needed)
    return false;

  memset(memory, 0, needed);
  AFTransportHeader *hdr = (AFTransportHeader *)memory;
  hdr->magic = AF_TRANSPORT_MAGIC;
  hdr->abiVersion = AF_TRANSPORT_ABI_VERSION;
  hdr->headerBytes = (uint32_t)header_region_bytes();
  hdr->totalBytes = (uint64_t)needed;
  hdr->channels = channels;
  hdr->slotFrames = slotFrames;
  hdr->slotCount = slotCount;
  hdr->slotStrideBytes = (uint32_t)compute_slot_stride(channels, slotFrames);
  hdr->sampleRate = sampleRate;

  atomic_init(&hdr->generation, 1ULL);
  atomic_init(&hdr->writerState, (uint64_t)AF_WRITER_DETACHED);
  atomic_init(&hdr->writerPid, 0ULL);
  atomic_init(&hdr->epochOriginHostTicks, originHostTicks);
  atomic_init(&hdr->epochOriginSample, originSample);

  atomic_init(&hdr->writeSlotIndex, 0ULL);
  atomic_init(&hdr->lastPublishedEndSample, 0ULL);
  hdr->lastWrittenEndSample = INT64_MIN;
  hdr->lastWrittenGeneration = 0ULL;
  atomic_init(&hdr->overruns, 0ULL);
  atomic_init(&hdr->leaseBlocks, 0ULL);

  atomic_init(&hdr->underflows, 0ULL);
  atomic_init(&hdr->generationMismatches, 0ULL);
  atomic_init(&hdr->staleZeroFills, 0ULL);
  atomic_init(&hdr->duplicateReads, 0ULL);

  for (uint32_t i = 0; i < slotCount; i++) {
    AFTransportSlotHeader *slot = slot_at(hdr, i);
    atomic_init(&slot->lock, 0ULL);
    slot->slotIndex = UINT64_MAX;
    slot->generation = 0ULL;
    slot->absSampleStart = 0;
    slot->hostTimeTicks = 0ULL;
    slot->frames = 0;
  }
  return true;
}

bool af_transport_validate(const void *memory, size_t bytes) {
  if (!memory || bytes < sizeof(AFTransportHeader))
    return false;
  const AFTransportHeader *hdr = (const AFTransportHeader *)memory;
  if (hdr->magic != AF_TRANSPORT_MAGIC ||
      hdr->abiVersion != AF_TRANSPORT_ABI_VERSION)
    return false;
  if (hdr->headerBytes != header_region_bytes())
    return false;
  size_t expected =
      af_transport_region_bytes(hdr->channels, hdr->slotFrames, hdr->slotCount);
  if (expected == 0 || hdr->totalBytes != (uint64_t)expected ||
      bytes < expected)
    return false;
  if (hdr->slotStrideBytes != compute_slot_stride(hdr->channels, hdr->slotFrames))
    return false;
  if (hdr->sampleRate < 8000.0 || hdr->sampleRate > 768000.0)
    return false;
  return true;
}

bool af_transport_create_heap(AFTransportMapping *mapping, uint32_t channels,
                              uint32_t slotFrames, uint32_t slotCount,
                              double sampleRate, uint64_t originHostTicks,
                              int64_t originSample) {
  if (!mapping)
    return false;
  memset(mapping, 0, sizeof(*mapping));
  mapping->shmFd = -1;
  size_t bytes = af_transport_region_bytes(channels, slotFrames, slotCount);
  if (bytes == 0)
    return false;
  void *mem = NULL;
  if (posix_memalign(&mem, AF_TRANSPORT_CACHELINE, bytes) != 0 || !mem)
    return false;
  if (!af_transport_init_in_place(mem, bytes, channels, slotFrames, slotCount,
                                  sampleRate, originHostTicks, originSample)) {
    free(mem);
    return false;
  }
  mapping->base = mem;
  mapping->totalBytes = bytes;
  mapping->ownsMemory = true;
  mapping->isShm = false;
  return true;
}

static bool valid_shm_name(const char *name) {
  if (!name || name[0] != '/')
    return false;
  size_t len = strlen(name);
  if (len < 2 || len > AF_TRANSPORT_MAX_SHM_NAME)
    return false;
  for (size_t i = 1; i < len; i++) {
    char c = name[i];
    if (c == '/' || c == '\0')
      return false;
  }
  return true;
}

bool af_transport_shm_create(AFTransportMapping *mapping, const char *name,
                             uint32_t channels, uint32_t slotFrames,
                             uint32_t slotCount, double sampleRate,
                             uint64_t originHostTicks, int64_t originSample) {
  if (!mapping || !valid_shm_name(name))
    return false;
  memset(mapping, 0, sizeof(*mapping));
  mapping->shmFd = -1;

  size_t bytes = af_transport_region_bytes(channels, slotFrames, slotCount);
  if (bytes == 0)
    return false;

  shm_unlink(name);
  int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
  if (fd < 0)
    return false;
  if (ftruncate(fd, (off_t)bytes) != 0) {
    close(fd);
    shm_unlink(name);
    return false;
  }
  void *base = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (base == MAP_FAILED) {
    close(fd);
    shm_unlink(name);
    return false;
  }
  if (!af_transport_init_in_place(base, bytes, channels, slotFrames, slotCount,
                                  sampleRate, originHostTicks, originSample)) {
    munmap(base, bytes);
    close(fd);
    shm_unlink(name);
    return false;
  }
  mapping->base = base;
  mapping->totalBytes = bytes;
  mapping->shmFd = fd;
  mapping->ownsMemory = true;
  mapping->isShm = true;
  strncpy(mapping->shmName, name, sizeof(mapping->shmName) - 1);
  return true;
}

bool af_transport_shm_open(AFTransportMapping *mapping, const char *name) {
  if (!mapping || !valid_shm_name(name))
    return false;
  memset(mapping, 0, sizeof(*mapping));
  mapping->shmFd = -1;

  int fd = shm_open(name, O_RDWR, 0600);
  if (fd < 0)
    return false;
  struct stat st;
  if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(AFTransportHeader)) {
    close(fd);
    return false;
  }
  size_t bytes = (size_t)st.st_size;
  void *base = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (base == MAP_FAILED) {
    close(fd);
    return false;
  }
  if (!af_transport_validate(base, bytes)) {
    munmap(base, bytes);
    close(fd);
    return false;
  }
  mapping->base = base;
  mapping->totalBytes = bytes;
  mapping->shmFd = fd;
  mapping->ownsMemory = false;
  mapping->isShm = true;
  strncpy(mapping->shmName, name, sizeof(mapping->shmName) - 1);
  return true;
}

void af_transport_close(AFTransportMapping *mapping, bool unlinkShm) {
  if (!mapping)
    return;
  if (mapping->base) {
    if (mapping->isShm) {
      munmap(mapping->base, mapping->totalBytes);
    } else if (mapping->ownsMemory) {
      free(mapping->base);
    }
    mapping->base = NULL;
  }
  if (mapping->shmFd >= 0) {
    close(mapping->shmFd);
    mapping->shmFd = -1;
  }
  if (unlinkShm && mapping->isShm && mapping->shmName[0] == '/') {
    shm_unlink(mapping->shmName);
  }
  mapping->totalBytes = 0;
}

void af_transport_writer_attach(AFTransportHeader *hdr, uint64_t pid,
                                uint64_t originHostTicks, int64_t originSample,
                                bool bumpGeneration) {
  if (!hdr)
    return;
  if (bumpGeneration) {
    atomic_fetch_add_explicit(&hdr->generation, 1ULL, memory_order_acq_rel);
  }
  atomic_store_explicit(&hdr->epochOriginHostTicks, originHostTicks,
                        memory_order_relaxed);
  atomic_store_explicit(&hdr->epochOriginSample, originSample,
                        memory_order_relaxed);
  atomic_store_explicit(&hdr->writerPid, pid, memory_order_relaxed);
  atomic_store_explicit(&hdr->writerState, (uint64_t)AF_WRITER_ACTIVE,
                        memory_order_release);
}

void af_transport_writer_detach(AFTransportHeader *hdr) {
  if (!hdr)
    return;
  atomic_store_explicit(&hdr->writerState, (uint64_t)AF_WRITER_DETACHED,
                        memory_order_release);
}

static bool transport_write_impl(AFTransportHeader *hdr, int64_t absSampleStart,
                                 uint64_t hostTimeTicks,
                                 const float *interleavedPCM, uint32_t frames,
                                 bool checkGen,
                                 uint64_t *ioExpectedGeneration) {
  if (!hdr || !interleavedPCM || frames == 0 || frames > hdr->slotFrames)
    return false;
  if (checkGen && !ioExpectedGeneration)
    return false;
  if (atomic_load_explicit(&hdr->writerState, memory_order_acquire) !=
      (uint64_t)AF_WRITER_ACTIVE)
    return false;

  uint64_t gen = atomic_load_explicit(&hdr->generation, memory_order_acquire);
  if (checkGen && gen != *ioExpectedGeneration)
    return false;

  uint64_t w = atomic_load_explicit(&hdr->writeSlotIndex, memory_order_relaxed);
  uint32_t phys = (uint32_t)(w & (hdr->slotCount - 1U));
  AFTransportSlotHeader *slot = slot_at(hdr, phys);

  // Exclusive non-blocking acquisition ensures zero concurrent readers touch PCM.
  uint64_t expected = 0ULL;
  if (!atomic_compare_exchange_strong_explicit(
          &slot->lock, &expected, AF_SLOT_WRITING, memory_order_acquire,
          memory_order_relaxed)) {
    atomic_fetch_add_explicit(&hdr->leaseBlocks, 1ULL, memory_order_relaxed);
    atomic_fetch_add_explicit(&hdr->overruns, 1ULL, memory_order_relaxed);
    return false;
  }

  // Re-verify writer active & pinned generation under slot lock before any
  // timeline transition so a concurrent reset or detach aborts immediately.
  if (atomic_load_explicit(&hdr->writerState, memory_order_acquire) !=
          (uint64_t)AF_WRITER_ACTIVE ||
      (checkGen &&
       atomic_load_explicit(&hdr->generation, memory_order_acquire) != gen)) {
    atomic_store_explicit(&slot->lock, 0ULL, memory_order_release);
    return false;
  }

  // Enforce strict ascending non-overlapping timeline within a generation:
  // a backward seek or overlapping overwrite advances generation via CAS
  // against the pinned generation (so an intervening reset can NEVER be
  // crossed by a stale writer!).
  bool selfBumped = false;
  if (w > 0ULL && hdr->lastWrittenGeneration == gen &&
      absSampleStart < hdr->lastWrittenEndSample) {
    if (checkGen) {
      uint64_t expectedGen = gen;
      if (!atomic_compare_exchange_strong_explicit(
              &hdr->generation, &expectedGen, gen + 1ULL, memory_order_acq_rel,
              memory_order_acquire)) {
        atomic_store_explicit(&slot->lock, 0ULL, memory_order_release);
        return false;
      }
      gen = gen + 1ULL;
    } else {
      gen = atomic_fetch_add_explicit(&hdr->generation, 1ULL,
                                      memory_order_acq_rel) +
            1ULL;
    }
    selfBumped = true;
  }

  slot->slotIndex = w;
  slot->generation = gen;
  slot->absSampleStart = absSampleStart;
  slot->hostTimeTicks = hostTimeTicks;
  slot->frames = frames;
  memcpy(slot_pcm(slot), interleavedPCM,
         (size_t)frames * hdr->channels * sizeof(float));

  // Final pre-publish verification: if a reset or detach raced with memcpy,
  // discard this unpublished slot without advancing writeSlotIndex.
  if (atomic_load_explicit(&hdr->writerState, memory_order_acquire) !=
          (uint64_t)AF_WRITER_ACTIVE ||
      (checkGen &&
       atomic_load_explicit(&hdr->generation, memory_order_acquire) != gen)) {
    slot->generation = 0ULL;
    slot->frames = 0U;
    atomic_store_explicit(&slot->lock, 0ULL, memory_order_release);
    return false;
  }

  hdr->lastWrittenEndSample = absSampleStart + (int64_t)frames;
  hdr->lastWrittenGeneration = gen;
  if (checkGen && selfBumped) {
    *ioExpectedGeneration = gen;
  }

  // Publish slot contents, then advance writeSlotIndex.
  atomic_store_explicit(&slot->lock, 0ULL, memory_order_release);
  atomic_store_explicit(&hdr->lastPublishedEndSample,
                        (uint64_t)(absSampleStart + (int64_t)frames),
                        memory_order_relaxed);
  atomic_store_explicit(&hdr->writeSlotIndex, w + 1ULL, memory_order_release);
  return true;
}

bool af_transport_write(AFTransportHeader *hdr, int64_t absSampleStart,
                        uint64_t hostTimeTicks, const float *interleavedPCM,
                        uint32_t frames) {
  return transport_write_impl(hdr, absSampleStart, hostTimeTicks,
                              interleavedPCM, frames, false, NULL);
}

bool af_transport_write_checked(AFTransportHeader *hdr, int64_t absSampleStart,
                                uint64_t hostTimeTicks,
                                const float *interleavedPCM, uint32_t frames,
                                uint64_t *ioExpectedGeneration) {
  return transport_write_impl(hdr, absSampleStart, hostTimeTicks,
                              interleavedPCM, frames, true,
                              ioExpectedGeneration);
}

static bool try_acquire_slot_read(AFTransportSlotHeader *slot) {
  for (int attempt = 0; attempt < 4; attempt++) {
    uint64_t cur = atomic_load_explicit(&slot->lock, memory_order_acquire);
    if ((cur & AF_SLOT_WRITING) != 0ULL)
      return false;
    if (atomic_compare_exchange_weak_explicit(
            &slot->lock, &cur, cur + 1ULL, memory_order_acquire,
            memory_order_relaxed)) {
      return true;
    }
  }
  return false;
}

static void release_slot_read(AFTransportSlotHeader *slot) {
  atomic_fetch_sub_explicit(&slot->lock, 1ULL, memory_order_release);
}

static uint32_t read_impl(AFTransportHeader *hdr, int64_t absSampleStart,
                          uint32_t frames, uint64_t expectedGeneration,
                          bool requireExactGeneration,
                          float *outInterleavedPCM,
                          float *const *channelPointers, uint32_t outChannels,
                          uint64_t *outGeneration) {
  if (!hdr || frames == 0)
    return 0;

  uint32_t channels = hdr->channels;
  if (outInterleavedPCM) {
    memset(outInterleavedPCM, 0, (size_t)frames * channels * sizeof(float));
  } else if (channelPointers) {
    for (uint32_t c = 0; c < outChannels; c++) {
      if (channelPointers[c])
        memset(channelPointers[c], 0, (size_t)frames * sizeof(float));
    }
  } else {
    return 0;
  }

  uint64_t state =
      atomic_load_explicit(&hdr->writerState, memory_order_acquire);
  uint64_t curGen =
      atomic_load_explicit(&hdr->generation, memory_order_acquire);
  if (outGeneration)
    *outGeneration = curGen;

  if (state != (uint64_t)AF_WRITER_ACTIVE) {
    atomic_fetch_add_explicit(&hdr->staleZeroFills, 1ULL, memory_order_relaxed);
    return 0;
  }
  if (requireExactGeneration && curGen != expectedGeneration) {
    atomic_fetch_add_explicit(&hdr->generationMismatches, 1ULL,
                              memory_order_relaxed);
    atomic_fetch_add_explicit(&hdr->staleZeroFills, 1ULL, memory_order_relaxed);
    return 0;
  }

  uint64_t published =
      atomic_load_explicit(&hdr->writeSlotIndex, memory_order_acquire);
  if (published == 0) {
    atomic_fetch_add_explicit(&hdr->underflows, 1ULL, memory_order_relaxed);
    return 0;
  }

  uint64_t oldest =
      published > hdr->slotCount ? published - hdr->slotCount : 0ULL;
  uint64_t newest = published - 1ULL;

  // O(log N) binary search over [oldest, newest] to locate the first slot
  // whose interval ends after absSampleStart, supporting arbitrary variable-
  // length writes (e.g., 14/32-frame writes inside 256-frame slots).
  uint64_t lo = oldest;
  uint64_t hi = newest;
  uint64_t firstCandidate = oldest;
  bool foundBracket = false;
  while (lo <= hi) {
    uint64_t mid = lo + (hi - lo) / 2ULL;
    AFTransportSlotHeader *slot =
        slot_at(hdr, (uint32_t)(mid & (hdr->slotCount - 1U)));
    if (!try_acquire_slot_read(slot)) {
      // Slot currently being written; fall back to bounded scan from lo.
      firstCandidate = lo;
      foundBracket = true;
      break;
    }
    bool valid = (slot->slotIndex == mid && slot->generation == curGen &&
                  slot->frames > 0 && slot->frames <= hdr->slotFrames);
    int64_t sEnd = valid ? (slot->absSampleStart + (int64_t)slot->frames) : 0;
    uint64_t sGen = slot->generation;
    release_slot_read(slot);

    if (!valid) {
      if (sGen < curGen) {
        lo = mid + 1ULL;
      } else {
        firstCandidate = lo;
        foundBracket = true;
        break;
      }
      continue;
    }
    if (sEnd <= absSampleStart) {
      lo = mid + 1ULL;
    } else {
      firstCandidate = mid;
      foundBracket = true;
      if (mid == 0ULL || mid == lo)
        break;
      hi = mid - 1ULL;
    }
  }

  if (!foundBracket) {
    atomic_fetch_add_explicit(&hdr->underflows, 1ULL, memory_order_relaxed);
    return 0;
  }

  uint64_t cursor = firstCandidate > oldest ? firstCandidate - 1ULL : oldest;
  int64_t reqEnd = absSampleStart + (int64_t)frames;
  uint32_t copied = 0;

  // Bounded linear sweep from located cursor to newest (at most slotCount).
  uint64_t maxSteps = newest - cursor + 1ULL;
  if (maxSteps > hdr->slotCount) {
    cursor = newest - hdr->slotCount + 1ULL;
    maxSteps = hdr->slotCount;
  }

  for (uint64_t step = 0; step < maxSteps && copied < frames; step++) {
    uint64_t sIdx = cursor + step;
    AFTransportSlotHeader *slot =
        slot_at(hdr, (uint32_t)(sIdx & (hdr->slotCount - 1U)));
    if (!try_acquire_slot_read(slot))
      continue;

    bool valid = (slot->slotIndex == sIdx && slot->generation == curGen &&
                  slot->frames > 0 && slot->frames <= hdr->slotFrames);
    if (valid) {
      int64_t sStart = slot->absSampleStart;
      int64_t sEnd = sStart + (int64_t)slot->frames;
      if (sStart >= reqEnd) {
        release_slot_read(slot);
        break;
      }
      if (sEnd > absSampleStart) {
        int64_t ovStart = sStart > absSampleStart ? sStart : absSampleStart;
        int64_t ovEnd = sEnd < reqEnd ? sEnd : reqEnd;
        uint32_t count = (uint32_t)(ovEnd - ovStart);
        uint32_t srcOff = (uint32_t)(ovStart - sStart);
        uint32_t dstOff = (uint32_t)(ovStart - absSampleStart);
        const float *pcm = slot_pcm(slot);
        if (outInterleavedPCM) {
          memcpy(outInterleavedPCM + (size_t)dstOff * channels,
                 pcm + (size_t)srcOff * channels,
                 (size_t)count * channels * sizeof(float));
        } else {
          uint32_t copyCh = outChannels < channels ? outChannels : channels;
          for (uint32_t f = 0; f < count; f++) {
            const float *srcFrame = pcm + (size_t)(srcOff + f) * channels;
            for (uint32_t c = 0; c < copyCh; c++) {
              if (channelPointers[c])
                channelPointers[c][dstOff + f] = srcFrame[c];
            }
          }
        }
        copied += count;
      }
    }
    release_slot_read(slot);
  }

  if (copied < frames) {
    atomic_fetch_add_explicit(&hdr->underflows, 1ULL, memory_order_relaxed);
  }
  return copied;
}

uint32_t af_transport_read(AFTransportHeader *hdr, int64_t absSampleStart,
                           uint32_t frames, uint64_t expectedGeneration,
                           bool requireExactGeneration,
                           float *outInterleavedPCM, uint64_t *outGeneration) {
  return read_impl(hdr, absSampleStart, frames, expectedGeneration,
                   requireExactGeneration, outInterleavedPCM, NULL, 0,
                   outGeneration);
}

uint32_t af_transport_read_noninterleaved(
    AFTransportHeader *hdr, int64_t absSampleStart, uint32_t frames,
    uint64_t expectedGeneration, bool requireExactGeneration,
    float *const *channelPointers, uint32_t outChannels,
    uint64_t *outGeneration) {
  return read_impl(hdr, absSampleStart, frames, expectedGeneration,
                   requireExactGeneration, NULL, channelPointers, outChannels,
                   outGeneration);
}

void af_transport_stats(const AFTransportHeader *hdr, AFTransportStats *out) {
  if (!hdr || !out)
    return;
  out->generation = atomic_load_explicit(&hdr->generation, memory_order_acquire);
  out->underflows = atomic_load_explicit(&hdr->underflows, memory_order_relaxed);
  out->overruns = atomic_load_explicit(&hdr->overruns, memory_order_relaxed);
  out->leaseBlocks =
      atomic_load_explicit(&hdr->leaseBlocks, memory_order_relaxed);
  out->generationMismatches =
      atomic_load_explicit(&hdr->generationMismatches, memory_order_relaxed);
  out->staleZeroFills =
      atomic_load_explicit(&hdr->staleZeroFills, memory_order_relaxed);
  out->writeSlotIndex =
      atomic_load_explicit(&hdr->writeSlotIndex, memory_order_acquire);
}
