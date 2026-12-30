package io.github.ccch1mneyyy.dsh_app.phone.background

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BackgroundReadPolicyTest {
    @Test fun automaticImageStillProbesTextFirst() {
        assertTrue(BackgroundReadPolicy.probeTreeFirst(
            image = false, automaticImage = true, knownPoor = false, ocrOnly = false))
    }

    @Test fun explicitImageSkipsTheTextProbe() {
        assertFalse(BackgroundReadPolicy.probeTreeFirst(
            image = true, automaticImage = true, knownPoor = false, ocrOnly = false))
    }

    @Test fun knownPoorScreenGoesStraightToPixels() {
        assertFalse(BackgroundReadPolicy.probeTreeFirst(
            image = false, automaticImage = true, knownPoor = true, ocrOnly = false))
    }

    @Test fun ocrOnlyReadStillProbesTextFirst() {
        assertTrue(BackgroundReadPolicy.probeTreeFirst(
            image = false, automaticImage = false, knownPoor = false, ocrOnly = true))
    }
}
