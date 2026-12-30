package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.ContextWrapper
import java.io.File
import java.nio.file.Files
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

class EngineUpdateTest {
    private val files = Files.createTempDirectory("engine-update-test").toFile()
    private val base = File(files, "runtime")
    private val abi = "arm64-v8a"
    private val baseId = "a".repeat(64)
    private val directories = setOf(
        "opt/dsh", "opt/node", "opt/dsh-go", "etc/dsh-app", "usr/local/lib/node_modules/pnpm",
    )

    @After fun cleanup() { files.deleteRecursively() }

    private fun write(path: String, text: String) {
        val file = File(base, path)
        file.parentFile!!.mkdirs()
        file.writeText(text)
    }

    private fun info(version: String, id: String = baseId) = JSONObject()
        .put("schema", 2).put("runtimeVersion", version).put("abi", abi).put("ubuntuVersion", "24.04.5")
        .put("upgrade", JSONObject().put("schema", 1).put("baseId", id)
            .put("ubuntuVersion", "24.04.5").put("paths", JSONArray(ENGINE_PATHS)))
        .put("baseCompatibility", JSONObject().put("schema", 1)
            .put("osRelease", JSONObject().put("ID", "ubuntu").put("VERSION_ID", "24.04"))
            .put("python3Sha256", JSONObject.NULL))

    private fun installed(version: String = "old") {
        for (path in ENGINE_PATHS) write("rootfs/$path" + if (path in directories) "/version" else "", "old engine")
        write("rootfs/etc/dsh-app/runtime.json", info(version).toString())
        write("rootfs/etc/os-release", "ID=ubuntu\nVERSION_ID=24.04\n")
        write("rootfs/root/workspace/notes.txt", "user notes")
        write("rootfs.version", version)
    }

    private fun tarEntry(name: String, data: ByteArray): ByteArray {
        val header = ByteArray(512)
        name.toByteArray().copyInto(header, 0)
        "0000644\u0000".toByteArray().copyInto(header, 100)
        "%011o\u0000".format(data.size).toByteArray().copyInto(header, 124)
        header[156] = '0'.code.toByte()
        "ustar\u0000".toByteArray().copyInto(header, 257)
        return header + data + ByteArray((512 - data.size % 512) % 512)
    }

    private fun archive(version: String = "new", info: JSONObject = info(version)): File {
        var tar = ByteArray(0)
        for (path in ENGINE_PATHS) {
            val name = if (path in directories) "$path/version" else path
            tar += tarEntry(name, "$version engine".toByteArray())
        }
        tar += tarEntry("etc/dsh-app/runtime.json", info.toString().toByteArray())
        tar += ByteArray(1024)
        return File(files, "engine-$version.tar").also { it.writeBytes(tar) }
    }

    private fun install(
        version: String = "new",
        archive: File = archive(version),
        expectedBaseId: String = baseId,
        sequence: Long = 7,
        bundledVersion: String = "old",
    ) = installEngineUpdateArchive(
        base = base, archive = archive, runtimeVersion = version, abi = abi,
        sequence = sequence, expectedBaseId = expectedBaseId,
        bundledVersion = bundledVersion, sync = {}, syncDirectory = {},
    )

    private fun manifest(version: String = "old") = RuntimeManifest(
        runtimeVersion = version, abi = abi,
        archives = listOf(RuntimeArchive("engine-arm64-v8a.tar.xz", 1L, null, 1024L)),
        dshVersion = "0.3.0", nodeVersion = "24.22.3",
        launchArgv = emptyList(), launchEnv = emptyMap(), raw = info(version),
    )

    @Test fun engineUpdateReplacesOnlyEnginePathsAndBecomesCurrent() {
        installed()
        val record = install()

        assertEquals(7L, record.sequence)
        assertEquals("new", File(base, "rootfs.version").readText())
        assertEquals("new engine", File(base, "rootfs/opt/dsh/version").readText())
        assertEquals("user notes", File(base, "rootfs/root/workspace/notes.txt").readText())
        assertFalse(File(base, "staging").exists())

        val stored = readEngineUpdateRecord(base)
        assertEquals(record, stored)
        assertTrue(engineUpdateIsCurrent(base, manifest("old"), "new"))
        assertFalse("a new APK's runtime is not this engine", engineUpdateIsCurrent(base, manifest("next"), "new"))
    }

    @Test fun installerIsCurrentAcceptsOnlyAnEngineUpdateForThisApk() {
        installed()
        install()
        val context = object : ContextWrapper(null) { override fun getFilesDir(): File = files }
        assertTrue(RuntimeInstaller(context, manifest("old"), onLog = {}, sync = {}).isCurrent())
        assertFalse(RuntimeInstaller(context, manifest("next"), onLog = {}, sync = {}).isCurrent())
    }

    @Test fun aNewApkOrAnotherBaseDoesNotReuseTheRecord() {
        installed()
        install()
        write("rootfs.version", "new")
        assertFalse(engineUpdateIsCurrent(base, manifest("old").copy(raw = info("old", id = "b".repeat(64))), "new"))
        write("rootfs.version", "other")
        assertFalse(engineUpdateIsCurrent(base, manifest("old"), "other"))
    }

    @Test fun wrongBaseIdIsRejectedBeforeChangingTheTree() {
        installed()
        val error = assertThrows(RuntimeUpgradeBlocked::class.java) { install(expectedBaseId = "b".repeat(64)) }
        assertEquals("runtime_upgrade_blocked:base", error.message)
        assertEquals("old", File(base, "rootfs.version").readText())
        assertEquals("old engine", File(base, "rootfs/opt/dsh/version").readText())
        assertNull(readEngineUpdateRecord(base))
    }

    @Test fun anArchiveForAnotherRuntimeVersionIsRejected() {
        installed()
        val error = assertThrows(RuntimeUpgradeBlocked::class.java) { install(version = "new", archive = archive("new", info("other"))) }
        assertEquals("runtime_upgrade_blocked:manifest", error.message)
        assertEquals("old", File(base, "rootfs.version").readText())
    }

    @Test fun recordRoundTripsAndMalformedRecordsAreIgnored() {
        base.mkdirs()
        val record = EngineUpdateRecord(7, "new", baseId, "old")
        writeEngineUpdateRecord(base, record, syncDirectory = {})
        assertEquals(record, readEngineUpdateRecord(base))

        write("engine.update.json", JSONObject().put("schema", 1).put("sequence", 0).put("runtimeVersion", "new")
            .put("baseId", baseId).put("bundledVersion", "old").toString())
        assertNull(readEngineUpdateRecord(base))

        write("engine.update.json", "{not json")
        assertNull(readEngineUpdateRecord(base))
    }

    @Test fun clearingTheRecordReturnsToTheApkVersionRule() {
        installed()
        install()
        assertTrue(engineUpdateIsCurrent(base, manifest("old"), "new"))
        clearEngineUpdateRecord(base)
        assertFalse(engineUpdateIsCurrent(base, manifest("old"), "new"))
        assertFalse(File(base, "engine.update.json").exists())
    }
}
