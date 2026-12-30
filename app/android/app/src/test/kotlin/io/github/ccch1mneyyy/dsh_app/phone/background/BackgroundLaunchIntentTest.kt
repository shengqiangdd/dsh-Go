package io.github.ccch1mneyyy.dsh_app.phone.background

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Test

class BackgroundLaunchIntentTest {
    @Test fun backgroundTasksStayOutOfMainRecents() {
        assertEquals(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK or
                Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS,
            BackgroundLaunchIntent.FLAGS,
        )
    }
}
