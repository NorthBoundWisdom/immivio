package org.vrpassthroughplayer.plugin

import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.storage.StorageManager
import android.provider.Settings
import java.io.File
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

internal object LocalStorageVolumePolicy {
    fun readOnlyPath(path: String, volumes: List<Pair<String, Boolean>>): Boolean {
        val candidate = File(path).canonicalPath.replace('\\', '/')
        return volumes.any { (location, removable) ->
            if (!removable || location.startsWith("content://")) return@any false
            val root = File(location).canonicalPath.replace('\\', '/').trimEnd('/')
            candidate == root || candidate.startsWith("$root/")
        }
    }

    fun publicDirectory(directory: String?): Boolean =
        directory != null &&
            directory.startsWith("/storage/") &&
            directory.split('/').none { it == "." || it == ".." }

    /** Null means untested, so first-time permission requests cannot change a public entry ID. */
    fun probeDirectoryReadability(
        directory: String?,
        removable: Boolean,
        permission: Boolean,
        probe: () -> Boolean,
    ): Boolean? = if (removable && publicDirectory(directory) && permission) probe() else null

    data class Access(val location: String, val documentOnly: Boolean)

    /** A UUID identifies a registered mounted volume, not a grant or a guessed filesystem path. */
    fun access(
        state: String,
        directory: String?,
        uuid: String?,
        removable: Boolean,
        directoryReadable: Boolean? = null,
    ): Access? {
        if (!mounted(state)) return null
        // A non-null StorageVolume.directory can still be a private /mnt/media_rw path.
        if (
            directory != null &&
                (!removable || (publicDirectory(directory) && directoryReadable != false))
        )
            return Access(directory, false)
        if (!removable || uuid == null || !Regex("[A-Za-z0-9-]{1,64}").matches(uuid)) return null
        val root = StorageDocumentPolicy.id("$uuid:")
        return Access(StorageDocumentPolicy.document(root, root), true)
    }

    /**
     * Pin missing/private-path entries only; a permission-dependent probe failure is reversible.
     */
    class Discovery {
        private val documentRoots = mutableMapOf<String, Access>()

        @Synchronized
        fun select(
            state: String,
            directory: String?,
            uuid: String?,
            removable: Boolean,
            directoryReadable: Boolean? = null,
        ): Access? {
            val current =
                access(state, directory, uuid, removable, directoryReadable) ?: return null
            if (!removable || uuid == null) return current
            val key = uuid.lowercase(Locale.ROOT)
            if (current.documentOnly && !publicDirectory(directory))
                documentRoots.putIfAbsent(key, current)
            return documentRoots[key] ?: current
        }
    }

    fun mounted(state: String) = state == "mounted" || state == "mounted_ro"

    fun removable(removable: Boolean, primary: Boolean, emulated: Boolean) =
        removable && !primary && !emulated

    fun legacyCandidates(uuid: String?, appDirectories: List<String>): List<String> {
        val candidates = mutableListOf<String>()
        if (uuid != null && Regex("[A-Za-z0-9-]{1,64}").matches(uuid))
            candidates.add("/storage/$uuid")
        for (path in appDirectories) {
            val marker = path.indexOf("/Android/data/")
            if (marker > 0) candidates.add(path.substring(0, marker))
        }
        return candidates.distinct()
    }

    fun chooseDirectory(
        preferred: String?,
        fallbacks: List<String>,
        permission: Boolean,
        verified: (String) -> Boolean,
        readable: (String) -> Boolean,
    ): String? {
        if (preferred != null && (!permission || readable(preferred))) return preferred
        val valid = fallbacks.distinct().filter(verified)
        return if (!permission) preferred ?: valid.firstOrNull()
        else valid.firstOrNull(readable) ?: preferred ?: valid.firstOrNull()
    }

    // Third-party apps cannot call StorageManager.unmount. These open the system's own UI.
    fun openEjectSettings(launch: (String) -> Unit): Boolean {
        for (action in
            listOf(
                Settings.ACTION_MEMORY_CARD_SETTINGS,
                Settings.ACTION_INTERNAL_STORAGE_SETTINGS,
            )) {
            try {
                launch(action)
                return true
            } catch (_: Exception) {}
        }
        return false
    }
}

internal object LocalStorageVolumes {
    private val discovery = LocalStorageVolumePolicy.Discovery()

    fun roots(context: Context): JSONArray {
        val result = JSONArray()
        val manager = context.getSystemService(StorageManager::class.java) ?: return result
        for (volume in manager.storageVolumes) {
            if (!LocalStorageVolumePolicy.mounted(volume.state)) continue
            val preferred =
                if (Build.VERSION.SDK_INT >= 30) volume.directory
                else if (volume.isPrimary) Environment.getExternalStorageDirectory() else null
            val permission =
                LocalStoragePermissions.allFiles(
                    Build.VERSION.SDK_INT,
                    Build.VERSION.SDK_INT >= 30 && Environment.isExternalStorageManager(),
                    Build.VERSION.SDK_INT < 30 && Environment.isExternalStorageLegacy(),
                    context.checkSelfPermission(
                        android.Manifest.permission.READ_EXTERNAL_STORAGE
                    ) == android.content.pm.PackageManager.PERMISSION_GRANTED,
                )
            val candidates =
                LocalStorageVolumePolicy.legacyCandidates(
                    volume.uuid,
                    emptyList(),
                )
            val selected =
                LocalStorageVolumePolicy.chooseDirectory(
                    preferred?.absolutePath,
                    candidates,
                    permission,
                    verified = {
                        runCatching { manager.getStorageVolume(File(it)) == volume }
                            .getOrDefault(false)
                    },
                    readable = { File(it).isDirectory && File(it).canRead() },
                )
            val directory = selected?.let(::File)
            val removable =
                LocalStorageVolumePolicy.removable(
                    volume.isRemovable,
                    volume.isPrimary,
                    volume.isEmulated,
                )
            val readable =
                LocalStorageVolumePolicy.probeDirectoryReadability(
                    selected,
                    removable,
                    permission,
                ) {
                    directory?.isDirectory == true && directory.canRead()
                }
            val access =
                discovery.select(volume.state, selected, volume.uuid, removable, readable)
                    ?: continue
            result.put(
                JSONObject()
                    .put("id", access.location)
                    .put("title", volume.getDescription(context))
                    .put("container", true)
                    .put("volume", true)
                    .put("uuid", volume.uuid ?: "")
                    .put(
                        "removable",
                        LocalStorageVolumePolicy.removable(
                            volume.isRemovable,
                            volume.isPrimary,
                            volume.isEmulated,
                        ),
                    )
                    .put(
                        "read_only",
                        removable || volume.state == Environment.MEDIA_MOUNTED_READ_ONLY,
                    )
                    .put("document_only", access.documentOnly)
                    .put("readable", !access.documentOnly && directory?.canRead() == true)
                    .put(
                        "permission_needed",
                        access.documentOnly || (!permission && directory?.canRead() != true),
                    )
            )
        }
        return result
    }
}
