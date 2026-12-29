package ani.baka

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/** Private foreground lifetime only for explicit hosting or receiving. */
internal class OfflineShareForegroundService : Service() {
    companion object {
        const val START = "ani.baka.emby.offline_share.START"
        const val STOP = "ani.baka.emby.offline_share.STOP"
        const val USER_STOPPED = "ani.baka.emby.offline_share.USER_STOPPED"
        const val TASK_REMOVED = "ani.baka.emby.offline_share.TASK_REMOVED"
        const val STATE_CHANGED = "ani.baka.emby.offline_share.STATE_CHANGED"
        private const val CHANNEL = "offline_share"
        private const val NOTIFICATION = 0x4253
        @Volatile var running = false
            private set
        @Volatile var allowStart = false
    }

    private var wakeLock: PowerManager.WakeLock? = null
    override fun onBind(intent: Intent?): IBinder? = null

    private fun signal(action: String) {
        try { sendBroadcast(Intent(action).setPackage(packageName), packageName + ".OFFLINE_SHARE_INTERNAL") }
        catch (_: Exception) { }
    }

    @Suppress("DEPRECATION")
    private fun notification(receiving: Boolean): Notification {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "附近共享影片", NotificationManager.IMPORTANCE_LOW))
        }
        val stopIntent = Intent(this, OfflineShareForegroundService::class.java).setAction(STOP)
        val stop = PendingIntent.getService(this, NOTIFICATION, stopIntent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        val open = launch?.let { PendingIntent.getActivity(this, NOTIFICATION + 1, it, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE) }
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL) else Notification.Builder(this)
        return builder.setContentTitle(if (receiving) "接收影片" else "共享影片").setContentText(if (receiving) "正在接收原文件 · 不使用互联网" else "附近设备可连接 · 不使用互联网")
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentIntent(open)
            .setOngoing(true).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .addAction(Notification.Action.Builder(null, if (receiving) "停止接收" else "停止共享", stop).build())
            .build()
    }

    @SuppressLint("WakelockTimeout")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            allowStart = false
            signal(USER_STOPPED)
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.action != START) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (running) return START_NOT_STICKY
        try {
            val notice = notification(intent.getBooleanExtra("receiving", false))
            if (Build.VERSION.SDK_INT >= 29) startForeground(NOTIFICATION, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            else startForeground(NOTIFICATION, notice)
            // If the host cancelled while Android was starting this service,
            // finish promptly without acquiring a CPU wake lock.
            if (!allowStart) {
                stopSelf()
                return START_NOT_STICKY
            }
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Baka:OfflineShare").apply {
                setReferenceCounted(false)
                // Released by every stop path/onDestroy. No restarting sticky
                // service, no lock while not explicitly sharing.
                acquire()
            }
            running = true
            signal(STATE_CHANGED)
        } catch (_: Exception) {
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        allowStart = false
        signal(TASK_REMOVED)
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    @Suppress("DEPRECATION")
    override fun onDestroy() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } finally {
            wakeLock = null
            running = false
            if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE) else stopForeground(true)
            signal(STATE_CHANGED)
            super.onDestroy()
        }
    }
}
