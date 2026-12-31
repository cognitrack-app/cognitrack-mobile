package com.cognitrack.cognitrack_mobile

/** Bracket a wall-clock read with elapsedRealtimeNanos. Agreement is a
 * diagnostic, not a proof of wall-clock event timestamp accuracy. */
data class ClockSample(
    val wallMs: Long,
    val elapsedBeforeNanos: Long,
    val elapsedAfterNanos: Long,
) {
    internal val beforeMs get() = elapsedBeforeNanos / 1_000_000L
    internal val afterMs get() = elapsedAfterNanos / 1_000_000L
    internal fun valid() = wallMs >= 0 && elapsedBeforeNanos >= 0 &&
        elapsedAfterNanos >= elapsedBeforeNanos &&
        elapsedAfterNanos - elapsedBeforeNanos <= 1_000_000_000L
}

/** Atomic, in-memory whole-window revision. Not a durable sync envelope.
 * Empty replacements and invalidations are meaningful; never append these
 * observations to the scalar buffer or interpret them as a UTC timeline. */
data class ProvenanceRevision(
    val clockId: String,
    val revision: Long,
    val windowStartWallMs: Long,
    val windowEndWallMs: Long,
    val replacesPrevious: Boolean,
    val observations: List<ActivityProvenanceObservation>,
    val invalidated: Boolean,
)

/**
 * Bounded full-window replay avoids ordering/checkpoint bugs in incremental
 * replay. Each fresh query is authoritative for the same era-local window,
 * including retractions. No raw identifiers are retained after a poll.
 * UsageEvents remains WALL_ONLY and device-state samples are NOT user activity.
 * No disk, network, account identifiers or Android SDK dependencies.
 */
class AndroidDualSourceCaptureEngine(
    private val ownPackage: String,
    private val maxWindowMs: Long = 300_000,
    private val maxEdges: Int = 4096,
) {
    init { require(maxWindowMs in 1..300_000 && maxEdges in 1..4096) }

    private data class Era(
        val id: String,
        val owner: String,
        val start: ClockSample,
        val bootCount: Int?,
        var last: ClockSample,
        var end: Long,
        var revision: Long = 0,
        var interactive: Boolean = false,
        var locked: Boolean = true,
    )
    private var era: Era? = null
    val queryStartWallMs: Long? get() = era?.start?.wallMs

    fun beginEra(id: String, owner: String, sample: ClockSample, bootCount: Int?) {
        check(era == null) { "Retire the current era before starting another" }
        require(id.matches(Regex("^[A-Za-z0-9_-]{1,128}$")) && owner.isNotEmpty() && sample.valid())
        era = Era(id, owner, sample, bootCount, sample, sample.wallMs)
    }

    private fun gap(reason: String) = ActivityProvenanceObservation(
        kind = ProvenanceKind.UNKNOWN_GAP, evidenceQuality = ProvenanceQuality.NONE,
        clockId = null, monoStartMs = null, monoEndMs = null,
        captureLatencyMs = 0, samplingUncertaintyMs = 0, extraRoundingMs = 0, reason = reason,
    )

    private fun retire(e: Era, reason: String): ProvenanceRevision {
        era = null
        return ProvenanceRevision(e.id, e.revision + 1, e.start.wallMs, e.end,
            e.revision > 0, listOf(gap(reason)), true)
    }

    fun invalidate(owner: String, reason: AndroidEraInvalidation): ProvenanceRevision? =
        era?.takeIf { it.owner == owner }?.let { retire(it, reason.wireName) }

    private fun consistent(start: ClockSample, end: ClockSample): Boolean {
        if (!start.valid() || !end.valid() ||
            end.elapsedBeforeNanos < start.elapsedAfterNanos || end.wallMs < start.wallMs) return false
        // Differences of nonnegative longs cannot overflow. Compare deltas
        // instead of subtracting arbitrary signed wall/monotonic offsets.
        val wallDelta = end.wallMs - start.wallMs
        val monoMin = end.beforeMs - start.afterMs
        val monoMax = end.afterMs - start.beforeMs
        return wallDelta - monoMin >= -2_000 && wallDelta - monoMax <= 2_000
    }

    fun poll(
        owner: String,
        start: ClockSample,
        end: ClockSample,
        bootCount: Int?,
        queryStart: Long,
        queryEnd: Long,
        edges: List<UsageEdge>?,
        hasPermission: Boolean,
        interactive: Boolean,
        locked: Boolean,
    ): ProvenanceRevision? {
        val e = era ?: return null
        // A stale caller must not invalidate or advance a new owner's era.
        if (owner != e.owner) return null
        if (!hasPermission) return retire(e, "permission-lost")
        if (e.bootCount != bootCount) return retire(e, "device-restart")
        if (!consistent(e.start, start) || !consistent(e.last, start) ||
            !consistent(start, end) || !consistent(e.start, end)) return retire(e, "clock-discontinuity")
        if (queryStart != e.start.wallMs || queryEnd < e.end || queryEnd <= queryStart || queryEnd > start.wallMs)
            return retire(e, "invalid-query-window")
        if (edges == null) return retire(e, "poll-evidence-unverified")
        if (end.wallMs - e.start.wallMs > maxWindowMs || edges.size > maxEdges)
            return retire(e, "replay-window-exceeded")
        if (edges.any { it.at < queryStart || it.at >= queryEnd })
            return retire(e, "query-event-out-of-range")
        if (edges.any { it.kind == UsageKind.RESET }) return retire(e, "device-restart")

        val out = if (edges.groupBy { it.at }.values.any { group -> group.distinct().size > 1 }) {
            // Different edges at the same timestamp do not have a proven order.
            listOf(gap("ambiguous-event-order"))
        } else {
            val mapper = AndroidProvenanceMapper(ownPackage)
            mapper.beginEra(e.id, owner, e.start.afterMs, e.start.wallMs)
            val observations = mapper.mapPoll(AndroidPollContext(
                owner, queryStart, queryEnd, start.afterMs, end.afterMs,
                start.wallMs, end.wallMs, hasPermission, interactive, locked,
            ), edges)
            if (mapper.activeClockId == null) return retire(e, mapper.lastInvalidation?.wireName ?: "poll-evidence-unverified")
            // Do not retain diagnostic projected endpoints even in this preview.
            observations.map {
                if (it.evidenceQuality == ProvenanceQuality.WALL_ONLY) {
                    it.copy(clockId = null, monoStartMs = null, monoEndMs = null,
                        samplingUncertaintyMs = 0, extraRoundingMs = 0)
                } else it
            }
        }
        e.last = end
        e.end = queryEnd
        e.interactive = interactive
        e.locked = locked
        val revision = ++e.revision
        return ProvenanceRevision(e.id, revision, queryStart, queryEnd, revision > 1, out.toList(), false)
    }

    /** Only the verified poll-end sample; no transition time or duration. */
    fun sampleDeviceState(owner: String, sample: ClockSample):
        ActivityProvenanceObservation? {
        val e = era ?: return null
        if (owner != e.owner || e.revision == 0L || sample != e.last) return null
        return ActivityProvenanceObservation(
            kind = if (e.interactive && !e.locked) ProvenanceKind.DEVICE_STATE_INTERACTIVE else ProvenanceKind.UNKNOWN_GAP,
            evidenceQuality = ProvenanceQuality.MONOTONIC_BRACKETED,
            clockId = e.id,
            monoStartMs = sample.beforeMs,
            monoEndMs = sample.afterMs + if (sample.elapsedAfterNanos % 1_000_000L == 0L) 0 else 1,
            captureLatencyMs = 0, samplingUncertaintyMs = 0, extraRoundingMs = 1,
            reason = if (e.interactive && !e.locked) "screen-interactive" else "live-state-blocked",
        )
    }
}
