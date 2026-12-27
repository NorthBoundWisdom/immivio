package org.vrpassthroughplayer.plugin

import android.content.Context
import android.net.Uri
import android.opengl.EGL14
import android.provider.OpenableColumns
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject

/**
 * Production MPV -> immutable shared GPU color -> complete display pairs. Native MPV survives
 * mode/layout/seek generations; old display claims survive invalidation only until Godot detaches
 * them after its last draw.
 */
internal class MpvVideoBridge(
    private val context: () -> Context?,
    private val render: (Runnable) -> Unit,
    private val emit: (String, Int, String) -> Unit,
    /** Library URI (smb://, http(s)://) -> MPV location; blocks, called on the worker. */
    private val resolveNetwork: (String) -> String = { it },
    /**
     * Library URI -> extra M4A tracks beside the video (clone voice); blocks, called on the worker.
     */
    private val sidecarAudio: (String) -> List<SidecarAudio.Track> = { emptyList() },
    private val releaseNetwork: (String) -> Unit = {},
    private val sidecarSubtitles: (String) -> List<SidecarSubtitles.Track> = { emptyList() },
    private val streams: (() -> LocalStreamServer)? = null,
    private val resolveShortcut: (String) -> String = { it },
) {
    private val worker = PlaybackWorkers.video
    private val gate = MediaSessionGate()
    private val layerSurfaceLease = VideoSurfaceLease<PlaybackHost>()
    private val sessions = ConcurrentHashMap<Int, Session>()
    private val hosts = ConcurrentHashMap.newKeySet<PlaybackHost>()

    @Volatile private var foreground = true
    @Volatile private var resumePending = false

    @Volatile private var stopped = false
    private val freezePending = AtomicBoolean(false)
    private val frozenFrames = ConcurrentHashMap<Long, AtomicInteger>()

    private var audioFocus: MpvAudioFocus? = null // worker only

    @Volatile private var audioFocusState = "none"
    private val lifecyclePauses = AtomicInteger(0)
    private val audioFocusInterruptions = AtomicInteger(0)

    /** Current sessions display source media; packed masks are interpreted by Godot. */
    private class Session(
        val scope: MediaSessionGate.Scope,
        val host: PlaybackHost,
        private val requestedStereo: Boolean,
        val vulkan: Boolean,
        private val requestedTopBottom: Boolean = false,
        minimumEpoch: Long = 1,
    ) {
        val stereo
            get() = requestedStereo

        val topBottom
            get() = requestedTopBottom

        val id
            get() = scope.decoderId

        val lock = Any()
        val disposed = AtomicBoolean(false)
        val display = PairDisplayGate(scope, depth = 2)
        val end = MpvEndGate(scope)
        val normal = FramePairGate(scope)
        val output = PlaybackDisplayLeases()
        var captureStartedNs = 0L
        var captureReadyCount = 0L
        var captureReadyUs = 0L
        var captureReadyMaxUs = 0L
        var deferredCopies = 0L
        val epochs = MpvSourceEpochGate(minimumEpoch)
        @Volatile var forwardKeyframe = false
        var diagnosing = false
        var epochChange: JSONObject? = null
        var latestPair = ""
        var firstPair = false
        var captured = 0L
        var ownerDraws = 0L
        var uniquePostDrawFrames = 0L
        var lastUniquePostDrawNs = 0L
        var maxUniquePostDrawGapNs = 0L
        var lastPostDrawFrame = -1L
        var lastPostDrawEpoch = -1L
        var drawnToken = 0L
    }

    fun supported() = !stopped && MpvSourceNative.supported()

    /** User setting: decoded color width cap for sources opened from now on (0 = source size). */
    @Volatile var outputWidthCap = 0
    @Volatile var networkCacheMib = 256
    @Volatile var silentOutput = false
    @Volatile var directOutput = false
    private val reorderOnOpen = LinkedHashSet<String>()

    private fun active(session: Session) =
        !stopped && !session.disposed.get() && gate.accepts(session.id)

    private fun event(name: String, session: Session, json: JSONObject) {
        json
            .put("session_id", session.id)
            .put("logical_session_id", session.scope.logicalSessionId)
            .put("generation", session.scope.generation)
            .put("backend", "Android_libmpv")
        emit(name, session.id, json.toString())
    }

    @Synchronized
    fun open(
        uri: String,
        startMs: Int,
        stereo: Boolean,
        vulkan: Boolean,
        hardware: Boolean = true,
        audio: Boolean = true,
        topBottom: Boolean = false,
        exactSeek: Boolean = false,
        layer: Boolean = false,
    ): Int {
        if (
            !supported() ||
                sessions.size >= 2 ||
                startMs < 0 ||
                Uri.parse(uri).scheme !in
                    setOf(
                        "content",
                        "file",
                        "smb",
                        "medialib",
                        "externalvideo",
                        "http",
                        "https",
                    )
        )
            return -1
        val id = gate.begin()
        if (id <= 0) return -1
        val initialMs =
            if (startMs == 0 && uri.startsWith("externalvideo://"))
                ExternalPlaybackPending.leases.request(uri)?.startMs ?: 0
            else startMs
        val host =
            PlaybackHost(
                uri,
                initialMs,
                hardware,
                audio,
                exactSeek,
                releaseNetwork,
                silentOutput,
                networkCacheMib,
                directOutput && hardware && !vulkan && !layer,
            )
        host.layerRequested = layer && hardware && VideoLayerNative.loaded
        val session =
            Session(
                gate.current(id) ?: return -1,
                host,
                stereo,
                vulkan,
                stereo && topBottom,
            )
        sessions[id] = session
        hosts.add(host)
        sessions.values.filter { it.id != id }.forEach { dispose(it, true) }
        worker.post {
            try {
                host.markStartup("worker_started_ms")
                if (host.closing || stopped) return@post
                val app = context() ?: error("Activity unavailable")
                event(
                    "mpv_state",
                    session,
                    JSONObject().put("state", "opening").put("loading_stage", "Resolving source"),
                )
                host.resources.adoptExternal(uri)
                val resolved = resolveShortcut(uri)
                if (host.closing || stopped) return@post
                val input =
                    host.resources.resolve(app, resolved) { location ->
                        val request =
                            if (location.startsWith("externalvideo://"))
                                ExternalPlaybackPending.leases.request(location)
                            else null
                        if (request != null && ExternalHls.matches(request) && streams != null) {
                            val playlist = ExternalHls(streams.invoke(), request)
                            synchronized(host) {
                                check(!host.closing)
                                host.hls = playlist
                            }
                            playlist.publish()
                        } else
                            resolveNetwork(
                                location
                            ) // MediaSources owns ordinary ExternalPlaybackStreams.
                    }
                val path = prepareNetwork(host, input)
                host.path = path
                val tlsCa = MpvTlsTrust.forInput(app, path)
                event(
                    "mpv_state",
                    session,
                    JSONObject()
                        .put("state", "opening")
                        .put("loading_stage", "Loading subtitles and audio"),
                )
                host.markStartup("source_resolved_ms")
                // Extra audio is optional: a failed lookup plays the video without it.
                val extra = if (audio) sidecarAudio(uri) else emptyList()
                host.markStartup("audio_sidecars_resolved_ms")
                host.resources.adoptAudio(extra)
                val discovered = sidecarSubtitles(uri)
                host.resources.adoptSubtitles(discovered)
                val choices = subtitleEncodingChoices[uri].orEmpty()
                val captions = discovered.map { caption ->
                    var staged: SubtitleCopies.Prepared? = null
                    try {
                        val prepared =
                            SubtitleCopies.prepare(caption, app.cacheDir, choices) { location ->
                                val connection =
                                    java.net.URL(location).openConnection().apply {
                                        connectTimeout = 3000
                                        readTimeout = 5000
                                    }
                                try {
                                    object :
                                        java.io.FilterInputStream(connection.getInputStream()) {
                                        override fun close() {
                                            try {
                                                super.close()
                                            } finally {
                                                (connection as? java.net.HttpURLConnection)
                                                    ?.disconnect()
                                            }
                                        }
                                    }
                                } catch (error: Exception) {
                                    (connection as? java.net.HttpURLConnection)?.disconnect()
                                    throw error
                                }
                            }
                        staged = prepared
                        synchronized(host) {
                            check(!host.closing)
                            prepared.file?.let { host.resources.importedSubtitles.add(it) }
                            host.subtitleKeys[prepared.track.location] = prepared.key
                            val identity =
                                if (uri.startsWith("smb://"))
                                    uri.substringBeforeLast('/') + "/" + caption.title
                                else caption.location
                            host.subtitleLocations[subtitleIdentity(identity)] =
                                prepared.track.location
                            if (prepared.encodingInvalid)
                                host.subtitleEncodingErrors.add(prepared.key)
                        }
                        staged = null
                        prepared.track
                    } finally {
                        staged?.file?.delete()
                    }
                }
                host.markStartup("subtitle_sidecars_resolved_ms")

                if (host.closing || stopped) {
                    host.closeDescriptors()
                    return@post
                }
                val audioFiles = extra.flatMap { listOf(it.location, it.title) }.toTypedArray()
                val subtitleFiles =
                    captions.flatMap { listOf(it.location, it.title) }.toTypedArray()
                // Let network playback reach FILE_LOADED before attaching additional network
                // readers.
                if (host.server != null && (audioFiles.isNotEmpty() || subtitleFiles.isNotEmpty()))
                    host.companions = audioFiles to subtitleFiles
                val releaseDeadline = android.os.SystemClock.elapsedRealtime() + 10_000
                render(
                    object : Runnable {
                        override fun run() {
                            if (host.closing || stopped) return
                            val closingSlots =
                                hosts.count { it !== host && it.handle > 0 } >= 2 &&
                                    hosts.any { it !== host && it.closing }
                            // Some headsets can decode only one high-resolution stream. Wait
                            // for native destruction, including when reopening from Surface to
                            // RGBA.
                            val decoderBusy =
                                host.hardware &&
                                    hosts.any { it !== host && it.hardware && it.handle > 0 }
                            if (decoderBusy) host.markStartup("waiting_for_decoder_release_ms")
                            if (
                                closingSlots ||
                                    decoderBusy ||
                                    (host.layerRequested && !layerSurfaceLease.acquire(host))
                            ) {
                                if (android.os.SystemClock.elapsedRealtime() < releaseDeadline) {
                                    worker.postDelayed({ render(this) }, 16L)
                                } else
                                    fail(
                                        session,
                                        "MPV_SOURCE_RELEASE_TIMEOUT",
                                        IllegalStateException("Previous video is still closing"),
                                    )
                                return
                            }
                            try {
                                event(
                                    "mpv_state",
                                    session,
                                    JSONObject()
                                        .put("state", "opening")
                                        .put("loading_stage", "Preparing playback"),
                                )
                                host.owner = EGL14.eglGetCurrentContext()
                                host.markStartup("native_create_started_ms")
                                if (host.layerRequested) {
                                    host.layerSurface =
                                        runCatching { VideoLayerNative.createSurface(4096, 4096) }
                                            .getOrNull()
                                    if (host.layerSurface == null)
                                        layerSurfaceLease.release(host) {}
                                }
                                host.handle =
                                    MpvSourceNative.createWithOptions(
                                        app,
                                        path,
                                        host.startMs,
                                        hardware,
                                        audio,
                                        outputWidthCap,
                                        if (host.companions == null) audioFiles else emptyArray(),
                                        if (host.companions == null) subtitleFiles
                                        else emptyArray(),
                                        host.exactStart,
                                        host.layerSurface,
                                        tlsCa,
                                        host.networkCacheMib,
                                        host.silent,
                                    )
                                check(host.handle > 0)
                                MpvSourceNative.setDirect(host.handle, host.direct)
                                host.markStartup("native_created_ms")
                                synchronized(host) {
                                    check(MpvSourceNative.setSpeed(host.handle, host.speed))
                                    check(MpvSourceNative.setHdrToSdr(host.handle, host.hdrToSdr))
                                    if (host.audio) {
                                        check(
                                            MpvSourceNative.setAudio(
                                                host.handle,
                                                host.audioTrackId,
                                                host.volume,
                                                host.muted,
                                            )
                                        )
                                        host.audioEnabled = host.audioTrackId != 0
                                    }
                                    if (host.fileGain != 0 || host.quietBoost)
                                        check(
                                            MpvSourceNative.setFileAudio(
                                                host.handle,
                                                host.fileGain,
                                                host.quietBoost,
                                            ) > 0
                                        )
                                    if (host.readHold)
                                        check(MpvSourceNative.setReadHold(host.handle, true))
                                    host.subtitleCommand =
                                        MpvSourceNative.setSyncWithSecondary(
                                            host.handle,
                                            host.subtitleMs,
                                            host.audioMs,
                                            host.secondaryMs ?: host.subtitleMs,
                                        )
                                    check(host.subtitleCommand > 0)
                                    host.secondarySubtitleCommand = host.subtitleCommand
                                }
                                MpvSourceNative.setFrameCap(host.handle, 0)
                                // Native creation stays paused until focus policy has
                                // run off the Godot GL thread.
                                refreshPlayback()
                            } catch (failure: Throwable) {
                                fail(session, "MPV_SOURCE_START_FAILED", failure)
                            }
                        }
                    }
                )
            } catch (failure: Throwable) {
                fail(session, "MPV_LOCAL_SOURCE_FAILED", failure)
            }
        }
        return id
    }

    /**
     * Model result -> GL upload into the pair's mask. True hands the color lease to the uploader.
     */
    /** Returns a new processing generation without reopening the MPV media/audio core. */
    @Synchronized
    fun revise(
        id: Int,
        stereo: Boolean,
        positionMs: Int = -1,
        topBottom: Boolean = false,
        exactSeek: Boolean = false,
    ): Int {
        val old = sessions[id] ?: return -1
        if (!active(old) || sessions.size >= 2) return -1
        val host = old.host
        if (
            positionMs >= 0 &&
                (host.handle <= 0 ||
                    !MpvSourceNative.seekWithOptions(
                        host.handle,
                        positionMs.toLong(),
                        exactSeek,
                        old.forwardKeyframe && !exactSeek,
                    ))
        )
            return -1
        if (positionMs >= 0) host.server?.jumped(host.path)
        val next = gate.replace(id)
        if (next <= 0) return -1
        val session =
            Session(
                gate.current(next) ?: return -1,
                host,
                stereo,
                old.vulkan,
                stereo && topBottom,
                old.epochs.floorForNextGeneration,
            )
        sessions[next] = session
        dispose(old, false)
        if (host.handle > 0) MpvSourceNative.setFrameCap(host.handle, 0)
        if (host.handle > 0 && positionMs < 0) MpvSourceNative.requestFrame(host.handle)
        return next
    }

    fun setPlaying(id: Int, playing: Boolean) {
        val session = sessions[id] ?: return
        if (!active(session)) return
        session.host.playing = playing
        if (!playing && session.host.handle > 0)
            MpvSourceNative.setPlaying(
                session.host.handle,
                false,
            )
        refreshPlayback(explicit = playing)
    }

    fun setHdrToSdr(id: Int, enabled: Boolean): Boolean {
        val session = sessions[id] ?: return false
        synchronized(session.host) {
            if (!active(session) || session.host.closing) return false
            if (
                session.host.handle > 0 &&
                    !MpvSourceNative.setHdrToSdr(session.host.handle, enabled)
            )
                return false
            session.host.hdrToSdr = enabled
            return true
        }
    }

    fun setSpeed(id: Int, speed: Double): Boolean {
        if (!speed.isFinite() || speed !in 0.25..3.0) return false
        val session = sessions[id] ?: return false
        synchronized(session.host) {
            if (!active(session) || session.host.closing) return false
            if (
                session.host.handle > 0 &&
                    !MpvSourceNative.setSpeed(
                        session.host.handle,
                        speed,
                    )
            )
                return false
            session.host.speed = speed
            return true
        }
    }

    fun setAudio(id: Int, trackId: Int, volume: Double, muted: Boolean): Boolean {
        if (!MpvAudioControl.valid(trackId, volume)) return false
        val session = sessions[id] ?: return false
        val outcome =
            synchronized(session.host) {
                if (!active(session) || session.host.closing || !session.host.audio) return false
                val state =
                    MpvAudioControl.State(
                        trackId = session.host.audioTrackId,
                        volume = session.host.volume,
                        muted = session.host.muted,
                        enabled = session.host.audioEnabled,
                    )
                val result =
                    MpvAudioControl.apply(
                        state = state,
                        hasHandle = session.host.handle > 0,
                        trackId = trackId,
                        volume = volume,
                        muted = muted,
                        pauseBeforeReenable = {
                            MpvSourceNative.setPlaying(session.host.handle, false)
                        },
                        dispatch = { track, gain, mute ->
                            MpvSourceNative.setAudio(session.host.handle, track, gain, mute)
                        },
                    )
                session.host.audioTrackId = state.trackId
                session.host.volume = state.volume
                session.host.muted = state.muted
                session.host.audioEnabled = state.enabled
                result
            }
        if (outcome.refreshPlayback) refreshPlayback(explicit = outcome.explicitRefresh)
        return outcome.accepted
    }

    fun forwardKeyframe(id: Int, forward: Boolean): Boolean {
        val session = sessions[id]?.takeIf(::active) ?: return false
        session.forwardKeyframe = forward
        return true
    }

    private inline fun control(id: Int, change: (PlaybackHost) -> Boolean): Boolean {
        val session = sessions[id] ?: return false
        return synchronized(session.host) {
            active(session) && !session.host.closing && change(session.host)
        }
    }

    fun fileAudio(id: Int, step: Int, boost: Boolean) =
        control(id) { host ->
            if (!host.audio || step !in -100..100) return@control false
            if (host.handle > 0 && MpvSourceNative.setFileAudio(host.handle, step, boost) <= 0)
                return@control false
            host.fileGain = step
            host.quietBoost = boost
            true
        }

    fun readHold(id: Int, hold: Boolean) =
        control(id) { host ->
            if (host.handle > 0 && !MpvSourceNative.setReadHold(host.handle, hold))
                return@control false
            host.readHold = hold
            true
        }

    fun frameStep(id: Int, forward: Boolean) =
        control(id) {
            dispatchFrameStep(it.handle, it.playing, forward, MpvSourceNative::frameStepDirection)
        }

    fun pumpSubtitles(id: Int) =
        control(id) {
            it.handle > 0 && MpvSourceNative.pumpTextSubtitles(it.handle)
        }

    fun networkStats(id: Int) = sessions[id]?.takeIf(::active)?.host?.stats ?: "{}"

    fun secondaryDelay(id: Int, delay: Int) =
        control(id) {
            setSync(id, it.subtitleMs, it.audioMs, delay)
        }

    fun setSync(id: Int, subtitleMs: Int, audioMs: Int, secondaryMs: Int? = null): Boolean {
        if (!validSyncDelays(subtitleMs, audioMs, secondaryMs)) return false
        val session = sessions[id] ?: return false
        synchronized(session.host) {
            if (!active(session) || session.host.closing) return false
            if (session.host.handle > 0) {
                val serial =
                    MpvSourceNative.setSyncWithSecondary(
                        session.host.handle,
                        subtitleMs,
                        audioMs,
                        secondaryMs ?: session.host.secondaryMs ?: subtitleMs,
                    )
                if (serial <= 0) return false
                session.host.subtitleCommand = maxOf(session.host.subtitleCommand, serial)
                session.host.secondarySubtitleCommand =
                    maxOf(session.host.secondarySubtitleCommand, serial)
            }
            if (secondaryMs != null) session.host.secondaryMs = secondaryMs
            session.host.subtitleMs = subtitleMs
            session.host.audioMs = audioMs
            return true
        }
    }

    private val subtitleEncodingChoices =
        java.util.concurrent.ConcurrentHashMap<String, Map<String, String>>()

    fun subtitleEncodings(uri: String, json: String): Boolean = runCatching {
        require(uri.length <= 8192 && json.length <= 8192)
        val values = JSONObject(json)
        require(values.length() <= 16)
        val choices =
            values.keys().asSequence().associateWith { key ->
                require(key.matches(Regex("[a-f0-9]{64}")))
                SubtitleEncoding.canonical(values.getString(key)) ?: error("Unsupported encoding")
            }
        subtitleEncodingChoices.clear()
        subtitleEncodingChoices[uri] = choices
        true
    }
        .getOrDefault(false)

    private fun subtitleIdentity(uri: String): String =
        if (uri.startsWith("file:")) Uri.parse(uri).path ?: uri else uri

    // A remembered sidecar can arrive before MPV publishes the tracks queued at open.
    // Select it once and use the same command fence as a normal import.
    private fun finishQueuedSubtitle(session: Session, details: JSONObject?) {
        val host = session.host
        synchronized(host) {
            val pending = host.queuedSubtitle
            if (pending != null) {
                val tracks = host.subtitleTracks
                val id =
                    (0 until tracks.length())
                        .map(tracks::getJSONObject)
                        .firstOrNull { it.optString("external_path") == pending.location }
                        ?.optInt("id") ?: 0
                if (
                    pending.serial == AWAIT_QUEUED &&
                        id > 0 &&
                        android.os.SystemClock.elapsedRealtime() < pending.deadline
                ) {
                    val serial = MpvSourceNative.setSubtitle(host.handle, id)
                    if (serial > 0) {
                        host.subtitleCommand = maxOf(host.subtitleCommand, serial)
                        host.queuedSubtitle = pending.copy(serial = serial)
                        event(
                            "mpv_subtitle_import",
                            session,
                            JSONObject()
                                .put("state", "queued")
                                .put("command", serial)
                                .put("uri", pending.uri),
                        )
                    }
                } else if (
                    pending.serial > 0 &&
                        (details?.optJSONObject("subtitle")?.optLong("command_id") ?: 0) >=
                            pending.serial
                ) {
                    host.selectedImport = pending.serial
                    host.queuedSubtitle = null
                    host.importingSubtitle.set(false)
                } else if (android.os.SystemClock.elapsedRealtime() >= pending.deadline) {
                    host.queuedSubtitle = null
                    host.importingSubtitle.set(false)
                    event(
                        "mpv_subtitle_import",
                        session,
                        JSONObject()
                            .put("state", "error")
                            .put("error", "Subtitle track unavailable"),
                    )
                }
            }
            if (
                details != null && host.selectedImport > details.optLong("subtitle_import_command")
            ) {
                details
                    .put("subtitle_import_command", host.selectedImport)
                    .put("subtitle_import_error", "")
            }
        }
    }

    fun addSubtitle(id: Int, text: String): Boolean {
        val session = sessions[id] ?: return false
        val uri = Uri.parse(text)
        if (
            !active(session) ||
                session.host.handle <= 0 ||
                text.length > 8192 ||
                uri.scheme !in
                    setOf(
                        "content",
                        "file",
                        "smb",
                    ) ||
                !session.host.importingSubtitle.compareAndSet(false, true)
        )
            return false
        val identity = subtitleIdentity(text)
        synchronized(session.host) {
            session.host.subtitleLocations[identity]?.let { location ->
                session.host.queuedSubtitle =
                    PlaybackHost.QueuedSubtitle(
                        text,
                        location,
                        android.os.SystemClock.elapsedRealtime() + QUEUED_SUBTITLE_WAIT_MS,
                        AWAIT_QUEUED,
                    )
                return true
            }
        }
        val queued =
            PlaybackWorkers.subtitles.post {
                var temporary: File? = null
                try {
                    val app = context() ?: error("Activity unavailable")
                    var name = uri.lastPathSegment.orEmpty()
                    if (uri.scheme == "content")
                        app.contentResolver
                            .query(
                                uri,
                                arrayOf(OpenableColumns.DISPLAY_NAME),
                                null,
                                null,
                                null,
                            )
                            ?.use {
                                if (it.moveToFirst()) name = it.getString(0).orEmpty()
                            }
                    val extension = SubtitleImport.extension(name)
                    val staged = File.createTempFile("subtitle-", ".$extension", app.cacheDir)
                    temporary = staged
                    val input =
                        if (uri.scheme == "file")
                            File(uri.path ?: error("Subtitle path missing")).inputStream()
                        else if (uri.scheme == "smb") {
                            val lease = resolveNetwork(text)
                            val connection =
                                java.net.URL(lease).openConnection().apply {
                                    connectTimeout = 3000
                                    readTimeout = 5000
                                }
                            try {
                                object : java.io.FilterInputStream(connection.getInputStream()) {
                                    override fun close() {
                                        try {
                                            super.close()
                                        } finally {
                                            (connection as? java.net.HttpURLConnection)
                                                ?.disconnect()
                                            releaseNetwork(lease)
                                        }
                                    }
                                }
                            } catch (error: Exception) {
                                (connection as? java.net.HttpURLConnection)?.disconnect()
                                releaseNetwork(lease)
                                throw error
                            }
                        } else
                            app.contentResolver.openInputStream(uri)
                                ?: error("Subtitle permission lost")
                    input.use { source ->
                        SubtitleCopies.write(
                            source,
                            staged,
                            subtitleEncodingChoices[session.host.uri]
                                .orEmpty()[SubtitleCopies.key(text)] ?: "auto",
                        )
                    }
                    synchronized(session.host) {
                        val current =
                            sessions.values.firstOrNull { it.host === session.host && active(it) }
                        check(current != null && !session.host.closing && session.host.handle > 0) {
                            "Subtitle session changed"
                        }
                        check(session.host.resources.importedSubtitles.size < 16) {
                            "Too many imported subtitles; reopen the video"
                        }
                        val serial =
                            MpvSourceNative.addSubtitle(
                                session.host.handle,
                                staged.absolutePath,
                                name.take(256),
                            )
                        check(serial > 0) { "Subtitle import busy" }
                        session.host.resources.importedSubtitles.add(staged)
                        session.host.subtitleKeys[staged.absolutePath] = SubtitleCopies.key(text)
                        session.host.subtitleLocations[identity] = staged.absolutePath
                        temporary = null // MPV may read it until the host fully closes.
                        session.host.subtitleCommand = maxOf(session.host.subtitleCommand, serial)
                        event(
                            "mpv_subtitle_import",
                            current,
                            JSONObject()
                                .put("state", "queued")
                                .put("uri", text)
                                .put("command", serial),
                        )
                    }
                } catch (failure: Exception) {
                    sessions.values
                        .firstOrNull { it.host === session.host && active(it) }
                        ?.let { current ->
                            event(
                                "mpv_subtitle_import",
                                current,
                                JSONObject()
                                    .put("state", "error")
                                    .put("error", failure.message ?: "Subtitle import failed"),
                            )
                        }
                } finally {
                    temporary?.delete()
                    session.host.importingSubtitle.set(false)
                }
            }
        if (!queued) session.host.importingSubtitle.set(false)
        return queued
    }

    fun setSubtitle(id: Int, trackId: Int): Boolean {
        val session = sessions[id] ?: return false
        if (!active(session) || session.host.handle <= 0 || trackId < -1) return false
        val serial = MpvSourceNative.setSubtitle(session.host.handle, trackId)
        if (serial <= 0) return false
        synchronized(session.host) {
            session.host.subtitleCommand = maxOf(session.host.subtitleCommand, serial)
        }
        return true
    }

    fun setSecondarySubtitle(id: Int, trackId: Int): Boolean {
        val session = sessions[id] ?: return false
        if (!active(session) || session.host.handle <= 0) return false
        val serial =
            SecondarySubtitleSelection.request(trackId, session.host.subtitleTracks) {
                MpvSourceNative.setSecondarySubtitle(session.host.handle, it)
            }
        if (serial <= 0) return false
        synchronized(session.host) {
            session.host.secondarySubtitleCommand =
                maxOf(session.host.secondarySubtitleCommand, serial)
        }
        return true
    }

    fun subtitleBitmap(id: Int, handle: Long, version: Long): ByteArray {
        val session = sessions[id] ?: return byteArrayOf()
        if (!active(session) || handle <= 0 || handle != session.host.handle) return byteArrayOf()
        return MpvSourceNative.subtitleBitmap(handle, version)
    }

    fun subtitles(id: Int, afterSequence: Long): String {
        val session = sessions[id] ?: return ""
        if (!active(session) || session.host.handle <= 0 || afterSequence < 0) return ""
        val text = MpvSourceNative.subtitleStatus(session.host.handle, afterSequence)
        if (text.isEmpty() || !active(session)) return ""
        return JSONObject(text)
            .put("session_id", session.id)
            .put("generation", session.scope.generation)
            .put("mpv_source_handle", session.host.handle)
            .put("required_command_id", session.host.subtitleCommand)
            .put("required_secondary_command_id", session.host.secondarySubtitleCommand)
            .toString()
    }

    private fun refreshPlayback(explicit: Boolean = false) {
        worker.post {
            val needsAudio =
                !stopped &&
                    foreground &&
                    hosts.any {
                        !it.closing &&
                            it.handle > 0 &&
                            it.playing &&
                            !it.silent &&
                            it.audioEnabled &&
                            it.audioAvailable
                    }
            if (needsAudio && audioFocus == null)
                context()?.let { app ->
                    audioFocus =
                        MpvAudioFocus(app) { change ->
                            if (change != MpvAudioFocusGate.Change.GAIN)
                                audioFocusInterruptions.incrementAndGet()
                            // Stop as soon as focus loss arrives; waiting for frame work to
                            // finish must not keep audio playing over another app.
                            if (change != MpvAudioFocusGate.Change.GAIN)
                                hosts
                                    .filter {
                                        !stopped &&
                                            !it.closing &&
                                            it.audioEnabled &&
                                            it.audioAvailable
                                    }
                                    .forEach {
                                        if (change == MpvAudioFocusGate.Change.LOSS)
                                            it.playing = false
                                        if (it.handle > 0)
                                            MpvSourceNative.setPlaying(it.handle, false)
                                    }
                            if (change == MpvAudioFocusGate.Change.LOSS)
                                sessions.values
                                    .filter {
                                        active(it) && it.host.audioEnabled && it.host.audioAvailable
                                    }
                                    .forEach {
                                        event(
                                            "mpv_state",
                                            it,
                                            JSONObject()
                                                .put("state", "paused")
                                                .put("audio_focus_change", "loss"),
                                        )
                                    }
                            refreshPlayback()
                        }
                }
            val granted =
                if (needsAudio) audioFocus?.acquire(explicit) == true
                else {
                    audioFocus?.release()
                    true
                }
            audioFocusState = if (needsAudio) audioFocus?.state() ?: "unavailable" else "none"
            hosts.forEach { host ->
                synchronized(host) {
                    if (!stopped && !host.closing && host.handle > 0) {
                        MpvSourceNative.setPlaying(
                            host.handle,
                            foreground &&
                                host.playing &&
                                (host.silent ||
                                    !(host.audioEnabled && host.audioAvailable) ||
                                    granted),
                        )
                    }
                }
            }
        }
    }

    // Only probe our own loopback leases. Rebuild an offset map against the newly
    // resolved bytes on reopen, never apply a stale map to a replacement file.
    private fun prepareNetwork(host: PlaybackHost, path: String): String {
        if (!path.startsWith("http://127.0.0.1:")) return path
        val server = streams?.invoke()?.takeIf { it.hasSource(path) } ?: return path
        host.server = server
        server.shareReadAhead(path)
        if (!synchronized(reorderOnOpen) { reorderOnOpen.remove(host.uri) }) return path
        val layout =
            Mp4InterleavePolicy.starvedLayoutHttp(path) { host.closing || stopped }.first
                ?: return path
        val view = runCatching { server.playbackView(path, layout) }.getOrNull() ?: return path
        synchronized(host) {
            if (host.closing || stopped) {
                server.revoke(view)
                return path
            }
            host.playbackView = view
            host.interleaveDiagnostic = "reinterleaved_view"
        }
        return view
    }

    private fun observeNetwork(host: PlaybackHost, status: JSONObject, details: JSONObject?) {
        val server = host.server
        val path = host.path
        val waiting = details?.optString("paused_for_cache") == "yes"
        if (server != null && host.playbackView == null && host.hls == null) {
            val starved =
                host.starved.observe(
                    System.nanoTime(),
                    waiting && host.playing,
                    status.optLong("epoch_floor"),
                )
            if (
                (!host.interleaveChecked && status.optBoolean("network_interleave_suspect")) ||
                    (!host.starvationChecked && starved)
            ) {
                host.interleaveChecked = true
                host.starvationChecked = starved
                PlaybackWorkers.network.post {
                    if (host.closing || stopped) return@post
                    val policy = Mp4InterleavePolicy.inspectHttp(path) { host.closing || stopped }
                    if (host.closing || stopped) return@post
                    host.interleaveDiagnostic = policy.diagnostic
                    if (policy.regionCache || policy.sequential)
                        server.enableInterleaveCache(path, policy.audioChunks)
                    if (policy.preferPlaybackView || (starved && policy.regionCache)) {
                        synchronized(reorderOnOpen) {
                            if (reorderOnOpen.size >= 32)
                                reorderOnOpen.remove(reorderOnOpen.first())
                            reorderOnOpen.add(host.uri)
                        }
                        host.retryInterleaved = true
                    }
                }
            }
        }
        val progress = if (host.hls == null) server?.progress(path) else null
        val rate = progress?.bytesPerSecond ?: details?.optLong("read_bytes_per_second") ?: 0L
        val stats =
            JSONObject()
                .put("read_bytes_per_second", rate)
                .put("paused_for_cache", waiting)
                .put("network_cache_mib", host.networkCacheMib)
                .put("network_interleave_diagnostic", host.interleaveDiagnostic)
                .put("network_interleave_retry", host.retryInterleaved)
        if (server != null) {
            stats
                .put("read_bytes", progress?.bytes)
                .put("read_state", JSONObject(server.readState(path)))
            server.interleaveCacheStats(path)?.let { stats.put("buffer", JSONObject(it)) }
        }
        host.stats = stats.toString()
        status
            .put("network_stats", stats)
            .put("network_interleave_diagnostic", host.interleaveDiagnostic)
            .put("network_interleave_retry", host.retryInterleaved)
        if (host.retryInterleaved)
            status.put(
                "network_interleave_restart_ms",
                ((details?.optDouble("position_seconds", 0.0) ?: 0.0) * 1000)
                    .toInt()
                    .coerceAtLeast(0),
            )
    }

    private var backgroundGpuMs = -1.0

    fun draw() {
        val timing = BuildConfig.DEBUG && foreground && hosts.any { it.direct && !it.closing }
        if (timing) {
            val sample = RenderBridgeNative.backgroundGpuTiming(1)
            if (sample.isFinite() && sample > 0) backgroundGpuMs = sample
        }
        try {
            drawSessions()
        } finally {
            if (timing) RenderBridgeNative.backgroundGpuTiming(0)
        }
    }

    private fun drawSessions() {
        if (resumePending) {
            resumePending = false
            foreground = true
            refreshPlayback()
        }
        if (!foreground) return
        for (session in sessions.values) synchronized(session.lock) {
            try {
                if (session.disposed.get()) {
                    cleanup(session)
                    return@synchronized
                }
                if (!active(session) || session.host.handle == 0L || session.diagnosing)
                    return@synchronized
                check(session.host.owner == EGL14.eglGetCurrentContext()) {
                    "MPV owner GL context changed"
                }
                if (session.output.renderer > 0) {
                    pollRetirements(session)
                    finishUploads(session)
                    if (session.display.drawn(session.drawnToken)) {
                        session.ownerDraws++
                        session.output.pairs[session.drawnToken]?.let { pair ->
                            val frame = pair.getLong("frame_id")
                            val epoch = pair.getLong("source_epoch")
                            if (
                                frame != session.lastPostDrawFrame ||
                                    epoch != session.lastPostDrawEpoch
                            ) {
                                val now = System.nanoTime()
                                if (session.lastUniquePostDrawNs > 0L)
                                    session.maxUniquePostDrawGapNs =
                                        maxOf(
                                            session.maxUniquePostDrawGapNs,
                                            now - session.lastUniquePostDrawNs,
                                        )
                                session.lastUniquePostDrawNs = now
                                session.uniquePostDrawFrames++
                                session.lastPostDrawFrame = frame
                                session.lastPostDrawEpoch = epoch
                            }
                            session.end.postDraw(identity(pair), pair.getLong("source_epoch"))
                        }
                    }
                }
                finishCopy(session)
                finishUploads(session)
                if (session.output.copying != null) return@synchronized
                // Open/revise starts MPV paused until Godot displays the first complete pair.
                // Keep the source ticket until a display lease can capture it; paused MPV
                // may have no replacement frame to offer.
                run {
                    val source =
                        session.output.pendingSource
                            ?: MpvSourceNative.acquire(session.host.handle)
                                .takeIf { it.isNotEmpty() }
                                ?.let { JSONObject(it) }
                    session.output.pendingSource = null
                    if (source != null && !capture(session, source)) {
                        session.output.pendingSource = source
                        session.deferredCopies++
                    }
                    // Cached opaque borrowing can be ready immediately: no copy or upload was
                    // submitted. Offer that pair in this draw instead of waiting another tick.
                    finishCopy(session)
                    finishUploads(session)
                }
                if (System.nanoTime() >= session.host.nextStatusNs) {
                    session.host.nextStatusNs = System.nanoTime() + 250_000_000L
                    val status = JSONObject(MpvSourceNative.status(session.host.handle))
                    session.epochChange?.let {
                        status.put("source_epoch_change", it)
                        session.epochChange = null
                    }
                    if (session.host.direct && backgroundGpuMs >= 0)
                        status.put("background_gpu_ms", backgroundGpuMs)
                    if (BuildConfig.DEBUG && session.output.renderer > 0)
                        status.put(
                            "bridge",
                            JSONObject(RenderBridgeNative.stats(session.output.renderer)),
                        )
                    if (status.optBoolean("surface") && !session.host.surfaceProof.ready) {
                        if (status.optBoolean("surface_ready"))
                            session.host.layerSurface?.let { session.host.surfaceProof.start(it) }
                        status.put("surface_ready", false)
                        if (session.host.surfaceProof.timedOut)
                            error("Decoder Surface did not deliver a frame")
                    }
                    if (status.optBoolean("surface"))
                        status.put(
                            "surface_context",
                            JSONObject()
                                .put("session_id", session.id)
                                .put("generation", session.scope.generation)
                                .put("logical_session_id", session.scope.logicalSessionId)
                                .put("source_epoch", status.optLong("last_source_epoch"))
                                .put("mpv_source_handle", session.host.handle),
                        )
                    val details = status.optJSONObject("details")
                    val host = session.host
                    if (
                        (status.optJSONObject("startup_native")?.optLong("file_loaded_us", -1)
                            ?: -1) >= 0
                    ) {
                        host.companions?.let { (audio, captions) ->
                            if (MpvSourceNative.addCompanions(host.handle, audio, captions))
                                host.companions = null
                        }
                    }
                    observeNetwork(host, status, details)
                    details?.optJSONArray("subtitle_tracks")?.let { tracks ->
                        session.host.subtitleTracks = JSONArray(tracks.toString())
                        for (i in 0 until tracks.length()) {
                            val track = tracks.getJSONObject(i)
                            val path = track.optString("external_path")
                            session.host.subtitleKeys[path]?.let { key ->
                                track
                                    .put("encoding_key", key)
                                    .put(
                                        "encoding_invalid",
                                        key in session.host.subtitleEncodingErrors,
                                    )
                            }
                            track.remove("external_path")
                        }
                    }
                    finishQueuedSubtitle(session, details)
                    if (!details?.optString("codec").isNullOrEmpty()) {
                        val available =
                            (details.optJSONArray("audio_tracks")?.length() ?: 0) > 0 &&
                                session.host.audio
                        if (available != session.host.audioAvailable) {
                            session.host.audioAvailable = available
                            refreshPlayback()
                        }
                    }
                    val terminal =
                        if (status.optBoolean("eof_source_resolved"))
                            status.optJSONObject("eof_source_ticket")
                        else null
                    session.end.observe(
                        terminal?.let {
                            MpvEndGate.Source(
                                it.getLong("source_epoch"),
                                it.getLong("frame_id"),
                                it.getLong("pts_us"),
                            )
                        }
                    )
                    event(
                        "mpv_state",
                        session,
                        status
                            .put("startup_bridge", JSONObject(session.host.startup as Map<*, *>))
                            .put("captured_frames", session.captured)
                            .put("capture_ready_count", session.captureReadyCount)
                            .put("capture_to_ready_us", session.captureReadyUs)
                            .put("capture_to_ready_max_us", session.captureReadyMaxUs)
                            .put("display_claims", session.display.heldClaims())
                            .put("post_draw_frames", session.ownerDraws)
                            .put("unique_post_draw_frames", session.uniquePostDrawFrames)
                            .put("display_rejected_pairs", session.display.rejectedCount)
                            .put("display_clock_corrections", session.display.clockCorrections)
                            .put("post_draw_gap_max_us", session.maxUniquePostDrawGapNs / 1000L)
                            .put("producer_copy_deferred", session.deferredCopies)
                            .put("producer_copy_pending", session.output.pendingSource != null)
                            .put("eof_pair_post_draw", session.end.complete())
                            .put("eof_presented_slot", session.end.completedSlot())
                            .put("audio_focus", audioFocusState)
                            .put("foreground", foreground)
                            .put("requested_play", session.host.playing)
                            .put("lifecycle_pauses", lifecyclePauses.get())
                            .put("audio_focus_interruptions", audioFocusInterruptions.get()),
                    )
                    if (
                        status.optString("state") == "failed" || status.optBoolean("render_failed")
                    ) {
                        val reason =
                            status.optString("error") + " " + status.optString("render_error")
                        val code =
                            when {
                                reason.contains("decoder produced no video frame") ->
                                    "MPV_DECODER_NO_FRAME"
                                status.optBoolean("render_failed") -> "MPV_VIDEO_OUTPUT_INTERRUPTED"
                                else -> "MPV_FRAME_PIPELINE_FAILED"
                            }
                        session.diagnosing = true
                        val upstream = host.server?.failure(host.path)
                        PlaybackWorkers.network.post {
                            if (!active(session)) return@post
                            val issue = runCatching {
                                val diagnosis = PlaybackFailure.native(status)
                                when (diagnosis.reason) {
                                    "media_incomplete" ->
                                        PlaybackFailure.indexChecked(
                                            diagnosis,
                                            Mp4BoxCheck.inspect(host.path),
                                        )
                                    "unknown_format" ->
                                        PlaybackFailure.headChecked(
                                            diagnosis,
                                            Mp4BoxCheck.inspectHead(host.path),
                                        )
                                    else -> diagnosis
                                }
                            }
                                .getOrElse { PlaybackFailure(detail = reason) }
                            if (active(session))
                                fail(session, code, PlaybackFailureException(issue), upstream)
                        }
                    }
                }
            } catch (failure: Throwable) {
                fail(session, "MPV_FRAME_PIPELINE_FAILED", failure)
            }
        }
        for (host in hosts) if (host.closing && sessions.values.none { it.host === host }) {
            try {
                if (
                    host.handle == 0L ||
                        MpvSourceNative.close(
                            host.handle,
                            host.owner != EGL14.eglGetCurrentContext(),
                        )
                ) {
                    host.handle = 0
                    host.surfaceProof.cancel()
                    layerSurfaceLease.release(host) {
                        VideoLayerNative.destroySurface()
                        host.layerSurface?.release()
                        host.layerSurface = null
                    }
                    host.closeDescriptors()
                    hosts.remove(host)
                }
            } catch (_: Throwable) {
                /* Preserve ownership and retry; never close a descriptor still used by MPV. */
            }
        }
    }

    private fun capture(session: Session, source: JSONObject): Boolean {
        session.captureStartedNs = System.nanoTime()
        val producer = source.getLong("producer_token")
        var releaseProducer = true
        try {
            check(
                source.getBoolean("source_ticket_valid") &&
                    source.getBoolean("producer_fence_ready") &&
                    source.getBoolean("owner_context_shared")
            )
            val width = source.getInt("width")
            val height = source.getInt("height")
            check(!session.stereo || (if (session.topBottom) height else width) % 2 == 0)
            val epoch = source.getLong("source_epoch")
            when (session.epochs.observe(epoch)) {
                MpvSourceEpochGate.Action.DROP -> return true
                MpvSourceEpochGate.Action.REVISE -> {
                    // Publish the discontinuity with the next sanitized native status.
                    session.epochChange =
                        JSONObject().put("previous", session.epochs.epoch).put("next", epoch)
                    session.host.nextStatusNs = 0
                    return true
                }
                MpvSourceEpochGate.Action.ACCEPT -> Unit
            }
            if (session.output.renderer == 0L) {
                session.output.owner = EGL14.eglGetCurrentContext()
                session.output.renderer =
                    RenderBridgeNative.create(
                        width,
                        height,
                        OPAQUE_MASK_WIDTH,
                        OPAQUE_MASK_HEIGHT,
                        session.stereo,
                        session.topBottom,
                    )
                // Ordinary playback also keeps the immutable MPV texture until Godot's last draw.
                // Avoid a second full-resolution RGBA read/write (256 MiB per 8192x4096 frame).
                // retire()/cleanup() release the producer through a consumer-context GPU fence;
                // display pins, seeks and mode changes retain the same ownership rules as Alpha.
                session.output.borrow =
                    RenderBridgeNative.enableBorrowedColor(session.output.renderer)
                if (session.host.direct)
                    check(RenderBridgeNative.setSlotLimit(session.output.renderer, 5))
            }
            val buffer = source.optLong("hardware_buffer")
            val token =
                if (buffer != 0L)
                    RenderBridgeNative.captureOpaqueBuffer(
                        session.output.renderer,
                        buffer,
                        source.getInt("buffer_width"),
                        source.getInt("buffer_height"),
                    )
                else
                    RenderBridgeNative.captureOpaqueTexture(
                        session.output.renderer,
                        source.getInt("color_texture_id"),
                    )
            if (token == 0L) {
                // A full consumer ring must not consume the only remaining EOF
                // frame. Keep the immutable producer lease and retry next draw.
                releaseProducer = false
                return false
            }
            source.remove("hardware_buffer")
            if (buffer != 0L || session.output.borrow) {
                session.output.copyingProducer = producer
                releaseProducer = false
            }
            val ticket =
                DecodedFrameGate.Ticket(
                    session.scope,
                    source.getLong("frame_id"),
                    source.getLong("pts_us"),
                    1,
                    1,
                )
            PlaybackFrameContract.color(
                source,
                session.scope,
                token,
                session.host.handle,
                session.stereo,
                session.topBottom,
            )
            session.output.copying = ticket to token
            session.output.copyingPair = source
            return true
        } finally {
            // This consumer fence follows the full-resolution GPU copy and small
            // input staging. There is never a CPU readback of the source image.
            if (releaseProducer)
                check(
                    MpvSourceNative.release(
                        session.host.handle,
                        producer,
                    )
                ) {
                    "Producer lease release failed"
                }
        }
    }

    private fun finishCopy(session: Session) {
        val copying = session.output.copying ?: return
        if (!RenderBridgeNative.ready(session.output.renderer, copying.second)) return
        val readyUs = (System.nanoTime() - session.captureStartedNs) / 1000
        session.captureReadyCount++
        session.captureReadyUs += readyUs
        session.captureReadyMaxUs = maxOf(session.captureReadyMaxUs, readyUs)
        val texture = RenderBridgeNative.texture(session.output.renderer, copying.second)
        val pair = session.output.copyingPair ?: error("Immutable copy descriptor missing")
        // Decoder images get a new texture each frame and always use zero-copy: no CPU planes.
        pair.put("color_texture_id", texture).put("consumer_copy_fence_ready", true)
        if (pair.has("buffer_width")) {
            val image = RenderBridgeNative.colorImage(session.output.renderer, copying.second)
            check(image != 0L)
            pair
                .put("color_target", "external")
                .put("color_egl_image", image.toString())
                .put(
                    "color_uv_scale",
                    JSONArray(
                        listOf(
                            pair.getDouble("width") / pair.getDouble("buffer_width"),
                            pair.getDouble("height") / pair.getDouble("buffer_height"),
                        )
                    ),
                )
        }
        val lease = PlaybackDisplayLeases.Lease(copying.first, pair, session.output.copyingProducer)
        session.output.copyingProducer = 0L
        session.output.leases[copying.second] = lease
        session.output.copying = null
        session.output.copyingPair = null
        session.captured++
        check(
            RenderBridgeNative.alphaReady(
                session.output.renderer,
                copying.second,
            )
        ) {
            "Opaque mask must share the completed color fence"
        }
        session.output.alphaUploads[copying.second] = PlaybackDisplayLeases.ReadyMask(pair)
    }

    private fun finishUploads(session: Session) {
        val iterator = session.output.alphaUploads.iterator()
        while (iterator.hasNext()) {
            val (token, upload) = iterator.next()
            if (!RenderBridgeNative.alphaReady(session.output.renderer, token)) continue
            iterator.remove()
            val pair =
                PlaybackFrameContract.complete(
                    upload.pair,
                    upload.pair.getInt("color_texture_id"),
                    RenderBridgeNative.alphaTexture(session.output.renderer, token),
                    OPAQUE_MASK_WIDTH,
                    OPAQUE_MASK_HEIGHT,
                )
            val obsolete = session.display.offer(identity(pair))
            if (obsolete == token) {
                retire(session, token)
                continue
            }
            obsolete?.let { retire(session, it) }
            session.output.pairs[token] = pair
            session.latestPair = pair.toString()
            // Godot claims the oldest ready pair; a newer one is offered once that is claimed. When
            // a full
            // queue drops the oldest (the one Godot was told about), tell Godot the new oldest:
            // otherwise its
            // claim of the dropped pair fails and no notice ever comes again (frozen picture at
            // high rates).
            val head = session.display.readyToken()
            if (head != null && (head == token || obsolete != null))
                session.output.pairs[head]?.let {
                    emit(
                        "mpv_pair_available",
                        session.id,
                        it.toString(),
                    )
                }
        }
    }

    private fun identity(pair: JSONObject) = PlaybackFrameContract.identity(pair)

    fun claim(id: Int, token: Long): String {
        val session = sessions[id] ?: return ""
        val next: String?
        val claimed: String
        synchronized(session.lock) {
            if (!active(session) || session.display.claim(token) == null) return ""
            claimed = session.output.pairs[token]?.toString() ?: ""
            next = session.display.readyToken()?.let { session.output.pairs[it]?.toString() }
        }
        // The next ready pair (a burst) is drawn on Godot's following frame.
        next?.let { emit("mpv_pair_available", session.id, it) }
        return claimed
    }

    /**
     * Capture on a real owner draw callback, while the original display claim is pinned. Its
     * returned copy outlives the old processing session, without a decoder lease.
     */
    fun freeze(id: Int, token: Long, request: Int): Boolean {
        val session = sessions[id] ?: return false
        if (request <= 0 || !freezePending.compareAndSet(false, true)) return false
        synchronized(session.lock) {
            if (!active(session) || !session.display.pin(token)) {
                freezePending.set(false)
                return false
            }
        }
        try {
            render(
                Runnable {
                    synchronized(session.lock) {
                        val report =
                            JSONObject().put("request_id", request).put("slot_token", token)
                        try {
                            check(active(session)) { "Freeze source no longer active" }
                            val pair = JSONObject(session.output.pairs.getValue(token).toString())
                            val copy = RenderBridgeNative.freezePair(session.output.renderer, token)
                            frozenFrames[copy[0]] = AtomicInteger(1)
                            pair
                                .put("frozen_frame_id", copy[0])
                                .put("freeze_copy_us", copy[5])
                                .put("color_target", "texture")
                                .put("color_texture_id", copy[1])
                                .put("alpha_texture_id", copy[2])
                                .put("color_egl_image", "0")
                                .put("color_uv_scale", JSONArray(listOf(1.0, 1.0)))

                            report.put("pair", pair).put("state", "ready")
                        } catch (failure: Throwable) {
                            report.put("state", "failed").put("error", failure.message)
                            if (BuildConfig.DEBUG)
                                android.util.Log.w(
                                    "ImmivioMpvFreeze",
                                    "Frame freeze failed",
                                    failure,
                                )
                        } finally {
                            session.display.unpin(token)
                            freezePending.set(false)
                            release(session, token)
                        }
                        emit("mpv_frozen_pair", session.id, report.toString())
                    }
                }
            )
            return true
        } catch (_: Throwable) {
            synchronized(session.lock) { session.display.unpin(token) }
            freezePending.set(false)
            return false
        }
    }

    fun releaseFrozen(id: Long) {
        if (id <= 0) return
        render(
            Runnable {
                val refs = frozenFrames[id] ?: return@Runnable
                if (
                    refs.decrementAndGet() == 0 &&
                        frozenFrames.remove(
                            id,
                            refs,
                        )
                )
                    RenderBridgeNative.releaseFrozen(id)
            }
        )
    }

    fun retainFrozen(id: Long): Boolean {
        val refs = frozenFrames[id] ?: return false
        while (true) {
            val count = refs.get()
            if (count <= 0) return false
            if (refs.compareAndSet(count, count + 1)) return true
        }
    }

    fun acknowledge(id: Int, token: Long): Boolean {
        val session = sessions[id] ?: return false
        synchronized(session.lock) {
            val pair = session.output.pairs[token] ?: return false
            if (!active(session) || !session.display.acknowledge(token)) return false
            session.drawnToken = token
            pair.put("pair_presented", true)
            session.firstPair = true
            session.host.markStartup("first_pair_bound_ms")
            return true
        }
    }

    fun detach(id: Int, token: Long): Boolean {
        val session = sessions[id] ?: return false
        synchronized(session.lock) { if (!session.display.detach(token)) return false }
        render(
            Runnable {
                synchronized(session.lock) {
                    if (
                        session.output.renderer > 0 &&
                            session.output.owner == EGL14.eglGetCurrentContext() &&
                            !session.display.owns(token)
                    )
                        retire(session, token)
                }
            }
        )
        return true
    }

    private fun release(session: Session, token: Long) {
        render(
            Runnable {
                synchronized(session.lock) {
                    if (
                        session.output.renderer > 0 &&
                            session.output.owner == EGL14.eglGetCurrentContext() &&
                            !session.display.owns(token)
                    )
                        retire(session, token)
                }
            }
        )
    }

    private fun retire(session: Session, token: Long) {
        check(!session.display.owns(token)) { "Cannot retire a Godot display claim" }
        val lease = session.output.leases.remove(token) ?: return
        session.output.pairs.remove(token)
        RenderBridgeNative.retire(
            session.output.renderer,
            token,
        )
        session.output.retiring[token] = lease.producer
    }

    fun requestPixelMask(request: Int, id: Int, token: Long): Boolean {
        if (!BuildConfig.DEBUG || request <= 0) return false
        val session = sessions[id] ?: return false
        val pair =
            synchronized(session.lock) {
                if (
                    !active(session) ||
                        !session.output.pairs.containsKey(token) ||
                        !session.display.pin(token)
                )
                    return false
                JSONObject(session.output.pairs.getValue(token).toString())
            }
        try {
            render(
                Runnable {
                    synchronized(session.lock) {
                        val report = JSONObject().put("request_id", request).put("pair", pair)
                        try {
                            check(
                                session.output.renderer > 0 &&
                                    session.output.owner == EGL14.eglGetCurrentContext()
                            )
                            val pixels = pair.getInt("alpha_width") * pair.getInt("alpha_height")
                            val buffer = ByteBuffer.allocateDirect(pixels)
                            check(
                                RenderBridgeNative.readAlpha(
                                    session.output.renderer,
                                    token,
                                    buffer,
                                )
                            )
                            val bytes = ByteArray(pixels)
                            buffer.position(0)
                            buffer.get(bytes)
                            val app = context() ?: error("Activity unavailable")
                            val directory =
                                java.io.File(app.filesDir, "diagnostics").apply { mkdirs() }
                            val name = "mpv_pixel_mask_$request.r8"
                            val temporary = java.io.File.createTempFile("mask-", ".tmp", directory)
                            try {
                                temporary.writeBytes(bytes)
                                check(
                                    temporary.renameTo(
                                        java.io.File(
                                            directory,
                                            name,
                                        )
                                    )
                                )
                            } finally {
                                temporary.delete()
                            }
                            report
                                .put("state", "ready")
                                .put("mask_file", name)
                                .put("mask_bytes", pixels)
                                .put("mask_origin", "same_pinned_pair_native_R8_readback")
                        } catch (failure: Throwable) {
                            report.put("state", "failed").put("error", failure.message)
                            unpinPixelPair(id, token)
                        }
                        emit("mpv_pixel_mask", request, report.toString())
                    }
                }
            )
            return true
        } catch (_: Throwable) {
            synchronized(session.lock) { session.display.unpin(token) }
            return false
        }
    }

    fun unpinPixelPair(id: Int, token: Long): Boolean {
        if (!BuildConfig.DEBUG) return false
        return unpinPair(id, token)
    }

    fun pinPair(id: Int, token: Long): Boolean {
        val session = sessions[id] ?: return false
        synchronized(session.lock) {
            return active(session) && session.display.pin(token)
        }
    }

    fun unpinPair(id: Int, token: Long): Boolean {
        val session = sessions[id] ?: return false
        synchronized(session.lock) { if (!session.display.unpin(token)) return false }
        release(session, token)
        return true
    }

    private fun pollRetirements(session: Session) {
        val iterator = session.output.retiring.entries.iterator()
        while (iterator.hasNext()) {
            val (token, producer) = iterator.next()
            if (!RenderBridgeNative.retired(session.output.renderer, token)) continue
            if (producer > 0)
                check(MpvSourceNative.release(session.host.handle, producer)) {
                    "Borrowed producer release failed"
                }
            iterator.remove()
        }
    }

    private fun cleanup(session: Session) {
        session.output.pendingSource?.let { source ->
            if (session.host.owner == EGL14.eglGetCurrentContext()) {
                check(
                    MpvSourceNative.release(
                        session.host.handle,
                        source.getLong("producer_token"),
                    )
                )
            } else {
                // The lost owner context cannot insert a consumer release fence.
                session.host.closing = true
                session.host.surfaceProof.cancel()
                MpvSourceNative.close(session.host.handle, true)
            }
            session.output.pendingSource = null
        }
        if (session.output.renderer > 0) {
            if (session.output.owner != EGL14.eglGetCurrentContext()) {
                RenderBridgeNative.abandon(session.output.renderer)
                session.output.renderer = 0
                session.output.retiring.clear()
            } else {
                session.output.copying?.let {
                    RenderBridgeNative.retire(
                        session.output.renderer,
                        it.second,
                    )
                    session.output.retiring[it.second] = session.output.copyingProducer
                }
                session.output.copyingProducer = 0L
                session.output.copying = null
                session.output.copyingPair = null
                session.output.alphaUploads.clear()
                session.output.leases.keys
                    .toList()
                    .filter { !session.display.owns(it) }
                    .forEach { retire(session, it) }
                pollRetirements(session)
            }
        }
        if (session.display.heldClaims() > 0 || session.output.retiring.isNotEmpty()) return
        if (session.output.renderer > 0) RenderBridgeNative.close(session.output.renderer)
        session.output.renderer = 0
        session.output.leases.clear()
        session.output.pairs.clear()
        sessions.remove(session.id)
        event(
            "mpv_released",
            session,
            JSONObject().put("renderer_closed", true).put("held_slots", 0),
        )
    }

    private fun dispose(session: Session, closeHost: Boolean) {
        if (!session.disposed.compareAndSet(false, true)) return
        session.normal.close()
        synchronized(session.lock) { session.display.close() }
        if (closeHost) {
            session.host.closing = true
            session.host.surfaceProof.cancel()
            if (session.host.handle > 0) MpvSourceNative.setPlaying(session.host.handle, false)
            refreshPlayback()
        }
        event("mpv_detach", session, JSONObject().put("reason", "generation_invalidated"))
    }

    private fun fail(
        session: Session,
        code: String,
        failure: Throwable,
        upstream: PlaybackFailure? = null,
    ) {
        if (session.disposed.get()) return
        val report =
            PlaybackFailure.report(
                if (failure is StrmFailure) failure.code else code,
                failure,
                "opening",
                upstream,
            )
        event("mpv_error", session, report)
        gate.invalidate(session.id)
        dispose(session, true)
    }

    fun close(id: Int) {
        sessions[id]?.let {
            gate.invalidate(id)
            dispose(it, true)
        }
    }

    // File worker only. GL must keep drawing until the last display lease retires.
    fun awaitFileRelease(uri: String) {
        val deadline = System.nanoTime() + 5_000_000_000L
        val prefix = uri.trimEnd('/') + "/"
        while (true) {
            val readers = hosts.filter { it.uri == uri || it.uri.startsWith(prefix) }
            if (readers.isEmpty()) return
            check(readers.all { it.closing }) { "Stop playback before file management" }
            if (System.nanoTime() >= deadline) {
                val stage = runCatching {
                    JSONObject(MpvSourceNative.closeWait(readers.first().handle)).optString("stage")
                }
                    .getOrNull()
                error("Playback is still closing (${stage ?: "release"}). Try again")
            }
            Thread.sleep(25)
        }
    }

    fun hasActiveVideo(): Boolean = sessions.isNotEmpty()

    fun pause() {
        lifecyclePauses.incrementAndGet()
        resumePending = false
        foreground = false
        hosts.forEach {
            if (it.handle > 0)
                MpvSourceNative.setPlaying(
                    it.handle,
                    false,
                )
        }
        refreshPlayback()
    }

    fun resume() {
        // Wait for the first Godot draw with an EGL context before resuming playback.
        resumePending = true
    }

    fun contextCreated() {
        frozenFrames.keys.toList().forEach {
            RenderBridgeNative.releaseFrozen(it)
            frozenFrames.remove(it)
        }
        // A real recreated context invalidates the complete pipeline. Initial
        // creation has no sessions; UI can reopen the same authorized URI.
        sessions.values.forEach {
            fail(
                it,
                "MPV_GL_CONTEXT_RECREATED",
                IllegalStateException("Owner context recreated"),
            )
        }
    }

    companion object {
        private val subtitleDelayRangeMs = -60_000..60_000

        internal fun validSyncDelays(subtitleMs: Int, audioMs: Int, secondaryMs: Int?) =
            subtitleMs in subtitleDelayRangeMs &&
                audioMs in -10_000..10_000 &&
                (secondaryMs == null || secondaryMs in subtitleDelayRangeMs)

        internal inline fun dispatchFrameStep(
            handle: Long,
            playing: Boolean,
            forward: Boolean,
            step: (Long, Boolean) -> Boolean,
        ) = !playing && handle > 0 && step(handle, forward)

        private const val AWAIT_QUEUED = -1L
        private const val QUEUED_SUBTITLE_WAIT_MS = 10_000L
        private const val OPAQUE_MASK_WIDTH = 320
        private const val OPAQUE_MASK_HEIGHT = 320
    }

    fun shutdown() {
        stopped = true
        gate.shutdown()
        sessions.values.forEach { dispose(it, true) }
        // Android may never deliver another draw during termination. Forget old
        // owner references and let each shared native context release its objects.
        hosts.forEach { host -> if (host.handle > 0) MpvSourceNative.close(host.handle, true) }
        Thread(
                {
                    for (host in hosts.toList()) {
                        while (host.handle > 0) {
                            if (MpvSourceNative.close(host.handle, true)) {
                                host.handle = 0
                                break
                            }
                            Thread.sleep(20)
                        }
                        host.closeDescriptors()
                    }
                },
                "QuestMpvDispose",
            )
            .start()
        // Session resources close above; the shared playback worker survives
        // Activity recreation so playback callbacks retain one worker owner.
    }
}
