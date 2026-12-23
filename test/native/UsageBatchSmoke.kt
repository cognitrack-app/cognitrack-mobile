package com.cognitrack.cognitrack_mobile

fun main() {
    val grant = CaptureBoundary.begin("a".repeat(64), "1".repeat(36), 0)
    val queue = UsageBatch("[]")
    val time = grant.sinceMs + 2000L
    fun event(duration: Long) = mapOf("timestamp" to time, "durationMs" to duration,
        "packageName" to "com.android.chrome", "eventType" to "active")
    queue.append(grant, listOf(event(2001), event(1000), event(999)))
    val prefix = queue.read()
    check(prefix.size == 2 && prefix[0]["eventId"] != prefix[1]["eventId"])
    val restored = UsageBatch(queue.toString())
    check(restored.read() == prefix)
    restored.append(grant, listOf(event(500)))
    check(!restored.acknowledge("unknown"))
    check(restored.read().size == 3)
    check(restored.acknowledge(prefix.last()["eventId"] as String))
    check(!restored.acknowledge(prefix.last()["eventId"] as String))
    check(restored.read().single()["durationMs"] == 500L)
    restored.append(grant, List(520) { event(100) })
    val page = restored.read()
    check(page.size == 512 && restored.acknowledge(page.last()["eventId"] as String))
    check(restored.read().size == 9)
    CaptureBoundary.end(grant.token)
    val renewed = CaptureBoundary.begin(grant.ownerKey, grant.token, 0)
    check(renewed.bufferKey != grant.bufferKey)
    println("PASS: native grant fencing, durable IDs, prefix acknowledgement, append race, pagination and regrant")
}
