package org.vrpassthroughplayer.plugin

import java.io.File
import java.lang.reflect.Modifier
import java.net.URL
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.*
import org.junit.Test
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Fixture
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Reply

class BridgeWiringTest {
    @Test
    fun syncAllowsSixtySecondsForEachSubtitleAndTenForAudio() {
        for (sign in listOf(-1, 1)) {
            assertTrue(MpvVideoBridge.validSyncDelays(sign * 60_000, sign * 10_000, null))
            assertTrue(MpvVideoBridge.validSyncDelays(sign * 60_000, 0, -sign * 60_000))
            assertFalse(MpvVideoBridge.validSyncDelays(sign * 60_001, 0, null))
            assertFalse(MpvVideoBridge.validSyncDelays(0, 0, sign * 60_001))
            assertFalse(MpvVideoBridge.validSyncDelays(0, sign * 10_001, 0))
        }
    }

    @Test
    fun frameStepForwardsBothDirectionsOnlyForPausedSources() {
        val calls = mutableListOf<Pair<Long, Boolean>>()
        val step = { handle: Long, forward: Boolean -> calls.add(handle to forward) }
        for (forward in listOf(true, false)) {
            assertTrue(MpvVideoBridge.dispatchFrameStep(42L, false, forward, step))
            assertFalse(MpvVideoBridge.dispatchFrameStep(42L, true, forward, step))
            assertFalse(MpvVideoBridge.dispatchFrameStep(0L, false, forward, step))
        }
        assertEquals(listOf(42L to true, 42L to false), calls)
    }

    @Test
    fun frameStepKeepsLegacyAndDirectionalJniSignatures() {
        val source = MpvSourceNative::class.java
        val legacy = source.getMethod("frameStep", Long::class.javaPrimitiveType)
        val directional =
            source.getMethod(
                "frameStepDirection",
                Long::class.javaPrimitiveType,
                Boolean::class.javaPrimitiveType,
            )
        for (method in listOf(legacy, directional)) {
            assertTrue(Modifier.isStatic(method.modifiers))
            assertTrue(Modifier.isNative(method.modifiers))
            assertEquals(Boolean::class.javaPrimitiveType, method.returnType)
        }
    }

    @Test
    fun videoLayerCapabilitiesExposeBooleanGodotAndNativeMethods() {
        // Loading the plugin on the host JVM would require Godot and Android GL classes.
        val plugin =
            File("src/main/java/org/vrpassthroughplayer/plugin/QuestPlayerPlugin.kt")
                .readText()
                .filterNot { it.isWhitespace() }
        val capabilities =
            mapOf(
                "video_layer_filters_supported" to "filtersSupported",
                "video_layer_color_scale_bias" to "colorScaleBiasSupported",
                "video_layer_alpha_blend" to "alphaBlendSupported",
            )
        for ((scriptName, nativeName) in capabilities) {
            val declaration = "@UsedByGodotfun$scriptName():Boolean="
            val guard = "!closed.get()&&VideoLayerNative.loaded&&"
            assertTrue(
                scriptName,
                plugin.contains("$declaration${guard}VideoLayerNative.$nativeName()"),
            )
            val method = VideoLayerNative::class.java.getMethod(nativeName)
            assertTrue(nativeName, Modifier.isStatic(method.modifiers))
            assertTrue(nativeName, Modifier.isNative(method.modifiers))
            assertEquals(Boolean::class.javaPrimitiveType, method.returnType)
        }
    }

    @Test
    fun motionUsesRelativeCountsBeforePositionAndResetsInvalidCoordinates() {
        assertEquals(2f to -1f, ExternalInputProbe.relativeOrPosition(2f, -1f, 4f to 2f, 4f, 2f))
        assertEquals(1f to 3f, ExternalInputProbe.relativeOrPosition(0f, 0f, 4f to 2f, 5f, 5f))
        assertEquals(
            0f to 0f,
            ExternalInputProbe.relativeOrPosition(0f, 0f, Float.NaN to 2f, 4f, 5f),
        )
        assertEquals(0f to 0f, ExternalInputProbe.relativeOrPosition(0f, 0f, null, 4f, 5f))
    }

    @Test
    fun axisHysteresisAndKeyPrivacy() {
        assertEquals(1, ExternalInputProbe.axisState(0, .7f))
        assertEquals(1, ExternalInputProbe.axisState(1, .5f))
        assertEquals(0, ExternalInputProbe.axisState(1, .35f))
        assertEquals(-1, ExternalInputProbe.axisState(0, -.8f))
        assertEquals("printable", ExternalInputProbe.keyCode("KEYCODE_A", true))
        assertEquals("KEYCODE_MEDIA_PLAY", ExternalInputProbe.keyCode("KEYCODE_MEDIA_PLAY", false))
    }

    @Test
    fun hlsRebasesVariantsAndRestrictsCredentialsToOrigin() {
        val seen = CopyOnWriteArrayList<String>()
        Fixture { _, headers, _ ->
            seen.add("cdn:" + headers["authorization"])
            Reply(body = "#EXTM3U\n#EXTINF:5,\nfragment.ts\n".toByteArray())
        }
            .use { cdn ->
                Fixture { line, headers, _ ->
                    seen.add(line.substringBefore(" HTTP") + ":" + headers["authorization"])
                    val body =
                        if (line.contains("/live/main.m3u8"))
                            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nvariant.m3u8\n"
                        else "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\n${cdn.url}/child.m3u8\n"
                    Reply(body = body.toByteArray())
                }
                    .use { origin ->
                        val request =
                            ExternalPlaybackRequest.parse(
                                "android.intent.action.VIEW",
                                origin.url + "/live/main.m3u8",
                                null,
                                "video/mp2t",
                                false,
                                headers = mapOf("Authorization" to "private"),
                                startMs = 735,
                            )
                        assertTrue(ExternalHls.matches(request))
                        assertEquals(735, request.startMs)
                        LocalStreamServer().use { local ->
                            val hls = ExternalHls(local, request)
                            val root = hls.publish()
                            fun child(url: String): String {
                                val data = URL(url).readText()
                                assertFalse(data.contains("private"))
                                assertFalse(data.contains(cdn.url))
                                return data.trim().substringAfterLast('\n').also {
                                    assertTrue(local.hasSource(it))
                                }
                            }
                            val segment = child(child(child(root)))
                            assertEquals(
                                listOf(
                                    "GET /live/main.m3u8:private",
                                    "GET /live/variant.m3u8:private",
                                    "cdn:null",
                                ),
                                seen.toList(),
                            )
                            hls.close()
                            assertFalse(local.hasSource(root))
                            assertFalse(local.hasSource(segment))
                        }
                    }
            }
    }
}
