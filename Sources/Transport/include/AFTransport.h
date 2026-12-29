#ifndef AUDIOFLOW_TRANSPORT_H
#define AUDIOFLOW_TRANSPORT_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Fixed-width C ABI shared by Audioflow's HAL driver, AUv2 bridge, and test
// harnesses. Contains no pointers or Swift/Objective-C objects.
//
// Production IPC boundary:
//   - User-space harnesses and the AUv2 bridge can map owner-only (0600)
//     POSIX shared memory via short names (<= 30 bytes on Darwin PSHMNAMLEN).
//   - A production sandboxed coreaudiod AudioServerPlugIn must NOT assume
//     direct access to user-owned POSIX SHM; it must obtain mapped descriptors
//     or mach memory entry ports from an authenticated AudioServerPlugIn
//     MachService broker declared via AudioServerPlugIn_MachServices.

#define AF_TRANSPORT_MAGIC 0x414654524E535032ULL
#define AF_TRANSPORT_ABI_VERSION 2U
#define AF_TRANSPORT_MAX_CHANNELS 8U
#define AF_TRANSPORT_MAX_SHM_NAME 30U
#define AF_TRANSPORT_CACHELINE 128U

#define AF_SLOT_WRITING (1ULL << 63)

enum AFWriterState {
  AF_WRITER_DETACHED = 0,
  AF_WRITER_ACTIVE = 1,
  AF_WRITER_CLOSING = 2,
};

typedef struct {
  _Atomic uint64_t lock; // Bit 63 = writer exclusive; bits 0..31 = active readers
  uint64_t slotIndex;
  uint64_t generation;
  int64_t absSampleStart;
  uint64_t hostTimeTicks;
  uint32_t frames;
  uint32_t reserved;
} AFTransportSlotHeader;

typedef struct {
  uint64_t magic;
  uint32_t abiVersion;
  uint32_t headerBytes;
  uint64_t totalBytes;
  uint32_t channels;
  uint32_t slotFrames;
  uint32_t slotCount; // Power of 2
  uint32_t slotStrideBytes;
  double sampleRate;

  _Alignas(AF_TRANSPORT_CACHELINE) _Atomic uint64_t generation;
  _Atomic uint64_t writerState;
  _Atomic uint64_t writerPid;
  _Atomic uint64_t epochOriginHostTicks;
  _Atomic int64_t epochOriginSample;

  _Alignas(AF_TRANSPORT_CACHELINE) _Atomic uint64_t writeSlotIndex;
  _Atomic uint64_t lastPublishedEndSample;
  int64_t lastWrittenEndSample;
  uint64_t lastWrittenGeneration;
  _Atomic uint64_t overruns;
  _Atomic uint64_t leaseBlocks;

  _Alignas(AF_TRANSPORT_CACHELINE) _Atomic uint64_t underflows;
  _Atomic uint64_t generationMismatches;
  _Atomic uint64_t staleZeroFills;
  _Atomic uint64_t duplicateReads;
} AFTransportHeader;

typedef struct {
  void *base;
  size_t totalBytes;
  int shmFd;
  bool ownsMemory;
  bool isShm;
  char shmName[AF_TRANSPORT_MAX_SHM_NAME + 2];
} AFTransportMapping;

typedef struct {
  uint64_t generation;
  uint64_t underflows;
  uint64_t overruns;
  uint64_t leaseBlocks;
  uint64_t generationMismatches;
  uint64_t staleZeroFills;
  uint64_t writeSlotIndex;
} AFTransportStats;

// Computes exact required byte size for a transport region, or 0 if invalid.
size_t af_transport_region_bytes(uint32_t channels, uint32_t slotFrames,
                                 uint32_t slotCount);

// Initializes a transport header inside caller-provided 128-byte-aligned memory.
bool af_transport_init_in_place(void *memory, size_t bytes, uint32_t channels,
                                uint32_t slotFrames, uint32_t slotCount,
                                double sampleRate, uint64_t originHostTicks,
                                int64_t originSample);

// Allocates a heap-backed region (useful for in-process harnesses & unit tests).
bool af_transport_create_heap(AFTransportMapping *mapping, uint32_t channels,
                              uint32_t slotFrames, uint32_t slotCount,
                              double sampleRate, uint64_t originHostTicks,
                              int64_t originSample);

// Creates an owner-only (0600) POSIX shared-memory transport for user-space
// harness or AUv2 bridge use. Name must start with '/' and be <= 30 chars.
bool af_transport_shm_create(AFTransportMapping *mapping, const char *name,
                             uint32_t channels, uint32_t slotFrames,
                             uint32_t slotCount, double sampleRate,
                             uint64_t originHostTicks, int64_t originSample);

// Opens an existing POSIX shared-memory transport region and validates ABI.
bool af_transport_shm_open(AFTransportMapping *mapping, const char *name);

// Closes mapping (and unlinks SHM if unlinkShm is true).
void af_transport_close(AFTransportMapping *mapping, bool unlinkShm);

// Validates magic, ABI version, bounds, and power-of-two slot geometry.
bool af_transport_validate(const void *memory, size_t bytes);

// Writer lifecycle and generation control.
void af_transport_writer_attach(AFTransportHeader *hdr, uint64_t pid,
                                uint64_t originHostTicks, int64_t originSample,
                                bool bumpGeneration);
void af_transport_writer_detach(AFTransportHeader *hdr);

// Publishes interleaved Float32 PCM frames at exact absolute sample address.
// Non-blocking and C11 data-race-free. Automatically advances generation on
// backward or overlapping sample addresses so stale data is never replayed.
// Returns false if a slow reader still holds the target slot or args are invalid.
bool af_transport_write(AFTransportHeader *hdr, int64_t absSampleStart,
                        uint64_t hostTimeTicks, const float *interleavedPCM,
                        uint32_t frames);

// Same as af_transport_write, but aborts without publishing if hdr->generation
// no longer equals *ioExpectedGeneration (preventing stale pre-reset writes).
// If this call itself bumps generation due to a backward seek, updates *ioExpectedGeneration.
bool af_transport_write_checked(AFTransportHeader *hdr, int64_t absSampleStart,
                                uint64_t hostTimeTicks,
                                const float *interleavedPCM, uint32_t frames,
                                uint64_t *ioExpectedGeneration);

// Reads interleaved Float32 PCM frames for [absSampleStart, absSampleStart + frames).
// Multiple simultaneous readers addressing the same interval receive identical
// samples. Missing/stale/mismatched intervals are filled with exact 0.0f.
// Returns the number of valid non-zero-filled frames copied (0..frames).
uint32_t af_transport_read(AFTransportHeader *hdr, int64_t absSampleStart,
                           uint32_t frames, uint64_t expectedGeneration,
                           bool requireExactGeneration,
                           float *outInterleavedPCM, uint64_t *outGeneration);

// Non-interleaved helper: reads into channelPointers[0..channels-1].
uint32_t af_transport_read_noninterleaved(
    AFTransportHeader *hdr, int64_t absSampleStart, uint32_t frames,
    uint64_t expectedGeneration, bool requireExactGeneration,
    float *const *channelPointers, uint32_t outChannels,
    uint64_t *outGeneration);

void af_transport_stats(const AFTransportHeader *hdr, AFTransportStats *out);

#ifdef __cplusplus
}
#endif

#endif // AUDIOFLOW_TRANSPORT_H
