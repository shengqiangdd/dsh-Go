package io.github.ccch1mneyyy.dsh_app.phone.shell

import java.util.Locale

/**
 * Shared shell-safety review for Android shell / root shell / RootHost execution.
 *
 * This is a static review layer, not a kernel sandbox: it blocks destructive shell
 * constructs that can escape a simple `rm -rf /` regex (cd + glob, variables,
 * command substitution, nested shells, find -exec/-delete, xargs).
 */
object ShellSafetyPolicy {
    private const val MAX_DEPTH = 8

    private const val PROTECTED_LABEL = "删除受保护目录"
    private const val STORAGE_LABEL = "删除内部存储根目录"

    private val EXACT_PROTECTED: Map<String, String> = mapOf(
        "/" to PROTECTED_LABEL,
        "/system" to PROTECTED_LABEL,
        "/system_ext" to PROTECTED_LABEL,
        "/vendor" to PROTECTED_LABEL,
        "/product" to PROTECTED_LABEL,
        "/odm" to PROTECTED_LABEL,
        "/apex" to PROTECTED_LABEL,
        "/data" to PROTECTED_LABEL,
        "/cache" to PROTECTED_LABEL,
        "/proc" to PROTECTED_LABEL,
        "/sys" to PROTECTED_LABEL,
        "/dev" to PROTECTED_LABEL,
        "/mnt" to PROTECTED_LABEL,
        "/etc" to PROTECTED_LABEL,
        "/bin" to PROTECTED_LABEL,
        "/sbin" to PROTECTED_LABEL,
        "/boot" to PROTECTED_LABEL,
        "/usr" to PROTECTED_LABEL,
        "/lib" to PROTECTED_LABEL,
        "/lib64" to PROTECTED_LABEL,
        "/workspace" to PROTECTED_LABEL,
        "/root" to PROTECTED_LABEL,
        "/data/local/tmp" to PROTECTED_LABEL,
        "/opt" to PROTECTED_LABEL,
        "/data/media" to STORAGE_LABEL,
        "/data/media/0" to STORAGE_LABEL,
        "/storage" to STORAGE_LABEL,
        "/storage/emulated" to STORAGE_LABEL,
        "/storage/emulated/0" to STORAGE_LABEL,
        "/sdcard" to STORAGE_LABEL,
        "/sdcard/Download" to STORAGE_LABEL,
        "/sdcard/DCIM" to STORAGE_LABEL,
        "/sdcard/Pictures" to STORAGE_LABEL,
        "/sdcard/Documents" to STORAGE_LABEL,
        "/sdcard/Movies" to STORAGE_LABEL,
        "/sdcard/Music" to STORAGE_LABEL,
        "/sdcard/Android" to STORAGE_LABEL,
    )

    private val PROTECTED_SUBTREES = listOf(
        "/system", "/system_ext", "/vendor", "/product", "/odm", "/apex",
        "/proc", "/sys", "/dev/block",
        "/etc", "/bin", "/sbin", "/boot", "/usr", "/lib", "/lib64",
        "/data/data", "/data/system", "/data/vendor", "/data/adb",
        "/data/misc", "/data/user", "/data/app",
        "/root/.dsh", "/opt/dsh", "/opt/dsh-go", "/opt/node",
    )

    private val WRITE_PROTECTED_SUBTREES = listOf(
        "/system", "/system_ext", "/vendor", "/product", "/odm", "/apex",
        "/proc", "/sys", "/dev/block",
        "/etc", "/bin", "/sbin", "/boot", "/usr", "/lib", "/lib64",
        "/data/data", "/data/system", "/data/vendor", "/data/adb",
        "/data/misc", "/data/user", "/data/app",
        "/root/.dsh", "/opt/dsh", "/opt/dsh-go", "/opt/node",
    )

    /** Android aliases of the same user storage; every name maps to /sdcard. */
    private val STORAGE_ALIASES = listOf(
        "/storage/emulated/0" to "/sdcard",
        "/storage/self/primary" to "/sdcard",
        "/mnt/sdcard" to "/sdcard",
        "/data/media/0" to "/sdcard",
    )

    private val DESTRUCTIVE_COMMANDS = setOf(
        "rm", "rmdir", "unlink", "shred", "mv", "cp", "dd", "truncate",
        "chmod", "chown", "chgrp", "mkfs", "mkfs.ext4", "mkfs.f2fs", "mkfs.vfat",
        "wipefs", "mkswap", "fdisk", "parted", "fastboot", "flash_image", "format",
    )

    private val PREFIX_NO_ARG = setOf("nohup", "time", "command", "builtin", "exec", "setsid")

    /** Commands that change system state (still allowed after a confirmation). */
    private val SYSTEM_MUTATORS = setOf(
        "pm", "am", "cmd", "settings", "svc", "setprop", "reboot", "kill", "pkill", "killall",
        "mount", "umount", "insmod", "rmmod", "monkey", "input", "appops",
    )

    private val CONTROL_WORDS = setOf(
        "if", "then", "else", "elif", "fi", "for", "do", "done", "while", "until",
        "case", "esac", "select", "in", "function", "!", "coproc",
    )

    private val SHELL_NAMES = setOf("sh", "bash", "ash", "zsh", "dash", "ksh", "mksh", "fish", "su")

    private sealed class Token
    private data class Word(
        val value: String,
        val dynamic: Boolean = false,
        val glob: Boolean = false,
        val substitutions: List<String> = emptyList(),
    ) : Token()

    private data class Op(val value: String) : Token()

    private data class Expanded(val value: String, val dynamic: Boolean = false, val glob: Boolean = false)

    private class ScanState(
        var cwd: String? = null,
        val vars: MutableMap<String, String> = HashMap(),
        val scripts: MutableList<Pair<String, String?>> = ArrayList(),
        val risks: MutableList<String> = ArrayList(),
    ) {
        fun copyForSubshell(): ScanState = ScanState(cwd, HashMap(vars), scripts, risks)
    }

    /** Returns a rejection reason, or null when the command is allowed. */
    fun check(command: String): String? {
        val trimmed = command.trim()
        if (trimmed.isEmpty()) return null
        return scan(trimmed, ScanState(), 0)
    }

    /** ShellProtocol-compatible error code: null means allowed. */
    fun commandError(command: String): String? = if (check(command) == null) null else "dangerousCommand"

    /**
     * Non-blocking review: why this command is risky enough to confirm before it runs
     * (it deletes or modifies files, writes through a redirection, or changes system state).
     * A null answer is an ordinary command that needs no confirmation when the person has
     * waived confirmations.
     */
    fun risk(command: String): String? {
        val state = ScanState()
        scan(command.trim(), state, 0)
        return state.risks.firstOrNull()
    }

    /**
     * The static review plus the script files the command hands to an interpreter
     * (sh/bash script, source/., python/node/perl/ruby file). A script file is read and
     * reviewed as its own command text; an unreadable one is refused.
     */
    fun review(command: String): Pair<String?, List<Pair<String, String?>>> {
        val state = ScanState()
        val reason = scan(command.trim(), state, 0)
        return reason to state.scripts.toList()
    }

    /** A script file uses variables for paths as a matter of course; only a literal
     * dangerous target matters there. A command typed directly stays strict. */
    private fun scanScriptBody(body: String, state: ScanState, depth: Int): String? {
        val result = scan(body, state.copyForSubshell(), depth + 1)
        return if (result != null && result.endsWith("无法静态确认")) null else result
    }

    private fun scan(script: String, state: ScanState, depth: Int): String? {
        if (depth > MAX_DEPTH) return "命令嵌套层级过深，疑似通过 shell 逃逸"
        val tokens = lex(script)
        val words = ArrayList<Word>()
        val redirects = ArrayList<Word>()
        var i = 0
        while (i < tokens.size) {
            val token = tokens[i]
            when (token) {
                is Word -> {
                    words.add(token)
                    i++
                }
                is Op -> {
                    when (token.value) {
                        "REDIR_OUT" -> {
                            val target = tokens.getOrNull(i + 1) as? Word
                            if (target != null) redirects.add(target)
                            i += if (target != null) 2 else 1
                        }
                        "REDIR_IN", "REDIR_DUP" -> {
                            i += if (tokens.getOrNull(i + 1) is Word) 2 else 1
                        }
                        ";", "&&", "||", "|", "&", "\n", "(", ")", "{", "}" -> {
                            processCommand(words, redirects, state, depth)?.let { return it }
                            words.clear()
                            redirects.clear()
                            i++
                        }
                        else -> i++
                    }
                }
            }
        }
        processCommand(words, redirects, state, depth)?.let { return it }
        return null
    }

    private fun envSplitCommandNames(args: List<Expanded>): List<String> {
        val names = ArrayList<String>()
        for (i in args.indices) {
            if (basename(args[i].value).lowercase(Locale.ROOT) != "env") continue
            var j = i + 1
            while (j < args.size) {
                val v = args[j].value
                if (v == "--") break
                if (!v.startsWith("-") || v == "-") break
                val script = when {
                    v == "-S" || v == "--split-string" -> args.getOrNull(j + 1)?.value
                    v.startsWith("--split-string=") -> v.removePrefix("--split-string=")
                    v.startsWith("-S") && v.length > 2 -> v.substring(2)
                    else -> null
                }
                if (script != null) {
                    val first = script.trim().split(Regex("\\s+")).firstOrNull().orEmpty()
                    if (first.isNotEmpty()) names.add(basename(first).lowercase(Locale.ROOT))
                }
                val takesNext = v in setOf("-u", "--unset", "-C", "--chdir", "-S", "--split-string")
                j += if (takesNext) 2 else 1
            }
        }
        return names
    }

    private fun processCommand(
        rawWords: List<Word>,
        rawRedirects: List<Word>,
        state: ScanState,
        depth: Int,
    ): String? {
        for (word in rawWords + rawRedirects) {
            for (sub in word.substitutions) {
                scan(sub, state.copyForSubshell(), depth + 1)?.let { return it }
            }
        }
        val expanded = rawWords.map { expandWord(it, state) }
        scanEnvSplitStrings(expanded, state, depth)?.let { return it }

        for (redirect in rawRedirects) {
            val value = expandWord(redirect, state)
            if (!value.dynamic) {
                val target = resolvePath(value.value, state.cwd) ?: continue
                if (isDangerousDevicePath(target)) return "直接写块设备"
                if (target.startsWith("/dev/")) {
                    val safe = target == "/dev/null" || target == "/dev/zero" ||
                        target == "/dev/stdout" || target == "/dev/stderr" ||
                        target == "/dev/tty" || target.startsWith("/dev/fd/")
                    if (!safe) return "直接写块设备"
                }
                protectedWriteLabel(target)?.let { return it }
                val dev = target == "/dev/null" || target == "/dev/zero" || target == "/dev/stdout" ||
                    target == "/dev/stderr" || target == "/dev/tty" || target.startsWith("/dev/fd/")
                if (!dev) state.risks.add("写入文件：$target")
            }
        }

        if (expanded.isEmpty()) return null
        var index = 0
        while (index < expanded.size) {
            val assign = parseAssignment(expanded[index].value)
            if (assign == null) break
            if (expanded[index].dynamic) state.vars.remove(assign.first) else state.vars[assign.first] = assign.second
            index++
        }
        if (index >= expanded.size) return null

        val firstBase = basename(expanded[index].value)
        if (firstBase == "export" || firstBase == "local" || firstBase == "declare" || firstBase == "readonly") {
            for (j in index + 1 until expanded.size) {
                val assign = parseAssignment(expanded[j].value) ?: continue
                if (expanded[j].dynamic) state.vars.remove(assign.first) else state.vars[assign.first] = assign.second
            }
            return null
        }

        val stripped = stripPrefixes(expanded, index)
        if (stripped.index >= expanded.size) return null
        index = stripped.index
        val commandName = basename(expanded[index].value).lowercase(Locale.ROOT)
        val args = expanded.subList(index + 1, expanded.size)
        if (commandName in DESTRUCTIVE_COMMANDS) state.risks.add("会删除或修改文件：$commandName")
        if (commandName in SYSTEM_MUTATORS) state.risks.add("会修改系统状态：$commandName")

        if (commandName == "xargs") {
            val subIndex = xargsSubcommandIndex(args)
            if (subIndex >= args.size) return null
            val subArgs = args.subList(subIndex, args.size)
            val strippedSub = stripPrefixes(subArgs, 0).index
            val subName = subArgs.getOrNull(strippedSub)?.let { basename(it.value).lowercase(Locale.ROOT) }
            if (subName in DESTRUCTIVE_COMMANDS) return "通过 xargs 执行破坏命令"
            if (subName in SHELL_NAMES || subName == "eval") return "通过 xargs 执行嵌套 shell"
            val envNames = envSplitCommandNames(subArgs)
            if (envNames.any { it in DESTRUCTIVE_COMMANDS }) return "通过 xargs 执行破坏命令"
            if (envNames.any { it in SHELL_NAMES || it == "eval" }) return "通过 xargs 执行嵌套 shell"
            scanEnvSplitStrings(subArgs, state, depth)?.let { return it }
            return null
        }

        if (commandName in SHELL_NAMES) {
            val shellArg = findShellCommandArgument(args)
            if (shellArg != null) {
                if (shellArg.dynamic) return "通过嵌套 shell 执行动态命令"
                return scan(shellArg.value, state.copyForSubshell(), depth + 1)
            }
            if (commandName != "su") {
                val script = scriptArgument(args) ?: return "通过管道或标准输入执行嵌套 shell"
                // A script file may build its paths from variables; only a command typed
                // directly has to name its script statically.
                if (script.dynamic || script.glob) return if (depth > 0) null else "脚本路径无法静态确认"
                val body = scriptBody(script.value, state.cwd)
                state.scripts.add(script.value to body)
                if (body == null) return if (depth > 0) null else "脚本内容无法确认：${script.value}"
                return scanScriptBody(body, state, depth)
            }
            return null
        }

        if (commandName == "source" || commandName == ".") {
            val script = args.firstOrNull() ?: return null
            if (script.dynamic || script.glob) return if (depth > 0) null else "脚本路径无法静态确认"
            val body = scriptBody(script.value, state.cwd)
            state.scripts.add(script.value to body)
            if (body == null) return if (depth > 0) null else "脚本内容无法确认：${script.value}"
            return scanScriptBody(body, state, depth)
        }

        if (commandName == "eval") {
            if (args.isEmpty()) return null
            if (args.any { it.dynamic }) return "通过 eval 执行动态命令"
            return scan(args.joinToString(" ") { it.value }, state.copyForSubshell(), depth + 1)
        }

        if (commandName == "find") return checkFind(args, state, depth)

        if (commandName == "python" || commandName == "python3" || commandName == "node" ||
            commandName == "perl" || commandName == "ruby"
        ) {
            val codeArg = findInlineCodeArgument(args, commandName)
            if (codeArg != null && !codeArg.dynamic) checkEmbeddedCode(codeArg.value, state, depth)?.let { return it }
            if (codeArg == null) {
                val script = scriptArgument(args)
                if (script != null && !script.dynamic && !script.glob) {
                    val body = scriptBody(script.value, state.cwd)
                    state.scripts.add(script.value to body)
                    if (body == null) return "脚本内容无法确认：${script.value}"
                    checkEmbeddedCode(body, state, depth)?.let { return it }
                }
            }
        }

        // 直接执行脚本文件（./x.sh、/path/x.sh）：shebang 脚本读出来按同一套规则查。
        // 二进制（含系统命令的绝对路径）不读、不拦。
        val directWord = expanded[index].value
        if (directWord.contains("/")) {
            val body = directScriptBody(directWord, state.cwd)
            if (body != null) {
                state.scripts.add(directWord to body)
                return scanScriptBody(body, state, depth)
            }
        }

        if (commandName == "cd" || commandName == "pushd" || commandName == "popd") {
            if (commandName != "cd") {
                state.cwd = null
                return null
            }
            val target = args.firstOrNull()
            state.cwd = when {
                target == null || target.dynamic || target.value == "-" -> null
                else -> resolvePath(target.value, state.cwd)
            }
            return null
        }

        if (commandName == "rm" || commandName == "rmdir" || commandName == "unlink" || commandName == "shred") {
            val targets = deletionTargets(args)
            for (target in targets) {
                if (target.dynamic && !target.glob) return "删除目标无法静态确认"
                val path = resolvePath(target.value, state.cwd)
                if (path == null) {
                    if (target.glob || !isClearlyRelativeSafe(target.value)) return "删除目标无法静态确认"
                    continue
                }
                protectedDeleteLabel(path)?.let { return it }
            }
            return null
        }

        if (commandName == "mv" || commandName == "cp" || commandName == "ln") {
            var targetDir: Expanded? = null
            val operands = ArrayList<Expanded>()
            var skipNext = false
            for (i in args.indices) {
                if (skipNext) { skipNext = false; continue }
                val arg = args[i]
                val v = arg.value
                if (v == "--") continue
                if (v == "-t" || v == "--target-directory") {
                    targetDir = args.getOrNull(i + 1)
                    skipNext = true
                    continue
                }
                if (v.startsWith("--target-directory=")) {
                    targetDir = Expanded(v.removePrefix("--target-directory="), arg.dynamic, arg.glob)
                    continue
                }
                if (v.startsWith("-t") && v.length > 2) {
                    targetDir = Expanded(v.substring(2), arg.dynamic, arg.glob)
                    continue
                }
                if (v.startsWith("-")) continue
                operands.add(arg)
            }
            val targets = if (targetDir != null) listOf(targetDir) else if (operands.isNotEmpty()) listOf(operands.last()) else emptyList()
            val sources = if (targetDir != null) operands else operands.dropLast(1)
            for (operand in sources + targets) {
                if (operand.dynamic && !operand.glob) return "文件变动目标无法静态确认"
                val path = resolvePath(operand.value, state.cwd)
                if (path == null) {
                    if (!isClearlyRelativeSafe(operand.value)) return "文件变动目标无法静态确认"
                    continue
                }
                if (isDangerousDevicePath(path)) return "直接写块设备"
                val isTarget = operand === targets.lastOrNull()
                if (commandName != "cp" || isTarget) {
                    protectedDeleteLabel(path)?.let { return it }
                }
                if (isTarget) protectedWriteLabel(path)?.let { return it }
            }
            return null
        }

        if (commandName == "chmod" || commandName == "chown" || commandName == "chgrp") {
            val operands = args.filter { !it.value.startsWith("-") }.drop(1)
            for (operand in operands) {
                if (operand.dynamic && !operand.glob) return "权限变更目标无法静态确认"
                val path = resolvePath(operand.value, state.cwd)
                if (path == null) {
                    if (isClearlyRelativeSafe(operand.value)) continue
                    return "权限变更目标无法静态确认"
                }
                protectedDeleteLabel(path)?.let { return it }
                protectedWriteLabel(path)?.let { return it }
            }
            return null
        }

        if (commandName == "dd") {
            val output = args.firstOrNull { it.value.startsWith("of=") }
            if (output != null) {
                if (output.dynamic) return "dd 输出目标无法静态确认"
                val target = resolvePath(output.value.removePrefix("of="), state.cwd)
                if (target != null && (isDangerousDevicePath(target) || target.startsWith("/dev/"))) return "直接写块设备"
                if (target != null) {
                    protectedWriteLabel(target)?.let { return it }
                    protectedDeleteLabel(target)?.let { return it }
                }
            }
            return null
        }

        if (commandName == "tee") {
            for (operand in args.filter { !it.value.startsWith("-") }) {
                if (operand.dynamic) return "写入目标无法静态确认"
                val target = resolvePath(operand.value, state.cwd) ?: continue
                if (isDangerousDevicePath(target)) return "直接写块设备"
                protectedWriteLabel(target)?.let { return it }
                protectedDeleteLabel(target)?.let { return it }
            }
            return null
        }

        if (commandName == "install") {
            for (operand in args.filter { !it.value.startsWith("-") }) {
                if (operand.dynamic) return "写入目标无法静态确认"
                val target = resolvePath(operand.value, state.cwd) ?: continue
                if (isDangerousDevicePath(target)) return "直接写块设备"
                protectedWriteLabel(target)?.let { return it }
                protectedDeleteLabel(target)?.let { return it }
            }
            return null
        }

        if (commandName == "sed" || commandName == "perl") {
            val inPlace = args.any {
                (it.value.startsWith("-") && !it.value.startsWith("--") && it.value.contains('i')) ||
                    it.value == "--in-place" || it.value.startsWith("--in-place=")
            }
            if (inPlace) {
                for (operand in args.filter { !it.value.startsWith("-") }) {
                    if (operand.dynamic) return "写入目标无法静态确认"
                    val target = resolvePath(operand.value, state.cwd) ?: continue
                    protectedWriteLabel(target)?.let { return it }
                    protectedDeleteLabel(target)?.let { return it }
                }
            }
            return null
        }

        // Interpreter one-liners that can reach the filesystem without an explicit shell.
        if (commandName in setOf("awk", "gawk", "mawk", "php", "lua", "luajit")) {
            for (arg in args) {
                if (arg.dynamic) continue
                checkEmbeddedCode(arg.value, state, depth)?.let { return it }
            }
            return null
        }

        if (commandName == "rsync" && args.any { it.value == "--delete" || it.value.startsWith("--delete-") }) {
            val operands = args.filter { !it.value.startsWith("-") }
            val destination = operands.lastOrNull() ?: return null
            if (destination.dynamic) return "写入目标无法静态确认"
            val target = resolvePath(destination.value, state.cwd) ?: return "写入目标无法静态确认"
            protectedDeleteLabel(target)?.let { return it }
            protectedWriteLabel(target)?.let { return it }
            return null
        }

        if (commandName == "git" && args.any { it.value == "clean" }) {
            for (i in args.indices) {
                if (args[i].value != "-C") continue
                val dir = args.getOrNull(i + 1) ?: continue
                if (dir.dynamic) return "删除目标无法静态确认"
                val target = resolvePath(dir.value, state.cwd) ?: continue
                protectedDeleteLabel(target)?.let { return it }
            }
            return null
        }

        if (commandName == "tar") {
            for (i in args.indices) {
                val v = args[i].value
                val dir = when {
                    v == "-C" || v == "--directory" -> args.getOrNull(i + 1)
                    v.startsWith("--directory=") -> Expanded(v.removePrefix("--directory="), args[i].dynamic)
                    v.startsWith("-C") && v.length > 2 -> Expanded(v.substring(2), args[i].dynamic)
                    else -> null
                } ?: continue
                if (dir.dynamic) return "写入目标无法静态确认"
                val target = resolvePath(dir.value, state.cwd) ?: return "写入目标无法静态确认"
                protectedWriteLabel(target)?.let { return it }
                protectedDeleteLabel(target)?.let { return it }
            }
            return null
        }

        if (commandName == "unzip") {
            for (i in args.indices) {
                if (args[i].value != "-d") continue
                val dir = args.getOrNull(i + 1) ?: continue
                if (dir.dynamic) return "写入目标无法静态确认"
                val target = resolvePath(dir.value, state.cwd) ?: return "写入目标无法静态确认"
                protectedWriteLabel(target)?.let { return it }
                protectedDeleteLabel(target)?.let { return it }
            }
            return null
        }

        if (commandName == "truncate") {
            for (operand in args.filter { !it.value.startsWith("-") }) {
                if (operand.dynamic) return "截断目标无法静态确认"
                val path = resolvePath(operand.value, state.cwd) ?: continue
                protectedDeleteLabel(path)?.let { return it }
                protectedWriteLabel(path)?.let { return it }
            }
            return null
        }

        if (commandName == "mkfs" || commandName.startsWith("mkfs.")) return "格式化分区"
        if (commandName == "wipefs" || commandName == "mkswap" || commandName == "fdisk" || commandName == "parted") {
            return "格式化分区"
        }
        if (commandName == "fastboot" || commandName == "flash_image" || commandName == "format") return "格式化或刷机命令"
        if (commandName == "reboot" || commandName == "shutdown" || commandName == "poweroff" || commandName == "halt") {
            return "重启或关机命令"
        }
        if (commandName == "setenforce" && args.firstOrNull()?.value == "0") return "关闭 SELinux 等安全设施"
        if (commandName == "pm" && args.firstOrNull()?.value == "uninstall" &&
            args.any { it.value == "--user" } && args.any { it.value == "0" }
        ) {
            return "卸载用户 0 的应用"
        }
        return null
    }

    private fun checkFind(args: List<Expanded>, state: ScanState, depth: Int): String? {
        if (args.isEmpty()) return null
        var exprStart = args.size
        for (i in args.indices) {
            val v = args[i].value
            if (v.startsWith("-") || v == "(" || v == "!" || v == ")") {
                exprStart = i
                break
            }
        }
        val paths = if (exprStart == 0) listOf(Expanded(".")) else args.subList(0, exprStart)
        val expr = args.subList(exprStart, args.size)
        val hasDelete = expr.any { it.value == "-delete" }
        val execIndex = expr.indexOfFirst { it.value == "-exec" || it.value == "-execdir" || it.value == "-ok" || it.value == "-okdir" }
        var execCommandName: String? = null
        if (execIndex >= 0) {
            val sub = expr.subList(execIndex + 1, expr.size)
            val end = sub.indexOfFirst { it.value == ";" || it.value == "+" }.let { if (it < 0) sub.size else it }
            val command = sub.subList(0, end)
            if (command.isNotEmpty()) {
                val strippedExec = stripPrefixes(command, 0).index
                execCommandName = command.getOrNull(strippedExec)?.let { basename(it.value).lowercase(Locale.ROOT) }
                for (envName in envSplitCommandNames(command)) {
                    if (envName in DESTRUCTIVE_COMMANDS || envName in SHELL_NAMES || envName == "eval") {
                        execCommandName = envName
                        break
                    }
                }
            }
        }
        val execDangerous = execCommandName != null &&
            (execCommandName in DESTRUCTIVE_COMMANDS || execCommandName in SHELL_NAMES || execCommandName == "eval")
        if (hasDelete || execDangerous) {
            for (path in paths) {
                if (path.dynamic) return "find 删除目标无法静态确认"
                val resolved = resolvePath(path.value, state.cwd)
                if (resolved == null) {
                    if (path.dynamic || !isClearlyRelativeSafe(path.value)) return "find 删除目标无法静态确认"
                    continue
                }
                protectedDeleteLabel(resolved)?.let { return it }
            }
        }
        if (execIndex >= 0) {
            val sub = expr.subList(execIndex + 1, expr.size)
            val end = sub.indexOfFirst { it.value == ";" || it.value == "+" }.let { if (it < 0) sub.size else it }
            val command = sub.subList(0, end)
            if (command.isNotEmpty()) {
                val strippedExec = stripPrefixes(command, 0).index
                val name = command.getOrNull(strippedExec)?.let { basename(it.value).lowercase(Locale.ROOT) }
                if (name in DESTRUCTIVE_COMMANDS) {
                    val resolved = resolvePath(command[strippedExec].value, state.cwd)
                    if (resolved == null) {
                        if (isClearlyRelativeSafe(command[strippedExec].value)) return null
                        return "通过 find -exec 执行破坏命令"
                    }
                    protectedDeleteLabel(resolved)?.let { return it }
                    return null
                }
                if (name in SHELL_NAMES || name == "eval") {
                    val nested = findShellCommandArgument(command.drop(strippedExec + 1))
                    if (nested != null && !nested.dynamic) return scan(nested.value, state.copyForSubshell(), depth + 1)
                    return "通过 find -exec 执行嵌套 shell"
                }
                scanEnvSplitStrings(command.drop(strippedExec + 1), state, depth)?.let { return it }
            }
        }
        return null
    }

    private fun findInlineCodeArgument(args: List<Expanded>, commandName: String): Expanded? {
        return if (commandName == "node") {
            val i = args.indexOfFirst { it.value == "-e" || it.value == "--eval" }
            if (i >= 0) args.getOrNull(i + 1) else null
        } else {
            val i = args.indexOfFirst { it.value == "-c" || it.value == "-e" }
            if (i >= 0) args.getOrNull(i + 1) else null
        }
    }

    private fun checkEmbeddedCode(code: String, state: ScanState, depth: Int): String? {
        val lower = code.lowercase(Locale.ROOT)
        // subprocess.run(['rm', '-rf', '/']) / os.remove(...) spell the argv out instead of a command string.
        val argvRuns = Regex("""\[([^\[\]]*)]""").findAll(code)
            .map { run -> Regex("""["']([^"'\n]*)["']""").findAll(run.groupValues[1]).map { it.groupValues[1] }.toList() }
            .filter { items -> items.size >= 2 && basename(items[0]).lowercase(Locale.ROOT) in DESTRUCTIVE_COMMANDS }
            .toList()
        val destructive = argvRuns.isNotEmpty() ||
            listOf("rmtree", "rm_sync", "rmsync", "rm -rf", "rm -fr", "shutil.rmtree", "os.removedirs", "unlink", "os.remove", "os.rmdir")
                .any { lower.contains(it) } ||
            Regex("""\brm\b[^\n"']*--(recursive|force)|\brm\b[^\n"']*-[a-z]*[rf]""").containsMatchIn(lower)
        if (!destructive) return null
        for (literal in Regex("""["'](/[^"'\\]*)["']""").findAll(code).map { it.groupValues[1] }) {
            protectedDeleteLabel(normalizePath(literal))?.let { return it }
        }
        if (Regex("""exec|system|spawn|popen|child_process|subprocess|shell""", RegexOption.IGNORE_CASE).containsMatchIn(code)) {
            for (literal in Regex("""["']([^"'\n]*)["']""").findAll(code).map { it.groupValues[1] }) {
                if (!Regex("""\brm\b.*(--recursive|--force|-[a-z]*[rf])|rmtree|rm_sync|rmsync""", RegexOption.IGNORE_CASE).containsMatchIn(literal)) continue
                scan(literal, state.copyForSubshell(), depth + 1)?.let { return it }
            }
        }
        for (items in argvRuns) {
            for (item in items.drop(1)) {
                if (item.startsWith("-")) continue
                protectedDeleteLabel(normalizePath(item))?.let { return it }
                protectedWriteLabel(normalizePath(item))?.let { return it }
            }
        }
        return null
    }

    private fun deletionTargets(args: List<Expanded>): List<Expanded> {
        val result = ArrayList<Expanded>()
        var endOptions = false
        for (arg in args) {
            if (!endOptions && arg.value == "--") {
                endOptions = true
                continue
            }
            if (!endOptions && arg.value.startsWith("-")) continue
            result.add(arg)
        }
        return result
    }

    private fun findShellCommandArgument(args: List<Expanded>): Expanded? {
        for (i in args.indices) {
            val v = args[i].value
            if (v == "-c" || v == "--command") return args.getOrNull(i + 1)
            if (v.startsWith("-") && !v.startsWith("--") && v.length > 1 && v.contains('c')) return args.getOrNull(i + 1)
        }
        return null
    }

    /** The script file operand of a shell/interpreter call (first word that is not an option). */
    private fun scriptArgument(args: List<Expanded>): Expanded? {
        var i = 0
        while (i < args.size) {
            val v = args[i].value
            if (v == "--") return args.getOrNull(i + 1)
            if (v.startsWith("-") || v.startsWith("+")) {
                i += if (v == "-o" || v == "+o" || v == "-O" || v == "+O") 2 else 1
                continue
            }
            return args[i]
        }
        return null
    }

    /** Reads the script text the way the shell would see it: relative paths from the shell cwd ("/" by default). */
    /** Shebang scripts and plain text a shell would fall back to running; binaries are left alone. */
    private fun directScriptBody(raw: String, cwd: String?): String? {
        val path = resolvePath(raw, cwd ?: "/") ?: return null
        return try {
            val file = java.io.File(path)
            if (!file.isFile || file.length() > 1_048_576L) return null
            val bytes = file.readBytes()
            val head = bytes.take(2).toByteArray()
            if (head.size == 2 && head[0] == '#'.code.toByte() && head[1] == '!'.code.toByte()) return file.readText()
            if (bytes.take(512).any { it == 0.toByte() }) return null
            file.readText()
        } catch (_: Exception) {
            null
        }
    }

    private fun scriptBody(raw: String, cwd: String?): String? {
        val path = resolvePath(raw, cwd ?: "/") ?: return null
        return try {
            val file = java.io.File(path)
            if (!file.isFile || file.length() > 1_048_576L) null else file.readText()
        } catch (_: Exception) {
            null
        }
    }

    private fun xargsSubcommandIndex(args: List<Expanded>): Int {
        var i = 0
        val takesArg = setOf("-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a", "-R")
        while (i < args.size) {
            val v = args[i].value
            if (v == "--") return i + 1
            if (v.startsWith("-")) {
                i += if (v in takesArg && i + 1 < args.size) 2 else 1
                continue
            }
            return i
        }
        return args.size
    }

    private data class Stripped(val index: Int)

    private fun stripPrefixes(args: List<Expanded>, start: Int): Stripped {
        var i = start
        while (i < args.size) {
            val name = basename(args[i].value).lowercase(Locale.ROOT)
            if (name in CONTROL_WORDS) {
                i++
                continue
            }
            if (name == "busybox" || name == "toybox") {
                i++
                continue
            }
            if (name in PREFIX_NO_ARG || name == "sudo" || name == "env" || name == "timeout" ||
                name == "nice" || name == "ionice" || name == "stdbuf"
            ) {
                i++
                if (name == "exec") {
                    while (i < args.size && args[i].value.startsWith("-")) {
                        val v = args[i].value
                        if (v == "--") { i++; break }
                        val takesArg = v == "-a" || v == "-S"
                        i++
                        if (takesArg && i < args.size) i++
                    }
                    continue
                }
                if (name == "command") {
                    while (i < args.size && args[i].value.startsWith("-")) {
                        val v = args[i].value
                        if (v == "--") { i++; break }
                        if (v == "-v" || v == "-V") return Stripped(args.size)
                        i++
                    }
                    continue
                }
                if (name == "env") {
                    while (i < args.size) {
                        val v = args[i].value
                        if (v == "--") { i++; break }
                        if (!v.startsWith("-") || v == "-") break
                        val takesNext = v in setOf("-u", "--unset", "-C", "--chdir", "-S", "--split-string")
                        i += if (takesNext) 2 else 1
                    }
                    while (i < args.size && parseAssignment(args[i].value) != null) i++
                    continue
                }
                while (i < args.size && args[i].value.startsWith("-")) {
                    val v = args[i].value
                    if (v == "--") { i++; break }
                    if (v == "-") break
                    val baseOpt = if ('=' in v) v.substring(0, v.indexOf('=')) else v
                    val takesArg = when (name) {
                        "sudo" -> baseOpt in setOf("-u", "-g", "-C", "-h", "-p", "-r", "-t", "-U", "-D",
                            "--user", "--group", "--host", "--prompt", "--role", "--type", "--other-user", "--chdir")
                        "timeout" -> baseOpt in setOf("-s", "-k", "--signal", "--kill-after")
                        "nice" -> baseOpt in setOf("-n", "--adjustment")
                        "ionice" -> baseOpt in setOf("-c", "-n", "--class", "--classdata")
                        else -> baseOpt in setOf("-i", "-o", "-e")
                    }
                    i++
                    if (takesArg && '=' !in v && i < args.size) i++
                }
                if (name == "timeout" && i < args.size && args[i].value.matches(Regex("""[0-9]+(\.[0-9]+)?[smh]?"""))) i++
                continue
            }
            break
        }
        return Stripped(i)
    }

    private fun scanEnvSplitStrings(args: List<Expanded>, state: ScanState, depth: Int): String? {
        for (i in args.indices) {
            val name = basename(args[i].value).lowercase(Locale.ROOT)
            if (name != "env") continue
            var j = i + 1
            while (j < args.size) {
                val v = args[j].value
                if (v == "--") break
                if (!v.startsWith("-") || v == "-") break
                var script: Expanded? = null
                if (v == "-S" || v == "--split-string") {
                    script = args.getOrNull(j + 1)
                } else if (v.startsWith("--split-string=")) {
                    script = Expanded(v.removePrefix("--split-string="), args[j].dynamic)
                } else if (v.startsWith("-S") && v.length > 2) {
                    script = Expanded(v.substring(2), args[j].dynamic)
                }
                if (script != null) {
                    if (script.dynamic) return "通过 env -S 执行动态命令"
                    scan(script.value, state.copyForSubshell(), depth + 1)?.let { return it }
                }
                val takesNext = v in setOf("-u", "--unset", "-C", "--chdir", "-S", "--split-string")
                j += if (takesNext) 2 else 1
            }
        }
        return null
    }

    private fun parseAssignment(value: String): Pair<String, String>? {
        val eq = value.indexOf('=')
        if (eq <= 0) return null
        val name = value.substring(0, eq)
        if (!name.matches(Regex("""[A-Za-z_][A-Za-z0-9_]*"""))) return null
        return name to value.substring(eq + 1)
    }

    private fun expandWord(word: Word, state: ScanState): Expanded {
        if (word.substitutions.isNotEmpty()) return Expanded(word.value, dynamic = true)
        // The lexer marks only unquoted $ / ` as dynamic; a quoted or escaped one
        // is a literal character, so it must not be expanded or reported as dynamic.
        if (!word.dynamic) return Expanded(word.value, dynamic = false, glob = word.glob)
        val raw = word.value
        val sb = StringBuilder()
        var i = 0
        var dynamic = false
        while (i < raw.length) {
            val c = raw[i]
            if (c == '$') {
                if (i + 1 < raw.length && raw[i + 1] == '{') {
                    val end = raw.indexOf('}', i + 2)
                    if (end > 0) {
                        val value = state.vars[raw.substring(i + 2, end)]
                        if (value != null) sb.append(value) else dynamic = true
                        i = end + 1
                        continue
                    }
                    dynamic = true
                    i++
                    continue
                }
                if (i + 1 < raw.length && (raw[i + 1].isLetter() || raw[i + 1] == '_')) {
                    var j = i + 1
                    while (j < raw.length && (raw[j].isLetterOrDigit() || raw[j] == '_')) j++
                    val value = state.vars[raw.substring(i + 1, j)]
                    if (value != null) sb.append(value) else dynamic = true
                    i = j
                    continue
                }
                dynamic = true
                i++
                continue
            }
            sb.append(c)
            i++
        }
        return Expanded(sb.toString(), dynamic, word.glob)
    }

    private fun resolvePath(raw: String, cwd: String?): String? {
        if (raw.isBlank() || raw.contains("\$SUB")) return null
        if (raw.contains('{') || raw.contains('}')) return null
        if (raw.startsWith("/")) return normalizePath(raw)
        if (raw.startsWith("~")) return null
        if (cwd == null) return null
        return normalizePath("$cwd/$raw")
    }

    private fun normalizePath(raw: String): String {
        val parts = ArrayList<String>()
        for (seg in raw.split('/')) {
            when (seg) {
                "", "." -> continue
                ".." -> if (parts.isNotEmpty()) parts.removeAt(parts.size - 1)
                else -> parts.add(seg)
            }
        }
        return if (parts.isEmpty()) "/" else "/" + parts.joinToString("/")
    }

    private fun isClearlyRelativeSafe(raw: String): Boolean {
        if (raw.isBlank() || raw.startsWith("/") || raw.startsWith("~")) return false
        if (raw.contains('$') || raw.contains('`')) return false
        val parts = raw.split('/').filter { it.isNotEmpty() }
        if (parts.isEmpty()) return false
        var depth = 0
        for (part in parts) {
            when (part) {
                "." -> continue
                ".." -> {
                    depth--
                    if (depth < 0) return false
                }
                else -> depth++
            }
        }
        return depth > 0
    }

    private fun globBase(normalized: String): String {
        if (!normalized.contains('*') && !normalized.contains('?') && !normalized.contains('[')) return normalized
        val keep = ArrayList<String>()
        for (part in normalized.split('/').filter { it.isNotEmpty() }) {
            if (part.contains('*') || part.contains('?') || part.contains('[')) break
            keep.add(part)
        }
        return if (keep.isEmpty()) "/" else "/" + keep.joinToString("/")
    }

    // Android exposes the same user storage under several paths; protecting one
    // name has to protect every alias of it.
    private fun canonicalStorage(normalized: String): String {
        for ((alias, target) in STORAGE_ALIASES) {
            if (normalized == alias) return target
            if (normalized.startsWith("$alias/")) return target + normalized.substring(alias.length)
        }
        return normalized
    }

    /** The check is lexical; a symlink would otherwise hide the real target from it. */
    private fun realPathOf(path: String): String = try {
        java.io.File(path).canonicalPath
    } catch (_: Exception) {
        path
    }

    private fun protectedDeleteLabel(normalized: String): String? {
        val path = canonicalStorage(realPathOf(normalized))
        val base = if (path.contains('*') || path.contains('?') || path.contains('[')) {
            globBase(path)
        } else {
            path.trimEnd('/').ifEmpty { "/" }
        }
        EXACT_PROTECTED[base]?.let { return it }
        for (subtree in PROTECTED_SUBTREES) {
            if (base == subtree || base.startsWith("$subtree/")) return PROTECTED_LABEL
        }
        return null
    }

    private fun protectedWriteLabel(normalized: String): String? {
        val base = canonicalStorage(realPathOf(normalized)).trimEnd('/').ifEmpty { "/" }
        EXACT_PROTECTED[base]?.let { return "写入受保护目录" }
        for (subtree in WRITE_PROTECTED_SUBTREES) {
            if (base == subtree || base.startsWith("$subtree/")) return "写入受保护目录"
        }
        return null
    }

    private fun isDangerousDevicePath(path: String): Boolean =
        path.startsWith("/dev/block") ||
            path.startsWith("/dev/sd") ||
            path.startsWith("/dev/mmcblk") ||
            path.startsWith("/dev/nvme") ||
            path.startsWith("/dev/dm-") ||
            path.startsWith("/dev/loop") ||
            path.startsWith("/dev/disk/")

    private fun basename(path: String): String = path.substringAfterLast('/')

    private fun readBacktick(script: String, start: Int): Pair<String?, Int> {
        val sb = StringBuilder()
        var i = start
        while (i < script.length) {
            val c = script[i]
            if (c == '\\' && i + 1 < script.length) {
                sb.append(script[i + 1])
                i += 2
                continue
            }
            if (c == '`') return sb.toString() to (i + 1)
            sb.append(c)
            i++
        }
        return null to script.length
    }

    private fun readDollarParen(script: String, start: Int): Pair<String?, Int> {
        val sb = StringBuilder()
        var depth = 1
        var i = start
        var quote: Char? = null
        while (i < script.length) {
            val c = script[i]
            if (quote != null) {
                if (c == '\\' && quote == '"' && i + 1 < script.length) {
                    sb.append(c).append(script[i + 1])
                    i += 2
                    continue
                }
                if (c == quote) quote = null
                sb.append(c)
                i++
                continue
            }
            when (c) {
                '\'', '"' -> {
                    quote = c
                    sb.append(c)
                }
                '(' -> {
                    depth++
                    sb.append(c)
                }
                ')' -> {
                    depth--
                    if (depth == 0) return sb.toString() to (i + 1)
                    sb.append(c)
                }
                else -> sb.append(c)
            }
            i++
        }
        return null to script.length
    }

    private fun lex(script: String): List<Token> {
        val tokens = ArrayList<Token>()
        var i = 0
        val n = script.length
        while (i < n) {
            val c = script[i]
            if (c == ' ' || c == '\t' || c == '\r') {
                i++
                continue
            }
            if (c == '\n') {
                tokens.add(Op("\n"))
                i++
                continue
            }
            if (c == '#') {
                while (i < n && script[i] != '\n') i++
                continue
            }
            if (c == ';' || c == '|' || c == '&' || c == '(' || c == ')') {
                when {
                    c == ';' -> {
                        tokens.add(Op(";"))
                        i++
                    }
                    c == '|' && i + 1 < n && script[i + 1] == '|' -> {
                        tokens.add(Op("||"))
                        i += 2
                    }
                    c == '|' && i + 1 < n && script[i + 1] == '&' -> {
                        tokens.add(Op("|"))
                        i += 2
                    }
                    c == '|' -> {
                        tokens.add(Op("|"))
                        i++
                    }
                    c == '&' && i + 1 < n && script[i + 1] == '&' -> {
                        tokens.add(Op("&&"))
                        i += 2
                    }
                    c == '&' && i + 1 < n && script[i + 1] == '>' -> {
                        tokens.add(Op("REDIR_OUT"))
                        i += 2
                        if (i < n && script[i] == '>') i++
                    }
                    c == '&' -> {
                        tokens.add(Op("&"))
                        i++
                    }
                    c == '(' -> {
                        tokens.add(Op("("))
                        i++
                    }
                    c == ')' -> {
                        tokens.add(Op(")"))
                        i++
                    }
                }
                continue
            }
            if (c == '>' || c == '<' || (c.isDigit() && i + 1 < n && (script[i + 1] == '>' || script[i + 1] == '<'))) {
                // Process substitution `<(...)` / `>(...)` runs its body as a command; keep the
                // body as a substitution so it is scanned and the word is never taken literally.
                if ((c == '<' || c == '>') && i + 1 < n && script[i + 1] == '(') {
                    val (inner, next) = readDollarParen(script, i + 2)
                    tokens.add(Word("\$SUB", dynamic = true, substitutions = if (inner == null) emptyList() else listOf(inner)))
                    i = next
                    continue
                }
                if (c.isDigit()) i++
                val ch = script[i]
                if (ch == '>') {
                    val duplicated = i + 1 < n && script[i + 1] == '&'
                    if (i + 1 < n && (script[i + 1] == '>' || script[i + 1] == '|' || script[i + 1] == '&')) i += 2 else i++
                    tokens.add(Op(if (duplicated) "REDIR_DUP" else "REDIR_OUT"))
                } else {
                    var skip = 1
                    if (i + 1 < n && script[i + 1] == ch) skip = 2
                    if (skip == 2 && i + 2 < n && script[i + 2] == '<') skip = 3
                    if (i + skip < n && script[i + skip] == '-') skip++
                    i += skip
                    tokens.add(Op("REDIR_IN"))
                }
                continue
            }
            val before = if (i == 0) ' ' else script[i - 1]
            val after = if (i + 1 >= n) ' ' else script[i + 1]
            if ((c == '{' || c == '}') &&
                (before == ' ' || before == '\t' || before == '\n' || before == ';' || before == '(' || before == ')') &&
                (after == ' ' || after == '\t' || after == '\n' || after == ';' || after == '}')
            ) {
                tokens.add(Op(c.toString()))
                i++
                continue
            }
            val sb = StringBuilder()
            var dynamic = false
            var glob = false
            val substitutions = ArrayList<String>()
            var consumed = false
            while (i < n) {
                val ch = script[i]
                if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == ';' || ch == '|' ||
                    ch == '&' || ch == '(' || ch == ')' || ch == '<' || ch == '>'
                ) break
                consumed = true
                when (ch) {
                    '\\' -> {
                        if (i + 1 < n) {
                            sb.append(script[i + 1])
                            i += 2
                        } else i++
                    }
                    '\'' -> {
                        i++
                        while (i < n && script[i] != '\'') {
                            sb.append(script[i])
                            i++
                        }
                        if (i < n) i++
                    }
                    '"' -> {
                        i++
                        while (i < n && script[i] != '"') {
                            val dc = script[i]
                            when {
                                dc == '\\' && i + 1 < n && (script[i + 1] == '"' || script[i + 1] == '\\' ||
                                    script[i + 1] == '$' || script[i + 1] == '`') -> {
                                    sb.append(script[i + 1])
                                    i += 2
                                }
                                dc == '`' -> {
                                    val (inner, next) = readBacktick(script, i + 1)
                                    if (inner != null) substitutions.add(inner)
                                    sb.append("\$SUB")
                                    dynamic = true
                                    i = next
                                }
                                dc == '$' && i + 1 < n && script[i + 1] == '(' -> {
                                    val (inner, next) = readDollarParen(script, i + 2)
                                    if (inner != null) substitutions.add(inner)
                                    sb.append("\$SUB")
                                    dynamic = true
                                    i = next
                                }
                                dc == '$' -> {
                                    dynamic = true
                                    sb.append(dc)
                                    i++
                                }
                                else -> {
                                    sb.append(dc)
                                    i++
                                }
                            }
                        }
                        if (i < n) i++
                    }
                    '`' -> {
                        val (inner, next) = readBacktick(script, i + 1)
                        if (inner != null) substitutions.add(inner)
                        sb.append("\$SUB")
                        dynamic = true
                        i = next
                    }
                    '$' -> {
                        if (i + 1 < n && script[i + 1] == '(') {
                            val (inner, next) = readDollarParen(script, i + 2)
                            if (inner != null) substitutions.add(inner)
                            sb.append("\$SUB")
                            dynamic = true
                            i = next
                        } else {
                            dynamic = true
                            sb.append(ch)
                            i++
                        }
                    }
                    '*', '?', '[' -> {
                        glob = true
                        dynamic = true
                        sb.append(ch)
                        i++
                    }
                    '~' -> {
                        if (sb.isEmpty()) dynamic = true
                        sb.append(ch)
                        i++
                    }
                    else -> {
                        sb.append(ch)
                        i++
                    }
                }
            }
            if (consumed) {
                tokens.add(Word(sb.toString(), dynamic = dynamic, glob = glob, substitutions = substitutions))
            } else {
                i++
            }
        }
        return tokens
    }
}
