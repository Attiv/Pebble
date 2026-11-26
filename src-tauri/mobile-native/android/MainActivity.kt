package com.vitta.pebble

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import androidx.activity.enableEdgeToEdge
import com.google.firebase.messaging.FirebaseMessaging
import org.json.JSONObject

class MainActivity : TauriActivity() {
  private var pebbleWebView: WebView? = null
  private var pendingMessageId: String? = null
  private var lastDeliveredToken: String? = null
  private val mainHandler = Handler(Looper.getMainLooper())

  override fun onCreate(savedInstanceState: Bundle?) {
    PebbleKeystore.configureEnvironmentForTauri(applicationContext)
    PebbleFirebaseMessagingService.ensureChannels(applicationContext)
    enableEdgeToEdge()
    super.onCreate(savedInstanceState)

    captureNotificationIntent(intent)

    FirebaseMessaging.getInstance().token.addOnSuccessListener { token ->
      if (!token.isNullOrBlank()) {
        getSharedPreferences("pebble_push_prefs", Context.MODE_PRIVATE)
          .edit()
          .putString("fcm_token", token)
          .apply()
        dispatchPendingPushBridge(0)
      }
    }
  }

  override fun onWebViewCreate(webView: WebView) {
    super.onWebViewCreate(webView)
    pebbleWebView = webView
    dispatchPendingPushBridge(0)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    captureNotificationIntent(intent)
    dispatchPendingPushBridge(0)
  }

  override fun onResume() {
    super.onResume()
    dispatchPendingPushBridge(0)
  }

  override fun onDestroy() {
    mainHandler.removeCallbacksAndMessages(null)
    pebbleWebView = null
    super.onDestroy()
  }

  private fun captureNotificationIntent(intent: Intent?) {
    val msgId = intent?.getStringExtra(PebbleFirebaseMessagingService.EXTRA_MESSAGE_ID)
    if (!msgId.isNullOrBlank()) {
      pendingMessageId = msgId
      intent.removeExtra(PebbleFirebaseMessagingService.EXTRA_MESSAGE_ID)
    }
  }

  private fun dispatchPendingPushBridge(attempt: Int) {
    runOnUiThread {
      val webView = pebbleWebView ?: return@runOnUiThread

      val token = getSharedPreferences("pebble_push_prefs", Context.MODE_PRIVATE)
        .getString("fcm_token", null)
      if (!token.isNullOrBlank() && token != lastDeliveredToken) {
        val quotedToken = JSONObject.quote(token)
        val script =
          "(function(){if(typeof window.__pebbleReceivePushToken==='function'){" +
            "window.__pebbleReceivePushToken('android',$quotedToken,'com.vitta.pebble');" +
            "return 'ok';}return 'wait';})();"
        webView.evaluateJavascript(script) { result ->
          if (result == "\"ok\"") {
            lastDeliveredToken = token
          } else if (attempt < MAX_BRIDGE_RETRIES) {
            scheduleBridgeRetry(attempt + 1)
          }
        }
      }

      val msgId = pendingMessageId
      if (!msgId.isNullOrBlank()) {
        val quotedMsgId = JSONObject.quote(msgId)
        val script =
          "(function(){if(typeof window.__pebbleOpenMessage==='function'){" +
            "window.__pebbleOpenMessage($quotedMsgId);return 'ok';}return 'wait';})();"
        webView.evaluateJavascript(script) { result ->
          if (result == "\"ok\"") {
            if (pendingMessageId == msgId) {
              pendingMessageId = null
            }
          } else if (attempt < MAX_BRIDGE_RETRIES) {
            scheduleBridgeRetry(attempt + 1)
          }
        }
      }
    }
  }

  private fun scheduleBridgeRetry(nextAttempt: Int) {
    mainHandler.postDelayed({ dispatchPendingPushBridge(nextAttempt) }, BRIDGE_RETRY_DELAY_MS)
  }

  companion object {
    private const val MAX_BRIDGE_RETRIES = 10
    private const val BRIDGE_RETRY_DELAY_MS = 500L
  }
}
