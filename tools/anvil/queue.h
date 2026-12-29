// One producer, one consumer. The reader owns the head slot through the entire
// synchronous encoder callback; the writer cannot reuse it until release.
enum { SLOTS = 3 };
#define FRAME_BYTES ((size_t)PIXELS * 3 / 2)
typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    uint8_t *storage;
    int head, count, peak, done, frames;
    const char *input, *dir;
    AVRational rate;
} Queue;

static atomic_bool stopped;

static int enqueue(Queue *q, const uint8_t *y, const uint8_t *u, const uint8_t *v) {
    pthread_mutex_lock(&q->lock);
    while (!stopped && q->count == SLOTS)
        pthread_cond_wait(&q->changed, &q->lock);
    if (stopped) {
        pthread_mutex_unlock(&q->lock);
        return -1;
    }
    int slot = (q->head + q->count) % SLOTS;
    pthread_mutex_unlock(&q->lock);
    uint8_t *dst = q->storage + slot * FRAME_BYTES;
    memcpy(dst, y, PIXELS);
    memcpy(dst + PIXELS, u, PIXELS / 4);
    memcpy(dst + PIXELS * 5 / 4, v, PIXELS / 4);
    pthread_mutex_lock(&q->lock);
    if (++q->count > q->peak)
        q->peak = q->count;
    pthread_cond_signal(&q->changed);
    pthread_mutex_unlock(&q->lock);
    return 0;
}

static void *produce(void *opaque);
typedef int (*Sink)(void *, uint8_t *, int64_t);

static int pipeline(const char *input, const char *dir, AVRational rate, Sink write_frame,
                    void *ctx) {
    Queue q = {.lock = PTHREAD_MUTEX_INITIALIZER,
               .changed = PTHREAD_COND_INITIALIZER,
               .input = input,
               .dir = dir,
               .rate = rate};
    pthread_t worker;
    q.storage = malloc(SLOTS * FRAME_BYTES);
    int count = 0, success = 0;
    int64_t sink_us = 0;
    if (!q.storage || pthread_create(&worker, NULL, produce, &q))
        goto cleanup;
    pthread_mutex_lock(&q.lock);
    for (;;) {
        while (!q.count && !q.done && !stopped)
            pthread_cond_wait(&q.changed, &q.lock);
        if (stopped || !q.count || (q.done && !q.frames))
            break;
        uint8_t *frame = q.storage + q.head * FRAME_BYTES;
        pthread_mutex_unlock(&q.lock);
        const int64_t pts =
            av_rescale_q(count, (AVRational){rate.den, 2 * rate.num}, AV_TIME_BASE_Q);
        int64_t t = av_gettime_relative();
        int rc = write_frame(ctx, frame, pts);
        sink_us += av_gettime_relative() - t;
        pthread_mutex_lock(&q.lock);
        if (rc) {
            stopped = 1;
            break;
        }
        ++count;
        q.head = (q.head + 1) % SLOTS;
        --q.count;
        pthread_cond_signal(&q.changed);
    }
    pthread_cond_broadcast(&q.changed);
    pthread_mutex_unlock(&q.lock);
    pthread_join(worker, NULL);
    success = !stopped && q.frames > 1 && count == 2 * q.frames - 1;
    LOG("success=%d delivered=%d queuePeak=%d capacityBytes=%zu sinkUs=%lld\n", success, count,
        q.peak, SLOTS * FRAME_BYTES, (long long)sink_us);
cleanup:
    free(q.storage);
    pthread_cond_destroy(&q.changed);
    pthread_mutex_destroy(&q.lock);
    return success ? q.frames : 0;
}
