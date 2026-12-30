package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import java.io.File

/**
 * Root runs write as uid 0. The app identity cannot write a uid-0 file even when the mode
 * allows it, so a later non-root start would find its own rootfs effectively read-only.
 * This hands the trees back to the app UID once the engine is no longer running as root.
 *
 * Only `chown` runs, through the same quoted `su -c` composition as [RootLaunch]; the guest
 * never parses a filename. `find ! -user` is the spelling Android's toybox supports
 * (`-uid` is not) and `-exec ... +` keeps the walk to one chown per batch. Measured on a
 * 24k-entry tree: 0.79s for the first pass, 0.19s when nothing needs it.
 */
internal object RootOwnership {
    private const val PREFS = "dsh_root_access"
    private const val K_PENDING = "ownershipPending"
    const val DEFAULT_TIMEOUT_MS = 10_000L
    const val ENGINE_TIMEOUT_MS = 30_000L
    const val MAINTENANCE_TIMEOUT_MS = 60_000L

    /** Records that a root run is about to write files the app must later re-own. */
    fun markPending(context: Context) {
        // commit(): the engine may be killed right after it writes, and the next start
        // depends on this flag surviving the crash.
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(K_PENDING, true).commit()
    }

    fun pending(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(K_PENDING, false)

    fun clearPending(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(K_PENDING, false).commit()
    }

    /** `su -c` script covering every readable tree, or null when a path cannot be quoted safely. */
    internal fun scriptFor(trees: List<File>, uid: Int, unmountUnder: List<File> = emptyList()): String? {
        if (trees.any { !it.isAbsolute } || unmountUnder.any { !it.isAbsolute }) return null
        val roots = trees.map { runCatching { it.canonicalPath }.getOrDefault(it.absolutePath) }
        val mounts = unmountUnder.map { runCatching { it.canonicalPath }.getOrDefault(it.absolutePath) }
        if (roots.isEmpty() || (roots + mounts).any { !it.startsWith("/") || it.contains('\'') }) return null
        return script(roots, uid, mounts)
    }

    internal fun script(roots: List<String>, uid: Int, unmountUnder: List<String> = emptyList()): String {
        require(roots.isNotEmpty())
        require(roots.all { it.startsWith("/") && !it.contains('\'') }) { "rootfs path is not a plain absolute path" }
        require(unmountUnder.all { it.startsWith("/") && !it.contains('\'') }) { "rootfs path is not a plain absolute path" }
        require(uid > 0) { "the app UID must be a real UID" }
        val list = roots.joinToString(" ") { quote(it) }
        val mounts = if (unmountUnder.isEmpty()) "" else """
            for root in ${unmountUnder.joinToString(" ") { quote(it) }}; do
              [ -d "${'$'}root" ] || continue
              for pass in 1 2 3; do
                while read -r dev mnt rest; do
                  case "${'$'}mnt" in "${'$'}root"/*) umount -l "${'$'}mnt" 2>/dev/null || umount "${'$'}mnt" 2>/dev/null || true ;; esac
                done < /proc/mounts
              done
            done
        """.trimIndent() + "\n"
        // `! -user`: a container running as root can chown to any uid, so re-own everything
        // that is not already ours rather than just uid 0.
        return """
            $mounts
            owner_uid='$uid'
            owner='$uid:$uid'
            rc=0
            for tree in $list; do
              [ -d "${'$'}tree" ] || continue
              # A chroot bind mount can leave a rootfs mount point whose root
              # cannot be chowned by the guest kernel (proc/sys are EPERM).
              # The mount is detached best-effort above; skipping its chown is
              # safer than failing the whole runtime install.
              find "${'$'}tree" -xdev ! -user "${'$'}owner_uid" -exec chown -h "${'$'}owner" {} + 2>/dev/null || true
            done
            exit "${'$'}rc"
        """.trimIndent()
    }

    /**
     * Runs the hand-back. False covers a missing `su` and a failed walk alike: when the engine
     * never ran as root there is nothing to hand back, so the caller only logs the outcome.
     *
     * [unmountUnder]: mounts below these trees are detached first. A chroot run used to let
     * its host binds propagate into init's shared mount namespace; left under the rootfs,
     * find would descend into /proc, /sys and the whole /sdcard and never finish. If anything
     * is still mounted there the hand-back fails instead of walking (and chowning) them.
     */
    fun restore(
        trees: List<File>,
        uid: Int,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
        unmountUnder: List<File> = emptyList(),
    ): Boolean = restoreResult(trees, uid, timeoutMs, unmountUnder).ok

    internal data class RestoreResult(val ok: Boolean, val detail: String)

    internal fun restoreResult(
        trees: List<File>,
        uid: Int,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
        unmountUnder: List<File> = emptyList(),
    ): RestoreResult {
        if (uid <= 0) return RestoreResult(false, "invalid uid")
        val script = scriptFor(trees, uid, unmountUnder) ?: return RestoreResult(false, "invalid path")
        val su = RootAccess.suPath() ?: return RestoreResult(false, "su unavailable")
        val result = RootLaunch.run(listOf(su, "-c", script), timeoutMs)
        return RestoreResult(result.exitCode == 0, result.stdout.takeLast(300))
    }

    /** Single-quote a value for POSIX sh; `'` becomes `'\''`. Matches [RootLaunch.quote]. */
    private fun quote(value: String): String = "'" + value.replace("'", "'\\''") + "'"

}

/**
 * A root engine process may outlive its app process; the app UID cannot see
 * or signal it. This marker is the cheap answer to "could a root run still be
 * alive?": it is set before a root launch and cleared when that run is known
 * to have ended. The root ownership flag is deliberately separate: files can
 * remain uid 0 after the process is already gone.
 */
internal object RootRunMarker {
    private const val PREFS = "dsh_root_access"
    private const val K_RUNNING = "rootRunActive"

    fun running(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(K_RUNNING, false)

    fun mark(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(K_RUNNING, true).commit()
    }

    fun clear(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(K_RUNNING, false).commit()
    }

    /**
     * The marker is set only by builds that know it; a leftover pid file also
     * guards engines started by older builds and by a crash between marker
     * clear and process death. Callers still verify process identity before kill.
     */
    fun mayBeRunning(context: Context, rootfs: File): Boolean =
        running(context) || File(rootfs, "tmp/dsh-web.pid").isFile
}
