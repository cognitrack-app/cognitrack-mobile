package com.cognitrack.cognitrack_mobile

import android.content.Context

/** Only the current authenticated grant may read or acknowledge its own events. */
object OwnedUsageBuffer {
    private const val PREFS = "cognitrack_owned_events_v2"

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun load(context: Context, grant: CaptureBoundary.Grant): UsageBatch {
        check(CaptureBoundary.isCurrent(grant))
        return UsageBatch(prefs(context).getString(grant.bufferKey, "[]") ?: "[]")
    }

    private fun save(context: Context, grant: CaptureBoundary.Grant, batch: UsageBatch) {
        if (!CaptureBoundary.isCurrent(grant)) return
        val encoded = batch.toString()
        val editor = prefs(context).edit()
        if (encoded == "[]") editor.remove(grant.bufferKey) else editor.putString(grant.bufferKey, encoded)
        check(editor.commit()) { "Capture buffer write failed" }
    }

    @Synchronized fun append(context: Context, grant: CaptureBoundary.Grant, events: List<Map<String, Any>>) {
        if (events.isEmpty() || !CaptureBoundary.isCurrent(grant)) return
        val batch = load(context, grant)
        batch.append(grant, events)
        save(context, grant, batch)
    }

    @Synchronized fun read(context: Context, grant: CaptureBoundary.Grant) = load(context, grant).read()

    @Synchronized fun acknowledge(context: Context, grant: CaptureBoundary.Grant, throughId: String) {
        val batch = load(context, grant)
        if (batch.acknowledge(throughId)) save(context, grant, batch)
    }
}
