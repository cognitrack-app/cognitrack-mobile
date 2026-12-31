package com.cognitrack.cognitrack_mobile

import com.cognitrack.cognitrack_mobile.UsageKind.*

private const val appA = "com.android.chrome"
private const val appB = "com.instagram.android"
private const val self = "com.cognitrack.cognitrack_mobile"
private fun edge(at: Long, kind: UsageKind, pkg: String? = null, activity: String? = null) =
    UsageEdge(at, kind, pkg, activity)

private fun List<Map<String, Any>>.duration(pkg: String) =
    filter { it["eventType"] == "active" && it["packageName"] == pkg }.sumOf { it["durationMs"] as Long }
private fun List<Map<String, Any>>.switches() =
    filter { it["eventType"] == "switch" }.map { it["timestamp"] }
private fun List<Map<String, Any>>.breaks() =
    filter { it["eventType"] == "break" }.map { it["durationMs"] }

fun main() {
    val first = UsageTimeline(1000, self)
    val part1 = first.advance(31000, listOf(edge(1000, RESUME, appA)))
    val part2 = first.advance(61000, emptyList())
    val part3 = first.advance(91000, listOf(edge(65000, PAUSE, appA), edge(65500, RESUME, appB)))
    val rows = part1 + part2 + part3
    check(rows.duration(appA) == 64000L) { "Session crossing 3 polls lost active time: $rows" }
    check(rows.duration(appB) == 25500L && rows.switches() == listOf(65500L))
    check(rows.none { it["eventType"] == "idle" || it.containsKey("activity") })
    check(first.advance(91000, listOf(edge(65500, RESUME, appB))).isEmpty())

    val repeated = UsageTimeline(0, self).advance(10000, listOf(
        edge(0, RESUME, appA, "a"), edge(1000, RESUME, appA, "b"),
        edge(1500, PAUSE, appA, "a"), edge(2000, RESUME, appA, "b"),
        edge(3000, RESUME, appB), edge(3100, PAUSE, appA, "b"),
        edge(4000, PAUSE, appB), edge(4300, RESUME, appB)
    ))
    check(repeated.duration(appA) == 3000L && repeated.duration(appB) == 6700L)
    check(repeated.switches() == listOf(3000L))

    val locked = UsageTimeline(0, self)
    val before = locked.advance(40000, listOf(edge(0, RESUME, appA),
        edge(10000, SCREEN_OFF), edge(10500, LOCK), edge(12000, RESUME, appB)), usableAtEnd = false)
    val after = locked.advance(380000, listOf(edge(350000, SCREEN_ON),
        edge(355000, RESUME, appA), edge(370000, UNLOCK), edge(371000, RESUME, appB)))
    check(before.duration(appA) == 10000L && before.duration(appB) == 0L)
    check(after.breaks() == listOf(360000L) && after.duration(appB) == 9000L)
    check(after.duration(appA) == 0L && (before + after).switches().isEmpty())

    val missedWake = UsageTimeline(0, self)
    missedWake.advance(30000, listOf(edge(0, SCREEN_OFF)), usableAtEnd = false)
    val missing = missedWake.advance(60000, listOf(edge(45000, RESUME, appA)), usableAtEnd = true)
    val recovery = missedWake.advance(330000, listOf(edge(90000, RESUME, appB)), usableAtEnd = true)
    val later = missedWake.advance(360000, listOf(edge(340000, SCREEN_ON)), usableAtEnd = true)
    check((missing + recovery + later).breaks().isEmpty()) { "Unverified lock became a break" }
    check(missing.isEmpty() && recovery.duration(appB) == 240000L && recovery.switches().isEmpty())

    // The OS can already be usable while the last two seconds of events
    // are still outside the query. A delayed wake is valid only in that gap.
    val delayedWake = UsageTimeline(0, self)
    delayedWake.advance(310000, listOf(edge(0, SCREEN_OFF)), usableAtEnd = true, wakeEvidenceThroughMs = 312000)
    val confirmed = delayedWake.advance(340000, listOf(edge(311000, SCREEN_ON), edge(312000, RESUME, appA)))
    check(confirmed.breaks() == listOf(311000L)) { "Wake in query lag lost a genuine break" }
    check(confirmed.duration(appA) == 28000L)

    val staleWake = UsageTimeline(0, self)
    staleWake.advance(310000, listOf(edge(0, SCREEN_OFF)), usableAtEnd = true, wakeEvidenceThroughMs = 312000)
    val stale = staleWake.advance(340000, listOf(edge(312001, SCREEN_ON), edge(313000, RESUME, appA)))
    check(stale.breaks().isEmpty() && stale.duration(appA) == 27000L)

    val boundaries = UsageTimeline(100, self)
    val filtered = boundaries.advance(10000, listOf(
        edge(99, RESUME, appB), edge(100, RESUME, appA),
        edge(1000, RESUME, "com.android.launcher3"), edge(1500, RESUME, appB),
        edge(2000, RESUME, self), edge(3000, RESUME, appA), edge(4000, PAUSE, appA),
        edge(9999, RESUME, appB), edge(10000, RESUME, appA)
    ))
    check(filtered.duration(appA) == 1900L && filtered.duration(appB) == 501L)
    check(filtered.switches().isEmpty())
    check(boundaries.advance(15000, listOf(edge(9999, RESUME, appB),edge(10000, RESUME, appA))).switches() == listOf(10000L))

    val rollback = UsageTimeline(0, self)
    rollback.advance(10000, listOf(edge(0, RESUME, appA)))
    check(rollback.advance(5000, emptyList()).isEmpty())
    val resumed = rollback.advance(15000, listOf(edge(11000, RESUME, appB)))
    check(resumed.switches().isEmpty() && resumed.duration(appA) == 0L)

    val blocked = UsageTimeline(0, self)
    val uncertain = blocked.advance(10000, listOf(edge(0, RESUME, appA)), usableAtEnd = false)
    check(uncertain.duration(appA) == 0L)
    check(blocked.advance(13000, listOf(edge(11500, RESUME, appB))).switches().isEmpty())

    val fails = UsageTimeline(0, self)
    fails.advance(10000, listOf(edge(0, RESUME, appA)))
    fails.skipTo(30000)
    val next = fails.advance(45000, listOf(edge(31000, RESUME, appB)))
    check(next.duration(appA)==0L && next.duration(appB)==14000L && next.switches().isEmpty())
    println("PASS: native cross-poll spans, app transitions, same-package activities, lock, filters, gaps and clock changes")
}
