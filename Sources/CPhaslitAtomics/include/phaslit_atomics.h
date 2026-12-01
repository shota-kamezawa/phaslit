#ifndef PHASLIT_ATOMICS_H
#define PHASLIT_ATOMICS_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PHASLIT_ATOMIC_PARAM_WORD_COUNT 6

/// Wait-free seqlock-protected 192-bit parameter block backed by C11 atomics.
///
/// Writers serialize externally (on non-real-time threads) and publish six 32-bit
/// words atomically using release ordering. Real-time audio readers perform a single
/// wait-free, lock-free acquire check without spinning or allocating.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uint32_t words[PHASLIT_ATOMIC_PARAM_WORD_COUNT];
} PhaslitAtomicParamBlock;

void phaslit_atomic_param_init(
    PhaslitAtomicParamBlock *block,
    uint32_t w0,
    uint32_t w1,
    uint32_t w2,
    uint32_t w3,
    uint32_t w4,
    uint32_t w5
);

void phaslit_atomic_param_store(
    PhaslitAtomicParamBlock *block,
    uint32_t w0,
    uint32_t w1,
    uint32_t w2,
    uint32_t w3,
    uint32_t w4,
    uint32_t w5
);

bool phaslit_atomic_param_try_load(
    PhaslitAtomicParamBlock *block,
    uint32_t *w0,
    uint32_t *w1,
    uint32_t *w2,
    uint32_t *w3,
    uint32_t *w4,
    uint32_t *w5
);

#ifdef __cplusplus
}
#endif

#endif // PHASLIT_ATOMICS_H
