package com.cognitrack.cognitrack_mobile

import kotlin.math.abs

/**
 * Android monotonic capture provenance (Phase 5B.2C).
 *
 * UsageEvents.Event.getTimeStamp() returns wall-clock UTC epoch millis, NOT
 * SystemClock.elapsedRealtime(). This pure-Kotlin mapper binds UsageEvents to a
 * provisional local elapsedRealtime projection when endpoint samples agree.
 * Endpoint agreement and configured lag thresholds do NOT establish a verified
 * error bound or continuous event delivery. All such candidates remain WALL_ONLY
 * on the wire until a separately verified native source is implemented.
 *
 * Zero Android SDK imports so JVM smoke tests exercise the compiled class.
 * Zero package names, activity names, or account UIDs leave this mapper.
 */
enum class AndroidClockSource {
    ELAPSED_REALTIME,
    WALL_CLOCK_ONLY,
}

enum class ProvenanceKind(val wireName: String) {
    FOREGROUND_ACTIVE("foreground-active"),
    DEVICE_STATE_INTERACTIVE("device-state-interactive"),
    CONFIRMED_INACTIVE("confirmed-inactive"),
    UNAVAILABLE("unavailable"),
    UNKNOWN_GAP("unknown-gap"),
}

enum class ProvenanceQuality(val wireName: String) {
    MONOTONIC_MAPPED("monotonic-mapped"),
    MONOTONIC_BRACKETED("monotonic-bracketed"),
    WALL_ONLY("wall-only"),
    NONE("none"),
}

enum class AndroidEraInvalidation(val wireName: String) {
    DEVICE_RESTART("device-restart"),
    CLOCK_DISCONTINUITY("clock-discontinuity"),
    SESSION_ENDED("session-ended"),
    CALIBRATION_INVALID("calibration-invalid"),
    ACCOUNT_CHANGED("account-changed"),
    PERMISSION_LOST("permission-lost"),
    SERVICE_INTERRUPTED("service-interrupted"),
    SERVICE_TIMEOUT("service-timeout"),
    TIMEZONE_CHANGED("timezone-changed"),
    WALL_CLOCK_CHANGED("wall-clock-changed"),
}

data class ActivityProvenanceObservation(
    val source: String = "android",
    val kind: ProvenanceKind,
    val evidenceQuality: ProvenanceQuality,
    val clockId: String?,
    val monoStartMs: Long?,
    val monoEndMs: Long?,
    val captureLatencyMs: Long,
    val samplingUncertaintyMs: Long,
    val extraRoundingMs: Long,
    val reason: String? = null,
) {
    fun toWireMap(): Map<String, Any?> = mapOf(
        "source" to source,
        "kind" to kind.wireName,
        "evidenceQuality" to evidenceQuality.wireName,
        "clockId" to if (evidenceQuality == ProvenanceQuality.WALL_ONLY) null else clockId,
        "monoStartMs" to if (evidenceQuality == ProvenanceQuality.WALL_ONLY) null else monoStartMs,
        "monoEndMs" to if (evidenceQuality == ProvenanceQuality.WALL_ONLY) null else monoEndMs,
        "captureLatencyMs" to captureLatencyMs,
        "samplingUncertaintyMs" to if (evidenceQuality == ProvenanceQuality.WALL_ONLY) 0L else samplingUncertaintyMs,
        "extraRoundingMs" to if (evidenceQuality == ProvenanceQuality.WALL_ONLY) 0L else extraRoundingMs,
        "reason" to reason,
    )
}

data class AndroidPollContext(
    val ownerToken: String,
    val queryStartWallMs: Long,
    val queryEndWallMs: Long,
    val pollStartElapsedMs: Long,
    val pollEndElapsedMs: Long,
    val pollStartWallMs: Long,
    val pollEndWallMs: Long,
    val hasPermission: Boolean,
    val isInteractive: Boolean,
    val isKeyguardLocked: Boolean,
)

class AndroidProvenanceMapper(
    private val ownPackage: String,
    private val maxOffsetDriftMs: Long = 2_000L,
    private val publishLagMs: Long = 2_000L,
) {
    init {
        require(maxOffsetDriftMs >= 0L)
        require(publishLagMs >= 0L)
    }

    var activeClockId: String? = null
        private set
    var lastInvalidation: AndroidEraInvalidation? = null
        private set

    private var activeOwnerToken: String? = null
    private var eraStartElapsedMs: Long = 0L
    private var eraStartWallMs: Long = 0L
    private var baselineOffsetMs: Long = 0L
    private var lastPollElapsedMs: Long = 0L
    private var lastPollWallMs: Long = 0L
    private var lastQueryEndWallMs: Long? = null
    private var lastContext: AndroidPollContext? = null
    private var lastEdges: List<UsageEdge> = emptyList()

    private val activeActivities = mutableMapOf<String, MutableSet<String>>()
    private var activeSinceElapsedMs: Long? = null
    private var blockedSinceElapsedMs: Long? = null
    private var screenOff = false
    private var keyguardLocked = false

    fun beginEra(
        clockId: String,
        ownerToken: String,
        startedElapsedMs: Long,
        startedWallMs: Long,
    ) {
        require(clockId.matches(Regex("^[A-Za-z0-9_-]{1,128}$")))
        require(ownerToken.isNotEmpty())
        require(startedElapsedMs >= 0L && startedWallMs >= 0L)
        activeClockId = clockId
        activeOwnerToken = ownerToken
        eraStartElapsedMs = startedElapsedMs
        eraStartWallMs = startedWallMs
        baselineOffsetMs = startedWallMs - startedElapsedMs
        lastPollElapsedMs = startedElapsedMs
        lastPollWallMs = startedWallMs
        lastInvalidation = null
        lastQueryEndWallMs = null
        lastContext = null
        lastEdges = emptyList()
        resetState()
    }

    fun invalidate(reason: AndroidEraInvalidation) {
        activeClockId = null
        activeOwnerToken = null
        lastInvalidation = reason
        lastQueryEndWallMs = null
        lastContext = null
        lastEdges = emptyList()
        resetState()
    }

    private fun resetState() {
        activeActivities.clear()
        activeSinceElapsedMs = null
        blockedSinceElapsedMs = null
        screenOff = false
        keyguardLocked = false
    }

    private fun gap(
        kind: ProvenanceKind,
        quality: ProvenanceQuality,
        reason: String,
        clockId: String? = null,
        monoStartMs: Long? = null,
        monoEndMs: Long? = null,
        captureLatencyMs: Long = 0L,
    ) = ActivityProvenanceObservation(
        kind = kind,
        evidenceQuality = quality,
        clockId = clockId,
        monoStartMs = monoStartMs,
        monoEndMs = monoEndMs,
        captureLatencyMs = captureLatencyMs,
        samplingUncertaintyMs = 0L,
        extraRoundingMs = 0L,
        reason = reason,
    )

    private fun mapped(
        kind: ProvenanceKind,
        clockId: String,
        startElapsed: Long,
        endElapsed: Long,
        captureLatencyMs: Long,
    ) = ActivityProvenanceObservation(
        kind = kind,
        evidenceQuality = ProvenanceQuality.WALL_ONLY,
        clockId = clockId,
        monoStartMs = startElapsed,
        monoEndMs = endElapsed,
        captureLatencyMs = captureLatencyMs,
        samplingUncertaintyMs = publishLagMs,
        extraRoundingMs = maxOffsetDriftMs,
        reason = "wall-mapping-unverified",
    )

    private fun mapWallToElapsed(wallMs: Long): Long? {
        val elapsed = wallMs - baselineOffsetMs
        return if (elapsed >= eraStartElapsedMs) elapsed else null
    }

    private fun isBlocked() = screenOff || keyguardLocked

    fun mapPoll(
        ctx: AndroidPollContext,
        edges: List<UsageEdge>,
    ): List<ActivityProvenanceObservation> {
        if (!ctx.hasPermission) {
            invalidate(AndroidEraInvalidation.PERMISSION_LOST)
            return listOf(gap(ProvenanceKind.UNAVAILABLE, ProvenanceQuality.NONE, "permission-lost"))
        }
        val clockId = activeClockId
        if (clockId == null || activeOwnerToken == null) {
            return listOf(
                gap(
                    ProvenanceKind.UNAVAILABLE,
                    ProvenanceQuality.NONE,
                    lastInvalidation?.wireName ?: "era-inactive",
                ),
            )
        }
        if (ctx.ownerToken != activeOwnerToken) {
            invalidate(AndroidEraInvalidation.ACCOUNT_CHANGED)
            return listOf(gap(ProvenanceKind.UNAVAILABLE, ProvenanceQuality.NONE, "account-changed"))
        }
        // An identical caller retry is not a second capture. Any changed data
        // in an already processed query requires a complete replay by a new era.
        val sorted = edges.sortedBy { it.at }
        if (ctx == lastContext && sorted == lastEdges) return emptyList()
        if (
            ctx.pollStartElapsedMs < lastPollElapsedMs ||
            ctx.pollEndElapsedMs < ctx.pollStartElapsedMs ||
            ctx.pollStartWallMs < lastPollWallMs ||
            ctx.pollEndWallMs < ctx.pollStartWallMs
        ) {
            invalidate(AndroidEraInvalidation.CLOCK_DISCONTINUITY)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "clock-discontinuity"))
        }
        val offsetStart = ctx.pollStartWallMs - ctx.pollStartElapsedMs
        val offsetEnd = ctx.pollEndWallMs - ctx.pollEndElapsedMs
        if (
            abs(offsetStart - baselineOffsetMs) > maxOffsetDriftMs ||
            abs(offsetEnd - baselineOffsetMs) > maxOffsetDriftMs ||
            abs(offsetEnd - offsetStart) > maxOffsetDriftMs
        ) {
            invalidate(AndroidEraInvalidation.CLOCK_DISCONTINUITY)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "wall-clock-jump"))
        }
        if (ctx.queryStartWallMs < eraStartWallMs) {
            if (lastQueryEndWallMs != null) invalidate(AndroidEraInvalidation.CALIBRATION_INVALID)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.WALL_ONLY, "pre-era-wall-only"))
        }
        if (ctx.queryEndWallMs <= ctx.queryStartWallMs || ctx.queryEndWallMs > ctx.pollStartWallMs) {
            invalidate(AndroidEraInvalidation.CALIBRATION_INVALID)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "invalid-query-window", clockId))
        }

        val pollLatencyMs = ctx.pollEndElapsedMs - ctx.pollStartElapsedMs
        lastPollElapsedMs = ctx.pollEndElapsedMs
        lastPollWallMs = ctx.pollEndWallMs

        val out = mutableListOf<ActivityProvenanceObservation>()
        val priorEnd = lastQueryEndWallMs
        if (priorEnd != null && ctx.queryStartWallMs < priorEnd) {
            invalidate(AndroidEraInvalidation.CALIBRATION_INVALID)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "query-overlap-replay-required", clockId))
        }
        if (priorEnd != null && ctx.queryStartWallMs > priorEnd) {
            resetState()
            out.add(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "query-gap", clockId))
        }

        // Do not continue stale state past an unexpected late event. It may
        // change already processed history; no revised qualified output exists.
        if (sorted.any { it.at < ctx.queryStartWallMs }) {
            invalidate(AndroidEraInvalidation.CALIBRATION_INVALID)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "late-event-rejected", clockId))
        }
        if (sorted.any { it.at >= ctx.queryEndWallMs }) {
            invalidate(AndroidEraInvalidation.CALIBRATION_INVALID)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "query-event-out-of-range", clockId))
        }
        lastQueryEndWallMs = ctx.queryEndWallMs
        lastContext = ctx
        lastEdges = sorted.toList()

        // Reject any reboot/reset edge anywhere in the active query window.
        if (sorted.any { it.kind == UsageKind.RESET && it.at >= ctx.queryStartWallMs && it.at < ctx.queryEndWallMs }) {
            invalidate(AndroidEraInvalidation.DEVICE_RESTART)
            return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "device-restart"))
        }

        for (edge in sorted) {
            val atElapsed = mapWallToElapsed(edge.at) ?: continue
            when (edge.kind) {
                UsageKind.RESET -> {
                    invalidate(AndroidEraInvalidation.DEVICE_RESTART)
                    return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "device-restart"))
                }
                UsageKind.LOCK, UsageKind.SCREEN_OFF -> {
                    val activeStart = activeSinceElapsedMs
                    if (activeStart != null && atElapsed > activeStart) {
                        out.add(mapped(ProvenanceKind.FOREGROUND_ACTIVE, clockId, activeStart, atElapsed, pollLatencyMs))
                    }
                    activeSinceElapsedMs = null
                    activeActivities.clear()
                    if (blockedSinceElapsedMs == null) blockedSinceElapsedMs = atElapsed
                    if (edge.kind == UsageKind.LOCK) keyguardLocked = true else screenOff = true
                }
                UsageKind.UNLOCK, UsageKind.SCREEN_ON -> {
                    if (edge.kind == UsageKind.UNLOCK) keyguardLocked = false else screenOff = false
                    val blockedStart = blockedSinceElapsedMs
                    if (!isBlocked() && blockedStart != null) {
                        if (atElapsed > blockedStart) {
                            out.add(mapped(ProvenanceKind.CONFIRMED_INACTIVE, clockId, blockedStart, atElapsed, pollLatencyMs))
                        }
                        blockedSinceElapsedMs = null
                    }
                }
                UsageKind.RESUME -> {
                    if (isBlocked()) continue
                    val pkg = edge.pkg
                    if (pkg.isNullOrBlank() || ExcludedPackages.isExcluded(pkg, ownPackage)) {
                        // Excluded launchers/self close app activity without asserting inactivity.
                        val activeStart = activeSinceElapsedMs
                        if (activeStart != null && atElapsed > activeStart) {
                            out.add(mapped(ProvenanceKind.FOREGROUND_ACTIVE, clockId, activeStart, atElapsed, pollLatencyMs))
                        }
                        activeSinceElapsedMs = null
                        activeActivities.clear()
                        out.add(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "excluded-package", clockId))
                        continue
                    }
                    val activities = activeActivities.getOrPut(pkg) { mutableSetOf() }
                    activities.add(edge.activity ?: "*")
                    if (activeSinceElapsedMs == null) activeSinceElapsedMs = atElapsed
                }
                UsageKind.PAUSE -> {
                    val pkg = edge.pkg ?: continue
                    val activities = activeActivities[pkg] ?: continue
                    if (edge.activity == null) {
                        activeActivities.remove(pkg)
                    } else {
                        activities.remove(edge.activity)
                        if (activities.isEmpty()) activeActivities.remove(pkg)
                    }
                    if (activeActivities.isEmpty()) {
                        val activeStart = activeSinceElapsedMs
                        if (activeStart != null && atElapsed > activeStart) {
                            out.add(mapped(ProvenanceKind.FOREGROUND_ACTIVE, clockId, activeStart, atElapsed, pollLatencyMs))
                        }
                        activeSinceElapsedMs = null
                    }
                }
            }
        }

        val endElapsed = mapWallToElapsed(ctx.queryEndWallMs)
        val usableAtEnd = ctx.isInteractive && !ctx.isKeyguardLocked
        if (endElapsed != null) {
            if ((activeSinceElapsedMs != null && !usableAtEnd) || (isBlocked() && usableAtEnd)) {
                resetState()
                // No assertions about query time from a later OS state sample.
                return listOf(gap(ProvenanceKind.UNKNOWN_GAP, ProvenanceQuality.NONE, "state-mismatch-at-poll-end", clockId))
            }
            val activeStart = activeSinceElapsedMs
            val blockedStart = blockedSinceElapsedMs
            if (activeStart != null) {
                if (endElapsed > activeStart) {
                    out.add(mapped(ProvenanceKind.FOREGROUND_ACTIVE, clockId, activeStart, endElapsed, pollLatencyMs))
                    activeSinceElapsedMs = endElapsed
                }
            } else if (blockedStart != null) {
                if (endElapsed > blockedStart) {
                    out.add(mapped(ProvenanceKind.CONFIRMED_INACTIVE, clockId, blockedStart, endElapsed, pollLatencyMs))
                    blockedSinceElapsedMs = endElapsed
                }
            }
        }

        return out
    }
}
