package io.github.ccch1mneyyy.dsh_app.phone.background

import android.content.Intent

/**
 * Background launches are independent tasks on a private display. Keep them out of the main
 * Recents list so a display teardown can never leave duplicate task cards behind.
 */
internal object BackgroundLaunchIntent {
    const val FLAGS: Int = Intent.FLAG_ACTIVITY_NEW_TASK or
        Intent.FLAG_ACTIVITY_MULTIPLE_TASK or
        Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
}
