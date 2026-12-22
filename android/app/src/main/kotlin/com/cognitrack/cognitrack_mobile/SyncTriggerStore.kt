package com.cognitrack.cognitrack_mobile

import android.content.Context

/** Stores only a wake-up marker, never usage events or account data. */
object SyncTriggerStore {
    private const val PREFS = "cognitrack_sync_trigger_v1"
    private const val PENDING = "pending"

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun appendSyncTrigger(context: Context) {
        check(prefs(context).edit().putBoolean(PENDING, true).commit())
    }

    fun hasSyncTrigger(context: Context): Boolean = prefs(context).getBoolean(PENDING, false)

    fun drainSyncTrigger(context: Context) {
        check(prefs(context).edit().remove(PENDING).commit())
    }
}
