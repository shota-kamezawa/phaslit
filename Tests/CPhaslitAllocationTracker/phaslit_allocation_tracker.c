#include "phaslit_allocation_tracker.h"

#if defined(__APPLE__) &&                                                                                              \
    !((defined(__has_feature) && (__has_feature(address_sanitizer) || __has_feature(thread_sanitizer))) ||             \
      defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__))
#define PHASLIT_ALLOC_TRACKER_SUPPORTED 1
#else
#define PHASLIT_ALLOC_TRACKER_SUPPORTED 0
#endif

#if PHASLIT_ALLOC_TRACKER_SUPPORTED

#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>

/* Darwin libmalloc logger callback signature (test-only target under Tests/). */
typedef void(phaslit_malloc_logger_t)(
    uint32_t type,
    uintptr_t arg1,
    uintptr_t arg2,
    uintptr_t arg3,
    uintptr_t result,
    uint32_t num_hot_frames_to_skip
);
extern phaslit_malloc_logger_t *malloc_logger;

#define PHASLIT_MALLOC_LOG_TYPE_ALLOCATE 2u
#define PHASLIT_MALLOC_LOG_TYPE_DEALLOCATE 4u

static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_tsd_key;
static _Atomic(phaslit_malloc_logger_t *) g_previous_logger = NULL;

static void phaslit_malloc_logger(
    uint32_t type,
    uintptr_t arg1,
    uintptr_t arg2,
    uintptr_t arg3,
    uintptr_t result,
    uint32_t num_hot_frames_to_skip
) {
    phaslit_malloc_logger_t *prev = atomic_load_explicit(&g_previous_logger, memory_order_acquire);
    if (prev != NULL && prev != phaslit_malloc_logger) {
        prev(type, arg1, arg2, arg3, result, num_hot_frames_to_skip);
    }

    /* Use pthread_getspecific instead of _Thread_local to avoid _tlv_get_addr calling malloc. */
    PhaslitAllocationScope *scope = (PhaslitAllocationScope *)pthread_getspecific(g_tsd_key);
    if (scope == NULL || !scope->active) {
        return;
    }

    uint32_t flags = type & 0xFFFFu;
    bool is_alloc = (flags & PHASLIT_MALLOC_LOG_TYPE_ALLOCATE) != 0;
    bool is_dealloc = (flags & PHASLIT_MALLOC_LOG_TYPE_DEALLOCATE) != 0;

    if (is_alloc) {
        scope->metrics.allocations += 1;
        /* For realloc (ALLOCATE | DEALLOCATE), arg3 holds the requested new size. */
        uint64_t bytes = is_dealloc ? (uint64_t)arg3 : (uint64_t)arg2;
        scope->metrics.allocated_bytes += bytes;
    }
    if (is_dealloc) {
        scope->metrics.deallocations += 1;
    }
}

static void phaslit_allocation_tracker_init_once(void) {
    /* Create the TSD key before installing the logger so logger callbacks never see an uninitialized key. */
    pthread_key_create(&g_tsd_key, NULL);

    _Atomic(phaslit_malloc_logger_t *) *global_slot = (_Atomic(phaslit_malloc_logger_t *) *)&malloc_logger;
    phaslit_malloc_logger_t *expected = atomic_load_explicit(global_slot, memory_order_acquire);
    do {
        atomic_store_explicit(&g_previous_logger, expected, memory_order_release);
    } while (!atomic_compare_exchange_weak_explicit(
        global_slot,
        &expected,
        phaslit_malloc_logger,
        memory_order_acq_rel,
        memory_order_acquire
    ));
}

bool phaslit_allocation_tracker_is_supported(void) {
    return true;
}

void phaslit_allocation_tracker_begin(PhaslitAllocationScope *scope) {
    if (scope == NULL) {
        return;
    }
    pthread_once(&g_init_once, phaslit_allocation_tracker_init_once);
    scope->metrics = (PhaslitAllocationMetrics){0, 0, 0};
    scope->previous = (PhaslitAllocationScope *)pthread_getspecific(g_tsd_key);
    scope->active = true;
    pthread_setspecific(g_tsd_key, scope);
}

PhaslitAllocationMetrics phaslit_allocation_tracker_end(PhaslitAllocationScope *scope) {
    if (scope == NULL) {
        return (PhaslitAllocationMetrics){0, 0, 0};
    }
    scope->active = false;
    PhaslitAllocationScope *previous = scope->previous;
    pthread_setspecific(g_tsd_key, previous);
    if (previous != NULL && previous->active) {
        previous->metrics.allocations += scope->metrics.allocations;
        previous->metrics.deallocations += scope->metrics.deallocations;
        previous->metrics.allocated_bytes += scope->metrics.allocated_bytes;
    }
    return scope->metrics;
}

#else

bool phaslit_allocation_tracker_is_supported(void) {
    return false;
}

void phaslit_allocation_tracker_begin(PhaslitAllocationScope *scope) {
    if (scope == NULL) {
        return;
    }
    scope->metrics = (PhaslitAllocationMetrics){0, 0, 0};
    scope->previous = NULL;
    scope->active = false;
}

PhaslitAllocationMetrics phaslit_allocation_tracker_end(PhaslitAllocationScope *scope) {
    if (scope == NULL) {
        return (PhaslitAllocationMetrics){0, 0, 0};
    }
    scope->active = false;
    return (PhaslitAllocationMetrics){0, 0, 0};
}

#endif
