package com.cognitrack.cognitrack_mobile

import com.cognitrack.cognitrack_mobile.LiveTransitionWindow.Signal
import org.json.JSONObject

fun main() {
    val token = "b".repeat(36)
    val grant = CaptureBoundary.begin("a".repeat(64), token, 0)
    var now = 5_000_000_001L
    val window = LiveTransitionWindow(grant) { now }
    check(window.read(grant) == null)
    window.record(Signal.SCREEN_OFF)
    now = 7_000_000_000L
    window.record(Signal.SCREEN_ON)
    now++
    window.record(Signal.USER_PRESENT)
    now = 30_000_000_001L
    window.record(Signal.APP_SWITCH)
    val page = window.read(grant)!!
    check(page == window.read(grant))
    val json = JSONObject(page)
    val expected = JSONObject(java.io.File("test/fixtures/live-transitions-v1.json").readText()).getJSONObject("android")
    expected.put("streamId", page["streamId"])
    for (i in 0..3) expected.getJSONArray("events").getJSONObject(i).put("sequence", i + 1)
    check(expected.similar(JSONObject(json.toString())))
    check(!json.toString().contains(grant.ownerKey) && !json.toString().contains(token))
    window.finishPoll(window.generation, true, 300)
    val entries = JSONObject(window.read(grant)!!).getJSONArray("events")
    check(entries.length() == 256 && entries.getJSONObject(0).getLong("sequence") == 49L)
    now += 300_000_000_001L
    check(window.read(grant) == null)
    window.record(Signal.USER_PRESENT)
    now--
    check(window.read(grant) == null)
    window.record(Signal.SCREEN_ON)
    check(window.read(grant)!!["streamId"] != page["streamId"])
    val generation = window.generation
    window.clear()
    window.record(Signal.USER_PRESENT)
    val fresh = window.read(grant)
    window.finishPoll(generation, true, 4)
    window.finishPoll(generation, false, 0)
    check(fresh != null && window.read(grant) == fresh)
    window.finishPoll(window.generation, false, 0)
    check(window.read(grant) == null)
    window.record(Signal.SCREEN_ON)
    grant.suspended = true
    check(window.read(grant) == null)
    grant.suspended = false
    window.record(Signal.SCREEN_OFF)
    CaptureBoundary.end(token)
    val next = CaptureBoundary.begin(grant.ownerKey, token, 0)
    window.record(Signal.SCREEN_ON)
    check(window.read(next) == null && window.read(grant) == null)
    CaptureBoundary.end(token)
    println("Live transition smoke passed")
}
