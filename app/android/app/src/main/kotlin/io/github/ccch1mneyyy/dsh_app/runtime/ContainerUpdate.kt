package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.nio.file.StandardOpenOption
import org.json.JSONObject

/**
 * A manual container (base + engine) update record, runtime/container.update.json.
 * The installed tree no longer matches the APK's base; [bundledVersion] ties the
 * record to the APK runtime that was present when it was written, so a new APK
 * still gets to replace the container with its own bundled runtime.
 */
internal data class ContainerUpdateRecord(
    val sequence: Long,
    val runtimeVersion: String,
    val baseId: String,
    val bundledVersion: String,
)

internal const val CONTAINER_UPDATE_FILE = "container.update.json"
internal const val CONTAINER_ROLLBACK_FILE = "container.previous.json"

private val CONTAINER_UPDATE_VERSION = Regex("[A-Za-z0-9._-]+")
private val CONTAINER_UPDATE_BASE_ID = Regex("[a-f0-9]{64}")

internal fun readContainerUpdateRecord(base: File): ContainerUpdateRecord? {
    val file = File(base, CONTAINER_UPDATE_FILE)
    if (!file.isFile) return null
    return try {
        val json = JSONObject(file.readText())
        if (json.optInt("schema") != 1) return null
        val record = ContainerUpdateRecord(
            sequence = json.getLong("sequence"),
            runtimeVersion = json.getString("runtimeVersion"),
            baseId = json.getString("baseId"),
            bundledVersion = json.getString("bundledVersion"),
        )
        if (record.sequence <= 0 || !CONTAINER_UPDATE_VERSION.matches(record.runtimeVersion) ||
            !CONTAINER_UPDATE_BASE_ID.matches(record.baseId) || record.bundledVersion.isEmpty()
        ) return null
        record
    } catch (_: Exception) {
        null
    }
}

internal fun writeContainerUpdateRecord(
    base: File,
    record: ContainerUpdateRecord,
    syncDirectory: (File) -> Unit,
) {
    val temp = File(base, "$CONTAINER_UPDATE_FILE.next")
    Files.deleteIfExists(temp.toPath())
    FileOutputStream(temp).use { out ->
        out.write(
            JSONObject()
                .put("schema", 1)
                .put("sequence", record.sequence)
                .put("runtimeVersion", record.runtimeVersion)
                .put("baseId", record.baseId)
                .put("bundledVersion", record.bundledVersion)
                .toString()
                .toByteArray(Charsets.UTF_8),
        )
        out.fd.sync()
    }
    Files.move(temp.toPath(), File(base, CONTAINER_UPDATE_FILE).toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
    syncDirectory(base)
}

internal fun clearContainerUpdateRecord(base: File, syncDirectory: (File) -> Unit = {}) {
    if (Files.deleteIfExists(File(base, CONTAINER_UPDATE_FILE).toPath())) syncDirectory(base)
}

/**
 * State kept after a container update so the previous base/engine can be
 * restored. Its /root was carried into the new tree, so rollback carries the
 * current /root into the previous tree instead of resurrecting old user data.
 */
internal data class ContainerRollbackState(
    val previousVersion: String,
    val previousBaseId: String,
    val previousContainerRecord: ContainerUpdateRecord?,
    val previousEngineRecord: EngineUpdateRecord?,
    val newVersion: String,
    val newBaseId: String,
)

internal fun readContainerRollbackState(base: File): ContainerRollbackState? {
    val file = File(base, CONTAINER_ROLLBACK_FILE)
    if (!file.isFile) return null
    return try {
        val json = JSONObject(file.readText())
        if (json.optInt("schema") != 1) return null
        val state = ContainerRollbackState(
            previousVersion = json.getString("previousVersion"),
            previousBaseId = json.getString("previousBaseId"),
            previousContainerRecord = json.optJSONObject("previousContainerRecord")?.let(::containerRecord),
            previousEngineRecord = json.optJSONObject("previousEngineRecord")?.let(::engineRecord),
            newVersion = json.getString("newVersion"),
            newBaseId = json.getString("newBaseId"),
        )
        if (!CONTAINER_UPDATE_VERSION.matches(state.previousVersion) ||
            !CONTAINER_UPDATE_VERSION.matches(state.newVersion) ||
            !CONTAINER_UPDATE_BASE_ID.matches(state.previousBaseId) ||
            !CONTAINER_UPDATE_BASE_ID.matches(state.newBaseId)
        ) return null
        state
    } catch (_: Exception) {
        null
    }
}

private fun containerRecord(json: JSONObject): ContainerUpdateRecord? = try {
    ContainerUpdateRecord(
        sequence = json.getLong("sequence"),
        runtimeVersion = json.getString("runtimeVersion"),
        baseId = json.getString("baseId"),
        bundledVersion = json.getString("bundledVersion"),
    ).takeIf { it.sequence > 0 }
} catch (_: Exception) {
    null
}

private fun engineRecord(json: JSONObject): EngineUpdateRecord? = try {
    EngineUpdateRecord(
        sequence = json.getLong("sequence"),
        runtimeVersion = json.getString("runtimeVersion"),
        baseId = json.getString("baseId"),
        bundledVersion = json.getString("bundledVersion"),
    )
} catch (_: Exception) {
    null
}

internal fun writeContainerRollbackState(
    base: File,
    state: ContainerRollbackState,
    syncDirectory: (File) -> Unit,
) {
    val temp = File(base, "$CONTAINER_ROLLBACK_FILE.next")
    Files.deleteIfExists(temp.toPath())
    val json = JSONObject()
        .put("schema", 1)
        .put("previousVersion", state.previousVersion)
        .put("previousBaseId", state.previousBaseId)
        .put("newVersion", state.newVersion)
        .put("newBaseId", state.newBaseId)
    state.previousContainerRecord?.let {
        json.put(
            "previousContainerRecord",
            JSONObject()
                .put("sequence", it.sequence)
                .put("runtimeVersion", it.runtimeVersion)
                .put("baseId", it.baseId)
                .put("bundledVersion", it.bundledVersion),
        )
    }
    state.previousEngineRecord?.let {
        json.put(
            "previousEngineRecord",
            JSONObject()
                .put("sequence", it.sequence)
                .put("runtimeVersion", it.runtimeVersion)
                .put("baseId", it.baseId)
                .put("bundledVersion", it.bundledVersion),
        )
    }
    FileOutputStream(temp).use { out ->
        out.write(json.toString().toByteArray(Charsets.UTF_8))
        out.fd.sync()
    }
    Files.move(temp.toPath(), File(base, CONTAINER_ROLLBACK_FILE).toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
    syncDirectory(base)
}

internal fun clearContainerRollbackState(base: File, syncDirectory: (File) -> Unit = {}) {
    if (Files.deleteIfExists(File(base, CONTAINER_ROLLBACK_FILE).toPath())) syncDirectory(base)
}

internal fun containerRollbackAvailable(base: File): Boolean =
    readContainerRollbackState(base) != null && File(base, "rootfs.old").isDirectory

/** Save the package lists in /root before the base is replaced, so they survive the carry. */
private fun writePackageBackups(rootfs: File) {
    val dir = File(rootfs, "root/.dsh/container-backup")
    if (!dir.mkdirs() && !dir.isDirectory) return
    val status = File(rootfs, "var/lib/dpkg/status")
    if (status.isFile) {
        val apt = status.readText().split(Regex("\\n\\s*\\n")).mapNotNull { block ->
            val lines = block.lines()
            if (lines.none { it == "Status: install ok installed" }) return@mapNotNull null
            lines.firstOrNull { it.startsWith("Package: ") }?.removePrefix("Package: ")?.trim()
        }.distinct().sorted()
        File(dir, "apt-packages.txt").writeText(apt.joinToString("\n").plus("\n"))
    }
    val pip = mutableListOf<String>()
    for (root in listOf("opt/python/lib", "usr/local/lib")) {
        File(rootfs, root).listFiles()?.filter { it.name.startsWith("python") }?.forEach { py ->
            for (sub in listOf("site-packages", "dist-packages")) {
                File(py, sub).listFiles()?.forEach { entry ->
                    val name = entry.name.removeSuffix(".dist-info").removeSuffix(".egg-info")
                    if (entry.name.endsWith(".dist-info") || entry.name.endsWith(".egg-info")) pip.add(name)
                }
            }
        }
    }
    File(dir, "pip-packages.txt").writeText(pip.distinct().sorted().joinToString("\n").plus("\n"))
    File(dir, "README.txt").writeText(
        "Package lists saved before a container update.\n" +
            "apt: sudo xargs apt-get install -y < /root/.dsh/container-backup/apt-packages.txt\n" +
            "pip: sudo pip install -r /root/.dsh/container-backup/pip-packages.txt (names only; versions may need pinning)\n",
    )
}

/**
 * Restores the previous base/engine tree while carrying the current /root.
 * The caller must have stopped the engine and must have no pending install.
 */
internal fun rollbackContainer(
    base: File,
    sync: () -> Unit = ::syncFilesystems,
    syncDirectory: (File) -> Unit = { dir ->
        FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) }
    },
): ContainerRollbackState {
    val state = readContainerRollbackState(base) ?: throw RuntimeUpgradeBlocked("rollback")
    val rootfs = File(base, "rootfs")
    val old = File(base, "rootfs.old")
    val carry = File(base, "home.carry")
    val temp = File(base, "rootfs.rollback")
    if (!old.isDirectory) throw RuntimeUpgradeBlocked("rollback")
    val currentVersion = runCatching {
        readRuntimeInfo(rootfs).optString("runtimeVersion")
    }.getOrNull()
    if (currentVersion != state.newVersion) throw RuntimeUpgradeBlocked("rollback")
    EngineUpgrade(base, sync, syncDirectory).recover()
    if (carry.exists()) throw RuntimeUpgradeBlocked("rollback")
    val home = File(rootfs, "root")
    if (home.isDirectory && !home.renameTo(carry)) throw RuntimeUpgradeBlocked("rollback")
    temp.deleteRecursivelySafely()
    if (!rootfs.renameTo(temp)) {
        if (carry.exists()) carry.renameTo(home)
        throw RuntimeUpgradeBlocked("rollback")
    }
    if (!old.renameTo(rootfs)) {
        temp.renameTo(rootfs)
        if (carry.exists()) carry.renameTo(home)
        throw RuntimeUpgradeBlocked("rollback")
    }
    if (carry.exists()) {
        val newHome = File(rootfs, "root")
        newHome.deleteRecursivelySafely()
        if (!carry.renameTo(newHome)) throw RuntimeUpgradeBlocked("rollback")
    }
    publishRuntimeVersion(base, state.previousVersion, syncDirectory)
    temp.deleteRecursivelySafely()
    clearEngineUpdateRecord(base, syncDirectory)
    state.previousEngineRecord?.let { writeEngineUpdateRecord(base, it, syncDirectory) }
    clearContainerUpdateRecord(base, syncDirectory)
    state.previousContainerRecord?.let { writeContainerUpdateRecord(base, it, syncDirectory) }
    clearContainerRollbackState(base, syncDirectory)
    sync()
    return state
}

/** The installed container update still describes this APK's runtime lineage. */
internal fun containerUpdateIsCurrent(base: File, manifest: RuntimeManifest, installedVersion: String): Boolean {
    val record = readContainerUpdateRecord(base) ?: return false
    val installedBaseId = runCatching {
        readRuntimeInfo(File(base, "rootfs")).optJSONObject("upgrade")?.optString("baseId")
    }.getOrNull()
    return record.runtimeVersion == installedVersion && record.baseId == installedBaseId &&
        record.bundledVersion == manifest.runtimeVersion
}

/**
 * Replaces the whole rootfs with a downloaded base + engine pair. The user's
 * /root is carried by [activateRootfs]; apt/pip packages outside /root are not.
 * The caller must have stopped the engine and must have checked that no
 * conversation is running. Both archives are app-private downloaded files.
 */
internal fun installContainerArchives(
    base: File,
    baseArchive: File,
    engineArchive: File,
    runtimeVersion: String,
    abi: String,
    sequence: Long,
    bundledVersion: String,
    onProgress: (Long, Long) -> Unit = { _, _ -> },
    sync: () -> Unit = ::syncFilesystems,
    syncDirectory: (File) -> Unit = { dir ->
        FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) }
    },
): ContainerUpdateRecord {
    if (sequence <= 0 || !CONTAINER_UPDATE_VERSION.matches(runtimeVersion)) throw RuntimeUpgradeBlocked("manifest")
    if (!baseArchive.isFile || !engineArchive.isFile) throw RuntimeUpgradeBlocked("manifest")
    val staging = File(base, "staging")
    // Finish a pending engine transaction before replacing the tree it lives in.
    EngineUpgrade(base, sync, syncDirectory).recover()
    val previousRootfs = File(base, "rootfs")
    if (!previousRootfs.isDirectory) throw RuntimeUpgradeBlocked("not_installed")
    val previousInfo = runCatching { readRuntimeInfo(previousRootfs) }.getOrNull()
        ?: throw RuntimeUpgradeBlocked("not_installed")
    val previousVersion = previousInfo.optString("runtimeVersion")
    val previousBaseId = previousInfo.optJSONObject("upgrade")?.optString("baseId").orEmpty()
    if (!CONTAINER_UPDATE_VERSION.matches(previousVersion) ||
        !CONTAINER_UPDATE_BASE_ID.matches(previousBaseId)
    ) throw RuntimeUpgradeBlocked("manifest")
    val previousContainerRecord = readContainerUpdateRecord(base)
    val previousEngineRecord = readEngineUpdateRecord(base)
    writePackageBackups(previousRootfs)
    staging.deleteRecursivelySafely()
    staging.mkdirs()
    return try {
        val total = baseArchive.length() + engineArchive.length()
        var done = 0L
        for ((index, archive) in listOf(baseArchive, engineArchive).withIndex()) {
            val size = archive.length()
            TarExtractor(staging, cleanTarget = index == 0, onProgress = { read ->
                onProgress(done + read, total)
            }).extract(FileInputStream(archive), archive.name)
            done += size
        }
        onProgress(total, total)
        val raw = try {
            JSONObject(File(staging, "etc/dsh-app/runtime.json").readText())
        } catch (_: Exception) {
            throw RuntimeUpgradeBlocked("manifest")
        }
        if (raw.optString("runtimeVersion") != runtimeVersion || raw.optString("abi") != abi) {
            throw RuntimeUpgradeBlocked("manifest")
        }
        checkLayeredFirstInstall(staging, raw, runtimeVersion, abi)
        activateRootfs(base, runtimeVersion, keep = null, dropKept = false, sync = sync, keepOld = true)
        clearEngineUpdateRecord(base, syncDirectory)
        val baseId = raw.optJSONObject("upgrade")?.optString("baseId") ?: throw RuntimeUpgradeBlocked("manifest")
        writeContainerRollbackState(
            base,
            ContainerRollbackState(
                previousVersion = previousVersion,
                previousBaseId = previousBaseId,
                previousContainerRecord = previousContainerRecord,
                previousEngineRecord = previousEngineRecord,
                newVersion = runtimeVersion,
                newBaseId = baseId,
            ),
            syncDirectory,
        )
        val record = ContainerUpdateRecord(sequence, runtimeVersion, baseId, bundledVersion)
        writeContainerUpdateRecord(base, record, syncDirectory)
        record
    } finally {
        staging.deleteRecursivelySafely()
    }
}
