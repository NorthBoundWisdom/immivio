package org.vrpassthroughplayer.plugin

import android.app.Activity
import android.content.Context
import android.net.wifi.WifiManager
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONObject

/**
 * Library sources for the in-headset menu: local MediaStore, DLNA servers and SMB shares. Every
 * request returns an id at once; the result arrives as media_list(id, json) with {source, state:
 * ready|error|denied, entries|servers, error}.
 */
internal class MediaSources(
    private val host: () -> Activity?,
    private val emit: (Int, String) -> Unit,
) {
    private val ids = AtomicInteger()
    private val network = Executors.newSingleThreadExecutor { Thread(it, "QuestMediaNetwork") }
    private val smbListings =
        SmbBrowseRequests(
            stalled = { smb.retire(it) },
            emit = { id, json ->
                if (!stopped) emit(id, json)
            },
        )
    private val smbDiscoveries =
        SmbBrowseRequests(
            deadlineMs = 6_000,
            stalled = {},
            emit = { id, json ->
                if (!stopped) emit(id, json)
            },
        )
    private val local = LocalVideoLibrary(host, emit)
    @Volatile private var fileManagementEnabled = false

    fun setFileManagement(enabled: Boolean) {
        fileManagementEnabled = enabled
        local.setFileManagement(enabled)
    }

    private val dlna by lazy {
        val prefs =
            (context() ?: error("Activity unavailable")).getSharedPreferences(
                "dlna_sources",
                Context.MODE_PRIVATE,
            )
        DlnaLibrary(
            { prefs.getString("catalog", "").orEmpty() },
            {
                check(prefs.edit().putString("catalog", it).commit()) {
                    "Could not save DLNA server"
                }
            },
        )
    }
    @Volatile private var server: LocalStreamServer? = null
    private val smbOwner = lazy {
        SmbLibrary(context() ?: error("Activity unavailable")) { streams() }
    }
    private val smb by smbOwner
    private val externalStreams = ExternalPlaybackStreams(::streams)
    private val mediaServers = MediaServerLibrary(::context, ::streams, ::nextId, emit = emit)

    fun reportPlayback(json: String): Boolean = mediaServers.reportPlayback(json)

    fun pauseServerPlayback() = mediaServers.pausePlayback()

    fun serverRequest(json: String): Int = mediaServers.request(json)

    fun serverCancel(id: Int) = mediaServers.cancel(id)

    fun releaseMediaStream(uri: String) {
        ExternalPlaybackPending.leases.release(uri)
        mediaServers.release(uri)
        server?.revoke(uri)
    }

    private fun context(): Context? = host()?.applicationContext

    @Synchronized
    fun streams(): LocalStreamServer =
        server ?: LocalStreamServer { recordStreamConnections(it, "new_peak") }.also { server = it }

    fun recordStreamConnections() {
        server?.connectionCounts()?.let { recordStreamConnections(it, "export") }
    }

    private fun recordStreamConnections(
        counts: LocalStreamServer.ConnectionCounts,
        reason: String,
    ) {
        val app = context() ?: return
        val event = "loopback_connections"
        val details =
            JSONObject().put("active", counts.active).put("peak", counts.peak).put("reason", reason)
        val entry =
            JSONObject()
                .put("schema_version", 1)
                .put("event", event)
                .put("monotonic_us", System.nanoTime() / 1000)
                .put("unix_seconds", System.currentTimeMillis() / 1000.0)
                .put("details", details)
        runCatching {
            DiagnosticLogs.record(File(app.filesDir, "diagnostics"), event, entry.toString())
        }
    }

    fun nextId(): Int = ids.incrementAndGet()

    /** Main thread: may show the media permission request. path "" lists the storage volumes. */
    fun browseLocal(id: Int, path: String) = local.browse(id, path)

    /** Main thread: requests legacy read access or opens settings, emitting local_access events. */
    fun grantAllFiles() = local.grantAllFiles()

    fun refreshLocalStorage() = local.refreshStorage()

    fun openLocalEjectSettings(id: Int, path: String) = local.openEjectSettings(id, path)

    fun onPermissionResult(requestCode: Int, granted: Boolean) =
        local.onPermissionResult(requestCode, granted)

    @Volatile private var stopped = false

    init {
        DlnaClient.log = { android.util.Log.i("ImmivioDlna", it) }
    }

    fun dlnaDiscover(): Int =
        run("dlna") {
            val lock =
                (context()?.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
                    ?.createMulticastLock("QuestDlna")
            lock?.setReferenceCounted(false)
            runCatching { lock?.acquire() }
            try {
                JSONObject().put("servers", dlna.refresh())
            } finally {
                if (lock?.isHeld == true) lock.release()
            }
        }

    fun dlnaServers(): Int = run("dlna") { JSONObject().put("servers", dlna.servers()) }

    fun dlnaSave(json: String): Int =
        run("dlna") {
            JSONObject().put("saved_id", dlna.save(JSONObject(json))).put("servers", dlna.servers())
        }

    fun dlnaRemove(id: String): Int =
        run("dlna") {
            dlna.remove(id)
            JSONObject().put("servers", dlna.servers())
        }

    fun dlnaBrowse(serverId: String, objectId: String): Int =
        run("dlna") {
            JSONObject()
                .put("server_id", serverId)
                .put("object_id", objectId)
                .put("entries", dlna.browse(serverId, objectId.ifEmpty { "0" }))
        }

    fun smbServers(): Int = run("smb") { JSONObject().put("servers", smb.serversJson()) }

    fun smbDiscover(): Int {
        val id = nextId()
        fun result() = JSONObject().put("source", "smb")
        smbDiscoveries.submit(
            id,
            "",
            work = {
                val lock =
                    (context()?.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
                        ?.createMulticastLock("ImmivioSmb")
                lock?.setReferenceCounted(false)
                try {
                    lock?.acquire()
                    result().put("state", "ready").put("discovered", smb.discover()).toString()
                } catch (error: Exception) {
                    result()
                        .put("state", "error")
                        .put(
                            "error",
                            SmbClientPolicy.nameFailure(error)
                                ?: PlaybackErrors.safe(error.message).ifBlank { "SMB unavailable" },
                        )
                        .toString()
                } finally {
                    if (lock?.isHeld == true) lock.release()
                }
            },
            timeout = {
                result()
                    .put("state", "error")
                    .put("error", "SMB discovery timed out; try again")
                    .toString()
            },
        )
        return id
    }

    fun smbSave(request: String): Int =
        run("smb") {
            JSONObject()
                .put("saved_id", smb.save(JSONObject(request)))
                .put("servers", smb.serversJson())
        }

    fun smbRemove(id: String): Int =
        run("smb") {
            smb.remove(id)
            JSONObject().put("servers", smb.serversJson())
        }

    fun smbBrowse(serverId: String, path: String): Int {
        val id = nextId()
        fun result() =
            JSONObject().put("source", "smb").put("server_id", serverId).put("path", path)
        smbListings.submit(
            id,
            serverId,
            work = {
                val response =
                    try {
                        result()
                            .put("state", "ready")
                            .put("entries", smb.browse(serverId, path))
                            .put("servers", smb.serversJson())
                    } catch (error: Exception) {
                        result()
                            .put("state", "error")
                            .put(
                                "error",
                                SmbClientPolicy.nameFailure(error)
                                    ?: PlaybackErrors.safe(error.message).ifBlank {
                                        "SMB unavailable"
                                    },
                            )
                    }
                response.toString()
            },
            timeout = {
                result()
                    .put("state", "error")
                    .put("error", "SMB listing timed out; try again")
                    .toString()
            },
        )
        return id
    }

    fun renameFile(json: String, prepare: Boolean): Int {
        val id = nextId()
        network.execute {
            var request = JSONObject()
            val result =
                try {
                    request = JSONObject(json)
                    val uri = request.getString("uri")
                    check(fileManagementEnabled) { "File management is off" }
                    val result =
                        when {
                            uri.startsWith("file://") -> local.renameFile(request, prepare)
                            uri.startsWith("smb://") -> smb.renameFile(request, prepare)
                            else -> error("File deletion unavailable for this source")
                        }
                    if (!result.has("state")) result.put("state", "ready") else result
                } catch (error: Exception) {
                    JSONObject()
                        .put("state", "error")
                        .put("error", error.message ?: "Rename failed; check the folder")
                }
            if (!stopped)
                emit(
                    id,
                    result
                        .put("source", "file_rename")
                        .put("uri", request.optString("uri"))
                        .put("prepare", prepare)
                        .toString(),
                )
        }
        return id
    }

    fun deleteFile(json: String, inspect: Boolean = false, prepare: Boolean = false): Int {
        val id = nextId()
        network.execute {
            var request = JSONObject()
            var sent = false
            val result =
                try {
                    request = JSONObject(json)
                    val uri = request.getString("uri")
                    require(uri.startsWith("file://") || uri.startsWith("smb://"))
                    if (!inspect) check(fileManagementEnabled) { "File management is off" }
                    sent = !inspect && !prepare
                    val result =
                        when {
                            uri.startsWith("file://") -> local.deleteFile(request, inspect, prepare)
                            uri.startsWith("smb://") -> smb.deleteFile(request, inspect, prepare)
                            else -> error("File deletion unavailable for this source")
                        }
                    if (!result.has("state")) result.put("state", "ready") else result
                } catch (error: Exception) {
                    // A transport error after dispatch is ambiguous. Never silently resend a
                    // delete.
                    val smbError = error as? org.codelibs.jcifs.smb.impl.SmbException
                    val definite =
                        error.message != "Delete result needs checking" &&
                            (error is IllegalArgumentException ||
                                error is IllegalStateException ||
                                error is android.system.ErrnoException ||
                                smbError?.ntStatus in
                                    setOf(
                                        0xC0000022.toInt(),
                                        0xC0000043.toInt(),
                                        0xC0000121.toInt(),
                                        0xC00000BA.toInt(),
                                    ))
                    JSONObject()
                        .put("state", if (sent && !definite) "uncertain" else "error")
                        .put(
                            "error",
                            if (smbError != null && definite) "File deletion permission denied"
                            else if (definite) error.message ?: "File deletion failed"
                            else "Delete result needs checking",
                        )
                }
            if (!stopped)
                emit(
                    id,
                    result
                        .put("source", "file_delete")
                        .put("uri", request.optString("uri"))
                        .put("inspect", inspect)
                        .toString(),
                )
        }
        return id
    }

    /**
     * Resolve shortcuts on the playback worker, retaining the original URI for sidecars/history.
     */
    fun resolveShortcut(uri: String, external: Boolean = false): String {
        if (uri.startsWith("externalvideo://")) {
            val target = ExternalPlaybackPending.leases.target(uri)
            return if (StrmFile.location(target)) resolveShortcut(target, true) else uri
        }
        val app = context() ?: error("Activity unavailable")
        fun named(value: String): Boolean {
            if (StrmFile.location(value)) return true
            val parsed = android.net.Uri.parse(value)
            if (parsed.scheme != "content") return false
            return app.contentResolver
                .query(
                    parsed,
                    arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null,
                )
                ?.use {
                    it.moveToFirst() && StrmFile.named(it.getString(0).orEmpty())
                } ?: false
        }
        return StrmResolver(
                read = { value ->
                    val parsed = android.net.Uri.parse(value)
                    when (parsed.scheme) {
                        "http",
                        "https" -> StrmHttp.read(value)
                        "smb" -> {
                            val location = smb.stream(value)
                            try {
                                StrmDocument(StrmHttp.read(location).bytes, value)
                            } finally {
                                releaseMediaStream(location)
                            }
                        }
                        "file" ->
                            StrmDocument(
                                java.io.File(parsed.path ?: "").inputStream().use(StrmFile::read),
                                value,
                            )
                        "content" ->
                            StrmDocument(
                                (app.contentResolver.openInputStream(parsed)
                                        ?: throw StrmFailure("STRM_READ_FAILED"))
                                    .use(StrmFile::read),
                                value,
                            )
                        else -> throw StrmFailure("STRM_UNSUPPORTED_ADDRESS")
                    }
                },
                isStrm = ::named,
                mapTarget = { origin, target ->
                    if (external)
                        require(java.net.URI(target).scheme in setOf("http", "https", "smb")) {
                            "External STRM target unavailable"
                        }
                    if (!target.startsWith("smb://")) target
                    else {
                        val servers = smb.serversJson()
                        StrmFile.smbTarget(
                            target,
                            (0 until servers.length()).map {
                                servers.getJSONObject(it).let { item ->
                                    item.getString("id") to item.getString("host")
                                }
                            },
                            android.net.Uri.parse(origin)
                                .takeIf { it.scheme == "smb" }
                                ?.host
                                .orEmpty(),
                        )
                    }
                },
            )
            .resolve(uri)
    }

    /** MPV-playable location for a library URI; blocks (SMB connects). Worker threads only. */
    fun playable(uri: String): String =
        when {
            uri.startsWith("externalvideo://") ->
                ExternalPlaybackPending.leases.target(uri).let {
                    when {
                        it.startsWith("file:") -> java.io.File(java.net.URI(it)).path
                        it.startsWith("http:", true) || it.startsWith("https:", true) ->
                            externalStreams.publish(
                                ExternalPlaybackPending.leases.request(uri)
                                    ?: error("External playback expired"),
                                uri,
                            )
                        else -> it
                    }
                }
            local.documents.owns(uri) -> {
                check(local.documents.tree.authorized(uri)) { "Storage access unavailable" }
                streams()
                    .publish(
                        DocumentStreamSource(
                            context() ?: error("Activity unavailable"),
                            android.net.Uri.parse(uri),
                        ),
                        StorageDocumentPolicy.parse(uri).document.path.substringAfterLast('/'),
                    )
            }
            uri.startsWith("medialib://") -> mediaServers.playable(uri)
            uri.startsWith("smb://") -> smb.stream(uri)
            uri.startsWith("dlna://") || uri.startsWith("http://") || uri.startsWith("https://") ->
                if (!dlna.known(uri)) uri
                else {
                    val resolved = java.net.URI(dlna.playable(uri))
                    val source = HttpRangeStreamSource.dlna(resolved)
                    try {
                        streams()
                            .publish(
                                source,
                                resolved.path.substringAfterLast('/').ifBlank { "video" },
                            )
                    } catch (error: Exception) {
                        source.close()
                        throw error
                    }
                }
            else -> uri
        }

    /**
     * Extra M4A tracks beside a video (clone voice first). Local files, the MediaStore library and
     * SMB; DLNA servers expose no sibling files. Blocks; worker threads only. Never throws.
     */
    fun sidecarAudio(uri: String): List<SidecarAudio.Track> =
        try {
            val source = android.net.Uri.parse(uri)
            when (source.scheme) {
                "file" -> source.path?.let { SidecarAudio.forFile(it) } ?: emptyList()
                "content" ->
                    context()?.let { SidecarAudio.forMediaStore(it, source) } ?: emptyList()
                "smb" -> smb.sidecarAudio(uri)
                "medialib" -> mediaServers.sidecarAudio(uri)
                else -> emptyList()
            }
        } catch (error: Throwable) {
            android.util.Log.w(
                "ImmivioSidecarAudio",
                "Sidecar audio lookup failed: ${error.javaClass.simpleName}",
            )
            emptyList()
        }

    fun subtitleCandidates(uri: String): Int =
        run("subtitle_candidates") {
            val entries =
                when {
                    uri.startsWith("smb://") -> smb.subtitleCandidates(uri)
                    uri.startsWith("file://") -> {
                        val file =
                            java.io.File(
                                android.net.Uri.parse(uri).path ?: error("File path unavailable")
                            )
                        org.json.JSONArray(
                            SidecarSubtitles.candidates(
                                    file.parentFile
                                        ?.listFiles()
                                        .orEmpty()
                                        .filter { it.isFile }
                                        .map { it.name }
                                )
                                .map { name ->
                                    JSONObject()
                                        .put("title", name)
                                        .put(
                                            "subtitle_uri",
                                            android.net.Uri.fromFile(
                                                    java.io.File(file.parentFile, name)
                                                )
                                                .toString(),
                                        )
                                }
                        )
                    }
                    else -> org.json.JSONArray()
                }
            JSONObject().put("entries", entries)
        }

    fun sidecarSubtitles(uri: String): List<SidecarSubtitles.Track> =
        try {
            when {
                uri.startsWith("file://") -> {
                    val video =
                        java.io.File(
                            android.net.Uri.parse(uri).path ?: error("File path unavailable")
                        )
                    SidecarSubtitles.forLocal(video)
                }
                uri.startsWith("smb://") -> smb.sidecarSubtitles(uri)
                uri.startsWith("medialib://") -> mediaServers.sidecarSubtitles(uri)
                uri.startsWith("http://") || uri.startsWith("https://") ->
                    SidecarSubtitles.forDlna(dlna.subtitles(uri)) { source, name ->
                        streams().publish(source, name)
                    }

                else -> emptyList()
            }
        } catch (error: Exception) {
            android.util.Log.w(
                "ImmivioSubtitles",
                "Network subtitle lookup failed: ${error.javaClass.simpleName}",
            )
            emptyList()
        }

    private fun run(
        source: String,
        executor: java.util.concurrent.Executor = network,
        block: () -> JSONObject,
    ): Int {
        val id = ids.incrementAndGet()
        executor.execute {
            val result =
                try {
                    block().put("state", "ready")
                } catch (error: Throwable) {
                    JSONObject()
                        .put("state", "error")
                        .put("error", error.message ?: error.javaClass.simpleName)
                }
            if (!stopped) emit(id, result.put("source", source).toString())
        }
        return id
    }

    fun close() {
        externalStreams.close()
        stopped = true
        ExternalPlaybackPending.leases.close()
        mediaServers.close()
        smbListings.close()
        smbDiscoveries.close()
        if (smbOwner.isInitialized()) smb.close()
        network.shutdownNow()
        local.close()
        server?.close()
        server = null
    }
}
