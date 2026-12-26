#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "phaslit_atomics.c"

static PhaslitAtomicLatencySnapshot g_snapshot;

static void *writer_thread(void *arg) {
    (void)arg;
    phaslit_atomic_latency_store(&g_snapshot, 2.0, 96000.0, 256U, true);
    return NULL;
}

static void *reader_thread(void *arg) {
    (void)arg;
    double delta_frames = 0.0;
    double sample_rate = 0.0;
    uint32_t buffer_frames = 0U;
    bool valid = false;

    if (phaslit_atomic_latency_try_load(&g_snapshot, &delta_frames, &sample_rate, &buffer_frames, &valid)) {
        bool is_initial = (delta_frames == 1.0 && sample_rate == 48000.0 && buffer_frames == 128U && !valid);
        bool is_updated = (delta_frames == 2.0 && sample_rate == 96000.0 && buffer_frames == 256U && valid);
        assert(is_initial || is_updated);
    }
    return NULL;
}

int main(void) {
    phaslit_atomic_latency_init(&g_snapshot);
    phaslit_atomic_latency_store(&g_snapshot, 1.0, 48000.0, 128U, false);

    pthread_t writer;
    pthread_t reader;
    assert(pthread_create(&writer, NULL, writer_thread, NULL) == 0);
    assert(pthread_create(&reader, NULL, reader_thread, NULL) == 0);
    assert(pthread_join(writer, NULL) == 0);
    assert(pthread_join(reader, NULL) == 0);
    return 0;
}
