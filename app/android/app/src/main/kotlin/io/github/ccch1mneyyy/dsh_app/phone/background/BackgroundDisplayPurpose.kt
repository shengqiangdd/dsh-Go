package io.github.ccch1mneyyy.dsh_app.phone.background

/**
 * Background task content must not be reparented onto the main display when its virtual display
 * disappears (app update, process death, display release). Explicit handoff moves the task first;
 * every other removal destroys the hidden task instead of leaving duplicate recent-task views.
 */
internal enum class BackgroundDisplayPurpose {
    TASK, INPUT_PROBE, TARGET_SELF_CHECK;

    fun flags(resolve: (String) -> Int): Int {
        val common = listOf("PUBLIC", "OWN_CONTENT_ONLY", "SUPPORTS_TOUCH", "TRUSTED", "OWN_FOCUS",
            "STEAL_TOP_FOCUS_DISABLED").fold(0) { bits, name -> bits or resolve(name) }
        val destroy = resolve("DESTROY_CONTENT_ON_REMOVAL")
        if (this == TASK) return common or destroy
        val maintenance = common or destroy
        return if (this == INPUT_PROBE) maintenance or resolve("PRESENTATION") else maintenance
    }
}
