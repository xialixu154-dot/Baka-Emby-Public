// Exercise the same 1080p slots and cancellation path without a GPU or disk I/O.
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libavutil/avutil.h>
#include <libavutil/time.h>
#define LOG(...) fprintf(stderr, __VA_ARGS__)
enum { PIXELS = 1920 * 1080 };
#include "queue.h"

static int frames;
static int read_count;
static atomic_int published;
static int fail_at;
static uint8_t planes[FRAME_BYTES];

static void *produce(void *opaque) {
    Queue *q = opaque;
    for (int i = 0; i < frames * 2 - 1; ++i) {
        memcpy(planes, &i, sizeof(i));
        planes[PIXELS] = (uint8_t)i;
        planes[FRAME_BYTES - 1] = (uint8_t)(i >> 8);
        if (enqueue(q, planes, planes + PIXELS, planes + PIXELS * 5 / 4))
            break;
        atomic_fetch_add(&published, 1);
    }
    pthread_mutex_lock(&q->lock);
    q->frames = stopped ? 0 : frames;
    q->done = 1;
    pthread_cond_broadcast(&q->changed);
    pthread_mutex_unlock(&q->lock);
    return NULL;
}

static int inspect(void *ctx, uint8_t *frame, int64_t pts) {
    if (read_count == 0) {
        while (published != SLOTS)
            usleep(100);
        usleep(5000);
        assert(published == SLOTS);
    }
    int id;
    memcpy(&id, frame, sizeof(id));
    assert(id == read_count && frame[PIXELS] == (uint8_t)id);
    assert(frame[FRAME_BYTES - 1] == (uint8_t)(id >> 8));
    assert(pts == ((int64_t)read_count * 1001000000 + 30000) / 60000);
    return read_count++ == fail_at ? -1 : 0;
}

int main(void) {
    frames = 54000;
    fail_at = 0; // encoder stops with producer blocked on a full queue
    AVRational rate = {30000, 1001};
    assert(!pipeline("", "", rate, inspect, NULL));
    assert(stopped && read_count == 1 && published == SLOTS);
    stopped = 0;
    published = read_count = 0;
    fail_at = -1;
    assert(pipeline("", "", rate, inspect, NULL) == frames);
    assert(read_count == 107999);
    puts("PASS: backpressure, failure wakeup, reuse, NTSC PTS, ordered 107999 frames");
}
