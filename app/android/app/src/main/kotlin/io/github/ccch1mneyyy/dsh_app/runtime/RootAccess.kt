package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import java.io.File

/**
 * The app-side root grant, in the same shape Eta uses: probe `su` once per explicit
 * request, remember the answer, and never turn a stale "granted" into a silent promise.
 *
 * Only [request] (and [confirmRemembered] for a grant the manager revoked) may show the
 * manager's UI. Launch paths read [state] and fall back to the ordinary app identity when
 * the grant is missing, so an automatic start never waits on a fresh authorization.
 */
internal enum class RootPermission(val wire: String) {
    UNKNOWN("unknown"),
    UNAVAILABLE("unavailable"),
    NOT_REQUESTED("notRequested"),
    GRANTED("granted"),
    DENIED("denied"),
    TIMED_OUT("timedOut"),
}

internal data class RootAccessState(
    val permission: RootPermission = RootPermission.UNKNOWN,
    val suPath: String? = null,
    val checking: Boolean = false,
) {
    val granted: Boolean get() = permission == RootPermission.GRANTED
}

internal object RootAccess {
    private const val PREFS = "dsh_root_access"
    private const val K_GRANTED = "lastGranted"
    const val PROBE_TIMEOUT_MS = 60_000L
    const val CONFIRM_TIMEOUT_MS = 4_000L

    /** Managers put `su` in one of these; PATH is checked as well. */
    private val CANDIDATES = listOf(
        "/system/bin/su",
        "/system/xbin/su",
        "/sbin/su",
        "/su/bin/su",
        "/debug_ramdisk/su",
        "/data/adb/ksu/bin/su",
        "/data/adb/magisk/su",
        "/data/adb/ap/bin/su",
    )

    @Volatile private var checking = false
    @Volatile private var last: RootPermission = RootPermission.UNKNOWN

    fun state(context: Context): RootAccessState {
        val su = suPath()
        val stored = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val permission = when {
            su == null -> RootPermission.UNAVAILABLE
            checking -> RootPermission.UNKNOWN
            last != RootPermission.UNKNOWN -> last
            stored.getBoolean(K_GRANTED, false) -> RootPermission.GRANTED
            else -> RootPermission.NOT_REQUESTED
        }
        return RootAccessState(permission, su, checking)
    }

    fun isGranted(context: Context): Boolean = state(context).granted

    fun suPath(): String? = CANDIDATES.firstOrNull { executable(it) }
        ?: System.getenv("PATH").orEmpty()
            .split(File.pathSeparatorChar)
            .filter(String::isNotBlank)
            .map { File(it, "su") }
            .firstOrNull { it.isFile && it.canExecute() }
            ?.absolutePath

    /**
     * Blocks until the manager answers or [PROBE_TIMEOUT_MS] passes. Call from a worker
     * thread: the authorization sheet belongs to the user, not to the launch path.
     */
    fun request(context: Context, timeoutMs: Long = PROBE_TIMEOUT_MS): RootAccessState {
        val su = suPath() ?: return RootAccessState(RootPermission.UNAVAILABLE).also {
            last = it.permission
        }
        synchronized(this) {
            if (checking) return state(context)
            checking = true
        }
        try {
            val result = RootLaunch.run(listOf(su, "-c", "id -u"), timeoutMs)
            val permission = probePermission(result.exitCode, result.stdout, result.timedOut)
            last = permission
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().putBoolean(K_GRANTED, permission == RootPermission.GRANTED).apply()
            return RootAccessState(permission, su)
        } finally {
            checking = false
        }
    }

    /** Forgets a grant the user revoked outside the app; the next request prompts again. */
    fun forget(context: Context) {
        last = RootPermission.UNKNOWN
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(K_GRANTED, false).apply()
    }

    /**
     * Confirms the grant this process has not checked yet (once per process, so later
     * launches only read the remembered answer). A valid grant answers immediately and
     * never shows the manager's sheet; a revoked one falls back instead of failing the
     * whole engine start. [CONFIRM_TIMEOUT_MS] keeps an unanswered prompt off the launch path.
     */
    fun confirmRemembered(context: Context): RootAccessState {
        if (last != RootPermission.UNKNOWN) return state(context)
        if (!context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(K_GRANTED, false)) {
            return state(context)
        }
        return request(context, CONFIRM_TIMEOUT_MS)
    }

    private fun executable(path: String): Boolean =
        File(path).let { it.isFile && it.canExecute() }
}

/** Pure answer mapping so the probe can be tested without spawning `su`. */
internal fun probePermission(exitCode: Int, stdout: String, timedOut: Boolean): RootPermission = when {
    timedOut -> RootPermission.TIMED_OUT
    exitCode == 0 && stdout.trim() == "0" -> RootPermission.GRANTED
    else -> RootPermission.DENIED
}
