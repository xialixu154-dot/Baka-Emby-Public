package ani.baka

import java.io.InputStream
import java.io.OutputStream
import java.io.IOException

internal object FrameCopy {
    fun fits(available: Long, estimate: Long) =
        estimate > 0 && available - 67108864L >= estimate

    fun copy(input: InputStream, output: OutputStream, length: Long, cancelled: () -> Boolean) {
        val buf = ByteArray(262144)
        var total = 0L
        while (!cancelled()) {
            val n = input.read(buf)
            if (n < 0) break
            output.write(buf, 0, n)
            total += n
        }
        if (cancelled() || total != length) throw IOException("Incomplete copy")
    }
}
