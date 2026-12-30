package io.github.ccch1mneyyy.dsh_app.phone.background

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Production capture policy only; no Android frame, transport, or snapshot behavior is simulated. */
class BackgroundFrameReadinessTest {
    @Test fun aNonblackFirstFrameIsReadyWithoutAnExtraFrame() {
        assertEquals(BackgroundFrameReadiness.Next.READY,
            BackgroundFrameReadiness.next(black = false, attempt = 0, remainingMs = 2_400))
    }

    @Test fun anInitialBlackFrameMayWaitOnceWithinTheExistingDeadline() {
        assertEquals(BackgroundFrameReadiness.Next.RETRY,
            BackgroundFrameReadiness.next(black = true, attempt = 0, remainingMs = 2_400))
        assertEquals(200L, BackgroundFrameReadiness.retryWaitMs(2_400))
    }

    @Test fun aRenderedSecondFrameCanBeUsed() {
        assertEquals(BackgroundFrameReadiness.Next.READY,
            BackgroundFrameReadiness.next(black = false, attempt = 1, remainingMs = 2_000))
    }

    @Test fun aSecondBlackFrameIsNotReadyRatherThanProofOfSecurity() {
        assertEquals(BackgroundFrameReadiness.Next.NOT_READY,
            BackgroundFrameReadiness.next(black = true, attempt = 1, remainingMs = 2_000))
    }

    @Test fun noRetryCanStartAfterTheOriginalDeadline() {
        for (remaining in listOf(0L, -1L)) {
            assertEquals(BackgroundFrameReadiness.Next.NOT_READY,
                BackgroundFrameReadiness.next(black = true, attempt = 0, remainingMs = remaining))
            assertEquals(0L, BackgroundFrameReadiness.retryWaitMs(remaining))
        }
    }

    @Test fun aShortRemainingBudgetIsNotExtendedToTwoHundredMilliseconds() {
        assertEquals(1L, BackgroundFrameReadiness.retryWaitMs(1))
        assertEquals(75L, BackgroundFrameReadiness.retryWaitMs(75))
        assertEquals(200L, BackgroundFrameReadiness.retryWaitMs(200))
        assertEquals(2_500L, BackgroundFrameReadiness.CAPTURE_TIMEOUT_MS)
    }

    @Test fun aLaunchReadIsReadyOnlyForTheRequestedAppWithAUsableTree() {
        assertTrue(BackgroundLaunchReadiness.ready(
            ok = true, shownPackage = "example.app", requestedPackage = "example.app",
            count = 3, secure = false, frameNotReady = false))
        assertTrue(BackgroundLaunchReadiness.ready(
            ok = true, shownPackage = "example.app", requestedPackage = "example.app",
            count = 0, secure = true, frameNotReady = false))
        assertFalse(BackgroundLaunchReadiness.ready(
            ok = true, shownPackage = "example.launcher", requestedPackage = "example.app",
            count = 10, secure = false, frameNotReady = false))
        assertFalse(BackgroundLaunchReadiness.ready(
            ok = true, shownPackage = "example.app", requestedPackage = "example.app",
            count = 10, secure = false, frameNotReady = true))
        assertFalse(BackgroundLaunchReadiness.ready(
            ok = false, shownPackage = "example.app", requestedPackage = "example.app",
            count = 10, secure = false, frameNotReady = false))
    }

    @Test fun aLaunchRetriesOnlyWithinItsBoundedBudget() {
        assertTrue(BackgroundLaunchReadiness.shouldRetry(ok = true, ready = false, elapsedMs = 0))
        assertTrue(BackgroundLaunchReadiness.shouldRetry(ok = true, ready = false, elapsedMs = 799))
        assertFalse(BackgroundLaunchReadiness.shouldRetry(ok = true, ready = false, elapsedMs = 800))
        assertFalse(BackgroundLaunchReadiness.shouldRetry(ok = true, ready = true, elapsedMs = 0))
        assertFalse(BackgroundLaunchReadiness.shouldRetry(ok = false, ready = false, elapsedMs = 0))
        assertEquals(300L, BackgroundLaunchReadiness.FIRST_WAIT_MS)
        assertEquals(80L, BackgroundLaunchReadiness.RETRY_WAIT_MS)
    }
}
