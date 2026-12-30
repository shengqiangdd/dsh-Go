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
 * The engine-layer update record (runtime/engine.update.json), written after an
 * engine-only update: an archive that replaces only the paths in [ENGINE_PATHS]
 * while the base layer (Ubuntu, Python, user packages) stays what the APK shipped.
 *
 * [bundledVersion] is the APK's manifest runtimeVersion at the time of the
 * update. When a new APK changes that, the record no longer describes the
 * installed engine and [RuntimeInstaller.isCurrent] falls back to the APK.
 */
internal data class EngineUpdateRecord(
    val sequence: Long,
    val runtimeVersion: String,
    val baseId: String,
    val bundledVersion: String,
)

internal const val ENGINE_UPDATE_FILE = "engine.update.json"

private val ENGINE_UPDATE_VERSION = Regex("[A-Za-z0-9._-]+")
private val ENGINE_UPDATE_BASE_ID = Regex("[a-f0-9]{64}")

internal fun readEngineUpdateRecord(base: File): EngineUpdateRecord? {
    val file = File(base, ENGINE_UPDATE_FILE)
    if (!file.isFile) return null
    return try {
        val json = JSONObject(file.readText())
        if (json.optInt("schema") != 1) return null
        val record = EngineUpdateRecord(
            sequence = json.getLong("sequence"),
            runtimeVersion = json.getString("runtimeVersion"),
            baseId = json.getString("baseId"),
            bundledVersion = json.getString("bundledVersion"),
        )
        if (record.sequence <= 0 || !ENGINE_UPDATE_VERSION.matches(record.runtimeVersion) ||
            !ENGINE_UPDATE_BASE_ID.matches(record.baseId) || record.bundledVersion.isEmpty()
        ) return null
        record
    } catch (_: Exception) {
        null
    }
}

internal fun writeEngineUpdateRecord(
    base: File,
    record: EngineUpdateRecord,
    syncDirectory: (File) -> Unit,
) {
    val temp = File(base, "$ENGINE_UPDATE_FILE.next")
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
    Files.move(temp.toPath(), File(base, ENGINE_UPDATE_FILE).toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
    syncDirectory(base)
}

internal fun clearEngineUpdateRecord(base: File, syncDirectory: (File) -> Unit = {}) {
    if (Files.deleteIfExists(File(base, ENGINE_UPDATE_FILE).toPath())) syncDirectory(base)
}

/** The installed engine is an engine-layer update that still matches this APK's base. */
internal fun engineUpdateIsCurrent(base: File, manifest: RuntimeManifest, installedVersion: String): Boolean {
    val record = readEngineUpdateRecord(base) ?: return false
    val container = readContainerUpdateRecord(base)
    val expectedBaseId = container?.baseId ?: manifest.raw.optJSONObject("upgrade")?.optString("baseId") ?: return false
    val installedBaseId = runCatching {
        readRuntimeInfo(File(base, "rootfs")).optJSONObject("upgrade")?.optString("baseId")
    }.getOrNull()
    return record.runtimeVersion == installedVersion && record.baseId == expectedBaseId &&
        record.baseId == installedBaseId &&
        record.bundledVersion == manifest.runtimeVersion
}

/**
 * Installs an engine-layer archive (schema 2 `layers.engine`).
 *
 * Only the engine paths are replaced, through the same forward-only transaction
 * as an APK runtime upgrade ([EngineUpgrade]). The caller must have stopped the
 * engine and must confirm that no conversation is running: this function has no
 * way to know about Flutter state.
 *
 * The archive is extracted into `staging`, its `etc/dsh-app/runtime.json` is
 * checked against this APK's base (`checkEngineCompatibility`), and only then is
 * the transaction committed. On success `rootfs.version` names [runtimeVersion]
 * and the [EngineUpdateRecord] makes [RuntimeInstaller.isCurrent] true.
 */
internal fun installEngineUpdateArchive(
    base: File,
    archive: File,
    runtimeVersion: String,
    abi: String,
    sequence: Long,
    expectedBaseId: String,
    bundledVersion: String,
    onProgress: (Long, Long) -> Unit = { _, _ -> },
    sync: () -> Unit = ::syncFilesystems,
    syncDirectory: (File) -> Unit = { dir ->
        FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) }
    },
): EngineUpdateRecord {
    if (sequence <= 0 || !ENGINE_UPDATE_VERSION.matches(runtimeVersion)) throw RuntimeUpgradeBlocked("manifest")
    val staging = File(base, "staging")
    // A transaction left by an interrupted update owns its payload outside staging.
    EngineUpgrade(base, sync, syncDirectory).recover()
    staging.deleteRecursivelySafely()
    staging.mkdirs()
    return try {
        val total = archive.length()
        TarExtractor(staging, cleanTarget = true, onProgress = { read -> onProgress(read, total) })
            .extract(FileInputStream(archive), archive.name)
        val raw = try {
            JSONObject(File(staging, "etc/dsh-app/runtime.json").readText())
        } catch (_: Exception) {
            throw RuntimeUpgradeBlocked("manifest")
        }
        if (raw.optString("runtimeVersion") != runtimeVersion) throw RuntimeUpgradeBlocked("manifest")
        val spec = checkEngineCompatibility(base, raw, runtimeVersion, abi)
        if (spec.baseId != expectedBaseId) throw RuntimeUpgradeBlocked("base")
        EngineUpgrade(base, sync, syncDirectory).activate(runtimeVersion, spec)
        val record = EngineUpdateRecord(sequence, runtimeVersion, expectedBaseId, bundledVersion)
        writeEngineUpdateRecord(base, record, syncDirectory)
        record
    } finally {
        staging.deleteRecursivelySafely()
    }
}
