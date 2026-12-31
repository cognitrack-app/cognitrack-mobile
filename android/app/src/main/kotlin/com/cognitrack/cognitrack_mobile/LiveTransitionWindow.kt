package com.cognitrack.cognitrack_mobile

import java.util.ArrayDeque
import java.util.UUID

/** A bounded, process-local preview. Neither source supplies a verified action time.
 * Sample inside the lock to serialize the main receiver and background poll. */
internal class LiveTransitionWindow(
    private val grant: CaptureBoundary.Grant,
    private val elapsedNanos: () -> Long,
) {
    enum class Signal(val wire: String) {
        SCREEN_ON("screen-on"), SCREEN_OFF("screen-off"), USER_PRESENT("user-present"),
        APP_SWITCH("app-switch")
    }

    private data class Entry(val sequence: Long, val signal: Signal, val nanos: Long) {
        val endMs get() = nanos / 1_000_000 + if (nanos % 1_000_000 == 0L) 0 else 1
        fun wire() = mapOf(
            "sequence" to sequence, "kind" to signal.wire,
            "basis" to if (signal == Signal.APP_SWITCH) "history-receipt" else "callback-receipt",
            "fromMonoMs" to nanos / 1_000_000, "toMonoMs" to endMs,
        )
    }

    private val entries = ArrayDeque<Entry>()
    @Volatile var generation = 0L
        private set
    private var sequence = 0L
    private var last = 0L
    private var streamId: String? = null

    @Synchronized fun clear() {
        generation++
        entries.clear()
        sequence = 0
        last = 0
        streamId = null
    }

    private fun advance(): Long? {
        val now = elapsedNanos()
        if (!CaptureBoundary.isCurrent(grant) || grant.suspended || now < last) {
            clear()
            return null
        }
        last = now
        while (entries.isNotEmpty() && now - entries.first.nanos > 300_000_000_000L) entries.removeFirst()
        return now
    }

    /** A clock change or retirement can race with a UsageEvents query.
     * Discard stale work under the same lock used to clear the window. */
    @Synchronized fun finishPoll(startGeneration: Long, healthy: Boolean, switches: Int) {
        if (generation != startGeneration) return
        if (!healthy) clear()
        else if (switches > 0) record(Signal.APP_SWITCH, switches)
        else advance()
    }

    @Synchronized fun record(signal: Signal, count: Int = 1) {
        val now = advance() ?: return
        if (count < 1 || sequence > 9_007_199_254_740_991L - count) {
            clear()
            return
        }
        // A long UsageEvents query may return many switches at one receipt time.
        sequence += (count - 256).coerceAtLeast(0)
        repeat(count.coerceAtMost(256)) {
            if (entries.size == 256) entries.removeFirst()
            entries.addLast(Entry(++sequence, signal, now))
        }
    }

    @Synchronized fun read(requester: CaptureBoundary.Grant): Map<String, Any>? {
        if (requester !== grant || advance() == null || entries.isEmpty()) return null
        if (streamId == null) streamId = UUID.randomUUID().toString()
        return mapOf("version" to 1, "source" to "android", "streamId" to requireNotNull(streamId),
            "events" to entries.map { it.wire() })
    }
}
