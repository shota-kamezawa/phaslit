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

/// Wait-free, lock-free SPSC triple-buffer coordination state backed by C11 atomics.
///
/// Bit layout of `state`:
/// - bits 0..1: index (0, 1, or 2) of the shared middle buffer slot
/// - bit 2 (`0x4`): dirty flag indicating an unconsumed frame is waiting in the middle slot
///
/// `write_index` is owned exclusively by the real-time producer thread.
/// `read_index` is owned exclusively by the UI consumer thread.
typedef struct {
    _Atomic uint32_t state;
    _Atomic bool active;
    uint32_t write_index;
    uint32_t read_index;
} PhaslitTripleBufferState;

void phaslit_triple_buffer_init(PhaslitTripleBufferState *tb);

uint32_t phaslit_triple_buffer_write_index(const PhaslitTripleBufferState *tb);

uint32_t phaslit_triple_buffer_publish(PhaslitTripleBufferState *tb);

bool phaslit_triple_buffer_try_consume(PhaslitTripleBufferState *tb, uint32_t *out_read_index);

uint32_t phaslit_triple_buffer_read_index(const PhaslitTripleBufferState *tb);

void phaslit_triple_buffer_set_active(PhaslitTripleBufferState *tb, bool active);

bool phaslit_triple_buffer_is_active(PhaslitTripleBufferState *tb);

/// Monotonic generation counter used to request a DSP pipeline reset on the real-time thread.
///
/// Non-real-time threads call `increment` (release); the audio thread compares `load` (acquire)
/// against the last generation it observed and resets its own state when they differ.
typedef struct {
    _Atomic uint64_t value;
} PhaslitAtomicGeneration;

void phaslit_atomic_generation_init(PhaslitAtomicGeneration *gen);

uint64_t phaslit_atomic_generation_increment(PhaslitAtomicGeneration *gen);

uint64_t phaslit_atomic_generation_load(const PhaslitAtomicGeneration *gen);

#ifdef __cplusplus
}
#endif

#endif // PHASLIT_ATOMICS_H
