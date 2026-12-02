#include "phaslit_atomics.h"
#include <string.h>

static uint64_t phaslit_double_to_bits(double value) {
    uint64_t bits = 0ULL;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static double phaslit_bits_to_double(uint64_t bits) {
    double value = 0.0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

void phaslit_atomic_param_init(
    PhaslitAtomicParamBlock *block,
    uint32_t w0,
    uint32_t w1,
    uint32_t w2,
    uint32_t w3,
    uint32_t w4,
    uint32_t w5
) {
    atomic_init(&block->sequence, 0ULL);
    atomic_init(&block->words[0], w0);
    atomic_init(&block->words[1], w1);
    atomic_init(&block->words[2], w2);
    atomic_init(&block->words[3], w3);
    atomic_init(&block->words[4], w4);
    atomic_init(&block->words[5], w5);
}

void phaslit_atomic_param_store(
    PhaslitAtomicParamBlock *block,
    uint32_t w0,
    uint32_t w1,
    uint32_t w2,
    uint32_t w3,
    uint32_t w4,
    uint32_t w5
) {
    uint64_t seq = atomic_load_explicit(&block->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&block->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&block->words[0], w0, memory_order_relaxed);
    atomic_store_explicit(&block->words[1], w1, memory_order_relaxed);
    atomic_store_explicit(&block->words[2], w2, memory_order_relaxed);
    atomic_store_explicit(&block->words[3], w3, memory_order_relaxed);
    atomic_store_explicit(&block->words[4], w4, memory_order_relaxed);
    atomic_store_explicit(&block->words[5], w5, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&block->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_param_try_load(
    PhaslitAtomicParamBlock *block,
    uint32_t *w0,
    uint32_t *w1,
    uint32_t *w2,
    uint32_t *w3,
    uint32_t *w4,
    uint32_t *w5
) {
    uint64_t s1 = atomic_load_explicit(&block->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uint32_t r0 = atomic_load_explicit(&block->words[0], memory_order_relaxed);
    uint32_t r1 = atomic_load_explicit(&block->words[1], memory_order_relaxed);
    uint32_t r2 = atomic_load_explicit(&block->words[2], memory_order_relaxed);
    uint32_t r3 = atomic_load_explicit(&block->words[3], memory_order_relaxed);
    uint32_t r4 = atomic_load_explicit(&block->words[4], memory_order_relaxed);
    uint32_t r5 = atomic_load_explicit(&block->words[5], memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&block->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *w0 = r0;
    *w1 = r1;
    *w2 = r2;
    *w3 = r3;
    *w4 = r4;
    *w5 = r5;
    return true;
}

void phaslit_triple_buffer_init(PhaslitTripleBufferState *tb) {
    atomic_init(&tb->state, 1U);
    atomic_init(&tb->active, true);
    tb->write_index = 0U;
    tb->read_index = 2U;
}

uint32_t phaslit_triple_buffer_write_index(const PhaslitTripleBufferState *tb) {
    return tb->write_index;
}

uint32_t phaslit_triple_buffer_publish(PhaslitTripleBufferState *tb) {
    uint32_t next_state = (tb->write_index & 0x3U) | 0x4U;
    uint32_t prev = atomic_exchange_explicit(&tb->state, next_state, memory_order_acq_rel);
    tb->write_index = prev & 0x3U;
    return tb->write_index;
}

bool phaslit_triple_buffer_try_consume(PhaslitTripleBufferState *tb, uint32_t *out_read_index) {
    uint32_t cur = atomic_load_explicit(&tb->state, memory_order_relaxed);
    if ((cur & 0x4U) == 0U) {
        *out_read_index = tb->read_index;
        return false;
    }

    uint32_t prev = atomic_exchange_explicit(&tb->state, tb->read_index & 0x3U, memory_order_acq_rel);
    tb->read_index = prev & 0x3U;
    *out_read_index = tb->read_index;
    return true;
}

uint32_t phaslit_triple_buffer_read_index(const PhaslitTripleBufferState *tb) {
    return tb->read_index;
}

void phaslit_triple_buffer_set_active(PhaslitTripleBufferState *tb, bool active) {
    atomic_store_explicit(&tb->active, active, memory_order_release);
}

bool phaslit_triple_buffer_is_active(PhaslitTripleBufferState *tb) {
    return atomic_load_explicit(&tb->active, memory_order_acquire);
}

void phaslit_atomic_generation_init(PhaslitAtomicGeneration *gen) {
    atomic_init(&gen->value, 0ULL);
}

uint64_t phaslit_atomic_generation_increment(PhaslitAtomicGeneration *gen) {
    return atomic_fetch_add_explicit(&gen->value, 1ULL, memory_order_release) + 1ULL;
}

uint64_t phaslit_atomic_generation_load(const PhaslitAtomicGeneration *gen) {
    return atomic_load_explicit(&gen->value, memory_order_acquire);
}

void phaslit_atomic_latency_init(PhaslitAtomicLatencySnapshot *snapshot) {
    atomic_init(&snapshot->sequence, 0ULL);
    atomic_init(&snapshot->io_delta_frames_bits, 0ULL);
    atomic_init(&snapshot->sample_rate_bits, 0ULL);
    atomic_init(&snapshot->io_buffer_frames, 0U);
    atomic_init(&snapshot->valid, 0U);
}

void phaslit_atomic_latency_store(
    PhaslitAtomicLatencySnapshot *snapshot,
    double io_delta_frames,
    double sample_rate,
    uint32_t io_buffer_frames,
    bool valid
) {
    uint64_t seq = atomic_load_explicit(&snapshot->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&snapshot->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(
        &snapshot->io_delta_frames_bits,
        phaslit_double_to_bits(io_delta_frames),
        memory_order_relaxed
    );
    atomic_store_explicit(
        &snapshot->sample_rate_bits,
        phaslit_double_to_bits(sample_rate),
        memory_order_relaxed
    );
    atomic_store_explicit(&snapshot->io_buffer_frames, io_buffer_frames, memory_order_relaxed);
    atomic_store_explicit(&snapshot->valid, valid ? 1U : 0U, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&snapshot->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_latency_try_load(
    const PhaslitAtomicLatencySnapshot *snapshot,
    double *out_io_delta_frames,
    double *out_sample_rate,
    uint32_t *out_io_buffer_frames,
    bool *out_valid
) {
    uint64_t s1 = atomic_load_explicit(&snapshot->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uint64_t delta_bits = atomic_load_explicit(&snapshot->io_delta_frames_bits, memory_order_relaxed);
    uint64_t rate_bits = atomic_load_explicit(&snapshot->sample_rate_bits, memory_order_relaxed);
    uint32_t buffer_frames = atomic_load_explicit(&snapshot->io_buffer_frames, memory_order_relaxed);
    uint32_t valid_flag = atomic_load_explicit(&snapshot->valid, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&snapshot->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_io_delta_frames = phaslit_bits_to_double(delta_bits);
    *out_sample_rate = phaslit_bits_to_double(rate_bits);
    *out_io_buffer_frames = buffer_frames;
    *out_valid = (valid_flag != 0U);
    return true;
}
