package org.vrpassthroughplayer.plugin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.File
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.FutureTask
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

/** App-private server profiles. UI requests never return the key. */
internal object MediaServerStore {
    private fun store(context: Context) =
        EncryptedAccountStore(context, "media-servers-v1.bin", "quest_media_servers_v1")

    @Synchronized
    fun accounts(context: Context): List<MediaServerAccount> {
        val data = store(context).load()
        return (0 until data.length()).map {
            data.getJSONObject(it).let { a ->
                MediaServerAccount(
                    a.getString("id"),
                    a.getString("name"),
                    a.getString("base"),
                    a.getString("key"),
                    a.optString("provider", "stash"),
                    a.optString("user_id"),
                    a.optString("username"),
                    a.optString("client"),
                )
            }
        }
    }

    fun get(context: Context, id: String) =
        accounts(context).find { it.id == id } ?: throw MediaServerFailure("Server removed")

    @Synchronized
    fun save(context: Context, value: MediaServerAccount) {
        val all = accounts(context).filterNot { it.id == value.id } + value
        mediaRequire(all.size <= 16, "Too many servers")
        store(context).save(JSONArray().apply { all.forEach { put(it.json(true)) } })
        MediaServerLibrary.invalidate(value.id)
    }

    @Synchronized
    fun remove(context: Context, id: String) {
        mediaRequire(MediaLibraryUri.validItemId(id))
        val stem = MediaLibraryUri.fileStem(id)
        get(context, id)
        store(context)
            .save(
                JSONArray().apply {
                    accounts(context).filterNot { it.id == id }.forEach { put(it.json(true)) }
                }
            )
        MediaServerLibrary.invalidate(id)
        File(context.cacheDir, "media-servers/$id").deleteRecursively()
    }
}

internal class MediaServerLibrary(
    private val context: () -> Context?,
    private val streams: () -> LocalStreamServer,
    private val nextId: () -> Int,
    private val accounts: () -> List<MediaServerAccount> = {
        MediaServerStore.accounts(context() ?: throw MediaServerFailure("Server unavailable"))
    },
    private val getAccount: (String) -> MediaServerAccount = { id ->
        MediaServerStore.get(context() ?: throw MediaServerFailure("Server unavailable"), id)
    },
    private val reporterFactory: (() -> Boolean) -> MediaServerPlaybackReporter = {
        MediaServerPlaybackReporter(it)
    },
    private val emit: (Int, String) -> Unit,
) {
    private val pool =
        ThreadPoolExecutor(
            3,
            3,
            0,
            TimeUnit.MILLISECONDS,
            ArrayBlockingQueue(24),
            { Thread(it, "QuestMediaServer") },
        )

    private class Job(val server: String) {
        @Volatile var http: MediaServerHttp? = null

        @Volatile var future: FutureTask<Unit>? = null
    }

    private val jobs = ConcurrentHashMap<Int, Job>()
    private val leases = ConcurrentHashMap<String, Pair<String, LocalStreamServer>>()

    private data class Playback(
        val account: MediaServerAccount,
        val scene: String,
        val stream: MediaStreamLink,
        val videoUrl: String,
    )

    private val playback = ConcurrentHashMap<String, Playback>()
    @Volatile private var historyAllowed = false
    private val reporter = reporterFactory { historyAllowed }

    fun pausePlayback() = reporter.pause()

    fun reportPlayback(raw: String): Boolean = runCatching {
        require(raw.length <= 8192 && !closed)
        val data = JSONObject(raw)
        when (data.getString("action")) {
            "privacy" -> {
                historyAllowed = data.getBoolean("enabled")
                reporter.privacyChanged()
            }
            "stop" -> reporter.stop(data.getString("token"))
            "state" -> {
                val uri = data.getString("uri")
                val selected = playback[uri] ?: return false
                val context = selected.stream.playback ?: return false
                if (getAccount(selected.account.id) != selected.account) return false
                reporter.observe(
                    data.getString("token"),
                    selected.account,
                    context,
                    MediaServerPlaybackState(
                        data.getLong("position_ms"),
                        data.getBoolean("paused"),
                        data.optBoolean("can_seek"),
                    ),
                )
            }
            else -> return false
        }
        true
    }
        .getOrDefault(false)

    @Volatile private var closed = false

    init {
        instances.add(this)
    }

    fun request(raw: String): Int {
        if (closed || raw.length > 32768) return -1
        val req = runCatching { JSONObject(raw) }.getOrNull() ?: return -1
        val id = nextId()
        val job = Job(if (req.optString("action") == "remove") "" else req.optString("server_id"))
        jobs[id] = job
        val task =
            FutureTask<Unit> {
                val result =
                    try {
                        val payload =
                            if (req.optString("action") == "servers")
                                JSONObject()
                                    .put(
                                        "servers",
                                        JSONArray().apply {
                                            accounts().forEach { account ->
                                                val capabilities =
                                                    MediaServerHttp(account).use { http ->
                                                        mediaClient(
                                                                account,
                                                                http,
                                                            )
                                                            .capabilities()
                                                    }
                                                put(
                                                    account.json().put("capabilities", capabilities)
                                                )
                                            }
                                        },
                                    )
                            else if (req.optString("action") == "remove") {
                                val app =
                                    context() ?: throw MediaServerFailure("Server unavailable")
                                MediaServerStore.remove(app, req.getString("server_id"))
                                JSONObject()
                            } else {
                                val app =
                                    context() ?: throw MediaServerFailure("Server unavailable")
                                val account = MediaServerStore.get(app, job.server)
                                MediaServerHttp(account).use { http ->
                                    job.http = http
                                    mediaRequire(jobs[id] === job && !closed, "Request cancelled")
                                    val client = mediaClient(account, http)
                                    when (req.optString("action")) {
                                        "home" -> client.home(req)
                                        "home_latest" ->
                                            (client as? EmbyClient
                                                    ?: throw MediaServerFailure(
                                                        "Server query unsupported"
                                                    ))
                                                .homeLatest()
                                        "home_resume" ->
                                            (client as? EmbyClient
                                                    ?: throw MediaServerFailure(
                                                        "Server query unsupported"
                                                    ))
                                                .homeResume()
                                        "preview" -> client.preview(req)
                                        "folder_artwork" ->
                                            client.folderArtwork(req.getString("scene_id"))
                                        "favorite" -> client.favorite(req)
                                        "browse" -> client.browse(req)
                                        "candidates" -> client.candidates(req)
                                        "detail" ->
                                            JSONObject()
                                                .put(
                                                    "detail",
                                                    client.detail(req.getString("scene_id")),
                                                )

                                        "cover" ->
                                            cover(
                                                app,
                                                account,
                                                client,
                                                http,
                                                req.getString("scene_id"),
                                                req.optJSONObject("cover_art"),
                                            )
                                        else -> throw MediaServerFailure("Invalid server request")
                                    }
                                }
                            }
                        // Mark every successful branch, including the local account list.
                        payload.put("state", "ready")
                    } catch (e: Exception) {
                        JSONObject()
                            .put("state", "error")
                            .put(
                                "error",
                                if (e is MediaServerFailure) e.code else "Server unavailable",
                            )
                    }
                if (jobs.remove(id, job) && !closed && !Thread.currentThread().isInterrupted)
                    emit(
                        id,
                        result
                            .put("source", "medialib")
                            .put("server_id", req.optString("server_id"))
                            .put("action", req.optString("action"))
                            .put("generation", req.optInt("generation"))
                            .toString(),
                    )
            }
        job.future = task
        try {
            pool.execute(task)
        } catch (_: Exception) {
            jobs.remove(id)
            return -1
        }
        return id
    }

    fun cancel(id: Int) {
        jobs.remove(id)?.let {
            it.http?.close()
            it.future?.cancel(true)
            it.future?.let(pool::remove)
        }
    }

    private fun cover(
        app: Context,
        account: MediaServerAccount,
        client: MediaLibraryClient,
        http: MediaServerHttp,
        id: String,
        artwork: JSONObject?,
    ): JSONObject {
        mediaRequire(MediaLibraryUri.validItemId(id))
        val stem = MediaLibraryUri.fileStem(id)
        val directory = File(app.cacheDir, "media-servers/${account.id}").apply { mkdirs() }
        val file = File(directory, "$stem.jpg")
        if (!file.isFile || System.currentTimeMillis() - file.lastModified() > 86400000) {
            val bitmap = runCatching {
                decodeCover(
                    http.picture(
                        if (artwork == null) client.cover(id) else client.cover(id, artwork),
                        8 * 1024 * 1024,
                    )
                )
            }
                .getOrElse { original ->
                    if (
                        original is MediaServerFailure &&
                            original.code in
                                setOf(
                                    "Request cancelled",
                                    "Server authentication required",
                                )
                    )
                        throw original
                    val fallback =
                        client.coverFallback(id) ?: throw MediaServerFailure("Cover unavailable")
                    decodeCover(http.bytes(fallback.uri, 16 * 1024 * 1024), fallback)
                }
            val temporary = File(directory, "$stem.${UUID.randomUUID()}.tmp")
            try {
                temporary.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 85, it) }
                synchronized(MediaServerStore) {
                    mediaRequire(
                        !Thread.currentThread().isInterrupted &&
                            MediaServerStore.get(
                                app,
                                account.id,
                            ) == account,
                        "Request cancelled",
                    )
                    mediaRequire(temporary.renameTo(file), "Cover unavailable")
                }
            } finally {
                bitmap.recycle()
                temporary.delete()
            }
            val cached =
                File(app.cacheDir, "media-servers")
                    .walkTopDown()
                    .filter { it.isFile && it.extension == "jpg" }
                    .toList()
            var total = cached.sumOf { it.length() }
            for (old in cached.sortedBy { it.lastModified() }) {
                if (total <= 128L * 1024 * 1024) break
                if (old != file) {
                    val size = old.length()
                    if (old.delete()) total -= size
                }
            }
        }
        return JSONObject().put("scene_id", id).put("path", file.absolutePath)
    }

    private fun decodeCover(bytes: ByteArray, region: MediaCover? = null): Bitmap {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        mediaRequire(
            bounds.outWidth in 1..32768 && bounds.outHeight in 1..32768,
            "Cover unavailable",
        )
        val width = region?.width ?: bounds.outWidth
        val height = region?.height ?: bounds.outHeight
        mediaRequire(width.toLong() * height <= 64000000, "Cover too large")
        var sample = 1
        while (maxOf(width, height) / sample > 512) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        if (region == null)
            return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                ?: throw MediaServerFailure("Cover unavailable")
        mediaRequire(
            region.x.toLong() + width <= bounds.outWidth &&
                region.y.toLong() + height <= bounds.outHeight,
            "Invalid server response",
        )
        val decoder =
            android.graphics.BitmapRegionDecoder.newInstance(bytes, 0, bytes.size, false)
                ?: throw MediaServerFailure("Cover unavailable")
        try {
            return decoder.decodeRegion(
                android.graphics.Rect(
                    region.x,
                    region.y,
                    region.x + width,
                    region.y + height,
                ),
                options,
            ) ?: throw MediaServerFailure("Cover unavailable")
        } finally {
            decoder.recycle()
        }
    }

    /** Films this run has opened: a server that now refuses one is refusing for the moment. */
    private val opened =
        object : LinkedHashMap<String, Unit>() {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Unit>?) =
                size > 32
        }
    /** Milliseconds before asking a refusing server again; tests shorten them. */
    internal var askAgainMs = longArrayOf(1000, 2000)

    private fun original(
        account: MediaServerAccount,
        http: MediaServerHttp,
        uri: String,
        scene: String,
        sourceId: String,
    ): MediaStreamLink {
        reporter.awaitStopped(account.id, 500)
        for ((attempt, wait) in askAgainMs.withIndex()) {
            try {
                return mediaClient(account, http).stream(scene, sourceId)
            } catch (error: MediaServerFailure) {
                val played = synchronized(opened) { opened.containsKey(uri) }
                if (error.code != NO_ORIGINAL || closed || !(played || tooManyStreams(error)))
                    throw error
                reporter.yieldStream(account.id)
                reporter.awaitStopped(account.id, 2000)
                Thread.sleep(wait)
                mediaRequire(!closed, "Request cancelled")
            }
        }
        return mediaClient(account, http).stream(scene, sourceId)
    }

    fun playable(uri: String): String {
        val (server, scene, sourceId) = MediaLibraryUri.identity(uri)
        val account = getAccount(server)
        var request = "metadata"
        var refusal = ""
        var remoteHost = ""
        var remoteFailure: MediaServerFailure? = null
        val source =
            try {
                HttpRangeStreamSource(
                    account,
                    serverVideo = true,
                    remoteFailed = {
                        remoteFailure = it
                        request = "server_original_range"
                    },
                ) { http ->
                    original(account, http, uri, scene, sourceId).also { link ->
                        request =
                            if (link.remote) "remote_original_range" else "server_original_range"
                        remoteHost =
                            if (link.remote) MediaServerConnectTrace.hostKind(link.url.host) else ""
                        refusal = link.refusal
                    }
                }
            } catch (error: MediaServerFailure) {
                val remote = request == "remote_original_range" || remoteFailure != null
                // The server's own redirect to a storage host that could not be reached.
                val redirected =
                    error.redirectHost.isNotEmpty() && error.transportError.isNotEmpty()
                // The server itself gave no HTTP answer: say how, so the report is not "no specific
                // cause".
                val unanswered =
                    !redirected && error.httpStatus == 0 && error.transportError.isNotEmpty()
                // the address answered, but not with a byte range (see [rangeAnswer]).
                val rangeless = error.code == "Server does not support seeking"
                val refused =
                    if (error.code == NO_ORIGINAL)
                        streamRefusalWords.matchEntire(error.serverDetail)
                    else null
                if (
                    error.httpStatus != 404 &&
                        refusal.isEmpty() &&
                        !remote &&
                        !redirected &&
                        !unanswered &&
                        !rangeless &&
                        refused == null
                )
                    throw error
                // Only fixed labels and flags leave the account scope in playback diagnostics.
                // A redirect that lands on 404 points at a rewriting proxy or a storage link, not
                // the item.
                val context =
                    JSONObject()
                        .put("provider", account.provider)
                        .put("request", request)
                        .put("redirect", error.redirect.ifEmpty { "unknown" })
                        .put("explicit_version", sourceId.isNotEmpty())
                if (refusal.isNotEmpty()) context.put("remote_address", refusal)
                if (rangeless && rangeAnswer.matches(error.serverDetail))
                    context.put("range_answer", error.serverDetail)
                if (refused != null)
                    context
                        .put("stream_error", refused.groupValues[1])
                        .put("stream_sources", refused.groupValues[2].toInt())
                        .put("stream_excluded", refused.groupValues[3])
                if (redirected)
                    context
                        .put("redirect_host", error.redirectHost)
                        .put(
                            "redirect_transport",
                            MediaServerConnectTrace.transportCategory(error.transportError)
                                .ifEmpty { "other" },
                        )
                        .put("redirect_exception", error.transportError.take(64))
                if (unanswered && !remote)
                    context
                        .put(
                            "server_transport",
                            MediaServerConnectTrace.transportCategory(error.transportError),
                        )
                        .put("server_exception", error.transportError.take(64))
                // A source with its own address: the kind of host and how reaching it failed, never
                // the address.
                if (remote) {
                    context.put("remote_host", remoteHost.ifEmpty { "unknown" })
                    val direct = remoteFailure ?: error
                    MediaServerConnectTrace.transportCategory(direct.transportError)
                        .takeIf { it.isNotEmpty() }
                        ?.let {
                            context
                                .put("remote_transport", it)
                                .put("remote_exception", direct.transportError.take(64))
                        }
                    if (direct.httpStatus > 0) context.put("remote_http_status", direct.httpStatus)
                    context.put("via_server", remoteFailure != null)
                }
                runCatching { java.net.URI(account.base).rawPath.orEmpty().trim('/').isNotEmpty() }
                    .onSuccess { context.put("has_base_path", it) }
                val failure = PlaybackFailure.from(error, "resolving").copy(mediaServer = context)
                throw PlaybackFailureException(failure, error)
            }
        try {
            synchronized(MediaServerStore) {
                mediaRequire(!closed && getAccount(server) == account, "Server changed")
                val local = streams()
                val url = local.publish(source, "video")
                leases[url] = server to local
                synchronized(opened) { opened[uri] = Unit }
                playback[uri] = Playback(account, scene, source.original(), url)
                return url
            }
        } catch (e: Exception) {
            source.close()
            throw e
        }
    }

    fun sidecarAudio(uri: String): List<SidecarAudio.Track> {
        val selected = playback[uri] ?: return emptyList()
        fun current() =
            mediaRequire(
                !closed &&
                    playback[uri] === selected &&
                    getAccount(selected.account.id) == selected.account,
                "Server changed",
            )
        synchronized(MediaServerStore) { current() }
        return MediaServerHttp(selected.account).use { http ->
            mediaClient(selected.account, http)
                .audio(selected.scene, selected.stream)
                .take(32)
                .mapNotNull { audio ->
                    runCatching {
                        var initial = true
                        val source =
                            HttpRangeStreamSource(selected.account) { refresh ->
                                val fresh =
                                    if (initial) {
                                        initial = false
                                        audio
                                    } else
                                        mediaClient(selected.account, refresh)
                                            .audio(
                                                selected.scene,
                                                selected.stream,
                                            )
                                            .firstOrNull { it.identity == audio.identity }
                                            ?: throw MediaServerFailure("Audio changed; reopen it")
                                MediaStreamLink(fresh.url, fresh.identity)
                            }
                        try {
                            synchronized(MediaServerStore) {
                                current()
                                val local = streams()
                                val url = local.publish(source, "audio.m4a")
                                leases[url] = selected.account.id to local
                                SidecarAudio.Track(url, audio.title)
                            }
                        } catch (error: Exception) {
                            source.close()
                            throw error
                        }
                    }
                        .getOrNull()
                }
        }
    }

    fun sidecarSubtitles(uri: String): List<SidecarSubtitles.Track> {
        val selected = playback[uri] ?: return emptyList()
        fun current() =
            mediaRequire(
                !closed &&
                    playback[uri] === selected &&
                    getAccount(selected.account.id) == selected.account,
                "Server changed",
            )
        synchronized(MediaServerStore) { current() }
        return MediaServerHttp(selected.account).use { http ->
            val captions =
                mediaClient(selected.account, http).subtitles(selected.scene, selected.stream)
            SidecarSubtitles.forServer(http, captions) { source, name ->
                synchronized(MediaServerStore) {
                    current()
                    val local = streams()
                    val url = local.publish(source, name)
                    leases[url] = selected.account.id to local
                    url
                }
            }
        }
    }

    fun release(uri: String) {
        leases.remove(uri)?.second?.revoke(uri)
        playback.entries
            .filter { it.value.videoUrl == uri }
            .forEach { playback.remove(it.key, it.value) }
    }

    fun close() {
        reporter.close()
        closed = true
        jobs.keys.toList().forEach(::cancel)
        pool.shutdownNow()
        instances.remove(this)
        leases.keys.toList().forEach(::release)
    }

    companion object {
        private val instances = ConcurrentHashMap.newKeySet<MediaServerLibrary>()

        fun invalidate(server: String) {
            instances.forEach { instance ->
                instance.reporter.invalidate(server)
                instance.jobs
                    .filterValues { it.server == server }
                    .keys
                    .toList()
                    .forEach(instance::cancel)
                instance.leases
                    .filterValues { it.first == server }
                    .keys
                    .toList()
                    .forEach(instance::release)
                // A headset runtime can keep the player resumed behind the native account window.
                // Notify after persistence instead of relying on another onMainResume.
                if (!instance.closed)
                    instance.emit(
                        0,
                        JSONObject()
                            .put("source", "medialib")
                            .put("state", "accounts_changed")
                            .toString(),
                    )
            }
        }
    }
}

private val rangeAnswer =
    Regex("status=[0-9]{3} accept_ranges=(absent|bytes|none|other) length=(known|unknown)")
private val streamRefusalWords =
    Regex("error=([A-Za-z]{1,40}) sources=([0-9]{1,3}) excluded=([a-z_]{1,32})")

/**
 * Why a listed picture could not be had, for the diagnostic log: each address tried, in fixed words
 * and numbers, never the address itself.
 */
internal fun coverRefusal(error: Throwable): String =
    (listOf(error) + error.suppressed).take(3).joinToString(" ") {
        val failure = it as? MediaServerFailure
        when {
            failure == null -> if (it is java.io.IOException) "read" else "other"
            failure.redirectHost.isNotEmpty() -> "redirect_" + failure.redirectHost
            failure.httpStatus > 0 -> "http_" + failure.httpStatus
            failure.transportError.isNotEmpty() ->
                MediaServerConnectTrace.transportCategory(failure.transportError).lowercase()
            failure.code == "Server response too large" || failure.code == "Cover too large" ->
                "too_large"
            else -> "unreadable"
        }
    }
