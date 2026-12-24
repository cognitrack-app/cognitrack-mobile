package com.cognitrack.cognitrack_mobile

import com.cognitrack.cognitrack_mobile.UsageKind.*

private const val appA = "com.android.chrome"
private const val appB = "com.instagram.android"
private const val self = "com.cognitrack.cognitrack_mobile"
private fun edge(at: Long, kind: UsageKind, pkg: String? = null, activity: String? = null) =
    UsageEdge(at, kind, pkg, activity)

fun main() {
    val mapper = AndroidProvenanceMapper(ownPackage = self, maxOffsetDriftMs = 2_000L, publishLagMs = 2_000L)
    val baseWall = 1_735_000_000_000L
    val baseElapsed = 50_000L
    mapper.beginEra(clockId = "boot-A", ownerToken = "tok-1", startedElapsedMs = baseElapsed, startedWallMs = baseWall)

    // Historic pre-era event window is rejected as WALL_ONLY.
    val preEra = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-1",
            queryStartWallMs = baseWall - 1_000L,
            queryEndWallMs = baseWall + 5_000L,
            pollStartElapsedMs = baseElapsed + 7_000L,
            pollEndElapsedMs = baseElapsed + 7_020L,
            pollStartWallMs = baseWall + 7_000L,
            pollEndWallMs = baseWall + 7_020L,
            hasPermission = true,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        emptyList(),
    )
    check(preEra.single().evidenceQuality == ProvenanceQuality.WALL_ONLY)
    check(preEra.single().clockId == null)

    // Multi-window foreground apps stay active while at least one non-excluded app remains resumed;
    // excluded launcher closes activity with unknown gap; screen off -> on emits confirmed-inactive.
    val mapped = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-1",
            queryStartWallMs = baseWall,
            queryEndWallMs = baseWall + 20_000L,
            pollStartElapsedMs = baseElapsed + 22_000L,
            pollEndElapsedMs = baseElapsed + 22_025L,
            pollStartWallMs = baseWall + 22_000L,
            pollEndWallMs = baseWall + 22_025L,
            hasPermission = true,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        listOf(
            edge(baseWall + 1_000L, RESUME, appA, "main"),
            edge(baseWall + 3_000L, RESUME, appB, "feed"),
            edge(baseWall + 4_000L, PAUSE, appA, "main"),
            edge(baseWall + 6_000L, PAUSE, appB, "feed"),
            edge(baseWall + 7_000L, RESUME, "com.android.launcher3"),
            edge(baseWall + 10_000L, SCREEN_OFF),
            edge(baseWall + 16_000L, SCREEN_ON),
        ),
    )
    val active = mapped.filter { it.kind == ProvenanceKind.FOREGROUND_ACTIVE }
    val inactive = mapped.filter { it.kind == ProvenanceKind.CONFIRMED_INACTIVE }
    check(active.size == 1 && active[0].monoStartMs == baseElapsed + 1_000L && active[0].monoEndMs == baseElapsed + 6_000L) {
        "Unexpected active spans: $mapped"
    }
    check(active[0].evidenceQuality == ProvenanceQuality.WALL_ONLY)
    check(active[0].captureLatencyMs == 25L && active[0].samplingUncertaintyMs == 2_000L && active[0].extraRoundingMs == 2_000L)
    check(inactive.size == 1 && inactive[0].monoStartMs == baseElapsed + 10_000L && inactive[0].monoEndMs == baseElapsed + 16_000L)
    check(mapped.any { it.reason == "excluded-package" })
    // Verify no package name, activity name, or owner token leaks into wire maps.
    for (obs in mapped) {
        val wire = obs.toWireMap()
        check(!wire.containsKey("packageName") && !wire.containsKey("activity") && !wire.containsKey("ownerToken"))
    }

    // Wall-clock jump invalidates era and rejects mapping.
    val jumped = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-1",
            queryStartWallMs = baseWall + 20_000L,
            queryEndWallMs = baseWall + 30_000L,
            pollStartElapsedMs = baseElapsed + 32_000L,
            pollEndElapsedMs = baseElapsed + 32_010L,
            pollStartWallMs = baseWall + 40_000L,
            pollEndWallMs = baseWall + 40_010L,
            hasPermission = true,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        emptyList(),
    )
    check(jumped.single().reason == "wall-clock-jump")
    check(mapper.activeClockId == null)
    check(mapper.lastInvalidation == AndroidEraInvalidation.CLOCK_DISCONTINUITY)

    // Reboot/reset edge invalidates era.
    mapper.beginEra("boot-B", "tok-1", baseElapsed + 40_000L, baseWall + 50_000L)
    val reboot = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-1",
            queryStartWallMs = baseWall + 50_000L,
            queryEndWallMs = baseWall + 60_000L,
            pollStartElapsedMs = baseElapsed + 52_000L,
            pollEndElapsedMs = baseElapsed + 52_010L,
            pollStartWallMs = baseWall + 62_000L,
            pollEndWallMs = baseWall + 62_010L,
            hasPermission = true,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        listOf(edge(baseWall + 55_000L, RESET)),
    )
    check(reboot.single().reason == "device-restart")
    check(mapper.activeClockId == null)

    // Account change invalidates era immediately.
    mapper.beginEra("boot-C", "tok-1", baseElapsed + 70_000L, baseWall + 80_000L)
    val acct = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-2",
            queryStartWallMs = baseWall + 80_000L,
            queryEndWallMs = baseWall + 90_000L,
            pollStartElapsedMs = baseElapsed + 82_000L,
            pollEndElapsedMs = baseElapsed + 82_010L,
            pollStartWallMs = baseWall + 92_000L,
            pollEndWallMs = baseWall + 92_010L,
            hasPermission = true,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        emptyList(),
    )
    check(acct.single().reason == "account-changed")
    check(mapper.activeClockId == null)

    // Permission loss invalidates era immediately.
    mapper.beginEra("boot-D", "tok-2", baseElapsed + 100_000L, baseWall + 110_000L)
    val perm = mapper.mapPoll(
        AndroidPollContext(
            ownerToken = "tok-2",
            queryStartWallMs = baseWall + 110_000L,
            queryEndWallMs = baseWall + 120_000L,
            pollStartElapsedMs = baseElapsed + 112_000L,
            pollEndElapsedMs = baseElapsed + 112_010L,
            pollStartWallMs = baseWall + 122_000L,
            pollEndWallMs = baseWall + 122_010L,
            hasPermission = false,
            isInteractive = true,
            isKeyguardLocked = false,
        ),
        emptyList(),
    )
    check(perm.single().reason == "permission-lost" && perm.single().kind == ProvenanceKind.UNAVAILABLE)
    check(mapper.activeClockId == null)

    println("PASS: Android monotonic provenance, multi-window, late/pre-era rejection, wall jump, reboot, account change, and permission loss")
    // Query coverage is not poll coverage. Discontinuities cannot continue old state.
    fun context(start: Long, end: Long, interactive: Boolean = true, locked: Boolean = false) =
        AndroidPollContext("tok", baseWall + start, baseWall + end,
            baseElapsed + end + 2_000, baseElapsed + end + 2_010,
            baseWall + end + 2_000, baseWall + end + 2_010, true, interactive, locked)
    fun fresh() = AndroidProvenanceMapper(self).also {
        it.beginEra("era", "tok", baseElapsed, baseWall)
    }
    fun resumed(at: Long) = edge(baseWall + at, RESUME, appA, "main")
    val missing = fresh()
    val first = missing.mapPoll(context(0, 10_000), listOf(resumed(1_000)))
    check(first.single().evidenceQuality == ProvenanceQuality.WALL_ONLY) {
        "Unverified wall-clock mapping must not qualify as monotonic"
    }
    check(first.single().toWireMap()["monoStartMs"] == null)
    val skipped = missing.mapPoll(context(100_000, 110_000), emptyList())
    check(skipped.none { it.kind == ProvenanceKind.FOREGROUND_ACTIVE })
    check(skipped.any { it.reason == "query-gap" })

    val delayed = fresh()
    delayed.mapPoll(context(0, 10_000), listOf(resumed(1_000)))
    val late = delayed.mapPoll(context(10_000, 20_000),
        listOf(edge(baseWall + 9_000, PAUSE, appA, "main")))
    check(late.none { it.kind == ProvenanceKind.FOREGROUND_ACTIVE })
    check(late.any { it.reason == "late-event-rejected" })
    check(delayed.activeClockId == null) // requires full reconstruction, not silent continuation

    val overlap = fresh()
    val original = context(0, 10_000)
    val originalEdges = listOf(resumed(1_000))
    overlap.mapPoll(original, originalEdges)
    check(overlap.mapPoll(original, originalEdges).isEmpty()) // exact repeat is idempotent
    val correction = overlap.mapPoll(context(5_000, 20_000),
        listOf(edge(baseWall + 7_000, PAUSE, appA, "main"), resumed(8_000)))
    check(correction.none { it.kind == ProvenanceKind.FOREGROUND_ACTIVE })
    check(correction.any { it.reason == "query-overlap-replay-required" })
    check(overlap.activeClockId == null)

    val lostUnlock = fresh()
    lostUnlock.mapPoll(context(0, 10_000, false, true), listOf(edge(baseWall + 1_000, LOCK)))
    val mismatch = lostUnlock.mapPoll(context(10_000, 20_000), emptyList())
    check(mismatch.any { it.reason == "state-mismatch-at-poll-end" })
    val recovered = lostUnlock.mapPoll(context(20_000, 30_000), listOf(resumed(21_000)))
    check(recovered.any { it.kind == ProvenanceKind.FOREGROUND_ACTIVE }) // tentative only
    println("PASS: missing/late/overlapping query, replay, unverified timing and lock recovery")
}
