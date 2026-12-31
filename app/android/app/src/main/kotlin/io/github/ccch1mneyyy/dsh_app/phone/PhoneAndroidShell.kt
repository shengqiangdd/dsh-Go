package io.github.ccch1mneyyy.dsh_app.phone

import io.github.ccch1mneyyy.dsh_app.phone.shell.ShellProtocol
import io.github.ccch1mneyyy.dsh_app.phone.shell.ShellSafetyPolicy

/** The native backend is selected only by App settings, never by model arguments. */
fun interface PhoneShellExecutor {
    fun execute(ownerId: Long, command: String, timeoutMs: Long, stillWanted: () -> Boolean,
                confirm: (String, Int) -> Decision): Map<String, Any?>
}

/** A separate grant: UI app/task waivers deliberately have no effect here. */
object PhoneAndroidShell {
    const val MAX_COMMAND_BYTES = 2048
    const val DEFAULT_TIMEOUT_MS = 30_000L
    const val MAX_TIMEOUT_MS = 300_000L

    /** 本轮允许 key for shell commands (they have no target app). */
    const val GRANT = "android-shell"
    data class Request(val command: String, val timeoutMs: Long)

    fun parse(args: Args): Request? {
        if (!args.onlyKeys("command", "timeout_ms")) return null
        val command = args.strictText("command") ?: return null
        if (!validCommand(command)) return null
        val timeout = if (args.provided("timeout_ms")) args.strictInt("timeout_ms")?.toLong() ?: return null
            else DEFAULT_TIMEOUT_MS
        if (timeout !in 100L..MAX_TIMEOUT_MS) return null
        return Request(command, timeout)
    }

    fun validCommand(command: String): Boolean = command.isNotBlank() &&
        command.toByteArray(Charsets.UTF_8).size <= MAX_COMMAND_BYTES && command.none {
            (it.code < 32 && it !in "\n\r\t") || it.code in 0x7f..0x9f ||
                it.code == 0x061c || it.code in 0x200e..0x200f || it.code in 0x202a..0x202e || it.code in 0x2066..0x2069
        }

    fun failure(code: String): Map<String, Any?> = linkedMapOf(
        "started" to false, "backend" to null, "uid" to null, "exitCode" to null,
        "stdout" to "", "stderr" to "", "timedOut" to false, "cancelled" to (code == "cancelled"),
        "truncated" to false, "errorCode" to code,
    )

    /** Shell grants are per command; unavailable or unanswered UI is not a user denial. */
    fun confirmationError(decision: Decision): String? = when (decision) {
        Decision.ALLOW_ONCE, Decision.ALLOW_APP_FOR_TASK -> null
        Decision.UNAVAILABLE -> "confirmationUnavailable"
        Decision.TIMEOUT -> "confirmationTimeout"
        Decision.STOP -> "cancelled"
        else -> "confirmationDenied"
    }

    fun run(request: Request, owner: PhoneTasks.Owner, tasks: PhoneTasks, scope: SerialWorker.Scope,
            executor: PhoneShellExecutor?, enabled: () -> Boolean, locked: () -> Boolean,
            gate: () -> UserGate?, ui: PhoneUiText,
            policies: () -> PhonePolicies = { PhonePolicies() },
            fullAccess: () -> Boolean = { false }): Map<String, Any?> {
        fun live() = tasks.isCurrent(owner) && !tasks.isPaused && enabled() && !locked() &&
            !Thread.currentThread().isInterrupted
        // 通道未开启 / 锁屏 / 本轮已结束 refuse this one command; they never end the turn.
        if (!enabled()) return failure("disabled")
        if (locked()) return failure("locked")
        if (!tasks.isCurrent(owner) || tasks.isPaused || Thread.currentThread().isInterrupted) return failure("stopped")
        val review = ShellSafetyPolicy.review(request.command)
        val reason = review.first
        val scripts = review.second
        if (reason != null) {
            return failure("dangerousCommand") + mapOf("message" to reason)
        }
        // Ordinary commands need no card once the person waived confirmations (手机操控 › 确认方式 ›
        // 全程自动, or 本轮允许): only a command that changes files or system state is confirmed.
        val risk = ShellSafetyPolicy.risk(request.command)
        if (executor == null) return failure("unsupported")
        val result = executor.execute(owner.taskId, request.command, request.timeoutMs, ::live) { backend, uid ->
            val grantName = "$GRANT:$backend:$uid"
            val policy = policies()
            val waived = policy.confirmMode == ConfirmMode.ALWAYS ||
                (policy.confirmMode == ConfirmMode.TASK && tasks.isWaived) || fullAccess()
            if (!live()) Decision.STOP
            else if (!ShellProtocol.validUid(backend, uid)) Decision.DENY
            else if (tasks.hasGrant(null, grantName)) Decision.ALLOW_ONCE
            else if (waived && risk == null) Decision.ALLOW_ONCE
            else {
                // A script file the command runs is shown with its text: the card must not
                // hide what will really execute.
                val scriptNote = scripts.joinToString("") { (path, body) ->
                    "\n\n脚本 $path：" + (body?.let { "\n" + it.take(3000) } ?: "（读不到内容）")
                }
                val riskNote = if (risk == null) "" else "\n\n需要确认：$risk"
                val prompt = ConfirmRequest(
                    ui.get("phone_shell_confirm",
                        "执行 Android 系统命令（%1\$s，UID %2\$s）。这可能修改系统或应用数据；屏幕操作的免确认不适用：\n\n%3\$s",
                        backend, uid.toString(), request.command) + scriptNote + riskNote, // l10n:keep test default
                    appLabel = null, packageName = null, firstInApp = false, owner = owner,
                    timeoutMs = 300_000,
                )
                val decision = scope.userWait { if (live()) gate()?.confirm(prompt) ?: Decision.UNAVAILABLE else Decision.STOP }
                if (decision == Decision.ALLOW_APP_FOR_TASK) tasks.confirmIfCurrent(owner, grant = PhoneTasks.grantKey(null, grantName))
                if (live()) decision else Decision.STOP
            }
        }
        return if (result["errorCode"] == "confirmationTimeout")
            result + ("message" to "用户未回应确认卡；命令没有执行。") else result // l10n:keep agent tool result
    }
}
