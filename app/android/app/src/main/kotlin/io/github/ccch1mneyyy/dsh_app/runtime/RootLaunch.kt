package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * The one place that builds `su -c` command lines. Keeping the composition here makes
 * two rules testable: every argument and environment value is single-quoted, and only
 * app-constructed commands reach the root shell.
 */
internal object RootLaunch {
    data class Result(val exitCode: Int, val stdout: String, val timedOut: Boolean)

    /** Runs a fixed argument vector with a bounded read; never used for user input. */
    fun run(argv: List<String>, timeoutMs: Long): Result {
        require(argv.isNotEmpty()) { "root command is empty" }
        val process = try {
            ProcessBuilder(argv).redirectErrorStream(true).start()
        } catch (error: Exception) {
            return Result(-1, error.message.orEmpty(), false)
        }
        process.outputStream.close()
        val output = StringBuilder()
        val reader = thread(name = "dsh-root-read", isDaemon = true) {
            runCatching {
                process.inputStream.bufferedReader().useLines { lines ->
                    for (line in lines) {
                        if (output.length < MAX_OUTPUT) output.append(line).append('\n')
                    }
                }
            }
        }
        val finished = runCatching { process.waitFor(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!finished) {
            process.destroyForcibly()
            process.waitFor(2, TimeUnit.SECONDS)
        }
        reader.join(2_000)
        val code = runCatching { if (finished) process.exitValue() else -1 }.getOrDefault(-1)
        return Result(code, output.toString(), !finished)
    }

    /**
     * Builds `su -c` for [argv]. `su` starts a fresh environment, so every planned value
     * is exported inside the script; the program is still `exec`ed, keeping one process.
     */
    fun wrap(argv: List<String>, environment: Map<String, String>, cwd: String): List<String> {
        require(argv.isNotEmpty()) { "root launch command is empty" }
        val script = buildString {
            append("cd ").append(quote(cwd)).append(" || exit 125; ")
            for ((key, value) in environment) {
                if (!ENV_NAME.matches(key)) continue
                append("export ").append(key).append('=').append(quote(value)).append("; ")
            }
            append("exec")
            for (arg in argv) append(' ').append(quote(arg))
        }
        return listOf(RootAccess.suPath() ?: "/system/bin/su", "-c", script)
    }

    /** Sends [signal] to a captured PID through the root shell (an app UID cannot). */
    fun kill(pid: Int, signal: Int): Boolean {
        if (pid <= 1 || signal !in 1..64) return false
        val su = RootAccess.suPath() ?: return false
        return run(listOf(su, "-c", "kill -$signal $pid"), 15_000).exitCode == 0
    }

    /**
     * Kills the engine tree this rootfs launched: the guest node from its pid file first,
     * then every process rooted at, executed from, or naming this exact rootfs. A stale
     * root process from a previous crash (or from a build before the run marker) is
     * therefore reaped before the next launch, not adopted by it.
     */
    fun terminate(rootfs: File): Boolean {
        // Launch commands expand `{ROOTFS}` to the canonical path; match that exact spelling.
        val root = runCatching { rootfs.canonicalPath }.getOrDefault(rootfs.absolutePath)
        if (!root.startsWith("/") || root.contains('\'')) return false
        val su = RootAccess.suPath() ?: return false
        return run(listOf(su, "-c", terminateScript(root)), 30_000).exitCode == 0
    }

    internal fun terminateScript(root: String): String {
        require(root.startsWith("/") && !root.contains('\'')) { "rootfs path is not a plain absolute path" }
        return """
            rootfs='$root'
            killed=0
            is_engine() {
              p=${'$'}1
              [ "${'$'}(readlink "/proc/${'$'}p/root" 2>/dev/null)" = "${'$'}rootfs" ] && return 0
              exe=${'$'}(readlink "/proc/${'$'}p/exe" 2>/dev/null)
              case "${'$'}exe" in "${'$'}rootfs"/*) return 0 ;; esac
              case "${'$'}exe" in
                *proot*) case "${'$'}(tr '\0' '\n' < "/proc/${'$'}p/cmdline" 2>/dev/null)" in *--rootfs="${'$'}rootfs"*) return 0 ;; esac ;;
              esac
              return 1
            }
            if [ -f "${'$'}rootfs/tmp/dsh-web.pid" ]; then
              pid=${'$'}(cat "${'$'}rootfs/tmp/dsh-web.pid" 2>/dev/null)
              case "${'$'}pid" in
                ''|*[!0-9]*) ;;
                *) if is_engine "${'$'}pid"; then kill -9 "${'$'}pid" 2>/dev/null && killed=1; fi ;;
              esac
            fi
            files=${'$'}(grep -lF "DSH_GO_RUNTIME_ROOT=${'$'}rootfs" /proc/[0-9]*/environ 2>/dev/null; grep -lF "${'$'}rootfs" /proc/[0-9]*/cmdline 2>/dev/null)
            for f in ${'$'}files; do
              p=${'$'}{f#/proc/}
              p=${'$'}{p%%/*}
              case "${'$'}p" in ''|*[!0-9]*) continue ;; esac
              [ "${'$'}p" = "${'$'}${'$'}" ] && continue
              [ "${'$'}p" = "${'$'}PPID" ] && continue
              kill -9 "${'$'}p" 2>/dev/null && killed=1
            done
            rm -f "${'$'}rootfs/tmp/dsh-web.pid"
            exit 0
        """.trimIndent()
    }

    /** Single-quote a value for POSIX sh; `'` becomes `'\''`. */
    internal fun quote(value: String): String = "'" + value.replace("'", "'\\''") + "'"

    private val ENV_NAME = Regex("[A-Za-z_][A-Za-z0-9_]*")
    private const val MAX_OUTPUT = 8 * 1024
}
