package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

class RootOwnershipTest {
    @Test fun scriptCoversEveryTreeAndReownsAnythingThatIsNotOurs() {
        val script = RootOwnership.script(
            listOf("/data/user/0/app/files/runtime/rootfs", "/data/user/0/app/cache/proot-tmp"),
            10613,
        )

        assertTrue(script.contains("for tree in '/data/user/0/app/files/runtime/rootfs' '/data/user/0/app/cache/proot-tmp'; do"))
        assertTrue(script.contains("owner_uid='10613'"))
        assertTrue(script.contains("owner='10613:10613'"))
        assertTrue(script.contains("find \"\$tree\" -xdev ! -user \"\$owner_uid\" -exec chown -h \"\$owner\" {} +") )
        // A chroot mount point can be un-chownable; it is detached best-effort
        // and must not fail the whole runtime install.
        assertTrue(script.contains("|| true"))
        assertTrue(script.contains("exit \"\$rc\""))
        // A missing tree must not abort the walk of the other one.
        assertTrue(script.contains("[ -d \"\$tree\" ] || continue"))
    }

    @Test fun scriptDetachesLeftoverMountsBeforeChowning() {
        val script = RootOwnership.script(
            listOf("/data/user/0/app/files", "/data/user/0/app/cache/proot-tmp"),
            10613,
            listOf("/data/user/0/app/files/runtime/rootfs"),
        )

        val unmount = script.indexOf("umount -l \"\$mnt\"")
        val chown = script.indexOf("find \"\$tree\"")
        assertTrue(unmount >= 0 && chown > unmount)
        assertTrue(script.contains("for root in '/data/user/0/app/files/runtime/rootfs'; do"))
        assertTrue(script.contains("case \"\$mnt\" in \"\$root\"/*)"))
        assertTrue(script.contains("done < /proc/mounts"))
        // Mounts that survive the best-effort detach are skipped by -xdev rather
        // than turning the whole ownership hand-back into a failure.
        assertFalse(script.contains("exit 1"))
        assertTrue(script.contains("-xdev ! -user"))
        assertNull(RootOwnership.scriptFor(listOf(File("/data/a")), 10613, listOf(File("relative"))))
    }

    @Test fun scriptRejectsPathsThatCannotBeQuotedAndAnUnprivilegedUid() {
        assertNull(RootOwnership.scriptFor(listOf(File("/data/user/0/app/files/it's-rootfs")), 10613))
        assertNull(RootOwnership.scriptFor(listOf(File("relative/rootfs")), 10613))
        assertNull(RootOwnership.scriptFor(emptyList(), 10613))
        for (uid in listOf(0, -1)) {
            assertFalse(runCatching { RootOwnership.script(listOf("/data"), uid) }.isSuccess)
        }
    }

    @Test fun generatedScriptParsesInPosixShell() {
        assumeTrue(File("/bin/sh").canExecute())
        val scripts = listOf(
            RootOwnership.script(listOf("/data/user/0/app/files/runtime/rootfs"), 10613),
            RootOwnership.script(
                listOf("/data/user/0/app/files/runtime/rootfs"),
                10613,
                listOf("/data/user/0/app/files/runtime/rootfs"),
            ),
            RootOwnership.script(listOf("/data/a", "/data/b c"), 1),
        )
        for (script in scripts) {
            val check = ProcessBuilder("/bin/sh", "-n").start()
            check.outputStream.use { it.write(script.toByteArray(Charsets.UTF_8)) }
            assertEquals(script, 0, check.waitFor())
        }
    }
}
