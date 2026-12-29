package ani.baka

import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.view.WindowInsets
import android.view.WindowInsetsController
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: AudioServiceActivity() {
    private val downloadBridgeOwner = Any()
    private var offlineP2p: OfflineP2pBridge? = null
    companion object {
        private const val CHANNEL = "baka/platform"
        private const val FEATURE_FIRE_TV = "amazon.hardware.fire_tv"
        private const val FEATURE_LEANBACK_ONLY = "android.software.leanback_only"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        DownloadForegroundService.install(applicationContext, flutterEngine.dartExecutor.binaryMessenger, downloadBridgeOwner)
        offlineP2p?.dispose()
        offlineP2p = OfflineP2pBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "baka/shared_media_tls").setMethodCallHandler { call, result ->
            if (call.method == "generate") {
                try {
                    result.success(SharedMediaTlsIdentity.generate())
                } catch (_: Exception) {
                    result.error("identity_failed", "无法创建临时加密身份", null)
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "space48", "publish48", "cancel48", "list2x", "play2x", "exportGallery2x", "encoder48", "anvil48" -> FrameStore.handle(this, call, result)
                "anvilCapabilities48" -> result.success(Anvil.capabilities(this))
                "anvilProgress48" -> result.success(Anvil.submittedFrames)
                "anvilBackend48" -> result.success(Anvil.completedBackend)
                "anvilDetails48" -> result.success(Anvil.completedDetails)
                "isTV" -> result.success(isTelevisionDevice())
                "playbackWindowMode" -> result.success(setPlaybackWindowMode(call.argument<Boolean>("fullscreen") == true))
                else -> result.notImplemented()
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        offlineP2p?.onRequestPermissionsResult(requestCode)
    }

    override fun shouldDestroyEngineWithHost(): Boolean =
        !DownloadForegroundService.engineHeld && super.shouldDestroyEngineWithHost()

    override fun onDestroy() {
        DownloadForegroundService.detach(downloadBridgeOwner)
        offlineP2p?.dispose()
        offlineP2p = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun setPlaybackWindowMode(fullscreen: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
        // The application targets SDK 36. Keep edge-to-edge decor geometry
        // stable and use modern insets instead of the legacy fullscreen flags.
        val insets = window.insetsController ?: return false
        window.setDecorFitsSystemWindows(false)
        if (fullscreen) {
            insets.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            insets.hide(WindowInsets.Type.systemBars())
        } else {
            insets.systemBarsBehavior = WindowInsetsController.BEHAVIOR_DEFAULT
            insets.show(WindowInsets.Type.systemBars())
        }
        // Ensure the FlutterView receives the new geometry after native
        // video output/orientation transitions, without changing its renderer.
        window.decorView.requestApplyInsets()
        window.decorView.requestLayout()
        return true
    }

    private fun isTelevisionDevice(): Boolean {
        val packageManager = packageManager
        val configurationMode =
            resources.configuration.uiMode and Configuration.UI_MODE_TYPE_MASK
        val managerMode = (getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager)
            ?.currentModeType

        if (
            configurationMode == Configuration.UI_MODE_TYPE_TELEVISION ||
            managerMode == Configuration.UI_MODE_TYPE_TELEVISION
        ) {
            return true
        }

        if (
            packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            packageManager.hasSystemFeature(PackageManager.FEATURE_TELEVISION) ||
            packageManager.hasSystemFeature(FEATURE_LEANBACK_ONLY) ||
            packageManager.hasSystemFeature(FEATURE_FIRE_TV)
        ) {
            return true
        }

        // Some uncertified TV boxes omit the standard TV feature flags, but still
        // expose a Leanback launcher and have no touchscreen.
        return !packageManager.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN) &&
            hasLeanbackLauncher(packageManager)
    }

    @Suppress("DEPRECATION")
    private fun hasLeanbackLauncher(packageManager: PackageManager): Boolean {
        val leanbackIntent = Intent(Intent.ACTION_MAIN).apply {
            addCategory(Intent.CATEGORY_LEANBACK_LAUNCHER)
        }
        return packageManager.resolveActivity(
            leanbackIntent,
            PackageManager.MATCH_DEFAULT_ONLY
        ) != null
    }
}

