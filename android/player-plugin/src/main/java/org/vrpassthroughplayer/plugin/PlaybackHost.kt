package org.vrpassthroughplayer.plugin

import android.opengl.EGLContext
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/** Decoder lifetime and playback controls, distinct from each presentation generation. */
internal class PlaybackHost(
    val uri: String,
    val startMs: Int,
    val hardware: Boolean,
    val audio: Boolean,
    val exactStart: Boolean,
    private val releaseNetwork: (String) -> Unit,
    val silent: Boolean = false,
    val networkCacheMib: Int = 256,
    val direct: Boolean = false,
) {
    private val openNs = System.nanoTime()
    val startup = ConcurrentHashMap<String, Double>()

    fun markStartup(stage: String) {
        startup.putIfAbsent(stage, (System.nanoTime() - openNs) / 1_000_000.0)
    }

    val surfaceProof = SurfaceFrameProof()
    var layerRequested = false
    @Volatile var layerSurface: android.view.Surface? = null
    @Volatile var handle = 0L
    @Volatile var owner: EGLContext? = null
    @Volatile var closing = false
    @Volatile var playing = true
    var hdrToSdr = false // synchronized(host)
    var speed = 1.0 // synchronized(host), retained across processing revisions
    var volume = MpvAudioControl.VOLUME_DEFAULT // synchronized(host), retained across revisions
    var muted = false // synchronized(host), retained across processing revisions
    var audioTrackId = -1 // synchronized(host), retained across processing revisions
    var subtitleMs = 0
    var audioMs = 0
    var secondaryMs: Int? = null
    var fileGain = 0
    var quietBoost = false
    var readHold = false
    var companions: Pair<Array<String>, Array<String>>? = null
    @Volatile var path = ""
    @Volatile var server: LocalStreamServer? = null
    var hls: ExternalHls? = null
    var playbackView: String? = null
    val starved = StarvedPlayback()
    var interleaveChecked = false
    var starvationChecked = false
    @Volatile var interleaveDiagnostic = ""
    @Volatile var retryInterleaved = false
    @Volatile var stats = "{}"
    val subtitleLocations = ConcurrentHashMap<String, String>()
    var queuedSubtitle: QueuedSubtitle? = null
    var selectedImport = 0L

    data class QueuedSubtitle(
        val uri: String,
        val location: String,
        val deadline: Long,
        val serial: Long,
    )

    val subtitleKeys =
        ConcurrentHashMap<String, String>() // staged path -> stable, non-secret identity
    val subtitleEncodingErrors = ConcurrentHashMap.newKeySet<String>()
    val importingSubtitle = AtomicBoolean(false)
    @Volatile var audioEnabled = audio
    @Volatile var audioAvailable = audio
    val resources = PlaybackSourceResources(releaseNetwork)

    fun closeDescriptors() =
        synchronized(this) {
            hls?.let { playlist -> PlaybackWorkers.network.post { playlist.close() } }
            hls = null
            playbackView?.let(releaseNetwork)
            playbackView = null
            resources.close()
        }

    @Volatile var subtitleCommand = 0L
    @Volatile var secondarySubtitleCommand = 0L
    @Volatile var subtitleTracks = org.json.JSONArray()
    var nextStatusNs = 0L // GL only
}

/**
 * A playlist must keep its original base URI even when MPV receives a loopback address. Publish
 * opaque child URLs lazily, including variant playlists, encryption keys and init segments. A live
 * playlist takes a fresh snapshot for each request.
 */
internal class ExternalHls(
    private val server: LocalStreamServer,
    private val request: ExternalPlaybackRequest,
) : java.io.Closeable {
    private val origin = URI(request.uri)
    private val http = RemoteMediaHttp()
    private val links = LinkedHashMap<Pair<URI, Boolean>, String>(32, 0.75f, true)
    @Volatile private var closed = false

    fun publish() = link(origin, true)

    private fun headers(uri: URI): Map<String, String> {
        fun port(u: URI) = if (u.port >= 0) u.port else if (u.scheme == "https") 443 else 80
        if (
            uri.scheme == origin.scheme &&
                uri.host.equals(origin.host, true) &&
                port(uri) == port(origin)
        )
            return request.headers
        return request.headers.filterKeys { it in setOf("user-agent", "accept", "accept-language") }
    }

    @Synchronized
    private fun link(uri: URI, playlist: Boolean): String {
        check(!closed)
        require(
            uri.scheme in setOf("http", "https") &&
                !uri.host.isNullOrBlank() &&
                uri.rawUserInfo == null &&
                uri.rawFragment == null &&
                uri.toString().length <= 8192
        )
        val key = uri to playlist
        return links.getOrPut(key) {
            if (links.size >= MAX_LINKS) links.remove(links.keys.first())?.let(server::revoke)
            val suffix = uri.path.substringAfterLast('.', "").lowercase()
            val name =
                if (playlist) "playlist.m3u8"
                else if (suffix in setOf("mp4", "m4s", "aac", "vtt", "key", "m4a", "ac3", "mp3"))
                    "part.$suffix"
                else "part.ts"
            server.publish(Entry(uri, playlist), name)
        }
    }

    private inner class Entry(val uri: URI, val playlist: Boolean) : StreamSnapshotSource {
        override val size = -1L

        override fun open(): StreamSource.Reader = error("Snapshot required")

        private val source = java.util.concurrent.atomic.AtomicReference<HttpRangeStreamSource?>()
        private val retired = java.util.concurrent.atomic.AtomicBoolean()

        override fun snapshot(): StreamSource {
            check(!closed && !retired.get())
            if (playlist) return manifest(uri)
            source.get()?.let {
                return it
            }
            val segment =
                HttpRangeStreamSource(
                    MediaServerAccount("external-video", "External video", "http://127.0.0.1", ""),
                    externalVideo = true,
                ) {
                    MediaStreamLink(uri, "hls", remote = true, headers = headers(uri))
                }
            if (!source.compareAndSet(null, segment)) segment.close()
            if (closed || retired.get()) close()
            return source.get() ?: error("Playlist closed")
        }

        override fun close() {
            retired.set(true)
            source.getAndSet(null)?.close()
        }
    }

    private fun manifest(uri: URI): StreamSource {
        val connection = http.open(uri, "", headers(uri))
        try {
            val base = connection.url.toURI()
            val body =
                connection.inputStream.use { input ->
                    val bytes = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        require(bytes.size() + n <= 1024 * 1024)
                        bytes.write(buffer, 0, n)
                    }
                    bytes.toString("UTF-8")
                }
            require(body.startsWith("#EXTM3U"))
            var variant = false
            var count = 0
            fun reference(value: String, child: Boolean): String {
                require(++count < MAX_LINKS)
                val target = base.resolve(value)
                return link(target, child || target.path.orEmpty().endsWith(".m3u8", true))
            }
            val content =
                body
                    .lineSequence()
                    .joinToString("\n") { raw ->
                        val line = raw.trim()
                        when {
                            line.isBlank() -> ""
                            line.startsWith("#EXT-X-STREAM-INF:") -> {
                                variant = true
                                line
                            }
                            line.startsWith("#") -> {
                                val child =
                                    line.startsWith("#EXT-X-MEDIA:") ||
                                        line.startsWith("#EXT-X-I-FRAME-STREAM-INF:") ||
                                        line.startsWith("#EXT-X-RENDITION-REPORT:")
                                URI_ATTRIBUTE.replace(line) {
                                    "URI=\"" + reference(it.groupValues[1], child) + "\""
                                }
                            }
                            else -> reference(line, variant).also { variant = false }
                        }
                    }
                    .toByteArray()
            return object : StreamSource {
                override val size = content.size.toLong()

                override fun open() =
                    object : StreamSource.Reader {
                        override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
                            val n = minOf(size - offset, length.toLong()).toInt()
                            content.copyInto(buffer, 0, offset.toInt(), offset.toInt() + n)
                            return n
                        }

                        override fun close() {}
                    }
            }
        } finally {
            http.release(connection)
        }
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        val leases = links.values.toList()
        links.clear()
        http.close()
        leases.forEach(server::revoke)
    }

    companion object {
        private const val MAX_LINKS = 4096
        private val URI_ATTRIBUTE = Regex("URI=\"([^\"]+)\"")

        fun matches(request: ExternalPlaybackRequest): Boolean =
            request.scheme in setOf("http", "https") &&
                (URI(request.uri).path.orEmpty().endsWith(".m3u8", true) ||
                    request.mime.contains("mpegurl", true))
    }
}
