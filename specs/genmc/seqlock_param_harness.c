#include <assert.h>
#include <pthread.h>
#include <stdint.h>

#include "phaslit_atomics.c"

static PhaslitAtomicParamBlock g_block;

static void *writer_thread(void *arg) {
    (void)arg;
    phaslit_atomic_param_store(&g_block, 2U, 2U, 2U, 2U, 2U, 2U, 2U);
    return NULL;
}

static void *reader_thread(void *arg) {
    (void)arg;
    uint32_t w0 = 0U;
    uint32_t w1 = 0U;
    uint32_t w2 = 0U;
    uint32_t w3 = 0U;
    uint32_t w4 = 0U;
    uint32_t w5 = 0U;
    uint32_t w6 = 0U;

    if (phaslit_atomic_param_try_load(&g_block, &w0, &w1, &w2, &w3, &w4, &w5, &w6)) {
        assert(w0 == 1U || w0 == 2U);
        assert(w1 == w0);
        assert(w2 == w0);
        assert(w3 == w0);
        assert(w4 == w0);
        assert(w5 == w0);
        assert(w6 == w0);
    }
    return NULL;
}

int main(void) {
    phaslit_atomic_param_init(&g_block, 1U, 1U, 1U, 1U, 1U, 1U, 1U);

    pthread_t writer;
    pthread_t reader;
    assert(pthread_create(&writer, NULL, writer_thread, NULL) == 0);
    assert(pthread_create(&reader, NULL, reader_thread, NULL) == 0);
    assert(pthread_join(writer, NULL) == 0);
    assert(pthread_join(reader, NULL) == 0);
    return 0;
}
