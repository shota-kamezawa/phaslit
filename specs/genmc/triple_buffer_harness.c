#include <assert.h>
#include <pthread.h>
#include <stdint.h>

#include "phaslit_atomics.c"

static PhaslitTripleBufferState g_tb;
// Non-atomic payload slots synchronized solely by PhaslitTripleBufferState.
static uint32_t g_slots[3];

static void *producer_thread(void *arg) {
    (void)arg;
    for (uint32_t frame = 1U; frame <= 3U; frame++) {
        uint32_t write_idx = phaslit_triple_buffer_write_index(&g_tb);
        assert(write_idx < 3U);
        g_slots[write_idx] = frame;
        (void)phaslit_triple_buffer_publish(&g_tb);
    }
    return NULL;
}

static void *consumer_thread(void *arg) {
    (void)arg;
    // Reading the initial owned slot establishes a conflict target if the
    // producer reuses slot 2 without release ordering on consume.
    uint32_t initial_idx = phaslit_triple_buffer_read_index(&g_tb);
    assert(initial_idx < 3U);
    assert(g_slots[initial_idx] == 0U);

    uint32_t last_seen = 0U;
    for (int poll = 0; poll < 2; poll++) {
        uint32_t read_idx = 0U;
        if (phaslit_triple_buffer_try_consume(&g_tb, &read_idx)) {
            assert(read_idx < 3U);
            uint32_t value = g_slots[read_idx];
            assert(value >= 1U && value <= 3U);
            assert(value > last_seen);
            last_seen = value;
        }
    }
    return NULL;
}

int main(void) {
    phaslit_triple_buffer_init(&g_tb);
    g_slots[0] = 0U;
    g_slots[1] = 0U;
    g_slots[2] = 0U;

    pthread_t producer;
    pthread_t consumer;
    assert(pthread_create(&producer, NULL, producer_thread, NULL) == 0);
    assert(pthread_create(&consumer, NULL, consumer_thread, NULL) == 0);
    assert(pthread_join(producer, NULL) == 0);
    assert(pthread_join(consumer, NULL) == 0);
    return 0;
}
