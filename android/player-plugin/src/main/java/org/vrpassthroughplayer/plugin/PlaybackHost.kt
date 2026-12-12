package org.vrpassthroughplayer.plugin

import android.opengl.EGLContext
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/** Decoder lifetime and playback controls, distinct from each presentation generation. */
internal class PlaybackHost(
    val uri: String,
    val startMs: Int,
    val hardware: Boolean,
    val audio: Boolean,
    val exactStart: Boolean,
    releaseNetwork: (String) -> Unit,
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
    val subtitleKeys =
        ConcurrentHashMap<String, String>() // staged path -> stable, non-secret identity
    val subtitleEncodingErrors = ConcurrentHashMap.newKeySet<String>()
    val importingSubtitle = AtomicBoolean(false)
    @Volatile var audioEnabled = audio
    @Volatile var audioAvailable = audio
    val resources = PlaybackSourceResources(releaseNetwork)

    fun closeDescriptors() = synchronized(this) { resources.close() }

    @Volatile var subtitleCommand = 0L
    @Volatile var secondarySubtitleCommand = 0L
    @Volatile var subtitleTracks = org.json.JSONArray()
    var nextStatusNs = 0L // GL only
}
