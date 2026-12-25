#ifndef PHASLIT_ALLOCATION_TRACKER_H
#define PHASLIT_ALLOCATION_TRACKER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t allocations;
    uint64_t deallocations;
    uint64_t allocated_bytes;
} PhaslitAllocationMetrics;

typedef struct PhaslitAllocationScope {
    PhaslitAllocationMetrics metrics;
    struct PhaslitAllocationScope *previous;
    bool active;
} PhaslitAllocationScope;

bool phaslit_allocation_tracker_is_supported(void);
void phaslit_allocation_tracker_begin(PhaslitAllocationScope *scope);
PhaslitAllocationMetrics phaslit_allocation_tracker_end(PhaslitAllocationScope *scope);

#ifdef __cplusplus
}
#endif

#endif /* PHASLIT_ALLOCATION_TRACKER_H */
