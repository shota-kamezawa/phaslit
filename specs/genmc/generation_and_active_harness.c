#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "phaslit_atomics.c"

static PhaslitAtomicGeneration g_generation;
static uint32_t g_reset_payload;

static PhaslitTripleBufferState g_tb;
static uint32_t g_active_payload;

static void *writer_thread(void *arg) {
    (void)arg;
    g_reset_payload = 42U;
    uint64_t next_gen = phaslit_atomic_generation_increment(&g_generation);
    assert(next_gen == 1ULL);

    g_active_payload = 99U;
    phaslit_triple_buffer_set_active(&g_tb, true);
    return NULL;
}

static void *reader_thread(void *arg) {
    (void)arg;
    if (phaslit_atomic_generation_load(&g_generation) >= 1ULL) {
        assert(g_reset_payload == 42U);
    }

    if (phaslit_triple_buffer_is_active(&g_tb)) {
        assert(g_active_payload == 99U);
    }
    return NULL;
}

int main(void) {
    phaslit_atomic_generation_init(&g_generation);
    g_reset_payload = 0U;

    phaslit_triple_buffer_init(&g_tb);
    phaslit_triple_buffer_set_active(&g_tb, false);
    g_active_payload = 0U;

    pthread_t writer;
    pthread_t reader;
    assert(pthread_create(&writer, NULL, writer_thread, NULL) == 0);
    assert(pthread_create(&reader, NULL, reader_thread, NULL) == 0);
    assert(pthread_join(writer, NULL) == 0);
    assert(pthread_join(reader, NULL) == 0);
    return 0;
}
