package com.vitta.pebble

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ContentResolver
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import com.google.firebase.FirebaseApp
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import java.util.UUID

class MainActivity : FlutterActivity() {
    private var notificationGeneration = 0
    private var notificationsEnabled = false
    private var notificationTag: String? = null
    private var pendingNotificationPermission: PendingNotificationPermission? = null
    private var pendingAttachmentSave: PendingAttachmentSave? = null
    private var pendingAttachmentImport: MethodChannel.Result? = null
    private var preparingAttachmentShare = false
    private var preparedAttachmentShare: AttachmentShares.Prepared? = null
    private var pendingOAuth: PendingOAuth? = null
    private val pushTokenHandler = Handler(Looper.getMainLooper())
    private var pendingPushToken: MethodChannel.Result? = null
    private var pendingPushTokenRevision: String? = null
    private var pushTokenRequestId = 0
    private var pushTokenTimeout: Runnable? = null
    private var pendingPushCleanup: MethodChannel.Result? = null
    private var pushCleanupRequestId = 0
    private var pushCleanupTimeout: Runnable? = null
    private var pushChannel: MethodChannel? = null
    private var pendingPushOpen: Map<String, String>? = null
    private var mailtoChannel: MethodChannel? = null
    private val pendingMailto = mutableListOf<String>()
    private var networkAvailability: NetworkAvailability? = null
    private val foregroundPushEvents = ForegroundPushEvents()

    private data class PendingOAuth(
        val requestId: String,
        val state: String,
        val result: MethodChannel.Result,
    )

    private data class PendingAttachmentSave(
        val bytes: ByteArray,
        val result: MethodChannel.Result,
    )

    private data class PendingNotificationPermission(
        val generation: Int,
        val result: MethodChannel.Result,
        val enableSessionNotifications: Boolean,
    )

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        networkAvailability = NetworkAvailability(getSystemService(ConnectivityManager::class.java))
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/network")
            .setStreamHandler(networkAvailability)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/provider-push")
            .setStreamHandler(foregroundPushEvents)
        AttachmentShares.prune(applicationContext)
        mailtoChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/mailto").also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "takePendingMailtoUrls") {
                    val values = pendingMailto.toList()
                    pendingMailto.clear()
                    result.success(values)
                } else {
                    result.notImplemented()
                }
            }
        }
        recordMailto(intent)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/oauth")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "authorize" -> authorizeOAuth(call.arguments, result)
                    "cancel" -> {
                        val requestId = call.argument<String>("requestId")
                        if (requestId != null && pendingOAuth?.requestId == requestId) finishOAuth(null)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/attachments")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickComposeAttachment" -> pickComposeAttachment(result)
                    "saveAttachment" -> exportAttachment(call.arguments, false, result)
                    "prepareAttachmentShare" -> exportAttachment(call.arguments, true, result)
                    "prepareAttachmentOpen" -> exportAttachment(call.arguments, true, result, opening = true)
                    "finishAttachmentShare" -> finishAttachmentShare(call.arguments, result)
                    "finishAttachmentOpen" -> finishAttachmentShare(call.arguments, result, opening = true)
                    "finishCalendarInvitation" -> finishAttachmentShare(call.arguments, result, calendar = true)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.vitta.pebble/profile")
            .setMethodCallHandler { call, result ->
                if (call.method == "getProfileDirectory") {
                    // Tauri's PathPlugin uses dataDir, not filesDir.
                    result.success(applicationInfo.dataDir)
                } else if (call.method == "authorizeProfileEditing") {
                    val requested = call.argument<String>("profileDirectory")
                    if (requested != applicationInfo.dataDir) {
                        result.error("profile_unavailable", "Profile editing is unavailable", null)
                    } else {
                        runCatching { PebbleKeystore.configureEnvironmentForTauri(applicationContext) }
                            .onSuccess { result.success(true) }
                            .onFailure { result.error("key_unavailable", "Secure profile access is unavailable", null) }
                    }
                } else if (call.method == "getMasterDekHex") {
                    runCatching { PebbleKeystore.getOrCreateDekHex(applicationContext) }
                        .onSuccess { result.success(it) }
                        .onFailure { result.error("key_unavailable", "Secure profile access is unavailable", null) }
                } else if (call.method == "releaseProfileEditing" || call.method == "setUnreadCount") {
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        pushChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PUSH_METHOD_CHANNEL)
            .also { channel ->
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "requestToken" -> requestPushToken(result)
                        "needsTokenCleanup" -> result.success(
                            PushTokenLifecycle.needsCleanup(applicationContext),
                        )
                        "unregisterToken" -> unregisterPushToken(result)
                        "getPendingTokenRefresh" -> result.success(
                            PebbleFirebaseMessagingService.pendingTokenRefresh(applicationContext),
                        )
                        "acknowledgeTokenRefresh" -> {
                            val revision = call.arguments as? String
                            if (revision.isNullOrBlank() || revision.length > 128) {
                                result.error("push_unavailable", "Push registration is unavailable", null)
                            } else {
                                result.success(PebbleFirebaseMessagingService.acknowledgeTokenRefresh(
                                    applicationContext,
                                    revision,
                                ))
                            }
                        }
                        "takePendingPushOpen" -> {
                            val pending = pendingPushOpen
                            pendingPushOpen = null
                            result.success(pending)
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PebbleMaintenanceScheduler.CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "setScheduled") {
                    val scheduled = call.argument<Boolean>("scheduled")
                    if (scheduled == null) {
                        result.error("maintenance_unavailable", "Maintenance scheduling is unavailable", null)
                    } else {
                        PebbleMaintenanceScheduler.setScheduled(applicationContext, scheduled)
                        result.success(null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NOTIFICATION_METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setEnabled" -> {
                        val enabled = call.arguments as? Boolean
                        if (enabled == null) {
                            result.success(false)
                        } else {
                            setNotificationsEnabled(enabled, result)
                        }
                    }
                    "getStatus" -> result.success(notificationPermissionStatus())
                    "requestPermission" -> requestNotificationPermission(result)
                    "showNewMail" -> showMailNotification(call.arguments, false, result)
                    "showTest" -> showMailNotification(call.arguments, true, result)
                    else -> result.notImplemented()
                }
            }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        capturePushOpen(intent)
    }

    private fun authorizeOAuth(arguments: Any?, result: MethodChannel.Result) {
        val values = arguments as? Map<*, *>
        val requestId = values?.get("requestId") as? String
        val raw = values?.get("authorizationUrl") as? String
        val url = raw?.let { runCatching { Uri.parse(it) }.getOrNull() }
        val states = url?.let { runCatching { it.getQueryParameters("state") }.getOrNull() }
        if (pendingOAuth != null || values == null || requestId.isNullOrEmpty() || raw == null || raw.length > 16 * 1024 ||
            url == null || url.scheme != "https" || url.userInfo != null || url.fragment != null ||
            url.host !in setOf("accounts.google.com", "login.microsoftonline.com") ||
            values["redirectUri"] != "com.vitta.pebble://oauth/callback" ||
            states == null || states.size != 1 || states[0].isEmpty()
        ) {
            result.error("oauth_unavailable", "Authorization is unavailable", null)
            return
        }
        pendingOAuth = PendingOAuth(requestId, states[0], result)
        try {
            startActivity(Intent(Intent.ACTION_VIEW, url).apply { addCategory(Intent.CATEGORY_BROWSABLE) })
        } catch (_: Exception) { finishOAuth(null) }
    }

    override fun onNewIntent(intent: Intent) {
        val mailto = recordMailto(intent)
        val callback = intent.data
        intent.data = null
        super.onNewIntent(intent)
        setIntent(intent)
        capturePushOpen(intent)
        if (mailto) return
        val pending = pendingOAuth ?: return
        if (callback == null || callback.scheme != "com.vitta.pebble" || callback.host != "oauth" ||
            callback.path != "/callback" || callback.fragment != null || callback.toString().length > 16 * 1024
        ) return
        val states = runCatching { callback.getQueryParameters("state") }.getOrNull() ?: return
        if (states.size == 1 && states[0] == pending.state) finishOAuth(callback.toString())
    }

    private fun recordMailto(intent: Intent): Boolean {
        val url = intent.data ?: return false
        if (!url.scheme.equals("mailto", ignoreCase = true)) return false
        intent.data = null
        if (intent.action != Intent.ACTION_VIEW && intent.action != Intent.ACTION_SENDTO) return true
        val value = url.toString()
        if (value.length <= 64 * 1024 && value.toByteArray(Charsets.UTF_8).size <= 64 * 1024 &&
            pendingMailto.size < 16 && !pendingMailto.contains(value)
        ) pendingMailto.add(value)
        mailtoChannel?.invokeMethod("pendingMailto", null)
        return true
    }

    private fun finishOAuth(callback: String?) {
        val result = pendingOAuth?.result
        pendingOAuth = null
        if (callback == null) result?.error("oauth_cancelled", "Authorization did not finish", null)
        else result?.success(callback)
    }

    private fun capturePushOpen(intent: Intent?) {
        if (intent?.action != PebbleFirebaseMessagingService.ACTION_OPEN_PUSH) return
        val accountId = intent.getStringExtra(PebbleFirebaseMessagingService.EXTRA_ACCOUNT_ID)
        val messageId = intent.getStringExtra(PebbleFirebaseMessagingService.EXTRA_MESSAGE_ID)
        intent.action = null
        intent.removeExtra(PebbleFirebaseMessagingService.EXTRA_ACCOUNT_ID)
        intent.removeExtra(PebbleFirebaseMessagingService.EXTRA_MESSAGE_ID)
        if (accountId.isNullOrBlank() || accountId.length > MAX_PUSH_ID_LENGTH ||
            accountId.any { it.isISOControl() } ||
            messageId.isNullOrBlank() || messageId.length > MAX_PUSH_ID_LENGTH ||
            messageId.any { it.isISOControl() }
        ) return
        pendingPushOpen = mapOf("accountId" to accountId, "messageId" to messageId)
        pushChannel?.invokeMethod("pendingPushOpen", null)
    }

    private fun requestPushToken(result: MethodChannel.Result) {
        if (pendingPushToken != null || pendingPushCleanup != null) {
            result.error("push_busy", "Push registration is unavailable", null)
            return
        }
        if (FirebaseApp.getApps(this).isEmpty()) {
            result.error("push_unavailable", "Push registration is unavailable", null)
            return
        }

        val requestId = ++pushTokenRequestId
        pendingPushToken = result
        pendingPushTokenRevision = PebbleFirebaseMessagingService.pendingTokenRefresh(applicationContext)
        val timeout = Runnable { completePushToken(requestId, null) }
        pushTokenTimeout = timeout
        pushTokenHandler.postDelayed(timeout, PUSH_TOKEN_TIMEOUT_MS)
        try {
            PushTokenLifecycle.requestToken(applicationContext).addOnCompleteListener { task ->
                val token = if (task.isSuccessful) {
                    runCatching { task.result }
                        .getOrNull()
                        ?.takeIf { it.isNotBlank() }
                } else null
                pushTokenHandler.post { completePushToken(requestId, token) }
            }
        } catch (_: Exception) {
            completePushToken(requestId, null)
        }
    }

    private fun completePushToken(requestId: Int, token: String?) {
        if (requestId != pushTokenRequestId) return
        val result = pendingPushToken ?: return
        val revision = pendingPushTokenRevision
        pendingPushToken = null
        pendingPushTokenRevision = null
        pushTokenTimeout?.let(pushTokenHandler::removeCallbacks)
        pushTokenTimeout = null
        if (token == null) {
            result.error("push_unavailable", "Push registration is unavailable", null)
        } else {
            val payload = mutableMapOf(
                "platform" to "android",
                "pushToken" to token,
                "bundleId" to packageName,
            )
            revision?.let { payload["refreshRevision"] = it }
            result.success(payload)
        }
    }

    private fun unregisterPushToken(result: MethodChannel.Result) {
        if (pendingPushToken != null || pendingPushCleanup != null) {
            result.error("push_busy", "Push cleanup is unavailable", null)
            return
        }
        if (FirebaseApp.getApps(this).isEmpty()) {
            result.error("push_unavailable", "Push cleanup is unavailable", null)
            return
        }
        val requestId = ++pushCleanupRequestId
        pendingPushCleanup = result
        val timeout = Runnable { completePushCleanup(requestId, false) }
        pushCleanupTimeout = timeout
        pushTokenHandler.postDelayed(timeout, PUSH_TOKEN_TIMEOUT_MS)
        try {
            PushTokenLifecycle.unregisterToken(applicationContext).addOnCompleteListener { task ->
                pushTokenHandler.post { completePushCleanup(requestId, task.isSuccessful) }
            }
        } catch (_: Exception) {
            completePushCleanup(requestId, false)
        }
    }

    private fun completePushCleanup(requestId: Int, success: Boolean) {
        if (requestId != pushCleanupRequestId) return
        val result = pendingPushCleanup ?: return
        pendingPushCleanup = null
        pushCleanupTimeout?.let(pushTokenHandler::removeCallbacks)
        pushCleanupTimeout = null
        result.success(success)
    }

    private fun exportAttachment(arguments: Any?, share: Boolean, result: MethodChannel.Result, opening: Boolean = false) {
        val values = arguments as? Map<*, *>
        val filename = values?.get("filename") as? String
        val bytes = values?.get("bytes") as? ByteArray
        if (pendingAttachmentImport != null || pendingAttachmentSave != null || preparingAttachmentShare || filename.isNullOrBlank() ||
            filename.startsWith('.') || filename.any { it == '/' || it == '\\' || it.isISOControl() } ||
            bytes == null || bytes.size > 25 * 1024 * 1024 ||
            (opening && !AttachmentShares.canOpenFilename(filename))
        ) {
            attachmentExportFailed(result)
            return
        }
        val extension = filename.substringAfterLast('.', "").lowercase()
        val mime = if (extension == "ics") "text/calendar" else
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
        preparedAttachmentShare?.let(AttachmentShares::discard)
        preparedAttachmentShare = null
        if (share) {
            preparingAttachmentShare = true
            AttachmentShares.prepare(applicationContext, filename, mime, bytes, opening = opening) { prepared ->
                runOnUiThread {
                    if (isDestroyed || isFinishing) {
                        prepared?.let(AttachmentShares::discard)
                        return@runOnUiThread
                    }
                    preparingAttachmentShare = false
                    preparedAttachmentShare = prepared
                    if (prepared == null) attachmentExportFailed(result) else result.success(prepared.token)
                }
            }
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
            putExtra(Intent.EXTRA_TITLE, filename)
        }
        pendingAttachmentSave = PendingAttachmentSave(bytes, result)
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, ATTACHMENT_SAVE_REQUEST)
        } catch (_: RuntimeException) {
            pendingAttachmentSave = null
            attachmentExportFailed(result)
        }
    }

    private fun finishAttachmentShare(arguments: Any?, result: MethodChannel.Result, calendar: Boolean = false, opening: Boolean = false) {
        val values = arguments as? Map<*, *>
        val prepared = preparedAttachmentShare
        if (prepared == null || prepared.token != values?.get("token")) {
            result.success(false)
            return
        }
        preparedAttachmentShare = null
        if (values["present"] != true || !hasWindowFocus() ||
            prepared.intent.action != (if (opening) Intent.ACTION_VIEW else Intent.ACTION_SEND)
        ) {
            AttachmentShares.discard(prepared)
            result.success(false)
            return
        }
        if (calendar) {
            val uri = prepared.intent.clipData?.getItemAt(0)?.uri
            if (prepared.intent.type != "text/calendar" || uri == null) {
                AttachmentShares.discard(prepared)
                result.error("calendar_unavailable", "Calendar invitation is unavailable", null)
                return
            }
            prepared.intent.action = Intent.ACTION_VIEW
            prepared.intent.setDataAndType(uri, "text/calendar")
            prepared.intent.removeExtra(Intent.EXTRA_STREAM)
        }
        try {
            startActivity(Intent.createChooser(prepared.intent, null))
            result.success(true)
        } catch (_: RuntimeException) {
            AttachmentShares.discard(prepared)
            attachmentExportFailed(result)
        }
    }

    private fun pickComposeAttachment(result: MethodChannel.Result) {
        if (pendingAttachmentImport != null || pendingAttachmentSave != null || preparingAttachmentShare) {
            result.error("attachment_busy", "Finish the current file action first", null)
            return
        }
        pendingAttachmentImport = result
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
            }, ATTACHMENT_IMPORT_REQUEST)
        } catch (_: RuntimeException) {
            pendingAttachmentImport = null
            result.error("attachment_unavailable", "The file chooser is unavailable", null)
        }
    }

    private fun importComposeAttachment(resultCode: Int, data: Intent?) {
        val pending = pendingAttachmentImport ?: return
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pendingAttachmentImport = null
            pending.success(null)
            return
        }
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            pendingAttachmentImport = null
            pending.error("attachment_unavailable", "Choose a readable file up to 25 MiB", null)
            return
        }
        Thread {
            val outcome = runCatching {
                val limit = 25 * 1024 * 1024
                val bytes = checkNotNull(contentResolver.openInputStream(uri)).use { stream ->
                    val output = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        check(output.size().toLong() + count <= limit)
                        output.write(buffer, 0, count)
                    }
                    output.toByteArray()
                }
                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                } ?: "attachment"
                mapOf("filename" to name, "bytes" to bytes)
            }
            runOnUiThread {
                if (pendingAttachmentImport === pending) {
                    pendingAttachmentImport = null
                    outcome.onSuccess { pending.success(it) }.onFailure {
                        pending.error("attachment_unavailable", "Choose a readable file up to 25 MiB", null)
                    }
                }
            }
        }.start()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == ATTACHMENT_IMPORT_REQUEST) {
            importComposeAttachment(resultCode, data)
            return
        }
        if (requestCode != ATTACHMENT_SAVE_REQUEST) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val pending = pendingAttachmentSave ?: return
        if (resultCode != Activity.RESULT_OK) {
            pendingAttachmentSave = null
            pending.result.success(false)
            return
        }
        val uri = data?.data
        if (uri == null || uri.scheme != ContentResolver.SCHEME_CONTENT ||
            (data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION) == 0
        ) {
            pendingAttachmentSave = null
            attachmentExportFailed(pending.result)
            return
        }
        // A document provider can block while opening or writing a new file.
        Thread {
            val saved = try {
                check(DocumentsContract.isDocumentUri(this, uri))
                val resolver = contentResolver
                try {
                    checkNotNull(resolver.openOutputStream(uri, "w")).use { it.write(pending.bytes) }
                    true
                } catch (_: Exception) {
                    // ACTION_CREATE_DOCUMENT creates a new document, never overwrites one.
                    runCatching { DocumentsContract.deleteDocument(resolver, uri) }
                    false
                }
            } catch (_: Exception) {
                false
            }
            runOnUiThread {
                if (pendingAttachmentSave === pending) {
                    pendingAttachmentSave = null
                    if (saved) pending.result.success(true) else attachmentExportFailed(pending.result)
                }
            }
        }.start()
    }

    override fun onDestroy() {
        foregroundPushEvents.onCancel(null)
        networkAvailability?.onCancel(null)
        finishOAuth(null)
        pushTokenRequestId++
        pushTokenTimeout?.let(pushTokenHandler::removeCallbacks)
        pushTokenTimeout = null
        pendingPushToken?.error(
            "push_unavailable",
            "Push registration is unavailable",
            null,
        )
        pendingPushToken = null
        pendingPushTokenRevision = null
        pushCleanupRequestId++
        pushCleanupTimeout?.let(pushTokenHandler::removeCallbacks)
        pushCleanupTimeout = null
        pendingPushCleanup?.error("push_unavailable", "Push cleanup is unavailable", null)
        pendingPushCleanup = null
        pendingAttachmentSave = null
        pendingAttachmentImport?.error("attachment_unavailable", "The file chooser closed", null)
        pendingAttachmentImport = null
        preparedAttachmentShare?.let(AttachmentShares::discard)
        preparedAttachmentShare = null
        super.onDestroy()
    }

    private fun attachmentExportFailed(result: MethodChannel.Result) {
        result.error("attachment_unavailable", "Attachment could not be exported", null)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != NOTIFICATION_PERMISSION_REQUEST) return

        val pending = pendingNotificationPermission ?: return
        pendingNotificationPermission = null
        if (pending.generation != notificationGeneration ||
            grantResults.firstOrNull() != PackageManager.PERMISSION_GRANTED
        ) {
            pending.result.success(
                if (pending.enableSessionNotifications) false else notificationPermissionStatus(),
            )
            return
        }
        if (pending.enableSessionNotifications) {
            enableNotifications(pending.generation, pending.result)
        } else {
            pending.result.success(notificationPermissionStatus())
        }
    }

    private fun setNotificationsEnabled(enabled: Boolean, result: MethodChannel.Result) {
        disableNotifications()
        if (!enabled) {
            result.success(false)
            return
        }

        ensureNotificationChannel()
        val generation = notificationGeneration
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingNotificationPermission = PendingNotificationPermission(
                generation,
                result,
                enableSessionNotifications = true,
            )
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST,
            )
            return
        }
        enableNotifications(generation, result)
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        ensureNotificationChannel()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(notificationPermissionStatus())
            return
        }
        val generation = notificationGeneration
        pendingNotificationPermission = PendingNotificationPermission(
            generation,
            result,
            enableSessionNotifications = false,
        )
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            NOTIFICATION_PERMISSION_REQUEST,
        )
    }

    private fun enableNotifications(generation: Int, result: MethodChannel.Result) {
        if (generation != notificationGeneration || !notificationsAllowed()) {
            result.success(false)
            return
        }
        notificationTag = "pebble.mail.${UUID.randomUUID()}"
        notificationsEnabled = true
        result.success(true)
    }

    private fun disableNotifications() {
        notificationGeneration++
        pendingNotificationPermission?.let { pending ->
            pending.result.success(
                if (pending.enableSessionNotifications) false else notificationPermissionStatus(),
            )
        }
        pendingNotificationPermission = null
        notificationsEnabled = false
        notificationTag?.let {
            val manager = getSystemService(NotificationManager::class.java)
            manager.cancel(it, NOTIFICATION_ID)
            manager.cancel(it, TEST_NOTIFICATION_ID)
        }
        notificationTag = null
    }

    private fun ensureNotificationChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID) != null) return
        val chinese = resources.configuration.locales[0].language == "zh"
        val name = if (chinese) "新邮件" else "New mail"
        manager.createNotificationChannel(
            NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                name,
                NotificationManager.IMPORTANCE_DEFAULT,
            ),
        )
    }

    private fun notificationsAllowed(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        val manager = getSystemService(NotificationManager::class.java)
        return manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID)?.importance !=
                NotificationManager.IMPORTANCE_NONE
    }

    private fun notificationPermissionStatus(): String {
        val manager = getSystemService(NotificationManager::class.java)
        if (!manager.areNotificationsEnabled() ||
            manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID)?.importance ==
                NotificationManager.IMPORTANCE_NONE
        ) {
            return "denied"
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            return "authorized"
        }
        return if (shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)) {
            "denied"
        } else {
            "notDetermined"
        }
    }

    private fun showMailNotification(arguments: Any?, test: Boolean, result: MethodChannel.Result) {
        val values = arguments as? Map<*, *>
        val count = (values?.get("count") as? Number)?.toLong()
        val chinese = values?.get("chinese") as? Boolean ?: false
        val tag = notificationTag
        val generation = notificationGeneration
        if (!notificationsEnabled || tag == null || (!test && (count == null || count <= 0)) ||
            (test && values?.get("chinese") !is Boolean) ||
            !notificationsAllowed()
        ) {
            result.success(false)
            return
        }

        val countText = if (test) {
            if (chinese) "这是一条本地通知测试。" else "This is a local notification test."
        } else if (chinese) {
            "收到 $count 封新邮件。"
        } else {
            "$count new message${if (count == 1L) "" else "s"}."
        }
        val notification = Notification.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(if (test) {
                if (chinese) "Pebble · 测试通知" else "Pebble · Test notification"
            } else if (chinese) "Pebble · 新邮件" else "Pebble · New mail")
            .setContentText(countText)
            .setCategory(if (test) Notification.CATEGORY_STATUS else Notification.CATEGORY_EMAIL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setAutoCancel(true)
            .setOnlyAlertOnce(!test)
            .build()

        if (generation != notificationGeneration || !notificationsEnabled ||
            tag != notificationTag
        ) {
            result.success(false)
            return
        }
        try {
            getSystemService(NotificationManager::class.java).notify(
                tag, if (test) TEST_NOTIFICATION_ID else NOTIFICATION_ID, notification,
            )
            result.success(true)
        } catch (_: SecurityException) {
            result.success(false)
        }
    }

    companion object {
        private const val PUSH_METHOD_CHANNEL = "com.vitta.pebble/push"
        private const val PUSH_TOKEN_TIMEOUT_MS = 30_000L
        private const val MAX_PUSH_ID_LENGTH = 512
        private const val NOTIFICATION_METHOD_CHANNEL = "com.vitta.pebble/mail-notifications"
        private const val NOTIFICATION_CHANNEL_ID = "mail_updates"
        private const val NOTIFICATION_PERMISSION_REQUEST = 0x5042
        private const val ATTACHMENT_SAVE_REQUEST = 0x5043
        private const val ATTACHMENT_IMPORT_REQUEST = 0x5044
        private const val NOTIFICATION_ID = 1
        private const val TEST_NOTIFICATION_ID = 2
    }
}


private class NetworkAvailability(private val manager: ConnectivityManager) : EventChannel.StreamHandler {
    private val handler = Handler(Looper.getMainLooper())
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var generation = 0

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        onCancel(null)
        val request = generation
        val current = object : ConnectivityManager.NetworkCallback() {
            private fun report(available: Boolean) {
                handler.post { if (request == generation) events.success(available) }
            }
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                report(capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED))
            }
            override fun onLost(network: Network) { report(false) }
        }
        callback = current
        try {
            manager.registerDefaultNetworkCallback(current)
            val capabilities = manager.getNetworkCapabilities(manager.activeNetwork)
            events.success(capabilities?.let {
                it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    it.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            } ?: false)
        } catch (_: Exception) {
            onCancel(null)
            events.error("network_unavailable", "Network monitoring is unavailable", null)
        }
    }

    override fun onCancel(arguments: Any?) {
        generation++
        callback?.let { try { manager.unregisterNetworkCallback(it) } catch (_: Exception) {} }
        callback = null
    }
}
