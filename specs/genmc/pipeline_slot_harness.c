#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

#include "phaslit_atomics.c"

typedef struct {
    uint64_t generation;
    uint32_t payload;
} DummyPipeline;

typedef struct {
    DummyPipeline *initial_pipeline;
    DummyPipeline *published_pipeline;
    int initial_freed_by_control;
} ControlResult;

static PhaslitAtomicPipelineSlot g_slot;

static void *control_thread(void *arg) {
    ControlResult *result = (ControlResult *)arg;
    DummyPipeline *next_pipeline = (DummyPipeline *)malloc(sizeof(DummyPipeline));
    assert(next_pipeline != NULL);
    next_pipeline->generation = 2ULL;
    next_pipeline->payload = 202U;
    result->published_pipeline = next_pipeline;

    phaslit_atomic_pipeline_slot_publish(&g_slot, (uintptr_t)next_pipeline, 2ULL);

    if (phaslit_atomic_pipeline_slot_acknowledged_generation(&g_slot) >= 2ULL) {
        free(result->initial_pipeline);
        result->initial_freed_by_control = 1;
    }
    return NULL;
}

static void *audio_thread(void *arg) {
    DummyPipeline *active = (DummyPipeline *)arg;
    assert(active->generation == 1ULL);
    assert(active->payload == 101U);

    uintptr_t next_ptr = 0U;
    uint64_t next_gen = 0ULL;
    if (phaslit_atomic_pipeline_slot_try_load(&g_slot, &next_ptr, &next_gen) && next_gen > 1ULL) {
        active = (DummyPipeline *)next_ptr;
        assert(active->generation == 2ULL);
        assert(active->payload == 202U);
        phaslit_atomic_pipeline_slot_acknowledge(&g_slot, next_gen);
    } else {
        assert(active->generation == 1ULL);
        assert(active->payload == 101U);
    }
    return NULL;
}

int main(void) {
    DummyPipeline *initial_pipeline = (DummyPipeline *)malloc(sizeof(DummyPipeline));
    assert(initial_pipeline != NULL);
    initial_pipeline->generation = 1ULL;
    initial_pipeline->payload = 101U;

    ControlResult result = {
        .initial_pipeline = initial_pipeline,
        .published_pipeline = NULL,
        .initial_freed_by_control = 0,
    };

    phaslit_atomic_pipeline_slot_init(&g_slot, (uintptr_t)initial_pipeline, 1ULL);

    pthread_t control;
    pthread_t audio;
    assert(pthread_create(&control, NULL, control_thread, &result) == 0);
    assert(pthread_create(&audio, NULL, audio_thread, initial_pipeline) == 0);
    assert(pthread_join(control, NULL) == 0);
    assert(pthread_join(audio, NULL) == 0);

    if (!result.initial_freed_by_control) {
        free(initial_pipeline);
    }
    free(result.published_pipeline);
    return 0;
}
