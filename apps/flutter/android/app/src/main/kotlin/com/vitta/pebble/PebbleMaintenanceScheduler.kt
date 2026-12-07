package com.vitta.pebble

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import java.util.concurrent.TimeUnit

/**
 * Owns the unique periodic WorkManager request for unattended
 * maintenance. The 6-hour interval matches the Rust push-watch
 * reconcile interval; every pass still applies its own due checks,
 * so an early or late window never causes duplicate work.
 */
object PebbleMaintenanceScheduler {
    const val CHANNEL = "com.vitta.pebble/maintenance"
    private const val WORK_NAME = "pebble_unattended_maintenance"

    fun setScheduled(context: Context, scheduled: Boolean) {
        val manager = WorkManager.getInstance(context.applicationContext)
        if (!scheduled) {
            manager.cancelUniqueWork(WORK_NAME)
            return
        }
        val request = PeriodicWorkRequestBuilder<PebbleMaintenanceWorker>(6, TimeUnit.HOURS)
            .setConstraints(
                Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED)
                    .build(),
            )
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.MINUTES)
            .build()
        manager.enqueueUniquePeriodicWork(
            WORK_NAME,
            ExistingPeriodicWorkPolicy.UPDATE,
            request,
        )
    }
}
