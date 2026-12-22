package com.cognitrack.cognitrack_mobile

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * Buffers events under an authenticated grant, never the legacy global queue.
 * Old tokens cannot drain another grant. Undrained old grants are retained but
 * not replayed automatically (capture/recovery migration is a later module).
 */
object OwnedUsageBuffer {
    private const val PREFS = "cognitrack_owned_events_v1"
    private const val LIMIT = 10_000
    private fun key(grant: CaptureBoundary.Grant) = "${grant.ownerKey}_${grant.token}"

    @Synchronized fun append(context: Context, grant: CaptureBoundary.Grant, events: List<Map<String, Any>>) {
        if (!CaptureBoundary.isCurrent(grant) || events.isEmpty()) return
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = JSONArray(prefs.getString(key(grant), "[]") ?: "[]")
        for (event in events) {
            val timestamp = (event["timestamp"] as? Number)?.toLong() ?: continue
            val duration = (event["durationMs"] as? Number)?.toLong() ?: continue
            if (duration < 0 || timestamp < grant.sinceMs || timestamp - duration < grant.sinceMs) continue
            array.put(JSONObject(event))
        }
        val bounded = JSONArray()
        for (i in maxOf(0, array.length() - LIMIT) until array.length()) bounded.put(array.get(i))
        prefs.edit().putString(key(grant), bounded.toString()).commit()
    }

    @Synchronized fun drain(context: Context, grant: CaptureBoundary.Grant): List<Map<String, Any>> {
        if (!CaptureBoundary.isCurrent(grant)) return emptyList()
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = JSONArray(prefs.getString(key(grant), "[]") ?: "[]")
        val result = mutableListOf<Map<String, Any>>()
        for (i in 0 until array.length()) {
            val event = array.getJSONObject(i)
            result.add(mapOf("packageName" to event.getString("packageName"), "timestamp" to event.getLong("timestamp"), "eventType" to event.getString("eventType"), "durationMs" to event.getLong("durationMs")))
        }
        if (!prefs.edit().remove(key(grant)).commit()) throw IllegalStateException("Unable to drain scoped usage buffer")
        return result
    }
}
