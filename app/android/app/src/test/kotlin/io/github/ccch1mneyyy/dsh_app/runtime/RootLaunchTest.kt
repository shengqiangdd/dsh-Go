package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

class RootLaunchTest {
    @Test fun wrapsEveryArgumentAndEnvironmentValueAsOneQuotedWord() {
        val command = RootLaunch.wrap(
            listOf("/data/app/lib/libproot.so", "--rootfs=/data/user/0/app/files/rootfs", "/usr/bin/env", "A=a b"),
            mapOf("PATH" to "/system/bin:/system/xbin", "TOKEN" to "it's-secret"),
            "/data/user/0/app/files",
        )

        assertEquals(3, command.size)
        assertEquals("-c", command[1])
        val script = command[2]
        assertTrue(script.startsWith("cd '/data/user/0/app/files' || exit 125; "))
        assertTrue(script.contains("export PATH='/system/bin:/system/xbin'; "))
        assertTrue(script.contains("export TOKEN='it'\\''s-secret'; "))
        assertTrue(script.contains("exec '/data/app/lib/libproot.so' '--rootfs=/data/user/0/app/files/rootfs' '/usr/bin/env' 'A=a b'"))
    }

    @Test fun skipsEnvironmentNamesTheShellCannotExport() {
        val script = RootLaunch.wrap(listOf("/bin/true"), mapOf("GOOD" to "1", "bad-name" to "2", "1BAD" to "3"), "/")
        assertTrue(script[2].contains("export GOOD='1';"))
        assertFalse(script[2].contains("bad-name"))
        assertFalse(script[2].contains("1BAD"))
    }

    @Test fun quoteHandlesEmptyAndApostrophes() {
        assertEquals("''", RootLaunch.quote(""))
        assertEquals("'a'\\''b'", RootLaunch.quote("a'b"))
    }

    @Test fun probeOnlyAcceptsUidZeroFromACompletedSu() {
        assertEquals(RootPermission.GRANTED, probePermission(0, "0\n", timedOut = false))
        assertEquals(RootPermission.DENIED, probePermission(0, "2000\n", timedOut = false))
        assertEquals(RootPermission.DENIED, probePermission(1, "0\n", timedOut = false))
        assertEquals(RootPermission.TIMED_OUT, probePermission(0, "0\n", timedOut = true))
    }

    @Test fun terminateRejectsAPathThatCouldBreakOutOfTheShellLiteral() {
        val bad = java.io.File("/data/user/0/app/files/it's-rootfs")
        assertFalse(RootLaunch.terminate(bad))
    }

    @Test fun terminateScriptMatchesOnlyThisRootfsAndEndsCleanly() {
        val script = RootLaunch.terminateScript("/data/user/0/app/files/rootfs")
        assertTrue(script.contains("rootfs='/data/user/0/app/files/rootfs'"))
        assertTrue(script.contains("readlink"))
        assertTrue(script.contains("proot"))
        assertTrue(script.contains("readlink \"/proc/\$p/root\""))
        assertTrue(script.contains("case \"\$exe\" in \"\$rootfs\"/*) return 0"))
        assertTrue(script.contains("--rootfs=\"\$rootfs\""))
        assertTrue(script.contains("= \"\$PPID\""))
        assertTrue(script.contains("grep -lF \"DSH_GO_RUNTIME_ROOT=\$rootfs\" /proc/[0-9]*/environ"))
        assertTrue(script.trimEnd().endsWith("exit 0"))
    }

    @Test fun generatedScriptsParseInPosixShell() {
        assumeTrue(File("/bin/sh").canExecute())
        val scripts = listOf(
            RootLaunch.wrap(listOf("/usr/bin/env", "sh", "-c", "echo hi"), mapOf("A" to "x y"), "/tmp").last(),
            RootLaunch.terminateScript("/data/user/0/app/files/rootfs"),
        )
        for (script in scripts) {
            val check = ProcessBuilder("/bin/sh", "-n").start()
            check.outputStream.use { it.write(script.toByteArray(Charsets.UTF_8)) }
            assertEquals(script, 0, check.waitFor())
        }
    }
}
