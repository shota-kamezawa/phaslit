#include "phaslit_atomics.h"
#include <string.h>

static uint32_t phaslit_float_to_bits(float value) {
    uint32_t bits = 0U;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static float phaslit_bits_to_float(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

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
    atomic_store_explicit(&snapshot->sample_rate_bits, phaslit_double_to_bits(sample_rate), memory_order_relaxed);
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

void phaslit_atomic_input_monitor_control_init(
    PhaslitAtomicInputMonitorControl *control,
    float gain,
    uint32_t routing_mode,
    uint32_t primary_channel,
    uint32_t secondary_channel,
    uint32_t flags
) {
    atomic_init(&control->sequence, 0ULL);
    atomic_init(&control->gain_bits, phaslit_float_to_bits(gain));
    atomic_init(&control->routing_mode, routing_mode);
    atomic_init(&control->primary_channel, primary_channel);
    atomic_init(&control->secondary_channel, secondary_channel);
    atomic_init(&control->flags, flags);
}

void phaslit_atomic_input_monitor_control_store(
    PhaslitAtomicInputMonitorControl *control,
    float gain,
    uint32_t routing_mode,
    uint32_t primary_channel,
    uint32_t secondary_channel,
    uint32_t flags
) {
    uint64_t seq = atomic_load_explicit(&control->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&control->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&control->gain_bits, phaslit_float_to_bits(gain), memory_order_relaxed);
    atomic_store_explicit(&control->routing_mode, routing_mode, memory_order_relaxed);
    atomic_store_explicit(&control->primary_channel, primary_channel, memory_order_relaxed);
    atomic_store_explicit(&control->secondary_channel, secondary_channel, memory_order_relaxed);
    atomic_store_explicit(&control->flags, flags, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&control->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_input_monitor_control_try_load(
    const PhaslitAtomicInputMonitorControl *control,
    float *out_gain,
    uint32_t *out_routing_mode,
    uint32_t *out_primary_channel,
    uint32_t *out_secondary_channel,
    uint32_t *out_flags
) {
    uint64_t s1 = atomic_load_explicit(&control->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uint32_t gain_bits = atomic_load_explicit(&control->gain_bits, memory_order_relaxed);
    uint32_t routing_mode = atomic_load_explicit(&control->routing_mode, memory_order_relaxed);
    uint32_t primary_channel = atomic_load_explicit(&control->primary_channel, memory_order_relaxed);
    uint32_t secondary_channel = atomic_load_explicit(&control->secondary_channel, memory_order_relaxed);
    uint32_t flags = atomic_load_explicit(&control->flags, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&control->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_gain = phaslit_bits_to_float(gain_bits);
    *out_routing_mode = routing_mode;
    *out_primary_channel = primary_channel;
    *out_secondary_channel = secondary_channel;
    *out_flags = flags;
    return true;
}

void phaslit_atomic_input_monitor_level_init(PhaslitAtomicInputMonitorLevel *level) {
    uint32_t zero_bits = phaslit_float_to_bits(0.0f);
    atomic_init(&level->sequence, 0ULL);
    atomic_init(&level->left_peak_bits, zero_bits);
    atomic_init(&level->right_peak_bits, zero_bits);
    atomic_init(&level->left_rms_bits, zero_bits);
    atomic_init(&level->right_rms_bits, zero_bits);
    atomic_init(&level->clipped, 0U);
    atomic_init(&level->frame_count, 0U);
}

void phaslit_atomic_input_monitor_level_store(
    PhaslitAtomicInputMonitorLevel *level,
    float left_peak,
    float right_peak,
    float left_rms,
    float right_rms,
    bool clipped,
    uint32_t frame_count
) {
    uint64_t seq = atomic_load_explicit(&level->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&level->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&level->left_peak_bits, phaslit_float_to_bits(left_peak), memory_order_relaxed);
    atomic_store_explicit(&level->right_peak_bits, phaslit_float_to_bits(right_peak), memory_order_relaxed);
    atomic_store_explicit(&level->left_rms_bits, phaslit_float_to_bits(left_rms), memory_order_relaxed);
    atomic_store_explicit(&level->right_rms_bits, phaslit_float_to_bits(right_rms), memory_order_relaxed);
    atomic_store_explicit(&level->clipped, clipped ? 1U : 0U, memory_order_relaxed);
    atomic_store_explicit(&level->frame_count, frame_count, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&level->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_input_monitor_level_try_load(
    const PhaslitAtomicInputMonitorLevel *level,
    float *out_left_peak,
    float *out_right_peak,
    float *out_left_rms,
    float *out_right_rms,
    bool *out_clipped,
    uint32_t *out_frame_count
) {
    uint64_t s1 = atomic_load_explicit(&level->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uint32_t left_peak_bits = atomic_load_explicit(&level->left_peak_bits, memory_order_relaxed);
    uint32_t right_peak_bits = atomic_load_explicit(&level->right_peak_bits, memory_order_relaxed);
    uint32_t left_rms_bits = atomic_load_explicit(&level->left_rms_bits, memory_order_relaxed);
    uint32_t right_rms_bits = atomic_load_explicit(&level->right_rms_bits, memory_order_relaxed);
    uint32_t clipped = atomic_load_explicit(&level->clipped, memory_order_relaxed);
    uint32_t frame_count = atomic_load_explicit(&level->frame_count, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&level->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_left_peak = phaslit_bits_to_float(left_peak_bits);
    *out_right_peak = phaslit_bits_to_float(right_peak_bits);
    *out_left_rms = phaslit_bits_to_float(left_rms_bits);
    *out_right_rms = phaslit_bits_to_float(right_rms_bits);
    *out_clipped = (clipped != 0U);
    *out_frame_count = frame_count;
    return true;
}

void phaslit_atomic_pitch_shift_control_init(
    PhaslitAtomicPitchShiftControl *control,
    int32_t semitones,
    uint32_t flags,
    uint64_t reset_generation
) {
    atomic_init(&control->sequence, 0ULL);
    atomic_init(&control->semitones, semitones);
    atomic_init(&control->flags, flags);
    atomic_init(&control->reset_generation, reset_generation);
}

void phaslit_atomic_pitch_shift_control_store(
    PhaslitAtomicPitchShiftControl *control,
    int32_t semitones,
    uint32_t flags,
    uint64_t reset_generation
) {
    uint64_t seq = atomic_load_explicit(&control->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&control->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&control->semitones, semitones, memory_order_relaxed);
    atomic_store_explicit(&control->flags, flags, memory_order_relaxed);
    atomic_store_explicit(&control->reset_generation, reset_generation, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&control->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_pitch_shift_control_try_load(
    const PhaslitAtomicPitchShiftControl *control,
    int32_t *out_semitones,
    uint32_t *out_flags,
    uint64_t *out_reset_generation
) {
    uint64_t s1 = atomic_load_explicit(&control->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    int32_t semitones = atomic_load_explicit(&control->semitones, memory_order_relaxed);
    uint32_t flags = atomic_load_explicit(&control->flags, memory_order_relaxed);
    uint64_t reset_generation = atomic_load_explicit(&control->reset_generation, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&control->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_semitones = semitones;
    *out_flags = flags;
    *out_reset_generation = reset_generation;
    return true;
}

void phaslit_atomic_pipeline_slot_init(
    PhaslitAtomicPipelineSlot *slot,
    uintptr_t initial_pointer,
    uint64_t initial_generation
) {
    atomic_init(&slot->sequence, 0ULL);
    atomic_init(&slot->published_pointer, initial_pointer);
    atomic_init(&slot->published_generation, initial_generation);
    atomic_init(&slot->acknowledged_generation, initial_generation);
}

void phaslit_atomic_pipeline_slot_publish(PhaslitAtomicPipelineSlot *slot, uintptr_t pointer, uint64_t generation) {
    uint64_t seq = atomic_load_explicit(&slot->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&slot->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&slot->published_pointer, pointer, memory_order_relaxed);
    atomic_store_explicit(&slot->published_generation, generation, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&slot->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_pipeline_slot_try_load(
    const PhaslitAtomicPipelineSlot *slot,
    uintptr_t *out_pointer,
    uint64_t *out_generation
) {
    uint64_t s1 = atomic_load_explicit(&slot->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uintptr_t pointer = atomic_load_explicit(&slot->published_pointer, memory_order_relaxed);
    uint64_t generation = atomic_load_explicit(&slot->published_generation, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&slot->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_pointer = pointer;
    *out_generation = generation;
    return true;
}

void phaslit_atomic_pipeline_slot_acknowledge(PhaslitAtomicPipelineSlot *slot, uint64_t generation) {
    atomic_store_explicit(&slot->acknowledged_generation, generation, memory_order_release);
}

uint64_t phaslit_atomic_pipeline_slot_acknowledged_generation(const PhaslitAtomicPipelineSlot *slot) {
    return atomic_load_explicit(&slot->acknowledged_generation, memory_order_acquire);
}

void phaslit_atomic_playback_volume_init(PhaslitAtomicPlaybackVolume *volume, float gain, uint32_t flags) {
    atomic_init(&volume->sequence, 0ULL);
    atomic_init(&volume->gain_bits, phaslit_float_to_bits(gain));
    atomic_init(&volume->flags, flags);
}

void phaslit_atomic_playback_volume_store(PhaslitAtomicPlaybackVolume *volume, float gain, uint32_t flags) {
    uint64_t seq = atomic_load_explicit(&volume->sequence, memory_order_relaxed);
    // Mark write in progress (odd sequence number).
    atomic_store_explicit(&volume->sequence, seq + 1ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    atomic_store_explicit(&volume->gain_bits, phaslit_float_to_bits(gain), memory_order_relaxed);
    atomic_store_explicit(&volume->flags, flags, memory_order_relaxed);

    // Publish consistent snapshot (even sequence number).
    atomic_store_explicit(&volume->sequence, seq + 2ULL, memory_order_release);
}

bool phaslit_atomic_playback_volume_try_load(
    const PhaslitAtomicPlaybackVolume *volume,
    float *out_gain,
    uint32_t *out_flags
) {
    uint64_t s1 = atomic_load_explicit(&volume->sequence, memory_order_acquire);
    if ((s1 & 1ULL) != 0ULL) {
        return false;
    }

    uint32_t gain_bits = atomic_load_explicit(&volume->gain_bits, memory_order_relaxed);
    uint32_t flags = atomic_load_explicit(&volume->flags, memory_order_relaxed);

    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&volume->sequence, memory_order_relaxed);
    if (s1 != s2) {
        return false;
    }

    *out_gain = phaslit_bits_to_float(gain_bits);
    *out_flags = flags;
    return true;
}
