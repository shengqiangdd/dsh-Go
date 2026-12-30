package io.github.ccch1mneyyy.dsh_app.phone.background

/** A black frame is uncertain, never evidence of FLAG_SECURE. Used by the actual capture loop. */
internal object BackgroundFrameReadiness {
    const val CAPTURE_TIMEOUT_MS = 2_500L
    const val RETRY_WAIT_MS = 200L

    enum class Next { READY, RETRY, NOT_READY }

    /** attempt is 0 for the first acquired frame, 1 for the only additional frame. */
    fun next(black: Boolean, attempt: Int, remainingMs: Long): Next = when {
        !black -> Next.READY
        attempt == 0 && remainingMs > 0 -> Next.RETRY
        else -> Next.NOT_READY
    }

    fun retryWaitMs(remainingMs: Long): Long = minOf(RETRY_WAIT_MS, remainingMs.coerceAtLeast(0))
}

/**
 * Maestro/UiAutomator-style bounded settle for a background launch. Instead of always
 * sleeping 300 ms, read the target tree as soon as the first short wait ends and retry
 * only while the launched package is not yet showing a usable tree.
 */
internal object BackgroundLaunchReadiness {
    // The platform needs this minimum after launch for the virtual display's input focus
    // and the new activity to settle; earlier reads can see the previous task and race it.
    const val FIRST_WAIT_MS = 300L
    const val RETRY_WAIT_MS = 80L
    const val MAX_WAIT_MS = 800L

    fun ready(ok: Boolean, shownPackage: String?, requestedPackage: String, count: Int,
              secure: Boolean, frameNotReady: Boolean): Boolean =
        ok && shownPackage == requestedPackage && !frameNotReady && (secure || count > 0)

    fun shouldRetry(ok: Boolean, ready: Boolean, elapsedMs: Long): Boolean =
        ok && !ready && elapsedMs < MAX_WAIT_MS
}
