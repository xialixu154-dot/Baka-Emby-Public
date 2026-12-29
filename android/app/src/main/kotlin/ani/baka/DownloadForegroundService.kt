package ani.baka

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Active downloads run on the existing Flutter engine. A separate binding to
 * audio_service keeps its cached engine alive when the Activity is removed.
 * This service never starts download work or restores tasks independently.
 */
class DownloadForegroundService : Service() {
    companion object {
        private const val CHANNEL = "baka/download_foreground"
        private const val NOTIFICATION_CHANNEL = "baka_downloads"
        private const val NOTIFICATION_ID = 28411
        private const val ACTION_PAUSE = "ani.baka.download.PAUSE"
        private val handler = Handler(Looper.getMainLooper())
        private var context: Context? = null
        private var channel: MethodChannel? = null
        private var owner: Any? = null
        private var instance: DownloadForegroundService? = null
        private var audioConnection: ServiceConnection? = null
        private var pendingStart: MethodChannel.Result? = null
        private var pendingStop: MethodChannel.Result? = null
        private var stopping = false
        private var startTimeout: Runnable? = null

        val engineHeld: Boolean get() = audioConnection != null

        fun install(appContext: Context, messenger: BinaryMessenger, ownerToken: Any) {
            context = appContext.applicationContext
            owner = ownerToken
            channel?.setMethodCallHandler(null)
            channel = MethodChannel(messenger, CHANNEL).also { ch ->
                ch.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "start" -> start(result)
                        "update" -> {
                            instance?.refresh(
                                (call.argument<Number>("bytes")?.toLong() ?: 0L).coerceAtLeast(0L),
                                (call.argument<Number>("total")?.toLong() ?: 0L).coerceAtLeast(0L),
                                (call.argument<Number>("activeCount")?.toInt() ?: 0).coerceAtLeast(0),
                                (call.argument<Number>("bytesPerSecond")?.toDouble() ?: 0.0).let {
                                    if (it.isFinite() && it > 0.0) it else 0.0
                                },
                                call.argument<Boolean>("playbackWaiting") == true
                            )
                            result.success(null)
                        }
                        "stop" -> stop(result)
                        else -> result.notImplemented()
                    }
                }
            }
        }

        fun detach(ownerToken: Any) {
            if (owner === ownerToken) {
                owner = null
                clearChannelIfUnused()
            }
        }

        private fun clearChannelIfUnused() {
            if (owner == null && !engineHeld && instance == null) {
                channel?.setMethodCallHandler(null)
                channel = null
                context = null
            }
        }

        private fun acquireEngine(app: Context): Boolean {
            if (audioConnection != null) return true
            val connection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName, binder: IBinder) = Unit
                override fun onServiceDisconnected(name: ComponentName) {
                    instance?.requestPause("engine_disconnected")
                }
                override fun onBindingDied(name: ComponentName) {
                    instance?.requestPause("engine_disconnected")
                }
                override fun onNullBinding(name: ComponentName) {
                    instance?.requestPause("engine_disconnected")
                }
            }
            val intent = Intent().setClassName(app, "com.ryanheise.audioservice.AudioService")
            // AudioService's service binder uses the MediaBrowserService action.
            intent.action = "android.media.browse.MediaBrowserService"
            return try {
                if (app.bindService(intent, connection, Context.BIND_AUTO_CREATE)) {
                    audioConnection = connection
                    true
                } else false
            } catch (_: Exception) { false }
        }

        private fun releaseEngine() {
            val connection = audioConnection ?: return
            audioConnection = null
            try { context?.unbindService(connection) } catch (_: Exception) {}
        }

        private fun finishStart(success: Boolean) {
            startTimeout?.let(handler::removeCallbacks)
            startTimeout = null
            val result = pendingStart
            pendingStart = null
            result?.success(success)
        }

        private fun start(result: MethodChannel.Result) {
            val app = context
            if (app == null || stopping || pendingStart != null) {
                result.success(false)
                return
            }
            if (instance?.foreground == true) {
                result.success(true)
                return
            }
            if (!acquireEngine(app)) {
                result.success(false)
                return
            }
            pendingStart = result
            try {
                val intent = Intent(app, DownloadForegroundService::class.java)
                if (Build.VERSION.SDK_INT >= 26) app.startForegroundService(intent)
                else app.startService(intent)
                val timeout = Runnable {
                    finishStart(false)
                    if (instance != null) {
                        stopping = true
                        instance?.stopSelf()
                    } else {
                        app.stopService(intent)
                        releaseEngine()
                        clearChannelIfUnused()
                    }
                }
                startTimeout = timeout
                handler.postDelayed(timeout, 4000)
            } catch (_: Exception) {
                finishStart(false)
                releaseEngine()
                clearChannelIfUnused()
            }
        }

        private fun stop(result: MethodChannel.Result) {
            finishStart(false)
            val running = instance
            if (running == null) {
                context?.let { app ->
                    app.stopService(Intent(app, DownloadForegroundService::class.java))
                }
                releaseEngine()
                clearChannelIfUnused()
                result.success(null)
                return
            }
            if (pendingStop != null) {
                result.success(null)
                return
            }
            stopping = true
            pendingStop = result
            running.stopSelf()
        }
    }

    private var foreground = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var pauseSent = false
    private var pauseDeadline: Runnable? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_PAUSE) {
            requestPause("user_pause")
            return START_NOT_STICKY
        }
        // Ignore unexpected restarts after the process or queue has gone away.
        if (pendingStart == null && !foreground) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (!foreground) {
            try {
                val manager = getSystemService(NotificationManager::class.java)
                if (Build.VERSION.SDK_INT >= 26) {
                    manager.createNotificationChannel(NotificationChannel(
                        NOTIFICATION_CHANNEL, "影视下载", NotificationManager.IMPORTANCE_LOW
                    ))
                }
                val initial = notification(0, 0, 0, 0.0, false)
                if (Build.VERSION.SDK_INT >= 29) {
                    startForeground(NOTIFICATION_ID, initial, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                } else startForeground(NOTIFICATION_ID, initial)
                foreground = true
                setWakeLock(true)
                finishStart(true)
            } catch (_: Exception) {
                stopping = true
                finishStart(false)
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    private fun setWakeLock(needed: Boolean) {
        try {
            if (!needed) {
                if (wakeLock?.isHeld == true) wakeLock?.release()
                wakeLock = null
            } else if (wakeLock?.isHeld != true) {
                val power = getSystemService(PowerManager::class.java)
                wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "baka:download").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        } catch (_: Exception) {}
    }

    private fun notification(bytes: Long, total: Long, count: Int, speed: Double, waiting: Boolean): Notification {
        val openIntent = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val open = PendingIntent.getActivity(this, 0, openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val pause = PendingIntent.getService(this, 1, Intent(this, DownloadForegroundService::class.java)
            .setAction(ACTION_PAUSE), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val percent = if (total > 0L) (100.0 * bytes / total).toInt().coerceIn(0, 100) else 0
        val status = if (waiting) "播放优先 · 下载等待中"
            else "$count 个任务 · ${size(bytes)} / ${if (total > 0) size(total) else "大小未知"} · ${size(speed.toLong())}/s"
        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, NOTIFICATION_CHANNEL)
            else Notification.Builder(this)
        return builder.setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("巴卡 · 下载")
            .setContentText(status)
            .setContentIntent(open)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setProgress(100, percent, total <= 0L)
            .addAction(Notification.Action.Builder(null, "暂停下载", pause).build())
            .build()
    }

    private fun size(bytes: Long): String = when {
        bytes >= 1073741824L -> String.format(Locale.ROOT, "%.2f GB", bytes / 1073741824.0)
        bytes >= 1048576L -> String.format(Locale.ROOT, "%.1f MB", bytes / 1048576.0)
        bytes >= 1024L -> String.format(Locale.ROOT, "%.1f KB", bytes / 1024.0)
        else -> "$bytes B"
    }

    private fun refresh(bytes: Long, total: Long, count: Int, speed: Double, waiting: Boolean) {
        if (!foreground || pauseSent) return
        setWakeLock(!waiting)
        try { getSystemService(NotificationManager::class.java)
            .notify(NOTIFICATION_ID, notification(bytes, total, count, speed, waiting)) } catch (_: Exception) {}
    }

    private fun requestPause(reason: String) {
        if (pauseSent) return
        pauseSent = true
        channel?.invokeMethod("pauseRequested", reason)
        val deadline = Runnable {
            stopping = true
            stopSelf()
        }
        pauseDeadline = deadline
        // Android requires stopping promptly after a data-sync timeout.
        handler.postDelayed(deadline, 1500)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        requestPause("android_timeout")
    }

    override fun onDestroy() {
        pauseDeadline?.let(handler::removeCallbacks)
        if (!stopping && foreground && !pauseSent) {
            channel?.invokeMethod("pauseRequested", "service_stopped")
        }
        foreground = false
        setWakeLock(false)
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
        else @Suppress("DEPRECATION") stopForeground(true)
        instance = null
        finishStart(false)
        val stopped = pendingStop
        pendingStop = null
        stopping = false
        stopped?.success(null)
        releaseEngine()
        clearChannelIfUnused()
        super.onDestroy()
    }
}
