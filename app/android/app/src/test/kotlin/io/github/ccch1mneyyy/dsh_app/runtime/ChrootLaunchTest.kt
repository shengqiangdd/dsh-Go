package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class ChrootLaunchTest {
    private fun tempRootfs(): File = Files.createTempDirectory("chroot-rootfs").toFile().also {
        File(it, "usr/bin").mkdirs()
        File(it, "root").mkdirs()
    }

    @Test fun buildsAMountNamespaceThatBindsHostDirsAndEntersChroot() {
        val rootfs = tempRootfs()
        val plan = ChrootLaunch.plan(
            rootfs,
            listOf("/usr/bin/env", "-i", "HOME=/root", "/bin/sh", "-c", "exec /usr/local/bin/dsh web"),
            listOf(
                DirectLaunch.Mount("/dev", "/dev"),
                DirectLaunch.Mount("/dev/urandom", "/dev/random"),
                DirectLaunch.Mount("/proc", "/proc"),
                DirectLaunch.Mount("/sys", "/sys"),
                DirectLaunch.Mount("/storage/emulated/0", "/sdcard"),
                DirectLaunch.Mount(rootfs.path + "/var/lib/dsh-app/shm", "/dev/shm"),
            ),
            4242,
        )!!
        assertEquals("/system/bin/nsenter", plan[0])
        assertEquals("-t", plan[1])
        assertEquals("4242", plan[2])
        assertEquals("-m", plan[3])
        assertEquals("--", plan[4])
        assertEquals("/system/bin/unshare", plan[5])
        assertEquals("-m", plan[6])
        val script = plan.last()
        assertTrue(script.contains("/system/bin/mount -o bind '/proc' '${rootfs.canonicalPath}/proc'"))
        assertTrue(script.contains("/system/bin/mount -o bind '/storage/emulated/0' '${rootfs.canonicalPath}/sdcard'"))
        assertTrue(script.contains("exec /system/bin/chroot '${rootfs.canonicalPath}' '/usr/bin/env' '-i' 'HOME=/root'"))
        assertTrue(script.contains("'/bin/sh' '-c' 'exec /usr/local/bin/dsh web'"))
        assertFalse(script.contains("/dev/random"))
        assertFalse(script.contains("/dev/shm"))
    }

    @Test fun chrootScriptTurnsProotLinksIntoRealFilesAndDropsTheStore() {
        assumeTrue(File("/bin/sh").canExecute() && File("/usr/bin/find").canExecute())
        val rootfs = tempRootfs()
        val store = File(rootfs, "root/.l2s").apply { mkdirs() }
        val stored = File(store, ".l2s.hello0001.0001").apply { writeText("hello-l2s") }
        Files.createSymbolicLink(File(store, ".l2s.hello0001").toPath(), stored.toPath())
        val dir = File(rootfs, "root/.dsh/sessions/s1").apply { mkdirs() }
        val name = File(dir, "session.v4.jsonl.zstd").toPath()
        Files.createSymbolicLink(name, File(store, ".l2s.hello0001").toPath())
        val other = File(rootfs, "root/plain").toPath()
        Files.createSymbolicLink(other, File("/etc/hostname").toPath())

        val process = ProcessBuilder("/bin/sh", "-c", ChrootLaunch.l2sTidyScript(rootfs.path, "/usr/bin"))
            .redirectErrorStream(true).start()
        val out = process.inputStream.bufferedReader().readText()
        assertEquals(0, process.waitFor())
        assertEquals("", out)
        assertFalse(Files.isSymbolicLink(name))
        assertEquals("hello-l2s", File(dir, "session.v4.jsonl.zstd").readText())
        assertFalse(store.exists())
        assertTrue(Files.isSymbolicLink(other))
    }

    @Test fun refusesAGuestCommandWithoutEnv() {
        val rootfs = tempRootfs()
        assertNull(ChrootLaunch.plan(rootfs, listOf("/bin/sh", "-c", "true"), emptyList(), 4242))
    }

    @Test fun generatedMountScriptParsesInPosixShell() {
        assumeTrue(File("/bin/sh").canExecute())
        val rootfs = tempRootfs()
        val plan = ChrootLaunch.plan(
            rootfs,
            listOf("/usr/bin/env", "-i", "A=a b", "/bin/sh", "-c", "echo hi"),
            listOf(DirectLaunch.Mount("/sdcard", "/sdcard")),
            4242,
        )!!
        val check = ProcessBuilder("/bin/sh", "-n").start()
        check.outputStream.use { it.write(plan.last().toByteArray(Charsets.UTF_8)) }
        assertEquals(plan.last(), 0, check.waitFor())
    }

    @Test fun sharedMountCoveringTheRootfsBlocksChroot() {
        val rootfs = "/data/user/0/app/files/runtime/rootfs"
        val slave = "1 0 0:1 / / rw master:59 - f2fs /dev/x rw\n" +
            "2 1 0:2 / /data rw master:60 - f2fs /dev/y rw\n"
        val sharedData = "1 0 0:1 / / rw shared:1 - f2fs /dev/x rw\n" +
            "2 1 0:2 / /data rw shared:99 - f2fs /dev/y rw\n"
        val sharedElsewhere = "1 0 0:1 / / rw shared:1 - f2fs /dev/x rw\n" +
            "2 1 0:2 / /data rw master:60 - f2fs /dev/y rw\n" +
            "3 2 0:3 / /data/user rw shared:7 - tmpfs tmpfs rw\n"
        val deepestSlave = "1 0 0:1 / / rw shared:1 - f2fs /dev/x rw\n" +
            "2 1 0:2 / /data rw shared:99 - f2fs /dev/y rw\n" +
            "3 2 0:3 / /data/user rw master:61 - tmpfs tmpfs rw\n"

        assertFalse(mountContainingIsShared(rootfs, slave))
        assertTrue(mountContainingIsShared(rootfs, sharedData))
        assertTrue(mountContainingIsShared(rootfs, sharedElsewhere))
        assertFalse(mountContainingIsShared(rootfs, deepestSlave))
        assertTrue(mountContainingIsShared(rootfs, ""))
        assertFalse(mountContainingIsShared("/data/a b", "1 0 0:1 / / rw private - f2fs /dev/x rw\n"))
    }
}
