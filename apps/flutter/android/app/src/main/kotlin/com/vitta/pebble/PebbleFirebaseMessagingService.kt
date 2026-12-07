package com.vitta.pebble

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class PebbleFirebaseMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        if (token.isBlank() || token.length > 4096 ||
            token.any { it.isISOControl() || it.isWhitespace() }
        ) return
        PushTokenLifecycle.noteToken(applicationContext)
        recordTokenRefresh(applicationContext)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        if (message.notification != null) return
        val accountId = message.data["account_id"]
            ?.takeIf {
                it.isNotBlank() && it.length <= MAX_ID_LENGTH &&
                    it.none { char -> char.isISOControl() }
            } ?: return
        val cursor = message.data["cursor"]
        if ((cursor?.length ?: 0) > MAX_CURSOR_LENGTH ||
            cursor?.any { it.isISOControl() } == true
        ) return
        if (ForegroundPushEvents.deliver(accountId)) return
        val result = PebblePushWakeup.run(applicationContext, accountId, cursor) ?: return
        if (result["ok"] != true ||
            result["should_notify"] != true ||
            result["account_id"] != accountId
        ) return

        val messageId = (result["message_id"] as? String)
            ?.takeIf {
                it.isNotBlank() && it.length <= MAX_ID_LENGTH &&
                    it.none { char -> char.isISOControl() }
            }
            ?: return
        val sender = ((result["sender_name"] as? String) ?: "")
            .bounded(MAX_NOTIFICATION_CHARS)
            .ifBlank { appName() }
        val subject = ((result["subject"] as? String) ?: "")
            .bounded(MAX_NOTIFICATION_CHARS)
            .ifBlank { appName() }
        val snippet = ((result["snippet"] as? String) ?: "")
            .bounded(MAX_NOTIFICATION_CHARS)
        val body = if (snippet.isBlank()) subject else "$subject — $snippet"
        val notification = buildNotification(sender, body, accountId, messageId)
        try {
            getSystemService(NotificationManager::class.java)
                .notify(messageId.hashCode(), notification)
        } catch (_: SecurityException) {
            // Android notification permission may be denied or revoked at delivery time.
        }
    }

    private fun buildNotification(
        sender: String,
        body: String,
        accountId: String,
        messageId: String,
    ): Notification {
        ensureChannel()
        val openIntent = Intent(this, MainActivity::class.java).apply {
            action = ACTION_OPEN_PUSH
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_ACCOUNT_ID, accountId)
            putExtra(EXTRA_MESSAGE_ID, messageId)
        }
        val requestId = messageId.hashCode()
        val contentIntent = PendingIntent.getActivity(
            this,
            requestId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_INCOMING)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(sender)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setCategory(Notification.CATEGORY_EMAIL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setContentIntent(contentIntent)
            .build()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_INCOMING) != null) return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_INCOMING,
                appName(),
                NotificationManager.IMPORTANCE_HIGH,
            ),
        )
    }

    private fun appName() = applicationInfo.loadLabel(packageManager).toString()

    private fun String.bounded(limit: Int): String =
        filterNot { it.isISOControl() }.take(limit).trim()

    companion object {
        const val ACTION_OPEN_PUSH = "com.vitta.pebble.OPEN_PUSH_NOTIFICATION"
        const val EXTRA_ACCOUNT_ID = "pebble_account_id"
        const val EXTRA_MESSAGE_ID = "pebble_message_id"
        const val CHANNEL_INCOMING = "mail_incoming"

        private const val TOKEN_REFRESH_PREFERENCES = "pebble_push_refresh"
        private const val TOKEN_REFRESH_REVISION = "revision"
        private const val MAX_ID_LENGTH = 512
        private const val MAX_CURSOR_LENGTH = 1024
        private const val MAX_NOTIFICATION_CHARS = 240

        @Synchronized
        private fun recordTokenRefresh(context: Context) {
            // Persist only a revision; tokens remain in the encrypted Rust profile.
            context.getSharedPreferences(TOKEN_REFRESH_PREFERENCES, Context.MODE_PRIVATE)
                .edit()
                .putString(TOKEN_REFRESH_REVISION, UUID.randomUUID().toString())
                .apply()
        }

        @Synchronized
        fun pendingTokenRefresh(context: Context): String? =
            context.getSharedPreferences(TOKEN_REFRESH_PREFERENCES, Context.MODE_PRIVATE)
                .getString(TOKEN_REFRESH_REVISION, null)

        @Synchronized
        fun acknowledgeTokenRefresh(context: Context, revision: String): Boolean {
            val preferences = context.getSharedPreferences(
                TOKEN_REFRESH_PREFERENCES,
                Context.MODE_PRIVATE,
            )
            if (preferences.getString(TOKEN_REFRESH_REVISION, null) != revision) return false
            return preferences.edit().remove(TOKEN_REFRESH_REVISION).commit()
        }
    }
}

/// Runs one push wakeup sync in a headless Flutter engine through
/// the Dart core (lib/background_push.dart), replacing the former
/// Rust `pebble_nse` JNI bridge. The profile key is deposited in the
/// process environment before the engine starts, exactly as for the
/// maintenance worker.
object PebblePushWakeup {
    private const val CHANNEL = "com.vitta.pebble/push_wakeup"
    private const val TIMEOUT_MS = 25_000L

    fun run(context: Context, accountId: String, cursor: String?): Map<String, Any?>? {
        runCatching { PebbleKeystore.configureEnvironmentForTauri(context) }
            .onFailure { return null }
        val completion = CountDownLatch(1)
        var outcome: Map<String, Any?>? = null
        var engine: FlutterEngine? = null
        val mainHandler = Handler(Looper.getMainLooper())
        mainHandler.post {
            runCatching {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(context)
                loader.ensureInitializationComplete(context, null)
                val created = FlutterEngine(context)
                engine = created
                MethodChannel(created.dartExecutor.binaryMessenger, CHANNEL)
                    .setMethodCallHandler { call, result ->
                        when (call.method) {
                            "pushArguments" -> result.success(
                                mapOf(
                                    "profileDirectory" to context.applicationInfo.dataDir,
                                    "accountId" to accountId,
                                    "cursor" to cursor,
                                ),
                            )
                            "pushWakeupComplete" -> {
                                @Suppress("UNCHECKED_CAST")
                                outcome = call.arguments as? Map<String, Any?> ?: emptyMap()
                                completion.countDown()
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    }
                created.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(
                        loader.findAppBundlePath(),
                        "package:pebble/background_push.dart",
                        "backgroundPushMain",
                    ),
                )
            }.onFailure { completion.countDown() }
        }
        completion.await(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        engine?.let { created ->
            mainHandler.post { runCatching { created.destroy() } }
        }
        return outcome
    }
}
