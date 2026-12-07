package com.vitta.pebble

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

class ForegroundPushEvents : EventChannel.StreamHandler {
    private val handler = Handler(Looper.getMainLooper())
    @Volatile private var sink: EventChannel.EventSink? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        active = this
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        if (active === this) active = null
    }

    companion object {
        @Volatile private var active: ForegroundPushEvents? = null

        fun deliver(accountId: String): Boolean {
            val owner = active ?: return false
            val current = owner.sink ?: return false
            // A subscribed Flutter writer owns synchronization; never run NSE beside it.
            owner.handler.post {
                if (active === owner && owner.sink === current) current.success(accountId)
            }
            return true
        }
    }
}
