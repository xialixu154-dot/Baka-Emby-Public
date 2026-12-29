package ani.baka

import java.io.ByteArrayOutputStream
import java.io.IOException

fun main() {
    check(!FrameCopy.fits(67108864L, 1024))
    check(FrameCopy.fits(67109888L, 1024))
    val bytes = ByteArray(700000) { it.toByte() }
    val out = ByteArrayOutputStream()
    FrameCopy.copy(bytes.inputStream(), out, bytes.size.toLong()) { false }
    check(out.toByteArray().contentEquals(bytes))
    out.reset()
    check(runCatching {
        FrameCopy.copy(bytes.inputStream(), out, bytes.size.toLong()) { out.size() > 0 }
    }.exceptionOrNull() is IOException)
    check(out.size() in 1 until bytes.size)
    check(runCatching {
        FrameCopy.copy(bytes.inputStream(), out, bytes.size.toLong()+1) { false }
    }.exceptionOrNull() is IOException)
    println("PASS space guard, intact copy, cancel during copy, short input")
}
