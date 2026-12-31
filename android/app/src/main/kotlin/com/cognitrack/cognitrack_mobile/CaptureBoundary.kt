package com.cognitrack.cognitrack_mobile

/** A process-local authenticated capture grant. Never restored after reboot. */
object CaptureBoundary {
    class Grant(val ownerKey: String, val token: String, val sinceMs: Long) {
        // Regranting permission during the same account session starts fresh.
        val bufferKey = "${ownerKey}_${java.util.UUID.randomUUID()}"
        @Volatile var nextQueryMs = sinceMs
        @Volatile var suspended = false
    }
    @Volatile private var active: Grant? = null
    fun current(): Grant? = active
    fun current(token: String?): Grant? = active?.takeIf { it.token == token }
    fun isCurrent(grant: Grant): Boolean = active === grant

    @Synchronized fun begin(ownerKey: String, token: String, sinceMs: Long): Grant {
        require(ownerKey.matches(Regex("[0-9a-f]{64}")))
        require(token.matches(Regex("[0-9a-f-]{36}")))
        val existing = active
        if (existing?.token == token && existing.ownerKey == ownerKey) {
            if (existing.suspended) {
                existing.nextQueryMs = maxOf(existing.nextQueryMs, System.currentTimeMillis())
                existing.suspended = false
            }
            return existing
        }
        return Grant(ownerKey, token, maxOf(sinceMs, System.currentTimeMillis())).also { active = it }
    }

    /** Preserve outstanding rows following a service start failure. A real
     * account change or permission revocation still ends the grant. */
    @Synchronized fun suspendAfterStartFailure(grant: Grant): Boolean {
        if (active !== grant) return false
        grant.suspended = true
        return true
    }

    @Synchronized fun end(token: String?): Boolean {
        if (token == null || active?.token != token) return false
        active = null
        return true
    }
}
