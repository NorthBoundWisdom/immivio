package org.vrpassthroughplayer.plugin

/** Shared audio gain/mute validation and focus-refresh transitions for MPV playback. */
internal object MpvAudioControl {
    const val VOLUME_MIN = 0.0
    const val VOLUME_MAX = 130.0
    const val VOLUME_DEFAULT = 100.0

    fun valid(trackId: Int, volume: Double): Boolean =
        trackId >= -1 && volume.isFinite() && volume in VOLUME_MIN..VOLUME_MAX

    data class State(
        var trackId: Int = -1,
        var volume: Double = VOLUME_DEFAULT,
        var muted: Boolean = false,
        var enabled: Boolean = true,
    )

    data class Outcome(
        val accepted: Boolean,
        val refreshPlayback: Boolean,
        val explicitRefresh: Boolean,
    )

    fun apply(
        state: State,
        hasHandle: Boolean,
        trackId: Int,
        volume: Double,
        muted: Boolean,
        pauseBeforeReenable: () -> Unit,
        dispatch: (Int, Double, Boolean) -> Boolean,
    ): Outcome {
        if (!valid(trackId, volume)) return Outcome(false, false, false)
        if (!hasHandle) {
            state.volume = volume
            state.muted = muted
            return if (trackId <= 0) {
                state.trackId = trackId
                state.enabled = trackId != 0
                Outcome(true, false, false)
            } else {
                Outcome(false, false, false)
            }
        }
        val prevEnabled = state.enabled
        val nextEnabled = trackId != 0
        val pausedForReenable = nextEnabled && !prevEnabled
        if (pausedForReenable) pauseBeforeReenable()
        val ok = dispatch(trackId, volume, muted)
        if (ok) {
            state.trackId = trackId
            state.volume = volume
            state.muted = muted
            state.enabled = nextEnabled
        }
        val refresh = pausedForReenable || (ok && prevEnabled != nextEnabled)
        return Outcome(ok, refresh, refresh && ok && nextEnabled)
    }
}
