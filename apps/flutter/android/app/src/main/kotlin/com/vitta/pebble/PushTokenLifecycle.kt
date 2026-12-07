package com.vitta.pebble

import android.content.Context
import com.google.android.gms.tasks.Task
import com.google.firebase.messaging.FirebaseMessaging

internal object PushTokenLifecycle {
    private const val PREFERENCES = "pebble_push_native_token"
    private const val NEEDS_CLEANUP = "needs_cleanup"
    // SDK tasks outlive Activity timeouts, so token deletion stays serialized here.
    private var tokenTask: Task<String>? = null
    private var cleanupTask: Task<Void>? = null

    @Synchronized
    fun noteToken(context: Context) {
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .edit().putBoolean(NEEDS_CLEANUP, true).apply()
    }

    @Synchronized
    fun needsCleanup(context: Context): Boolean =
        // Pre-migration tokens remain eligible until a successful SDK deletion.
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .getBoolean(NEEDS_CLEANUP, true)

    @Synchronized
    fun requestToken(context: Context): Task<String> {
        check(cleanupTask == null) { "Push cleanup is running" }
        tokenTask?.let { return it }
        val appContext = context.applicationContext
        noteToken(appContext)
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = true
        val task = messaging.token
        tokenTask = task
        task.addOnCompleteListener {
            synchronized(this) {
                if (tokenTask === task) tokenTask = null
            }
        }
        return task
    }

    @Synchronized
    fun unregisterToken(context: Context): Task<Void> {
        cleanupTask?.let { return it }
        check(tokenTask == null) { "Push registration is running" }
        val appContext = context.applicationContext
        noteToken(appContext)
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = false
        val revision = PebbleFirebaseMessagingService.pendingTokenRefresh(appContext)
        val task = messaging.deleteToken()
        cleanupTask = task
        task.addOnCompleteListener { completed ->
            synchronized(this) {
                if (cleanupTask === task) {
                    if (completed.isSuccessful) {
                        appContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
                            .edit().putBoolean(NEEDS_CLEANUP, false).apply()
                        revision?.let {
                            PebbleFirebaseMessagingService.acknowledgeTokenRefresh(appContext, it)
                        }
                    }
                    cleanupTask = null
                }
            }
        }
        return task
    }
}
