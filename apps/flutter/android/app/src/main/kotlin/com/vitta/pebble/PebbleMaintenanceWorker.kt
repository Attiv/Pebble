package com.vitta.pebble

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import com.google.android.gms.tasks.Tasks
import com.google.firebase.messaging.FirebaseMessaging
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Runs one bounded unattended-maintenance pass in a headless Flutter
 * engine. The Dart entry point performs due snooze wake, consented
 * push-watch renewal and due auto-backup through the Rust session;
 * this worker only owns key custody, the engine lifecycle and the
 * completion timeout. A pass deferred by the profile writer lease is
 * a success: the foreground client is already running the same work.
 */
class PebbleMaintenanceWorker(
    context: Context,
    parameters: WorkerParameters,
) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        runCatching {
            PebbleKeystore.configureEnvironmentForTauri(applicationContext)
        }.onFailure {
            return Result.retry()
        }
        val pushToken = currentPushToken()
        val completion = CompletableDeferred<Map<String, Any?>>()
        val engine = withContext(Dispatchers.Main) { startEngine(completion, pushToken) }
        val outcome = withTimeoutOrNull(COMPLETION_TIMEOUT_MS) { completion.await() }
        withContext(Dispatchers.Main) { engine.destroy() }
        if (outcome == null) return Result.retry()
        val snoozesWoken = (outcome["snoozesWoken"] as? Number)?.toInt() ?: 0
        if (outcome["failed"] != true && snoozesWoken > 0) {
            notifySnoozesWoken(snoozesWoken)
        }
        return if (outcome["failed"] == true) Result.retry() else Result.success()
    }

    /// Tells the user mail returned while the app was away. The notice
    /// carries only a count: no sender, subject or body ever leaves the
    /// profile, matching the push notification privacy boundary.
    private fun notifySnoozesWoken(count: Int) {
        runCatching {
            val context = applicationContext
            val manager = context.getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                manager.getNotificationChannel(SNOOZE_CHANNEL_ID) == null
            ) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        SNOOZE_CHANNEL_ID,
                        context.applicationInfo.loadLabel(context.packageManager).toString(),
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ),
                )
            }
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            val contentIntent = launch?.let {
                PendingIntent.getActivity(
                    context,
                    0,
                    it,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            }
            val text = if (count == 1) {
                "A snoozed message has returned to your inbox."
            } else {
                "$count snoozed messages have returned to your inbox."
            }
            val builder = Notification.Builder(context, SNOOZE_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(
                    context.applicationInfo.loadLabel(context.packageManager).toString(),
                )
                .setContentText(text)
                .setCategory(Notification.CATEGORY_REMINDER)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setAutoCancel(true)
            if (contentIntent != null) builder.setContentIntent(contentIntent)
            manager.notify(SNOOZE_NOTIFICATION_ID, builder.build())
        }
    }

    /// Best-effort current FCM token for the unattended registration
    /// renewal. A failure simply skips renewal for this pass; the
    /// foreground registration flow remains the repair path.
    private suspend fun currentPushToken(): String? =
        withContext(Dispatchers.IO) {
            runCatching {
                Tasks.await(
                    FirebaseMessaging.getInstance().token,
                    TOKEN_TIMEOUT_SECONDS,
                    TimeUnit.SECONDS,
                )
            }.getOrNull()
        }

    private fun startEngine(
        completion: CompletableDeferred<Map<String, Any?>>,
        pushToken: String?,
    ): FlutterEngine {
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(applicationContext)
        loader.ensureInitializationComplete(applicationContext, null)
        val engine = FlutterEngine(applicationContext)
        MethodChannel(
            engine.dartExecutor.binaryMessenger,
            PebbleMaintenanceScheduler.CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "maintenanceArguments" -> result.success(
                    mapOf(
                        "profileDirectory" to applicationContext.applicationInfo.dataDir,
                        "pushToken" to pushToken,
                    ),
                )
                "maintenanceComplete" -> {
                    @Suppress("UNCHECKED_CAST")
                    val values = call.arguments as? Map<String, Any?> ?: emptyMap()
                    completion.complete(values)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(
                loader.findAppBundlePath(),
                "package:pebble/background_maintenance.dart",
                "backgroundMaintenanceMain",
            ),
        )
        return engine
    }

    private companion object {
        const val COMPLETION_TIMEOUT_MS = 55_000L
        const val TOKEN_TIMEOUT_SECONDS = 10L
        const val SNOOZE_CHANNEL_ID = "snooze_wake"
        const val SNOOZE_NOTIFICATION_ID = 4211
    }
}
