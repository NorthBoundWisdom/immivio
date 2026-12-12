package org.vrpassthroughplayer.plugin

import org.junit.Assert.*
import org.junit.Test

class MpvAudioControlTest {
    @Test
    fun validatesTrackAndVolumeRangeUpTo130() {
        assertTrue(MpvAudioControl.valid(-1, 0.0))
        assertTrue(MpvAudioControl.valid(0, 100.0))
        assertTrue(MpvAudioControl.valid(2, 130.0))
        assertFalse(MpvAudioControl.valid(-2, 100.0))
        assertFalse(MpvAudioControl.valid(1, -0.01))
        assertFalse(MpvAudioControl.valid(1, 130.01))
        assertFalse(MpvAudioControl.valid(1, Double.NaN))
        assertFalse(MpvAudioControl.valid(1, Double.POSITIVE_INFINITY))
        assertFalse(MpvAudioControl.valid(1, Double.NEGATIVE_INFINITY))
    }

    @Test
    fun storesGainBeforeNativeHandleAndPreservesTrackRetry() {
        val state = MpvAudioControl.State()
        var dispatched = 0
        val preAuto =
            MpvAudioControl.apply(
                state = state,
                hasHandle = false,
                trackId = -1,
                volume = 125.0,
                muted = true,
                pauseBeforeReenable = { error("Should not pause without handle") },
                dispatch = { _, _, _ ->
                    dispatched++
                    true
                },
            )
        assertTrue(preAuto.accepted)
        assertFalse(preAuto.refreshPlayback)
        assertEquals(0, dispatched)
        assertEquals(125.0, state.volume, 0.0)
        assertTrue(state.muted)
        assertEquals(-1, state.trackId)
        assertTrue(state.enabled)

        val preSpecific =
            MpvAudioControl.apply(
                state = state,
                hasHandle = false,
                trackId = 3,
                volume = 85.0,
                muted = false,
                pauseBeforeReenable = { error("Should not pause without handle") },
                dispatch = { _, _, _ ->
                    dispatched++
                    true
                },
            )
        assertFalse(preSpecific.accepted)
        assertFalse(preSpecific.refreshPlayback)
        assertEquals(85.0, state.volume, 0.0)
        assertFalse(state.muted)
        assertEquals(-1, state.trackId)
    }

    @Test
    fun volumeAndMuteAdjustmentsSkipPlaybackRefreshWhenAudioEnabledUnchanged() {
        val state =
            MpvAudioControl.State(trackId = 1, volume = 100.0, muted = false, enabled = true)
        var pauses = 0
        val calls = mutableListOf<Triple<Int, Double, Boolean>>()
        val boost =
            MpvAudioControl.apply(
                state = state,
                hasHandle = true,
                trackId = 1,
                volume = 130.0,
                muted = false,
                pauseBeforeReenable = { pauses++ },
                dispatch = { track, volume, muted ->
                    calls.add(Triple(track, volume, muted))
                    true
                },
            )
        assertTrue(boost.accepted)
        assertFalse(boost.refreshPlayback)
        assertEquals(0, pauses)
        assertEquals(130.0, state.volume, 0.0)
        assertFalse(state.muted)

        val mute =
            MpvAudioControl.apply(
                state = state,
                hasHandle = true,
                trackId = 1,
                volume = 130.0,
                muted = true,
                pauseBeforeReenable = { pauses++ },
                dispatch = { track, volume, muted ->
                    calls.add(Triple(track, volume, muted))
                    true
                },
            )
        assertTrue(mute.accepted)
        assertFalse(mute.refreshPlayback)
        assertEquals(0, pauses)
        assertTrue(state.muted)
        assertEquals(
            listOf(Triple(1, 130.0, false), Triple(1, 130.0, true)),
            calls,
        )
    }

    @Test
    fun disablingAndReenablingTrackTriggersPlaybackRefresh() {
        val state =
            MpvAudioControl.State(trackId = 1, volume = 115.0, muted = false, enabled = true)
        var pauses = 0
        val disable =
            MpvAudioControl.apply(
                state = state,
                hasHandle = true,
                trackId = 0,
                volume = 115.0,
                muted = false,
                pauseBeforeReenable = { pauses++ },
                dispatch = { _, _, _ -> true },
            )
        assertTrue(disable.accepted)
        assertTrue(disable.refreshPlayback)
        assertFalse(disable.explicitRefresh)
        assertFalse(state.enabled)
        assertEquals(0, pauses)

        val rejectedReenable =
            MpvAudioControl.apply(
                state = state,
                hasHandle = true,
                trackId = 99,
                volume = 115.0,
                muted = false,
                pauseBeforeReenable = { pauses++ },
                dispatch = { _, _, _ -> false },
            )
        assertFalse(rejectedReenable.accepted)
        assertTrue(rejectedReenable.refreshPlayback)
        assertFalse(rejectedReenable.explicitRefresh)
        assertFalse(state.enabled)
        assertEquals(1, pauses)

        val reenable =
            MpvAudioControl.apply(
                state = state,
                hasHandle = true,
                trackId = 2,
                volume = 115.0,
                muted = false,
                pauseBeforeReenable = { pauses++ },
                dispatch = { _, _, _ -> true },
            )
        assertTrue(reenable.accepted)
        assertTrue(reenable.refreshPlayback)
        assertTrue(reenable.explicitRefresh)
        assertTrue(state.enabled)
        assertEquals(2, state.trackId)
        assertEquals(2, pauses)
    }
}
