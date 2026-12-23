package com.cognitrack.cognitrack_mobile

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** An ordered, grant-local buffer. An ack removes only the delivered prefix. */
class UsageBatch(encoded: String) {
    private var rows = JSONArray(encoded)

    fun append(grant: CaptureBoundary.Grant, events: List<Map<String, Any>>) {
        for (event in events) {
            val end = (event["timestamp"] as Number).toLong()
            val duration = (event["durationMs"] as Number).toLong()
            if (duration < 0 || end < grant.sinceMs || duration > end - grant.sinceMs) continue
            // Never evict unacknowledged events to make space for a new poll.
            check(rows.length() < 10_000) { "Capture buffer full" }
            rows.put(JSONObject(event).put("eventId", UUID.randomUUID().toString()))
        }
    }

    fun read(): List<Map<String, Any>> = List(minOf(512, rows.length())) { i ->
        val event = rows.getJSONObject(i)
        mapOf(
            "eventId" to event.getString("eventId"),
            "packageName" to event.getString("packageName"),
            "timestamp" to event.getLong("timestamp"),
            "eventType" to event.getString("eventType"),
            "durationMs" to event.getLong("durationMs"),
        )
    }

    fun acknowledge(throughId: String): Boolean {
        val last = (0 until minOf(512, rows.length())).firstOrNull {
            rows.getJSONObject(it).getString("eventId") == throughId
        } ?: return false
        val remaining = JSONArray()
        for (i in last + 1 until rows.length()) remaining.put(rows.get(i))
        rows = remaining
        return true
    }

    override fun toString() = rows.toString()
}
