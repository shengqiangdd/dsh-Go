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
     * then every PRoot whose argv names this exact rootfs. A stale root process from a
     * previous crash is therefore reaped before the next launch, not adopted by it.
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
            if [ -f "${'$'}rootfs/tmp/dsh-web.pid" ]; then
              pid=${'$'}(cat "${'$'}rootfs/tmp/dsh-web.pid" 2>/dev/null)
              case "${'$'}pid" in
                ''|*[!0-9]*) ;;
                *)
                  if [ -r "/proc/${'$'}pid/cmdline" ]; then
                    a=${'$'}(tr '\0' '\n' < "/proc/${'$'}pid/cmdline" 2>/dev/null)
                    case "${'$'}a" in
                      *dsh*|*/opt/node*) kill -9 "${'$'}pid" 2>/dev/null && killed=1 ;;
                    esac
                  fi
                  ;;
              esac
            fi
            for d in /proc/[0-9]*; do
              p=${'$'}{d#/proc/}
              [ "${'$'}p" = "${'$'}${'$'}" ] && continue
              a=${'$'}(tr '\0' '\n' < "${'$'}d/cmdline" 2>/dev/null) || continue
              exe=${'$'}(readlink "${'$'}d/exe" 2>/dev/null)
              if [ "${'$'}{exe#*proot}" != "${'$'}exe" ] && [ "${'$'}{a#*--rootfs=${'$'}rootfs}" != "${'$'}a" ]; then
                kill -9 "${'$'}p" 2>/dev/null && killed=1
              fi
            done
            exit 0
        """.trimIndent()
    }

    /** Single-quote a value for POSIX sh; `'` becomes `'\''`. */
    internal fun quote(value: String): String = "'" + value.replace("'", "'\\''") + "'"

    private val ENV_NAME = Regex("[A-Za-z_][A-Za-z0-9_]*")
    private const val MAX_OUTPUT = 8 * 1024
}
