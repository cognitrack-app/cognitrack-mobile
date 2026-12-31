package com.cognitrack.cognitrack_mobile

enum class UsageKind { RESUME, PAUSE, LOCK, UNLOCK, SCREEN_OFF, SCREEN_ON, RESET }

data class UsageEdge(
    val at: Long,
    val kind: UsageKind,
    val pkg: String? = null,
    val activity: String? = null,
)

/**
 * One timeline per authenticated grant. Query windows are [cursor, end).
 * No title, activity name or raw usage history leaves this state machine.
 * A resumed activity is an app-level foreground estimate in multi-window mode.
 */
class UsageTimeline(var cursor: Long, private val ownPackage: String) {
    private var foreground: UsageEdge? = null
    private var paused: UsageEdge? = null
    private var screenOff = false
    private var keyguard = false
    private var blockedSince: Long? = null
    private var wakeDeadline: Long? = null

    /** Discard uncertain intervals, including clock rollbacks, without replay. */
    fun skipTo(end: Long) {
        cursor = maxOf(cursor, end)
        foreground = null
        paused = null
        blockedSince = null
        wakeDeadline = null
        screenOff = false
        keyguard = false
    }

    fun advance(
        end: Long,
        edges: List<UsageEdge>,
        usableAtEnd: Boolean = true,
        wakeEvidenceThroughMs: Long = end,
    ): List<Map<String, Any>> {
        if (end < cursor) skipTo(cursor)
        if (end <= cursor) return emptyList()
        val rows = mutableListOf<Map<String, Any>>()

        fun emit(pkg: String, kind: String, at: Long, duration: Long = 0L) {
            rows.add(mapOf("packageName" to pkg, "eventType" to kind, "timestamp" to at, "durationMs" to duration))
        }

        fun closeActive(at: Long) {
            val current = foreground ?: return
            val elapsed = at - current.at
            if (elapsed > 0) emit(current.pkg!!, "active", at, elapsed)
            foreground = null
        }

        // The live screen sample can be ahead of our exclusive query end.
        // Wait for that slice of history once. A later wake cannot confirm
        // the earlier block, so discard it before processing fresh events.
        fun expireMissingWake(at: Long) {
            val deadline = wakeDeadline ?: return
            if (at > deadline) skipTo(deadline)
        }

        for (edge in edges.sortedBy { it.at }) {
            val at = edge.at
            if (at < cursor || at >= end) continue
            expireMissingWake(at)
            when (edge.kind) {
                UsageKind.RESET -> skipTo(at)
                UsageKind.LOCK, UsageKind.SCREEN_OFF -> {
                    closeActive(at)
                    paused = null
                    if (blockedSince == null) blockedSince = at
                    if (edge.kind == UsageKind.LOCK) keyguard = true else screenOff = true
                }
                UsageKind.UNLOCK, UsageKind.SCREEN_ON -> {
                    if (edge.kind == UsageKind.UNLOCK) keyguard = false else screenOff = false
                    val from = blockedSince
                    if (!keyguard && !screenOff && from != null) {
                        if (at - from >= 300_000L) emit("cognitrack_locked", "break", at, at - from)
                        blockedSince = null
                        wakeDeadline = null
                    }
                }
                UsageKind.RESUME -> {
                    if (blockedSince != null) continue
                    val pkg = edge.pkg
                    if (pkg.isNullOrBlank() || ExcludedPackages.isExcluded(pkg, ownPackage)) {
                        closeActive(at)
                        paused = null
                        continue
                    }
                    val current = foreground
                    if (current?.pkg == pkg) {
                        // An internal activity change does not interrupt the app.
                        foreground = current.copy(activity = edge.activity)
                        continue
                    }
                    // Activity pause often precedes the next resume. Keep a
                    // short handoff identity, never count the gap as usage.
                    val previous = current ?: paused?.takeIf { at - it.at <= 5_000L }
                    closeActive(at)
                    if (previous != null && previous.pkg != pkg) emit(pkg, "switch", at)
                    foreground = edge
                    paused = null
                }
                UsageKind.PAUSE -> {
                    val current = foreground ?: continue
                    if (edge.pkg != current.pkg) continue
                    if (current.activity != null && edge.activity != null && current.activity != edge.activity) continue
                    closeActive(at)
                    paused = edge
                }
            }
        }
        expireMissingWake(end)
        if (usableAtEnd && blockedSince != null && wakeDeadline == null) {
            wakeDeadline = maxOf(end, wakeEvidenceThroughMs)
        }
        // Advance the duration cursor even when the next query has no events.
        // If the device is now locked and no lock edge arrived, drop the tail.
        val current = foreground
        if (!usableAtEnd) {
            foreground = null
            paused = null
        } else if (current != null) {
            closeActive(end)
            foreground = current.copy(at = end)
        }
        cursor = end
        return rows
    }
}
