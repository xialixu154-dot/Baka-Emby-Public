// This callback runs on the Java caller's worker thread. Direct buffer access
// ends before the producer is allowed to recycle the frame.
typedef struct {
    JNIEnv *env;
    jobject encoder;
    jmethodID consume;
} AndroidSink;

static int android_sink(void *opaque, uint8_t *data, int64_t pts) {
    AndroidSink *sink = opaque;
    JNIEnv *env = sink->env;
    jobject frame = (*env)->NewDirectByteBuffer(env, data, FRAME_BYTES);
    if (!frame)
        return -1;
    (*env)->CallVoidMethod(env, sink->encoder, sink->consume, frame, (jlong)pts);
    (*env)->DeleteLocalRef(env, frame);
    return (*env)->ExceptionCheck(env) ? -1 : 0;
}

JNIEXPORT void JNICALL Java_ani_baka_Anvil_cancel(JNIEnv *env, jobject self) { stopped = 1; }

JNIEXPORT void JNICALL Java_ani_baka_Anvil_reset(JNIEnv *env, jobject self) { stopped = 0; last_backend = "未完成"; }

JNIEXPORT jint JNICALL Java_ani_baka_Anvil_compute(JNIEnv *env, jobject self, jstring input,
                                                   jobject encoder, jstring assets, jint num,
                                                   jint den, jint width, jint height) {
    jclass cls = (*env)->GetObjectClass(env, encoder);
    if (!cls || num <= 0 || num > 96000 || den <= 0 || den > 2002 || set_geometry(width,height)) {
        last_error = "分辨率或帧率不支持";
        return 0;
    }
    jmethodID consume = (*env)->GetMethodID(env, cls, "consume", "(Ljava/nio/ByteBuffer;J)V");
    if (!consume)
        return 0;
    AndroidSink sink = {env, encoder, consume};
    const char *src = (*env)->GetStringUTFChars(env, input, NULL);
    if (!src)
        return 0;
    const char *dir = (*env)->GetStringUTFChars(env, assets, NULL);
    int frames = 0;
    if (dir) {
#ifdef BAKA_QNN
        const char *old = getenv("ADSP_LIBRARY_PATH");
        char *saved = old ? strdup(old) : NULL;
#endif
        frames = pipeline(src, dir, (AVRational){num, den}, android_sink, &sink);
#ifdef BAKA_QNN
        if (*dir) {
            if (saved)
                setenv("ADSP_LIBRARY_PATH", saved, 1);
            else
                unsetenv("ADSP_LIBRARY_PATH");
        }
        free(saved);
#endif
        (*env)->ReleaseStringUTFChars(env, assets, dir);
    }
    (*env)->ReleaseStringUTFChars(env, input, src);
    return frames;
}

JNIEXPORT jstring JNICALL Java_ani_baka_Anvil_lastNativeError(JNIEnv *env, jobject self) {
    return (*env)->NewStringUTF(env,last_error);
}

JNIEXPORT jstring JNICALL Java_ani_baka_Anvil_lastNativeBackend(JNIEnv *env, jobject self) {
    return (*env)->NewStringUTF(env,last_backend);
}

// Flexible YUV input images may be planar or interleaved and padded. Respect
// each plane's buffer slice, pixel stride and row stride, including the last row.
JNIEXPORT jboolean JNICALL Java_ani_baka_FrameEncoder_copyPlane(JNIEnv *env, jobject self,
                                                                jobject src, jint plane,
                                                                jobject dst, jint row, jint pixel) {
    if (plane < 0 || plane > 2 || (pixel != 1 && pixel != 2))
        return JNI_FALSE;
    int w = plane ? WIDTH / 2 : WIDTH, h = plane ? HEIGHT / 2 : HEIGHT;
    int rowBytes = (w - 1) * pixel + 1;
    if (row < rowBytes || (*env)->GetDirectBufferCapacity(env, src) < FRAME_BYTES ||
        (*env)->GetDirectBufferCapacity(env, dst) < (jlong)(h - 1) * row + rowBytes)
        return JNI_FALSE;
    uint8_t *s = (*env)->GetDirectBufferAddress(env, src);
    uint8_t *d = (*env)->GetDirectBufferAddress(env, dst);
    if (!s || !d)
        return JNI_FALSE;
    if (plane)
        s += PIXELS + (plane - 1) * PIXELS / 4;
    for (int y = 0; y < h; ++y) {
        uint8_t *line = d + (size_t)y * row;
        if (pixel == 1)
            memcpy(line, s, w);
        else
            for (int x = 0; x < w; ++x)
                line[2 * x] = s[x];
        s += w;
    }
    return JNI_TRUE;
}
