package ani.baka

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.SystemClock
import android.util.Log
import java.io.File
import java.nio.ByteBuffer

internal class FrameEncoderIntegrityException(message: String) : IllegalStateException(message)

/** All codec calls and the JNI callback run on the same export worker. */
internal class FrameEncoder(private val output: File, private val width: Int, private val height: Int, private val cancelled: () -> Boolean,
                            private val retryFrom: String? = null, private val progress: (Int) -> Unit) {
    private lateinit var codec: MediaCodec
    private lateinit var mux: MediaMuxer
    private val info = MediaCodec.BufferInfo()
    private var track = -1
    private var submitted = 0
    private var written = 0
    private var lastPts = -1L
    private var eos = false
    private var microsPerFrame = 0.0
    private var maxPtsErrorUs = 0L
    var encoderName = ""
        private set
    var bitrateMode = -1
        private set
    fun diagnostics() = "codec=$encoderName mode=$bitrateMode submitted=$submitted written=$written maxPtsErrorUs=$maxPtsErrorUs"

    private external fun copyPlane(frame: ByteBuffer, plane: Int, buffer: ByteBuffer,
                                   rowStride: Int, pixelStride: Int): Boolean

    fun encode(num: Int, den: Int, bitrate: Int, produce: () -> Int): Int {
        val fps = 2.0 * num / den
        require(fps in 23.9..96.0 && bitrate in 3_000_000..50_000_000)
        microsPerFrame = 1_000_000.0 / fps
        fun makeFormat(mode: Int) = MediaFormat.createVideoFormat("video/avc", width, height).apply {
            setFloat(MediaFormat.KEY_FRAME_RATE, fps.toFloat())
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_BITRATE_MODE, mode)
            // Offline export must not be planned as a real-time capture session.
            setInteger(MediaFormat.KEY_PRIORITY, 1)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
        }
        val vbr = MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR
        val cbr = MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR
        val candidates = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            it.isEncoder && it.isHardwareAccelerated && !it.isSoftwareOnly &&
                it.supportedTypes.contains("video/avc")
        }
        val modes = if (retryFrom == null) listOf(vbr) else listOf(cbr, vbr)
        val choices = modes.flatMap { mode ->
            candidates.mapNotNull { candidate ->
                if (retryFrom != null && mode == vbr && candidate.name == retryFrom) null
                else if (runCatching {
                    val caps = candidate.getCapabilitiesForType("video/avc")
                    caps.encoderCapabilities.isBitrateModeSupported(mode) &&
                        caps.videoCapabilities.areSizeAndRateSupported(width, height, fps) &&
                        caps.isFormatSupported(makeFormat(mode))
                }.getOrDefault(false)) candidate to mode else null
            }
        }
        val (choice, mode) = choices.firstOrNull()
            ?: error("无支持 ${width}×${height} $fps fps 的备用硬件 AVC 编码器")
        val format = makeFormat(mode)
        encoderName = choice.name
        bitrateMode = mode
        Log.i("BakaAnvil", "codec=$encoderName bitrate=$bitrate fps=$fps mode=$mode offlinePriority=1 retry=${retryFrom != null}")
        codec = MediaCodec.createByCodecName(choice.name)
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            mux = MediaMuxer(output.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            try {
                val frames = produce()
                check(frames >= 2 && submitted == 2 * frames - 1) { "native frame count $frames/$submitted" }
                val index = inputSlot()
                codec.queueInputBuffer(index, 0, 0, submitted * 1_000_000L * den / (2L * num),
                    MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                val deadline = SystemClock.elapsedRealtime() + 15000
                while (!eos) {
                    check(!cancelled() && SystemClock.elapsedRealtime() < deadline) { "EOS timeout or cancelled" }
                    drain(10000)
                }
                if (written != submitted) throw FrameEncoderIntegrityException("AVC frame count $written/$submitted")
                mux.stop()
                Log.i("BakaAnvil", "encoded=$written lastPtsUs=$lastPts maxPtsErrorUs=$maxPtsErrorUs compressedBytes=${output.length()}")
                return frames
            } finally {
                mux.release()
            }
        } finally {
            codec.release()
        }
    }

    // Called synchronously from android_sink.h. Never retain the native buffer.
    fun consume(frame: ByteBuffer, pts: Long) {
        val expected = (submitted * microsPerFrame).toLong()
        check(kotlin.math.abs(pts - expected) <= 2) { "Native timeline mismatch input=$submitted pts=$pts expected=$expected" }
        // Bound in-flight frames; give the codec time to drain rather than
        // pushing an unbounded wave of buffers under thermal pressure.
        val deadline = SystemClock.elapsedRealtime() + 10_000
        val maxPending = if (retryFrom == null) 16 else 12
        while (submitted - written >= maxPending) {
            check(!cancelled() && SystemClock.elapsedRealtime() < deadline) { "encoder backpressure timeout" }
            drain(5000)
        }
        val index = inputSlot()
        val image = checkNotNull(codec.getInputImage(index)) { "no writable YUV input image" }
        check(image.planes.size == 3 && image.width == width && image.height == height)
        image.planes.forEachIndexed { i, plane ->
            check(copyPlane(frame, i, plane.buffer.slice(), plane.rowStride, plane.pixelStride)) {
                "unsupported plane $i stride=${plane.rowStride}/${plane.pixelStride}"
            }
        }
        codec.queueInputBuffer(index, 0, width * height * 3 / 2, pts, 0)
        submitted++
        progress(submitted)
        while (drain(0)) check(!eos && !cancelled())
    }

    private fun inputSlot(): Int {
        val deadline = SystemClock.elapsedRealtime() + 10000
        while (!cancelled() && SystemClock.elapsedRealtime() < deadline) {
            val index = codec.dequeueInputBuffer(5000)
            if (index >= 0) return index
            drain(5000)
        }
        error("input timeout or cancelled")
    }

    private fun drain(timeoutUs: Long): Boolean {
        val index = codec.dequeueOutputBuffer(info, timeoutUs)
        if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            check(track < 0)
            track = mux.addTrack(codec.outputFormat)
            mux.start()
        } else if (index >= 0) {
            try {
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    check(track >= 0) { "missing AVC track" }
                    val expected = (written * microsPerFrame).toLong()
                    val skew = kotlin.math.abs(info.presentationTimeUs - expected)
                    maxPtsErrorUs = maxOf(maxPtsErrorUs, skew)
                    if (written >= submitted || info.presentationTimeUs <= lastPts || skew > 1000) {
                        throw FrameEncoderIntegrityException("AVC PTS drift ${skew}us at frame $written submitted=$submitted pts=${info.presentationTimeUs} expected=$expected")
                    }
                    mux.writeSampleData(track, checkNotNull(codec.getOutputBuffer(index)), info)
                    written++
                    lastPts = info.presentationTimeUs
                }
                eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
            } finally {
                codec.releaseOutputBuffer(index, false)
            }
        } else return false
        return true
    }
}
