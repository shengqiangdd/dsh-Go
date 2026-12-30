package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File

/**
 * Kernel chroot launch for rooted devices: the engine runs as real uid 0
 * inside the app's rootfs, without PRoot's syscall emulation. The rootfs is
 * entered in a private mount namespace so the host /proc, /sys, /dev and
 * storage binds disappear when the engine exits.
 *
 * Only root mode can use this. A failed preflight (missing toybox tools,
 * denied unshare, denied chroot) falls back to the existing root PRoot launch;
 * the caller keeps root identity in either case.
 */
internal object ChrootLaunch {
    private const val SH = "/system/bin/sh"
    private const val NSENTER = "/system/bin/nsenter"
    private const val UNSHARE = "/system/bin/unshare"
    private const val CHROOT = "/system/bin/chroot"
    private const val MOUNT = "/system/bin/mount"

    /**
     * Fast compatibility check for normal starts: host tools and a root path.
     * It deliberately skips the su/unshare/chroot probe, which can cost 15s
     * when the root manager is slow. A real launch failure still falls back
     * to root PRoot; the full probe stays on the explicit check button.
     */
    fun available(rootfs: File): String? {
        if (!File(UNSHARE).canExecute() || !File(CHROOT).canExecute() || !File(SH).canExecute() ||
            !File(MOUNT).canExecute() || !File(NSENTER).canExecute()) {
            return "chrootUnavailable"
        }
        RootAccess.suPath() ?: return "chrootUnavailable"
        val root = runCatching { rootfs.canonicalPath }.getOrDefault(rootfs.absolutePath)
        if (!root.startsWith("/") || root.contains('\'')) return "chrootUnavailable"
        val info = runCatching { File("/proc/self/mountinfo").readText() }.getOrNull() ?: return "chrootUnavailable"
        if (mountContainingIsShared(root, info)) return "chrootUnavailable"
        return null
    }

    /** Null when the host tools and a root chroot probe both work, else a wire reason. */
    fun preflight(rootfs: File, supervisorPid: Int): String? {
        available(rootfs)?.let { return it }
        val su = RootAccess.suPath() ?: return "chrootUnavailable"
        val root = runCatching { rootfs.canonicalPath }.getOrDefault(rootfs.absolutePath)
        val probe = "$NSENTER -t $supervisorPid -m -- $UNSHARE -m $SH -c " +
            RootLaunch.quote("$CHROOT ${RootLaunch.quote(root)} /usr/bin/true")
        val result = RootLaunch.run(listOf(su, "-c", probe), 15_000)
        return when {
            result.timedOut -> "chrootTimeout"
            result.exitCode == 0 -> null
            else -> "chrootUnavailable"
        }
    }

    /**
     * Builds the `nsenter -m unshare -m sh -c ...` argv that mounts host
     * directories and execs chroot with [guestArgv]. The app's own mount
     * namespace is a slave of init's shared one; entering it before unshare
     * keeps the new bind mounts from propagating into init's namespace, where
     * they would outlive the engine and sit under the rootfs forever.
     * Null when [guestArgv] has no /usr/bin/env or a bind target is not a
     * plain absolute guest path.
     */
    fun plan(rootfs: File, guestArgv: List<String>, mounts: List<DirectLaunch.Mount>, supervisorPid: Int): List<String>? {
        val envIndex = guestArgv.indexOf("/usr/bin/env")
        if (envIndex < 0) return null
        val guest = guestArgv.subList(envIndex, guestArgv.size)
        val root = runCatching { rootfs.canonicalPath }.getOrDefault(rootfs.absolutePath)
        if (!root.startsWith("/") || root.contains('\'')) return null

        // Parent mounts first; children under /proc or /dev are already visible
        // through the host bind. Rootfs-internal binds need no host mount.
        val targets = linkedMapOf(
            "/proc" to "/proc",
            "/sys" to "/sys",
            "/dev" to "/dev",
        )
        for (mount in mounts) {
            val host = mount.host.trimEnd('/').ifEmpty { "/" }
            val guestPath = mount.guest.trimEnd('/').ifEmpty { "/" }
            if (guestPath == "/" || guestPath == "/proc" || guestPath == "/sys" || guestPath == "/dev") continue
            if (guestPath.startsWith("/proc/") || guestPath.startsWith("/dev/")) continue
            if (host == root || host.startsWith("$root/")) continue
            if (!File(host).exists()) continue
            targets[guestPath] = host
        }

        val script = buildString {
            for ((guestPath, host) in targets) {
                val target = root + guestPath
                append("mkdir -p ").append(RootLaunch.quote(target)).append(" || exit 126; ")
                append(MOUNT).append(" -o bind ").append(RootLaunch.quote(host)).append(' ')
                    .append(RootLaunch.quote(target)).append(" 2>/dev/null || ")
                    .append(MOUNT).append(' ').append(RootLaunch.quote(host)).append(' ')
                    .append(RootLaunch.quote(target)).append(" || exit 126; ")
            }
            append(l2sTidyScript(root)).append("; ")
            append("exec ").append(CHROOT).append(' ').append(RootLaunch.quote(root))
            for (arg in guest) append(' ').append(RootLaunch.quote(arg))
        }
        return listOf(NSENTER, "-t", supervisorPid.toString(), "-m", "--", UNSHARE, "-m", SH, "-c", script)
    }

    /**
     * PRoot's --link2symlink left host-absolute `.l2s` symlinks. A chroot has no such host
     * path, and the app UID cannot read the root-written files (their SELinux level has the
     * root process's categories), so the launch script makes each name a real file while it
     * is still uid 0 on the host and drops the store once nothing names it.
     */
    internal fun l2sTidyScript(root: String, tools: String = "/system/bin"): String {
        val r = RootLaunch.quote(root)
        val store = RootLaunch.quote("$root/root/.l2s")
        val find = "$tools/find"
        val readlink = "$tools/readlink"
        val cp = "$tools/cp"
        val mv = "$tools/mv"
        val rm = "$tools/rm"
        val ls = "$tools/ls"
        return "if [ -d $store ] && [ -n \"\$($ls -A $store 2>/dev/null)\" ]; then " +
            "$find $r -xdev -type l 2>/dev/null | while IFS= read -r f; do " +
            "case \"\$f\" in $store/*) continue ;; esac; " +
            "t=\$($readlink \"\$f\" 2>/dev/null) || continue; " +
            "case \"\$t\" in $store/*) ;; *) continue ;; esac; " +
            "i=0; while [ -L \"\$t\" ] && [ \"\$i\" -lt 16 ]; do " +
            "u=\$($readlink \"\$t\" 2>/dev/null) || break; " +
            "case \"\$u\" in $r/*) t=\"\$u\" ;; /*) t=$r\"\$u\" ;; *) t=\"\${t%/*}/\$u\" ;; esac; " +
            "i=\$((i + 1)); done; " +
            "[ -f \"\$t\" ] || continue; " +
            "$cp -p \"\$t\" \"\$f.l2s-tmp\" 2>/dev/null && $mv -f \"\$f.l2s-tmp\" \"\$f\"; " +
            "done; " +
            "if [ -z \"\$($find $r -xdev -type l 2>/dev/null | while IFS= read -r f; do " +
            "case \"\$f\" in $store/*) continue ;; esac; " +
            "t=\$($readlink \"\$f\" 2>/dev/null) || continue; " +
            "case \"\$t\" in $store/*) echo x; break ;; esac; done)\" ]; then $rm -rf $store; fi; fi"
    }
}

/**
 * A bind mount created under a shared mount propagates to every peer, including
 * init's namespace, and outlives the engine. True when the mount that contains
 * [rootfsPath] (the longest matching mountpoint) is shared, or no mount covers
 * the path at all (unknown layout: stay conservative and use root PRoot).
 */
internal fun mountContainingIsShared(rootfsPath: String, mountInfo: String): Boolean {
    var bestLength = -1
    var shared = true
    for (line in mountInfo.lineSequence()) {
        val fields = line.split(' ')
        if (fields.size < 6) continue
        val mountPoint = unescapeMountPath(fields[4]).trimEnd('/').ifEmpty { "/" }
        if (mountPoint != "/" && rootfsPath != mountPoint && !rootfsPath.startsWith("$mountPoint/")) continue
        if (mountPoint.length <= bestLength) continue
        bestLength = mountPoint.length
        val optionalEnd = fields.indexOf("-").let { if (it < 0) fields.size else it }
        shared = (6 until optionalEnd).any { fields[it].startsWith("shared:") }
    }
    return bestLength < 0 || shared
}

private val mountOctal = Regex("""\\([0-7]{3})""")

private fun unescapeMountPath(value: String): String =
    mountOctal.replace(value) { it.groupValues[1].toInt(8).toChar().toString() }
