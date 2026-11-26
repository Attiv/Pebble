package com.vitta.pebble

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import org.json.JSONObject

/**
 * Android FCM-only push handler (no third-party OEM push SDKs).
 *
 * Receives high-priority Data-Only FCM messages from `apps/push-server`,
 * invokes `libpebble_nse.so` to fetch & decrypt the new message into local
 * SQLite, and posts a native notification with tap-to-open deep routing.
 */
class PebbleFirebaseMessagingService : FirebaseMessagingService() {

    companion object {
        const val CHANNEL_INCOMING = "mail_incoming"
        const val CHANNEL_SNOOZE = "mail_snooze"
        const val EXTRA_MESSAGE_ID = "pebble_message_id"

        fun ensureChannels(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val incoming = NotificationChannel(
                CHANNEL_INCOMING,
                "New Mail",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Incoming email notifications"
            }
            val snooze = NotificationChannel(
                CHANNEL_SNOOZE,
                "Snoozed Reminders",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Scheduled email snooze reminders"
            }
            nm.createNotificationChannel(incoming)
            nm.createNotificationChannel(snooze)
        }
    }

    override fun onNewToken(token: String) {
        super.onNewToken(token)
        // Persist latest FCM token so MainActivity passes it to `window.__pebbleReceivePushToken("android", token)`
        getSharedPreferences("pebble_push_prefs", Context.MODE_PRIVATE)
            .edit()
            .putString("fcm_token", token)
            .apply()
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        ensureChannels(applicationContext)

        val accountId = message.data["account_id"] ?: return
        val cursor = message.data["cursor"]
        val dekHex = runCatching { PebbleKeystore.getOrCreateDekHex(applicationContext) }
            .getOrNull() ?: return
        val dataDir = applicationContext.filesDir.absolutePath

        val rawJson = runCatching {
            PebblePushBridge.handlePush(dataDir, dekHex, accountId, cursor)
        }.getOrNull()

        val parsed = rawJson?.let { runCatching { JSONObject(it) }.getOrNull() }
        val shouldNotify = parsed?.optBoolean("should_notify", true) ?: true
        if (!shouldNotify) return

        val sender = parsed?.optString("sender_name")?.takeIf { it.isNotBlank() } ?: "Pebble"
        val subject = parsed?.optString("subject")?.takeIf { it.isNotBlank() } ?: "New email"
        val snippet = parsed?.optString("snippet")?.takeIf { it.isNotBlank() } ?: ""
        val messageId = parsed?.optString("message_id")?.takeIf { it.isNotBlank() }

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (messageId != null) putExtra(EXTRA_MESSAGE_ID, messageId)
        }
        val pendingIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                (messageId ?: accountId).hashCode(),
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        val notif = NotificationCompat.Builder(this, CHANNEL_INCOMING)
            .setSmallIcon(android.R.drawable.ic_dialog_email)
            .setContentTitle(sender)
            .setContentText(if (snippet.isNotEmpty()) "$subject — $snippet" else subject)
            .setStyle(NotificationCompat.BigTextStyle().bigText(if (snippet.isNotEmpty()) "$subject\n$snippet" else subject))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        runCatching {
            NotificationManagerCompat.from(this).notify((messageId ?: accountId).hashCode(), notif)
        }
    }
}

object PebblePushBridge {
    init {
        System.loadLibrary("pebble_nse")
    }

    external fun handlePush(
        dataDir: String,
        dekHex: String,
        accountId: String,
        cursorHint: String?
    ): String
}
