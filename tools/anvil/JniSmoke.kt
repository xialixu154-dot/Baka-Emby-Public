// JVM-only smoke test for the native handshake. This does not run MediaCodec.
package ani.baka

import java.nio.ByteBuffer

object Anvil {
    external fun reset()
    external fun cancel()
    external fun compute(src: String, encoder: FrameEncoder, dir: String, n: Int, d: Int, w: Int, h: Int): Int
}

class FrameEncoder(private val mode: Int) {
    private external fun copyPlane(frame: ByteBuffer, plane: Int, buffer: ByteBuffer,
                                   rowStride: Int, pixelStride: Int): Boolean
    var count = 0
    private val padded = ByteBuffer.allocateDirect(2048 * 1080)
    private val uv = ByteBuffer.allocateDirect(2048 * 540)

    fun consume(frame: ByteBuffer, pts: Long) {
        check(pts == (count * 1_000_000L + 30) / 60)
        check(frame.isDirect && frame.capacity() == 3110400)
        check(!copyPlane(frame, 0, uv, 1920, 1))
        check(copyPlane(frame, 0, padded, 2048, 1))
        check(copyPlane(frame, 1, uv, 2048, 2))
        check(copyPlane(frame, 2, uv.duplicate().position(1).slice(), 2048, 2))
        for (i in listOf(0, 179, 539)) {
            for (j in listOf(0, 253, 959)) {
                check(padded[i * 2048 + j] == frame[i * 1920 + j])
                check(uv[i * 2048 + 2 * j] == frame[2073600 + i * 960 + j])
                check(uv[i * 2048 + 2 * j + 1] == frame[2592000 + i * 960 + j])
            }
        }
        count++
        if (mode == 1) Anvil.cancel()
        if (mode == 2) error("injected encoder failure")
    }
}

fun main(args: Array<String>) {
    System.load(args[0])
    for (mode in listOf(1, 2, 0)) {
        Anvil.reset()
        val encoder = FrameEncoder(mode)
        val result = runCatching { Anvil.compute(args[1], encoder, "", 60, 2, 1920, 1080) }
        when (mode) {
            1 -> check(result.getOrThrow() == 0 && encoder.count == 1)
            2 -> check(result.exceptionOrNull()?.message == "injected encoder failure")
            0 -> check(result.getOrThrow() >= 2 && encoder.count == 2 * result.getOrThrow() - 1)
        }
    }
    println("PASS: JNI direct frames, plane strides, timestamps, cancellation and sink failure")
}
