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

/// Wait-free seqlock-protected I/O latency measurement snapshot backed by C11 atomics.
///
/// The real-time Core Audio IOProc publishes measured timestamp deltas (`inOutputTime - inInputTime`
/// in samples), active sample rate, and callback buffer frame count using release semantics without
/// locking or allocating. Non-real-time readers perform a wait-free acquire check to obtain a
/// consistent snapshot.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uint64_t io_delta_frames_bits;
    _Atomic uint64_t sample_rate_bits;
    _Atomic uint32_t io_buffer_frames;
    _Atomic uint32_t valid;
} PhaslitAtomicLatencySnapshot;

void phaslit_atomic_latency_init(PhaslitAtomicLatencySnapshot *snapshot);

void phaslit_atomic_latency_store(
    PhaslitAtomicLatencySnapshot *snapshot,
    double io_delta_frames,
    double sample_rate,
    uint32_t io_buffer_frames,
    bool valid
);

bool phaslit_atomic_latency_try_load(
    const PhaslitAtomicLatencySnapshot *snapshot,
    double *out_io_delta_frames,
    double *out_sample_rate,
    uint32_t *out_io_buffer_frames,
    bool *out_valid
);

#define PHASLIT_INPUT_MONITOR_ROUTING_MONO 0U
#define PHASLIT_INPUT_MONITOR_ROUTING_STEREO 1U
#define PHASLIT_INPUT_MONITOR_FLAG_MUTED (1U << 0)

/// Wait-free seqlock-protected input monitor control block backed by C11 atomics.
///
/// Writers serialize externally (on non-real-time threads) and publish monitor gain,
/// channel routing, and mute state atomically using release ordering. Real-time audio
/// readers perform a single wait-free, lock-free acquire check without spinning or allocating.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uint32_t gain_bits;
    _Atomic uint32_t routing_mode;
    _Atomic uint32_t primary_channel;
    _Atomic uint32_t secondary_channel;
    _Atomic uint32_t flags;
} PhaslitAtomicInputMonitorControl;

void phaslit_atomic_input_monitor_control_init(
    PhaslitAtomicInputMonitorControl *control,
    float gain,
    uint32_t routing_mode,
    uint32_t primary_channel,
    uint32_t secondary_channel,
    uint32_t flags
);

void phaslit_atomic_input_monitor_control_store(
    PhaslitAtomicInputMonitorControl *control,
    float gain,
    uint32_t routing_mode,
    uint32_t primary_channel,
    uint32_t secondary_channel,
    uint32_t flags
);

bool phaslit_atomic_input_monitor_control_try_load(
    const PhaslitAtomicInputMonitorControl *control,
    float *out_gain,
    uint32_t *out_routing_mode,
    uint32_t *out_primary_channel,
    uint32_t *out_secondary_channel,
    uint32_t *out_flags
);

/// Wait-free seqlock-protected input monitor level meter snapshot backed by C11 atomics.
///
/// The real-time Core Audio IOProc publishes peak, RMS, clipping state, and measured frame
/// count using release semantics without locking or allocating. Non-real-time UI/control
/// readers perform a wait-free acquire check to obtain a consistent snapshot.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uint32_t left_peak_bits;
    _Atomic uint32_t right_peak_bits;
    _Atomic uint32_t left_rms_bits;
    _Atomic uint32_t right_rms_bits;
    _Atomic uint32_t clipped;
    _Atomic uint32_t frame_count;
} PhaslitAtomicInputMonitorLevel;

void phaslit_atomic_input_monitor_level_init(PhaslitAtomicInputMonitorLevel *level);

void phaslit_atomic_input_monitor_level_store(
    PhaslitAtomicInputMonitorLevel *level,
    float left_peak,
    float right_peak,
    float left_rms,
    float right_rms,
    bool clipped,
    uint32_t frame_count
);

bool phaslit_atomic_input_monitor_level_try_load(
    const PhaslitAtomicInputMonitorLevel *level,
    float *out_left_peak,
    float *out_right_peak,
    float *out_left_rms,
    float *out_right_rms,
    bool *out_clipped,
    uint32_t *out_frame_count
);

#define PHASLIT_PITCH_SHIFT_FLAG_BYPASSED (1U << 0)

/// Wait-free seqlock-protected pitch shift control block backed by C11 atomics.
///
/// Writers serialize externally (on non-real-time threads) and publish semitone offset,
/// bypass flags, and reset generation counter atomically using release ordering. Real-time
/// audio readers perform a single wait-free, lock-free acquire check without spinning or allocating.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic int32_t semitones;
    _Atomic uint32_t flags;
    _Atomic uint64_t reset_generation;
} PhaslitAtomicPitchShiftControl;

void phaslit_atomic_pitch_shift_control_init(
    PhaslitAtomicPitchShiftControl *control,
    int32_t semitones,
    uint32_t flags,
    uint64_t reset_generation
);

void phaslit_atomic_pitch_shift_control_store(
    PhaslitAtomicPitchShiftControl *control,
    int32_t semitones,
    uint32_t flags,
    uint64_t reset_generation
);

bool phaslit_atomic_pitch_shift_control_try_load(
    const PhaslitAtomicPitchShiftControl *control,
    int32_t *out_semitones,
    uint32_t *out_flags,
    uint64_t *out_reset_generation
);

/// Wait-free, lock-free pipeline pointer swap slot backed by C11 atomics.
///
/// The non-real-time control thread serializes publications externally, stores a newly
/// constructed opaque pointer paired with a monotonically increasing generation using
/// seqlock release semantics, and polls `acknowledged_generation` to safely reclaim
/// retired pipelines only after the real-time audio thread has moved past them.
///
/// The real-time audio thread performs a single wait-free acquire load and publishes
/// its adopted generation via a release store without allocating, locking, or spinning.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uintptr_t published_pointer;
    _Atomic uint64_t published_generation;
    _Atomic uint64_t acknowledged_generation;
} PhaslitAtomicPipelineSlot;

void phaslit_atomic_pipeline_slot_init(
    PhaslitAtomicPipelineSlot *slot,
    uintptr_t initial_pointer,
    uint64_t initial_generation
);

void phaslit_atomic_pipeline_slot_publish(PhaslitAtomicPipelineSlot *slot, uintptr_t pointer, uint64_t generation);

bool phaslit_atomic_pipeline_slot_try_load(
    const PhaslitAtomicPipelineSlot *slot,
    uintptr_t *out_pointer,
    uint64_t *out_generation
);

void phaslit_atomic_pipeline_slot_acknowledge(PhaslitAtomicPipelineSlot *slot, uint64_t generation);

uint64_t phaslit_atomic_pipeline_slot_acknowledged_generation(const PhaslitAtomicPipelineSlot *slot);

#define PHASLIT_PLAYBACK_VOLUME_FLAG_MUTED (1U << 0)

/// Wait-free seqlock-protected playback volume control block backed by C11 atomics.
///
/// Writers serialize externally (on non-real-time threads) and publish main playback gain
/// and mute state atomically using release ordering. Real-time audio readers perform a single
/// wait-free, lock-free acquire check without spinning or allocating.
typedef struct {
    _Atomic uint64_t sequence;
    _Atomic uint32_t gain_bits;
    _Atomic uint32_t flags;
} PhaslitAtomicPlaybackVolume;

void phaslit_atomic_playback_volume_init(PhaslitAtomicPlaybackVolume *volume, float gain, uint32_t flags);

void phaslit_atomic_playback_volume_store(PhaslitAtomicPlaybackVolume *volume, float gain, uint32_t flags);

bool phaslit_atomic_playback_volume_try_load(
    const PhaslitAtomicPlaybackVolume *volume,
    float *out_gain,
    uint32_t *out_flags
);

#ifdef __cplusplus
}
#endif

#endif // PHASLIT_ATOMICS_H
