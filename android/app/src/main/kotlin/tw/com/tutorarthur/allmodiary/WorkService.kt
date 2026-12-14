package tw.com.tutorarthur.allmodiary

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Keeps the app running while it exports, imports or uploads a lot and another app is in front: without it
 * the phone takes the network away, or pauses the app altogether, within a minute. Does no work itself; it
 * only holds the notification that Android asks for in exchange.
 */
class WorkService : Service() {
    private var lock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(ID, notice(this, intent?.getStringExtra(TEXT) ?: ""), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } catch (e: Exception) {
            // Today's six hours are used up, say: the work goes on for as long as the phone lets it. Not
            // caught, this would close the app.
            Log.w("AllMoDiary", "work service refused: ${e.javaClass.simpleName}")
            stopSelf()
            return START_NOT_STICKY
        }
        here = this
        if (!wanted) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (lock == null) {
            // The screen may go off meanwhile, and the processor with it.
            lock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "allmodiary:work")
                .apply { acquire(LONGEST_MS) }
        }
        return START_NOT_STICKY
    }

    /** Swiped away: the work went with the app's screen. */
    override fun onTaskRemoved(rootIntent: Intent?) = stopSelf()

    /** Android 15 allows this kind six hours a day; staying longer would crash the app. */
    override fun onTimeout(startId: Int, fgsType: Int) = stopSelf()

    override fun onDestroy() {
        lock?.let { if (it.isHeld) it.release() }
        lock = null
        here = null
        super.onDestroy()
    }

    companion object {
        private const val ID = 0x7ffffff0
        private const val CHANNEL = "work"
        private const val TEXT = "text"
        private const val ASK_REQUEST = 7301
        private const val LONGEST_MS = 6 * 60 * 60 * 1000L

        // ★ Android closes an app whose service was asked to start and is stopped before it came to the
        //   front. So work that is over at once doesn't stop the service: it finds out by itself. Both are
        //   used on the main thread only.
        private var wanted = false
        private var here: WorkService? = null

        private fun notice(context: Context, text: String): Notification {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "進行中的工作", NotificationManager.IMPORTANCE_LOW)
                    .apply { description = "匯出、匯入、取回日記與大量上傳時顯示，讓手機不要中途暫停它" })
            val open = PendingIntent.getActivity(
                context, 0,
                Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            return Notification.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentTitle("全心日記")
                .setContentText(text)
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_PROGRESS)
                .build()
        }

        /**
         * The work is over, or went with the engine that did it: without this the service would hold the phone
         * awake for hours for nothing.
         */
        fun stop() {
            wanted = false
            here?.stopSelf()
        }

        /** Android itself stops asking once the user has said no twice. */
        private fun ask(activity: Activity) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
            val permission = Manifest.permission.POST_NOTIFICATIONS
            if (activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) return
            activity.requestPermissions(arrayOf(permission), ASK_REQUEST)
        }

        fun register(activity: Activity, messenger: BinaryMessenger) {
            val context = activity.applicationContext
            MethodChannel(messenger, "tw.com.tutorarthur.allmodiary/work").setMethodCallHandler { call, result ->
                val service = Intent(context, WorkService::class.java)
                try {
                    when (call.method) {
                        "ask" -> ask(activity)
                        "show" -> {
                            context.startForegroundService(service.putExtra(TEXT, call.arguments as String))
                            wanted = true
                        }
                        "update" -> if (here != null) context.getSystemService(NotificationManager::class.java)
                            .notify(ID, notice(context, call.arguments as String))
                        "stop" -> stop()
                        else -> return@setMethodCallHandler result.notImplemented()
                    }
                    result.success(null)
                } catch (e: Exception) {
                    // Not allowed to start from the background: the work goes on as long as the phone lets it.
                    result.error("work_failed", e.javaClass.simpleName, null)
                }
            }
        }
    }
}
