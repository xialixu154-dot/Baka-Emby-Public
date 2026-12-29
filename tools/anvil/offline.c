// Research-only variable-geometry CFR exporter. No mpv dependency, no synthetic end frame.
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdatomic.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/time.h>
#ifdef __ANDROID__
#include <android/log.h>
#include <jni.h>
#define REPORT(...) __android_log_print(ANDROID_LOG_INFO, "BakaAnvil", __VA_ARGS__)
#else
#define REPORT(...) fprintf(stderr, __VA_ARGS__)
#endif
#define LOG(fmt, ...) REPORT("%s:%d " fmt, __FILE__, __LINE__, ##__VA_ARGS__)
#define MP_WARN(f, ...) LOG(__VA_ARGS__)
#define MP_INFO(f, ...) LOG(__VA_ARGS__)
#define CHECK_VK(expr)                                                                             \
    do {                                                                                           \
        VkResult r = (expr);                                                                       \
        if (r != VK_SUCCESS) {                                                                     \
            LOG("%s VkResult=%d\n", #expr, r);                                                     \
            return -1;                                                                             \
        }                                                                                          \
    } while (0)
struct mp_filter {
    const char *dir;
};
#include "kernels.h"

// The JNI entry is serialized by the Android Anvil.busy guard. The same
// producer/consumer job owns these dimensions until the worker is joined.
enum { DEFAULT_WIDTH = 1920, DEFAULT_HEIGHT = 1080 };
static int WIDTH=DEFAULT_WIDTH, HEIGHT=DEFAULT_HEIGHT, PIXELS=DEFAULT_WIDTH*DEFAULT_HEIGHT;
static int set_geometry(int w,int h) {
    if(w<320 || h<180 || w>1920 || h>1080 || w%4 || h%4) return -1;
    WIDTH=w; HEIGHT=h; PIXELS=w*h;
    return 0;
}
static const char *last_error = "未开始";
static const char *last_backend = "未完成";
#include "queue.h"
typedef struct {
    struct vk_compute vk;
#ifdef BAKA_QNN
    struct qnn_state q;
#endif
    float *flow;
    Queue *out;
    AVFrame *prev;
    AVRational tb, rate;
    int64_t first, start, decode, prep, gpu, copy, htp, residual, enqueue_time;
    int frames, with_mv, htp_frames;
} Export;

static void pack(uint8_t *dst, AVFrame *src) {
    int ys, cs, u, v;
    vk_pack_yuv(dst, src->data[0], src->linesize[0], src->data[1], src->linesize[1], src->data[2],
                src->linesize[2], WIDTH, HEIGHT, &ys, &cs, &u, &v);
}

static int emit(Export *e, uint8_t *y, uint8_t *u, uint8_t *v) {
    int64_t begin = av_gettime_relative();
    if (enqueue(e->out, y, u, v))
        return -1;
    e->enqueue_time += av_gettime_relative() - begin;
    return 0;
}

static int accept_frame(Export *e, AVFrame *cur) {
    struct vk_compute *g = &e->vk;
    int64_t pts = cur->best_effort_timestamp;
    if (stopped || cur->width != WIDTH || cur->height != HEIGHT ||
        cur->format != AV_PIX_FMT_YUV420P || (cur->flags & AV_FRAME_FLAG_INTERLACED) || pts == AV_NOPTS_VALUE || cur->decode_error_flags ||
        e->frames >= INT_MAX / 2) {
        last_error = "解码帧尺寸、像素格式或逐行扫描条件不符";
        return -1;
    }
    if (!e->frames)
        e->first = pts;
    const double delta = (pts - e->first) * av_q2d(e->tb) - e->frames / av_q2d(e->rate);
    if (fabs(delta) > 0.002) {
        LOG("non-CFR delta=%g\n", delta);
        last_error = "视频实际时间戳不是稳定固定帧率";
        return -1;
    }
    int64_t t = av_gettime_relative();
    pack(g->curr_yuv_ptr, cur);
    if (e->frames) {
        AVFrameSideData *sd = av_frame_get_side_data(cur, AV_FRAME_DATA_MOTION_VECTORS);
        int n = sd ? sd->size / sizeof(AVMotionVector) : 0;
        if (n)
            ++e->with_mv;
        zoh_fill(n ? (AVMotionVector *)sd->data : NULL, n, e->flow, e->flow + PIXELS, HEIGHT,
                 WIDTH);
        int h, w;
        downsample(e->flow, g->sm_fx_a_ptr, HEIGHT, WIDTH, PA_DS, &h, &w);
        downsample(e->flow + PIXELS, g->sm_fy_a_ptr, HEIGHT, WIDTH, PA_DS, &h, &w);
        pack(g->prev_yuv_ptr, e->prev);
        struct pc_residual_yuv pc = {.W = WIDTH,
                                     .H = HEIGHT,
                                     .y_stride = WIDTH,
                                     .in_scale = 1.0f / 255,
                                     .uv_stride = WIDTH / 2};
#ifdef BAKA_QNN
        if (e->q.ready) {
            pc.in_scale = e->q.in_scale;
            pc.in_offset = e->q.in_offset;
            pc.out_scale = e->q.out_scale;
            pc.out_offset = e->q.out_offset;
        }
#endif
        e->prep += av_gettime_relative() - t;
        t = av_gettime_relative();
        if (vk_dispatch(g, WIDTH, WIDTH / 2, PIXELS, PIXELS * 5 / 4, 1, 1.0f / pc.in_scale,
                        pc.in_offset)) {
            last_error = "GPU 运动变形计算失败";
            return -1;
        }
        e->gpu += av_gettime_relative() - t;
#ifdef BAKA_QNN
        if (e->q.ready) {
            t = av_gettime_relative();
            memcpy(e->q.in_quant_buf, g->nhwc_u8_ptr, PIXELS * 6);
            e->copy += av_gettime_relative() - t;
            t = av_gettime_relative();
            Qnn_ErrorHandle_t status = qnn_execute(&e->q);
            if (status != QNN_SUCCESS) {
                LOG("graphExecute=0x%llx\n", (unsigned long long)status);
                last_error = "NPU graphExecute 失败，详见诊断日志";
                return -1;
            }
            e->htp += av_gettime_relative() - t;
            ++e->htp_frames;
            t = av_gettime_relative();
            memcpy(g->qnn_out_ptr, e->q.out_quant_buf, PIXELS * 3);
            e->copy += av_gettime_relative() - t;
            pc.qnn_ok = 1;
        }
#endif
        t = av_gettime_relative();
        memset(g->y_ptr, 0, g->y_size);
        memset(g->u_ptr, 0, g->u_size);
        memset(g->v_ptr, 0, g->v_size);
        if (vk_dispatch_residual_yuv(g, &pc)) {
            last_error = "GPU YUV 合成失败";
            return -1;
        }
        e->residual += av_gettime_relative() - t;
        if (emit(e, g->y_ptr, g->u_ptr, g->v_ptr))
            return -1;
    }
    uint8_t *p = g->curr_yuv_ptr;
    if (emit(e, p, p + PIXELS, p + PIXELS * 5 / 4))
        return -1;
    av_frame_unref(e->prev);
    av_frame_move_ref(e->prev, cur);
    ++e->frames;
    return 0;
}

static int run(const char *input, Queue *out, const char *dir, AVRational rate) {
    struct mp_filter env = {dir};
    Export e = {.rate = rate, .out = out};
    int ok = 0, err;
    last_error = "解码或内存分配失败";
    AVFormatContext *fmt = NULL;
    AVCodecContext *dec = NULL;
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    e.prev = av_frame_alloc();
    AVDictionary *opts = NULL;
    e.flow = malloc(2 * PIXELS * sizeof(float));
#define TRY(call)                                                                                  \
    do {                                                                                           \
        err = (call);                                                                              \
        if (err < 0) {                                                                             \
            LOG("%s: %s (%d)\n", #call, av_err2str(err), err);                                     \
            goto done;                                                                             \
        }                                                                                          \
    } while (0)
    if (!frame || !pkt || !e.prev || !e.flow || input[0] != '/')
        goto done;
    TRY(av_dict_set(&opts, "protocol_whitelist", "file", 0));
    TRY(av_dict_set(&opts, "format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts", 0));
    TRY(avformat_open_input(&fmt, input, NULL, &opts));
    TRY(avformat_find_stream_info(fmt, NULL));
    TRY(av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0));
    const int video = err;
    AVStream *st = fmt->streams[video];
    e.tb = st->time_base;
    if (st->codecpar->codec_id != AV_CODEC_ID_H264 ||
        st->codecpar->width != WIDTH || st->codecpar->height != HEIGHT) {
        last_error = "输入编码或尺寸与预检不符";
        goto done;
    }
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    if (!codec || !(dec = avcodec_alloc_context3(codec)))
        goto done;
    TRY(avcodec_parameters_to_context(dec, st->codecpar));
    dec->flags2 |= AV_CODEC_FLAG2_EXPORT_MVS;
    dec->export_side_data |= AV_CODEC_EXPORT_DATA_MVS;
    dec->thread_count = 2;
    dec->err_recognition = AV_EF_EXPLODE;
    TRY(avcodec_open2(dec, codec, NULL));
#ifdef BAKA_QNN
    if (WIDTH == DEFAULT_WIDTH && HEIGHT == DEFAULT_HEIGHT && *dir && qnn_init(&e.q, &env, WIDTH, HEIGHT)) {
        LOG("HTP init failed; restarting in Vulkan mode\n");
        qnn_cleanup(&e.q);
    }
    LOG("backend=%s\n", e.q.ready ? "Vulkan+HTP" : "Vulkan");
#else
    LOG("backend=Vulkan (no QNN)\n");
#endif
    if (vk_init(&e.vk, &env, WIDTH, HEIGHT)) {
        last_error = "Vulkan GPU 初始化失败";
        goto done;
    }
    last_error = "视频解码或硬件编码失败";

    e.start = av_gettime_relative();
    int64_t reading = e.start;
    while (!stopped) {
        int r = av_read_frame(fmt, pkt);
        if (r != AVERROR_EOF) {
            TRY(r);
            if (pkt->stream_index != video) {
                av_packet_unref(pkt);
                continue;
            }
        }
        TRY(avcodec_send_packet(dec, r == AVERROR_EOF ? NULL : pkt));
        av_packet_unref(pkt);
        while ((err = avcodec_receive_frame(dec, frame)) >= 0) {
            e.decode += av_gettime_relative() - reading;
            if (accept_frame(&e, frame))
                goto done;
            reading = av_gettime_relative();
        }
        if (err == AVERROR_EOF)
            break;
        if (err != AVERROR(EAGAIN)) {
            LOG("decode %s\n", av_err2str(err));
            goto done;
        }
    }
    ok = !stopped && e.frames > 1 && e.with_mv > 0;
    if(!stopped && e.with_mv==0) last_error = "无可用的解码运动矢量";
done:
    if (ok) last_backend = e.htp_frames == e.frames - 1 && e.htp > 0 ? "NPU+GPU" : "GPU";
    LOG("completedBackend=%s htpFrames=%d\n", last_backend, e.htp_frames);

    LOG("ok=%d frames=%d withMV=%d totalUs=%lld decodeUs=%lld prepUs=%lld warpUs=%lld copyUs=%lld "
        "htpUs=%lld residualUs=%lld enqueueUs=%lld\n",
        ok, e.frames, e.with_mv, (long long)(e.start ? av_gettime_relative() - e.start : 0),
        (long long)e.decode, (long long)e.prep, (long long)e.gpu, (long long)e.copy,
        (long long)e.htp, (long long)e.residual, (long long)e.enqueue_time);
    vk_cleanup(&e.vk);
#ifdef BAKA_QNN
    qnn_cleanup(&e.q);
#endif
    free(e.flow);
    av_dict_free(&opts);
    av_packet_free(&pkt);
    av_frame_free(&frame);
    av_frame_free(&e.prev);
    avcodec_free_context(&dec);
    avformat_close_input(&fmt);
    return ok ? e.frames : 0;
}
static void *produce(void *opaque) {
    Queue *q = opaque;
    int frames = run(q->input, q, q->dir, q->rate);
    pthread_mutex_lock(&q->lock);
    q->frames = frames;
    q->done = 1;
    pthread_cond_broadcast(&q->changed);
    pthread_mutex_unlock(&q->lock);
    return NULL;
}

#ifndef __ANDROID__
#include <signal.h>
#include <unistd.h>
static int pipe_sink(void *ctx, uint8_t *data, int64_t pts) {
    for (size_t offset = 0; offset < FRAME_BYTES;) {
        ssize_t n = write(STDOUT_FILENO, data + offset, FRAME_BYTES - offset);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            LOG("pipe: %s\n", strerror(errno));
            return -1;
        }
        offset += n;
    }
    return 0;
}
int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if ((argc != 2 && argc != 4 && argc != 6) || isatty(STDOUT_FILENO))
        return 2;
    if (argc >= 4 && set_geometry(atoi(argv[2]),atoi(argv[3]))) return 2;
    int n=argc==6?atoi(argv[4]):30, d=argc==6?atoi(argv[5]):1;
    if (!((d==1 && n>=12 && n<48) || (d==1001 && n>=12000 && n<48000 && n%1000==0))) return 2;
    return !pipeline(argv[1], "", (AVRational){n,d}, pipe_sink, NULL);
}
#else
#include "android_sink.h"
#endif
