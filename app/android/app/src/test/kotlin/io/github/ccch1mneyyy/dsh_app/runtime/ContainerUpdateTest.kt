package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.ContextWrapper
import java.io.File
import java.nio.file.Files
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

class ContainerUpdateTest {
    private val files = Files.createTempDirectory("container-update-test").toFile()
    private val base = File(files, "runtime")
    private val abi = "arm64-v8a"
    private val oldBase = "a".repeat(64)
    private val newBase = "d".repeat(64)

    @After fun cleanup() { files.deleteRecursively() }

    private fun write(path: String, text: String) {
        val file = File(base, path)
        file.parentFile!!.mkdirs()
        file.writeText(text)
    }

    private fun info(version: String, baseId: String) = JSONObject()
        .put("runtimeVersion", version).put("abi", abi).put("ubuntuVersion", "24.04.5")
        .put("dshVersion", "0.3.0").put("nodeVersion", "24.22.3")
        .put("upgrade", JSONObject().put("schema", 1).put("baseId", baseId)
            .put("ubuntuVersion", "24.04.5").put("paths", JSONArray(ENGINE_PATHS)))
        .put("baseCompatibility", JSONObject().put("schema", 1)
            .put("osRelease", JSONObject().put("ID", "ubuntu").put("VERSION_ID", "24.04"))
            .put("python3Sha256", JSONObject.NULL))

    private fun tarEntry(name: String, data: ByteArray): ByteArray {
        val header = ByteArray(512)
        name.toByteArray().copyInto(header, 0)
        "0000644\u0000".toByteArray().copyInto(header, 100)
        "%011o\u0000".format(data.size).toByteArray().copyInto(header, 124)
        header[156] = '0'.code.toByte()
        "ustar\u0000".toByteArray().copyInto(header, 257)
        return header + data + ByteArray((512 - data.size % 512) % 512)
    }

    private fun tar(name: String, entries: Map<String, String>): File {
        var bytes = ByteArray(0)
        for ((path, text) in entries) bytes += tarEntry(path, text.toByteArray())
        bytes += ByteArray(1024)
        return File(files, name).also { it.writeBytes(bytes) }
    }

    private fun installed() {
        write("rootfs/etc/dsh-app/runtime.json", info("old", oldBase).toString())
        write("rootfs/etc/os-release", "ID=ubuntu\nVERSION_ID=24.04\n")
        write("rootfs/root/workspace/notes.txt", "user notes")
        write("rootfs/var/lib/dpkg/status", "Package: git\nStatus: install ok installed\n\n")
        write("rootfs/usr/share/old-apt", "old package")
        write("rootfs.version", "old")
    }

    private fun manifest(version: String) = RuntimeManifest(
        runtimeVersion = version, abi = abi,
        archives = listOf(RuntimeArchive("engine-arm64-v8a.tar.xz", 1L, null, 1024L)),
        dshVersion = "0.3.0", nodeVersion = "24.22.3",
        launchArgv = emptyList(), launchEnv = emptyMap(), raw = info("old", oldBase),
    )

    private fun installer() = RuntimeInstaller(
        object : ContextWrapper(null) { override fun getFilesDir(): File = files },
        manifest("old"), onLog = {}, sync = {},
    )

    @Test fun containerUpdateReplacesTheBaseButCarriesRootAndBecomesCurrent() {
        installed()
        val baseArchive = tar("base.tar", mapOf(
            "etc/os-release" to "ID=ubuntu\nVERSION_ID=24.04\n",
            "usr/share/new-base" to "new base",
        ))
        val engineArchive = tar("engine.tar", mapOf(
            "etc/dsh-app/runtime.json" to info("new", newBase).toString(),
            "opt/dsh/version" to "new engine",
        ))

        val record = installer().installContainer(baseArchive, engineArchive, "new", abi, 4)
        assertEquals(4L, record.sequence)
        assertEquals(newBase, record.baseId)
        assertEquals("new", File(base, "rootfs.version").readText())
        assertEquals("new base", File(base, "rootfs/usr/share/new-base").readText())
        assertEquals("new engine", File(base, "rootfs/opt/dsh/version").readText())
        assertEquals("user notes", File(base, "rootfs/root/workspace/notes.txt").readText())
        assertFalse(File(base, "rootfs/usr/share/old-apt").exists())
        assertFalse(File(base, "staging").exists())
        assertFalse(File(base, "engine.update.json").exists())
        assertTrue(File(base, "rootfs/root/.dsh/container-backup/apt-packages.txt").readText().contains("git"))
        assertTrue(File(base, "rootfs.old").isDirectory)
        assertTrue(containerRollbackAvailable(base))
        assertEquals(record, readContainerUpdateRecord(base))
        assertTrue(installer().isCurrent())
        assertFalse(RuntimeInstaller(
            object : ContextWrapper(null) { override fun getFilesDir(): File = files },
            manifest("next"), onLog = {}, sync = {},
        ).isCurrent())
    }

    @Test fun rollbackRestoresThePreviousTreeAndCarriesTheCurrentRoot() {
        installed()
        val baseArchive = tar("base.tar", mapOf(
            "etc/os-release" to "ID=ubuntu\nVERSION_ID=24.04\n",
            "usr/share/new-base" to "new base",
        ))
        val engineArchive = tar("engine.tar", mapOf(
            "etc/dsh-app/runtime.json" to info("new", newBase).toString(),
            "opt/dsh/version" to "new engine",
        ))
        installer().installContainer(baseArchive, engineArchive, "new", abi, 4)
        File(base, "rootfs/root/after-update.txt").writeText("after")

        val state = installer().rollbackContainer()

        assertEquals("old", state.previousVersion)
        assertEquals("old", File(base, "rootfs.version").readText())
        assertTrue(File(base, "rootfs/usr/share/old-apt").isFile)
        assertFalse(File(base, "rootfs/usr/share/new-base").exists())
        assertEquals("after", File(base, "rootfs/root/after-update.txt").readText())
        assertEquals("user notes", File(base, "rootfs/root/workspace/notes.txt").readText())
        assertNull(readContainerUpdateRecord(base))
        assertNull(readContainerRollbackState(base))
        assertFalse(File(base, "rootfs.old").exists())
        assertFalse(containerRollbackAvailable(base))
    }

    @Test fun aWrongVersionLeavesTheOldContainerIntact() {
        installed()
        val baseArchive = tar("base.tar", mapOf("etc/os-release" to "ID=ubuntu\nVERSION_ID=24.04\n"))
        val engineArchive = tar("engine.tar", mapOf(
            "etc/dsh-app/runtime.json" to info("other", newBase).toString(),
        ))
        val error = assertThrows(RuntimeUpgradeBlocked::class.java) {
            installer().installContainer(baseArchive, engineArchive, "new", abi, 4)
        }
        assertEquals("runtime_upgrade_blocked:manifest", error.message)
        assertEquals("old", File(base, "rootfs.version").readText())
        assertEquals("user notes", File(base, "rootfs/root/workspace/notes.txt").readText())
        assertNull(readContainerUpdateRecord(base))
        assertFalse(File(base, "staging").exists())
    }

    @Test fun recordRoundTripsAndMalformedRecordsAreIgnored() {
        base.mkdirs()
        val record = ContainerUpdateRecord(4, "new", newBase, "old")
        writeContainerUpdateRecord(base, record, syncDirectory = {})
        assertEquals(record, readContainerUpdateRecord(base))
        write("container.update.json", JSONObject().put("schema", 1).put("sequence", 0)
            .put("runtimeVersion", "new").put("baseId", newBase).put("bundledVersion", "old").toString())
        assertNull(readContainerUpdateRecord(base))
        write("container.update.json", "{not json")
        assertNull(readContainerUpdateRecord(base))
    }
}
