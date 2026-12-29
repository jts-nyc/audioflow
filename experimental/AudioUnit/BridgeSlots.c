#include "BridgeInternal.h"

typedef struct {
  AFBridgeSlot slots[AF_BRIDGE_MAX_SLOTS];
} AFBridgePool;

static AFBridgePool gBridgePool;
static pthread_once_t gBridgePoolOnce = PTHREAD_ONCE_INIT;

static void bridge_pool_init_once(void) {
  for (uint32_t s = 0; s < AF_BRIDGE_MAX_SLOTS; s++) {
    AFBridgeSlot *slot = &gBridgePool.slots[s];
    atomic_init(&slot->ownerWord, AF_OWNER_RETIRED);
    if (af_transport_create_heap(&slot->mapping, 2U, AF_BRIDGE_SLOT_FRAMES,
                                 AF_BRIDGE_SLOT_COUNT, 48000.0, 0ULL, 0LL)) {
      slot->hdr = (AFTransportHeader *)slot->mapping.base;
      af_transport_writer_detach(slot->hdr);
    } else {
      slot->hdr = NULL;
    }
  }
}

void af_bridge_pool_ensure_init(void) {
  pthread_once(&gBridgePoolOnce, bridge_pool_init_once);
}

AFBridgeSlot *af_bridge_pool_slot(int32_t idx) {
  if (idx < 0 || idx >= (int32_t)AF_BRIDGE_MAX_SLOTS)
    return NULL;
  return &gBridgePool.slots[idx];
}

// Acquires exclusive non-blocking write lease on `slot` for (endpointID, myEpoch).
bool af_bridge_slot_begin_write(AFBridgeSlot *slot, uint32_t endpointID,
                                int32_t group,
                                const _Atomic uint64_t *auEpochPtr,
                                uint64_t myEpoch, uint64_t *outGen) {
  if (!slot || !slot->hdr || endpointID == 0U || !auEpochPtr || !outGen)
    return false;
  if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch)
    return false;
  if (group < 0)
    group = 0;
  if (group > (int32_t)AF_BRIDGE_MAX_GROUP)
    group = (int32_t)AF_BRIDGE_MAX_GROUP;

  for (int attempt = 0; attempt < 4; attempt++) {
    uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur & AF_OWNER_WRITING) != 0ULL)
      return false; // Another write or cleanup is in flight.

    uint32_t curID = (uint32_t)(cur & AF_OWNER_ID_MASK);
    bool curRetired = (cur & AF_OWNER_RETIRED) != 0ULL;
    bool takingOver = false;

    if (curID == endpointID) {
      if (curRetired) {
        if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch)
          return false;
        takingOver = true;
      }
    } else if (curID == 0U || curRetired) {
      takingOver = true;
    } else {
      return false;
    }

    uint64_t desired = AF_OWNER_WRITING |
                       (((uint64_t)(uint32_t)group) << AF_OWNER_GROUP_SHIFT) |
                       (uint64_t)endpointID;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_acq_rel,
            memory_order_acquire)) {
      if (atomic_load_explicit(auEpochPtr, memory_order_acquire) != myEpoch) {
        af_transport_writer_detach(slot->hdr);
        atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                  memory_order_acq_rel);
        atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                              memory_order_release);
        return false;
      }
      if (takingOver ||
          atomic_load_explicit(&slot->hdr->writerState, memory_order_acquire) !=
              (uint64_t)AF_WRITER_ACTIVE) {
        af_transport_writer_attach(slot->hdr, (uint64_t)getpid(), 0ULL, 0LL,
                                   true);
      }
      *outGen =
          atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
      return true;
    }
  }
  return false;
}

void af_bridge_slot_end_write(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_WRITING) != 0ULL) {
    if ((cur & AF_OWNER_RETIRED) != 0ULL) {
      if (slot->hdr) {
        af_transport_writer_detach(slot->hdr);
        atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                  memory_order_acq_rel);
      }
      atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                            memory_order_release);
      return;
    }
    uint64_t desired = cur & ~AF_OWNER_WRITING;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_release,
            memory_order_acquire)) {
      return;
    }
  }
}

void af_bridge_slot_retire_owner(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_RETIRED) == 0ULL) {
    uint64_t genBefore =
        atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
    uint64_t desired = (cur | AF_OWNER_RETIRED) & ~AF_OWNER_GROUP_MASK;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, desired, memory_order_acq_rel,
            memory_order_acquire)) {
      uint64_t expectedGen = genBefore;
      atomic_compare_exchange_strong_explicit(
          &slot->hdr->generation, &expectedGen, genBefore + 1ULL,
          memory_order_acq_rel, memory_order_relaxed);
      return;
    }
  }
}

void af_bridge_slot_release_quiescent(AFBridgeSlot *slot, uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
  while ((cur & AF_OWNER_ID_MASK) == (uint64_t)endpointID &&
         (cur & AF_OWNER_WRITING) == 0ULL) {
    uint64_t cleaning =
        AF_OWNER_WRITING | AF_OWNER_RETIRED | (uint64_t)endpointID;
    if (atomic_compare_exchange_weak_explicit(
            &slot->ownerWord, &cur, cleaning, memory_order_acq_rel,
            memory_order_acquire)) {
      af_transport_writer_detach(slot->hdr);
      atomic_fetch_add_explicit(&slot->hdr->generation, 1ULL,
                                memory_order_acq_rel);
      atomic_store_explicit(&slot->ownerWord, AF_OWNER_RETIRED,
                            memory_order_release);
      return;
    }
  }
}

void af_bridge_slot_bump_generation_if_owned(AFBridgeSlot *slot,
                                             uint32_t endpointID) {
  if (!slot || !slot->hdr || endpointID == 0U)
    return;
  for (int attempt = 0; attempt < 8; attempt++) {
    uint64_t cur = atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur & AF_OWNER_ID_MASK) != (uint64_t)endpointID ||
        (cur & AF_OWNER_RETIRED) != 0ULL) {
      return;
    }
    uint64_t genBefore =
        atomic_load_explicit(&slot->hdr->generation, memory_order_acquire);
    uint64_t cur2 =
        atomic_load_explicit(&slot->ownerWord, memory_order_acquire);
    if ((cur2 & AF_OWNER_ID_MASK) != (uint64_t)endpointID ||
        (cur2 & AF_OWNER_RETIRED) != 0ULL) {
      return;
    }
    uint64_t expectedGen = genBefore;
    if (atomic_compare_exchange_strong_explicit(
            &slot->hdr->generation, &expectedGen, genBefore + 1ULL,
            memory_order_acq_rel, memory_order_relaxed)) {
      return;
    }
  }
}

void af_bridge_release_all_owned_slots(AFBridgeAU *au) {
  for (int32_t s = 0; s < (int32_t)AF_BRIDGE_MAX_SLOTS; s++) {
    af_bridge_slot_release_quiescent(af_bridge_pool_slot(s), au->endpointID);
  }
  au->renderOwnedSendSlot = -1;
}
