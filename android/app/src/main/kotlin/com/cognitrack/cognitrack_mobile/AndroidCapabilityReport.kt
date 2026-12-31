package com.cognitrack.cognitrack_mobile

/** Native runtime capability record. Positive timeline flags remain gated. */
internal fun androidCapabilityReport(
    demo: Boolean, permission: Boolean, enabled: Boolean, running: Boolean, preview: Boolean,
): Map<String, Any> {
    val available = !demo && permission && enabled
    val active = available && running
    val dual = active && preview
    val reasons = when {
        demo -> listOf("demo-capture-disabled")
        !permission -> listOf("usage-permission-missing")
        !enabled -> listOf("fgs-capture-disabled-no-backfill")
        else -> listOf(
            if (active) "android-capture-timing-unverified" else "fgs-not-running",
            "fgs-special-use-play-review-required",
        )
    }
    return mapOf(
        "platform" to "android",
        "captureMode" to when {
            dual -> "dual-source-monotonic"
            active -> "legacy-wall-polling"
            else -> "unavailable"
        },
        "backgroundExecution" to if (active) "fgs-special-use" else "none",
        "clockSource" to when {
            dual -> "elapsed-realtime-nanos"
            active -> "wall-clock-only"
            else -> "none"
        },
        "measurementTier" to if (active) "estimated" else "unavailable",
        "supportsLiveTransitions" to false,
        "supportsIntervalTimeline" to false,
        "supportsOverlapBounds" to false,
        "requiresEntitlementReview" to false,
        "playPolicyReviewRequired" to available,
        "reasons" to reasons,
    )
}
