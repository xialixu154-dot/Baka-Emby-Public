package ani.baka

import android.app.Activity
import android.os.Build
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

internal object Anvil {
    private val busy = AtomicBoolean(false)
    @Volatile private var loaded = false
    @Volatile private var cancelled = false
    @Volatile var submittedFrames = 0
        private set
    private external fun compute(src: String, encoder: FrameEncoder, dir: String, n: Int, d: Int, w: Int, h: Int): Int
    private external fun lastNativeError(): String
    private external fun lastNativeBackend(): String
    @Volatile var completedDetails = ""
        private set
    @Volatile var completedBackend = "未完成"
        private set
    private external fun reset()
    private external fun cancel()

    fun stop() {
        cancelled = true
        if (loaded && busy.get()) cancel()
    }

    // A missing or mismatched context is a Vulkan-only run. Never reuse
    // extracted assets from an earlier installation or another DSP generation.
    private fun contextDir(activity: Activity, soc: String): String {
        val arch = when (soc) {
            "SM8650" -> 75
            "SM8750" -> 79
            else -> return ""
        }
        return try {
            val assets = "anvil/v$arch"
            val names = listOf("context.serialized.bin", "libQnnHtpV${arch}Skel.so")
            if (!activity.assets.list(assets).orEmpty().toList().containsAll(names)) return ""
            val dir = File(activity.noBackupFilesDir, "anvil-v$arch")
            check(dir.isDirectory || dir.mkdirs())
            for (name in names) {
                val file = File(dir, name)
                if (file.exists()) check(file.delete())
                activity.assets.open("$assets/$name").use { input ->
                    file.outputStream().use { input.copyTo(it) }
                }
                check(file.length() > 0 && file.setReadOnly())
            }
            dir.absolutePath
        } catch (error: Exception) {
            Log.w("BakaAnvil", "V$arch asset extraction failed, using Vulkan", error)
            ""
        }
    }

    // Capability check only; the actual backend is confirmed by the export.
    fun capabilities(activity: Activity): Map<String, Any> {
        val soc = if (Build.VERSION.SDK_INT >= 31) Build.SOC_MODEL.trim().uppercase() else ""
        val abi = Build.VERSION.SDK_INT >= 31 && android.os.Process.is64Bit() &&
            "arm64-v8a" in Build.SUPPORTED_64_BIT_ABIS
        val gpu = abi && activity.packageManager.hasSystemFeature(
            android.content.pm.PackageManager.FEATURE_VULKAN_HARDWARE_VERSION
        ) && runCatching { System.loadLibrary("baka_anvil") }.isSuccess
        val npu = gpu && soc == "SM8750" && runCatching {
            activity.assets.list("anvil/v79").orEmpty().toList().containsAll(
                listOf("context.serialized.bin", "libQnnHtpV79Skel.so"))
        }.getOrDefault(false)
        return mapOf("soc" to soc, "gpu" to gpu, "npu" to npu)
    }

    fun start(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 31 || !android.os.Process.is64Bit() ||
            "arm64-v8a" !in Build.SUPPORTED_64_BIT_ABIS) {
            result.error("abi", "需要 Android 12 或以上的 ARM64 设备", null)
            return
        }
        if (!busy.compareAndSet(false, true)) {
            result.error("busy", "已有试验运行中", null)
            return
        }
        cancelled = false
        submittedFrames = 0
        completedBackend = "未完成"
        completedDetails = ""
        thread(name = "AnvilExport") {
            val power = activity.getSystemService(PowerManager::class.java)
            var frames = 0
            var failure: String? = null
            try {
                val src = File(requireNotNull(call.argument<String>("input")))
                val dst = File(requireNotNull(call.argument<String>("output")))
                require(src.isFile && !dst.exists() &&
                    dst.canonicalFile.toPath().startsWith(activity.cacheDir.canonicalFile.toPath()))
                val num = requireNotNull(call.argument<Int>("num"))
                val den = requireNotNull(call.argument<Int>("den"))
                val bitrate = requireNotNull(call.argument<Int>("bitrate"))
                val width = requireNotNull(call.argument<Int>("width"))
                val height = requireNotNull(call.argument<Int>("height"))
                require(width in 320..1920 && height in 180..1080 && width % 4 == 0 && height % 4 == 0)
                System.loadLibrary("baka_anvil")
                loaded = true
                reset()
                val soc = Build.SOC_MODEL.trim().uppercase()
                val requestNpu = call.argument<Boolean>("requestNpu") == true
                val dir = if (requestNpu && soc == "SM8750" && width == 1920 && height == 1080) contextDir(activity, soc) else ""
                Log.i("BakaAnvil", "soc=$soc context=${dir.isNotEmpty()} thermalStart=${power?.currentThermalStatus}")
                fun attempt(previous: String? = null): Int {
                    reset()
                    submittedFrames = 0
                    completedBackend = "未完成"
                    check(!cancelled) { "已取消" }
                    val encoder = FrameEncoder(dst, width, height, { cancelled }, previous) { submittedFrames = it }
                    try {
                        val count = encoder.encode(num, den, bitrate) {
                            compute(src.absolutePath, encoder, dir, num, den, width, height).also {
                                if (it <= 0 && !cancelled) failure = lastNativeError()
                            }
                        }
                        if (count > 0 && !cancelled) completedBackend = lastNativeBackend()
                        completedDetails += "; " + encoder.diagnostics()
                        return count
                    } catch (error: FrameEncoderIntegrityException) {
                        completedDetails += "; " + encoder.diagnostics() + " " + (error.message ?: "AVC integrity")
                        // Store only safe diagnostic fields; no file paths or URLs.
                        throw error
                    }
                }
                if (!cancelled) {
                    try {
                        frames = attempt()
                    } catch (error: FrameEncoderIntegrityException) {
                        check(!cancelled) { "已取消" }
                        val previous = Regex("codec=([^ ]+)").find(completedDetails)?.groupValues?.get(1)
                            ?: throw error
                        Log.w("BakaAnvil", "retrying hardware encoder after integrity failure: ${error.message}")
                        check(!dst.exists() || dst.delete()) { "无法删除未完成的编码文件" }
                        failure = null
                        frames = attempt(previous)
                    }
                }
            } catch (error: Exception) {
                Log.e("BakaAnvil", "export failed", error)
                if (failure == null) failure = error.message?.take(100)?.replace(Regex("/[^ ]+"), "[path]") ?: error.javaClass.simpleName
            } catch (error: LinkageError) {
                Log.e("BakaAnvil", "native load failed", error)
                failure = "GPU 原生库加载失败"
            } finally {
                Log.i("BakaAnvil", "frames=$frames backend=$completedBackend thermalEnd=${power?.currentThermalStatus}")
                busy.set(false)
                activity.runOnUiThread {
                    if (failure != null && !cancelled) result.error("anvil_native", failure, null)
                    else result.success(frames)
                }
            }
        }
    }
}
