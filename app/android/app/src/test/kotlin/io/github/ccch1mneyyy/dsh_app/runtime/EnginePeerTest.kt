package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EnginePeerTest {
    @Test fun appUidAndKernelRootAreAdmitted() {
        assertTrue(isEnginePeer(10613, 10613))
        assertTrue(isEnginePeer(0, 10613))
    }

    @Test fun otherUidsAndUnknownAreRefused() {
        assertFalse(isEnginePeer(10614, 10613))
        assertFalse(isEnginePeer(2000, 10613))
        assertFalse(isEnginePeer(-1, 10613))
    }
}
