package ani.baka

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel

/** Short-lived generation off the UI thread. Never log key data or raw exceptions. */
internal object SharedMediaIdentityBridge {
    fun generate(rsaOnly: Boolean, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        Thread({
            try {
                val identity = if (rsaOnly) SharedMediaTlsIdentity.generateRsa()
                    else SharedMediaTlsIdentity.generate()
                main.post {
                    try {
                        // MethodChannel's standard codec copies the byte arrays.
                        result.success(identity)
                    } finally {
                        (identity["privateKeyPkcs8"] as? ByteArray)?.fill(0)
                    }
                }
            } catch (failure: SharedMediaTlsIdentity.IdentityFailure) {
                main.post {
                    result.error("identity_failed", "无法创建临时加密身份",
                        mapOf("primary" to failure.primary, "fallback" to failure.fallback))
                }
            } catch (_: Exception) {
                main.post {
                    result.error("identity_failed", "无法创建临时加密身份",
                        mapOf("primary" to "platformFailure"))
                }
            }
        }, "baka-ephemeral-tls").start()
    }
}
