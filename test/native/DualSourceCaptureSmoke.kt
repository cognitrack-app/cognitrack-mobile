package com.cognitrack.cognitrack_mobile

fun main() {
    val base = 1_700_000_000_000L
    fun sample(ms: Long) = ClockSample(base + ms, ms * 1_000_000L, ms * 1_000_000L)
    fun edge(ms: Long, kind: UsageKind) = UsageEdge(base + ms, kind, "private.app", "PrivateActivity")
    fun fresh() = AndroidDualSourceCaptureEngine("self").apply { beginEra("era", "owner", sample(0), 1) }
    fun poll(engine: AndroidDualSourceCaptureEngine, ms: Long, edges: List<UsageEdge>?,
             owner: String = "owner", boot: Int? = 1, queryStart: Long = base,
             interactive: Boolean = true, permission: Boolean = true) =
        engine.poll(owner, sample(ms), sample(ms + 1), boot, queryStart, base + ms,
            edges, permission, interactive, false)

    val engine = fresh()
    val resume = edge(100, UsageKind.RESUME)
    val first = checkNotNull(poll(engine, 1000, listOf(resume)))
    check(first.observations.any { it.kind == ProvenanceKind.FOREGROUND_ACTIVE })
    check(first.observations.all { it.evidenceQuality == ProvenanceQuality.WALL_ONLY && it.monoStartMs == null })
    check(!first.replacesPrevious)
    val empty = checkNotNull(poll(engine, 2000, emptyList()))
    check(empty.replacesPrevious && empty.revision == 2L && empty.observations.isEmpty())
    check(poll(engine, 3000, emptyList(), owner = "stale") == null)
    val pair = listOf(resume, edge(100, UsageKind.PAUSE))
    val replay = checkNotNull(poll(engine, 3000, pair))
    val direct = checkNotNull(poll(fresh(), 3000, pair.reversed()))
    check(replay.observations == direct.observations)
    check(replay.observations.single().reason == "ambiguous-event-order")
    val gap = checkNotNull(poll(engine, 4000, emptyList(), queryStart = base + 3000))
    check(gap.invalidated && gap.replacesPrevious && engine.queryStartWallMs == null)

    // A late edge in the already queried window replaces prior history;
    // replay must match a fresh query even when the end does not advance.
    val delayed = fresh()
    checkNotNull(poll(delayed, 1000, listOf(resume)))
    val correctedEdges = listOf(resume, edge(500, UsageKind.PAUSE))
    val corrected = checkNotNull(delayed.poll("owner", sample(1010), sample(1011),
        1, base, base + 1000, correctedEdges, true, true, false))
    val freshCorrected = checkNotNull(fresh().poll("owner", sample(1010), sample(1011),
        1, base, base + 1000, correctedEdges, true, true, false))
    check(corrected.replacesPrevious && corrected.revision == 2L)
    check(corrected.observations == freshCorrected.observations)
    check(poll(delayed, 2000, emptyList(), owner = "stale", permission = false) == null)
    check(delayed.queryStartWallMs == base)
    val limited = AndroidDualSourceCaptureEngine("self", maxEdges = 1).apply {
        beginEra("limited", "owner", sample(0), 1)
    }
    check(checkNotNull(poll(limited, 1000, correctedEdges)).invalidated)
    check(checkNotNull(delayed.invalidate("owner", AndroidEraInvalidation.WALL_CLOCK_CHANGED)).invalidated)
    check(delayed.queryStartWallMs == null)

    val blocked = fresh()
    val firstBlocked = checkNotNull(poll(blocked, 1000, listOf(edge(100, UsageKind.SCREEN_OFF)), interactive = false))
    check(firstBlocked.observations.all { it.evidenceQuality != ProvenanceQuality.MONOTONIC_BRACKETED })
    val missedWake = checkNotNull(poll(blocked, 2000, listOf(edge(100, UsageKind.SCREEN_OFF))))
    check(missedWake.observations.none { it.kind == ProvenanceKind.CONFIRMED_INACTIVE })
    check(missedWake.observations.single().reason == "state-mismatch-at-poll-end")
    val receipt = checkNotNull(blocked.sampleDeviceState("owner", sample(2001)))
    check(receipt.kind == ProvenanceKind.DEVICE_STATE_INTERACTIVE && receipt.monoStartMs == receipt.monoEndMs)
    check(blocked.sampleDeviceState("stale", sample(2001)) == null)
    check(blocked.sampleDeviceState("owner", sample(2100)) == null)
    check(checkNotNull(poll(blocked, 3000, emptyList(), boot = 2)).invalidated)
    check(checkNotNull(poll(fresh(), 3000, listOf(edge(3100, UsageKind.RESUME)))).invalidated)
    check(checkNotNull(poll(fresh(), 3000, null)).invalidated)
    check(checkNotNull(poll(fresh(), 3000, emptyList(), permission = false)).invalidated)
    check(checkNotNull(poll(fresh(), 301_000, emptyList())).invalidated)
    val revision = checkNotNull(poll(fresh(), 1000, listOf(resume)))
    check(!revision.observations.toString().contains("private.app"))
    val jumped = fresh()
    check(checkNotNull(jumped.poll("owner", sample(1000), ClockSample(base + 10_000, 1_001_000_000, 1_001_000_000),
        1, base, base + 1000, emptyList(), true, true, false)).invalidated)
    val fixture = org.json.JSONObject(java.io.File("test/fixtures/evidence-contract-v1.json").readText())
    val cases = fixture.getJSONArray("androidCases")
    for (i in 0 until cases.length()) {
        val case = cases.getJSONObject(i)
        val input = case.getJSONObject("input")
        val mode = input.getString("fgsMode")
        // The native service cannot select the obsolete dataSync mode and
        // all supported Android API levels have elapsedRealtimeNanos.
        if (mode == "data-sync" || !input.getBoolean("hasElapsedRealtimeNanos")) continue
        val actual = androidCapabilityReport(false, input.getBoolean("hasUsagePermission"),
            mode == "special-use", input.optBoolean("captureRunning"), input.optBoolean("monotonicPreviewRunning"))
        check(org.json.JSONObject(actual).similar(case.getJSONObject("expected"))) { case.getString("name") }
    }
    check(androidCapabilityReport(true, true, true, true, true)["measurementTier"] == "unavailable")
    check(androidCapabilityReport(false, true, false, true, true)["measurementTier"] == "unavailable")
    println("DualSourceCaptureSmoke: PASS")
}
