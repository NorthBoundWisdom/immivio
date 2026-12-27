package org.vrpassthroughplayer.plugin

import java.net.URI
import java.net.URL
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.*
import org.junit.Test
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Fixture
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Reply

class MediaCompatibilityTest {
    @Test
    fun appleDoubleFilesNeedAMatchingOriginalAndDirectoriesStayHidden() {
        assertEquals(
            setOf("._one.mp4"),
            MediaKinds.macCompanions(listOf("one.mp4", "._one.mp4", "._two.mp4")),
        )
        assertTrue(MediaKinds.hiddenFolder(".metadata"))
        assertFalse(MediaKinds.hiddenFolder("Film.1"))
        assertTrue(MediaKinds.listedFileName("a%#?.mkv"))
    }

    @Test
    fun audioKeepsTheEntireFilenameAndAllowsThirtyTwoChoices() {
        val files = (1..40).map { "clip.$it.m4a" }
        val names = SidecarAudio.select("clip.mp4", files)
        assertEquals(32, names.size)
        assertTrue(names.all { SidecarAudio.title("clip.mp4", it) == it })
        assertTrue(SidecarAudio.Track("sample", "sample", requiredPrimary = true).requiredPrimary)
    }

    @Test
    fun skippedExportDoesNotUseOneOfTheEightSlots() {
        val names = listOf("film.vtt", "film.ass", "film.srt") + (1..9).map { "film.$it.srt" }
        val tracks =
            SidecarSubtitles.forDirectoryVideo(
                "film.mp4",
                { names },
                { _, _ -> false },
                { it.title == "film.vtt" },
            ) { _, name ->
                SidecarSubtitles.Track(name, name)
            }
        assertEquals(8, tracks.size)
        assertEquals(listOf("film.srt", "film.ass"), tracks.take(2).map { it.title })
        assertFalse(tracks.any { it.title == "film.vtt" })
    }

    @Test
    fun renamingADottedFolderDoesNotTreatItsNameAsAnExtension() {
        val bundle =
            RenameBundle("Season.1", "Show.2", listOf("Season.1", "Season.1.nfo"), folder = true)
        assertEquals(listOf(RenameBundle.Move("Season.1", "Show.2")), bundle.moves)
    }

    @Test
    fun strmKeepsCombiningCharactersDistinct() {
        val first = StrmFile.target("https://example.org/x.strm", "e\u0301.ts")
        assertEquals("https://example.org/e%CC%81.ts", first)
        assertNotEquals(first, StrmFile.target("https://example.org/x.strm", "é.ts"))
    }

    @Test
    fun miniDlnaProbesTwoBytes() {
        val ranges = mutableListOf<String>()
        Fixture { _, headers, _ ->
            ranges.add(headers.getValue("range"))
            Reply(206, "Content-Range: bytes 0-1/9\r\n", byteArrayOf(1, 2))
        }
            .use { server ->
                HttpRangeStreamSource.dlna(URI(server.url)).use { assertEquals(9L, it.size) }
                assertEquals(listOf("bytes=0-1"), ranges)
            }
    }

    @Test
    fun latestRowsRespectTheUsersLibraryExclusions() {
        val calls = java.util.concurrent.CopyOnWriteArrayList<String>()
        Fixture { line, _, _ ->
            val uri = URI(line.split(" ")[1])
            calls.add(uri.toString())
            val body =
                when {
                    uri.path.endsWith("/Views") ->
                        """{"Items":[{"Id":"a","Name":"Films"},{"Id":"b","Name":"Other"}]}"""
                    uri.path.endsWith("/Latest") -> """[{"Id":"1","Type":"Movie","Name":"Film"}]"""
                    else -> """{"Configuration":{"LatestItemsExcludes":["b"]}}"""
                }
            Reply(body = body.toByteArray())
        }
            .use { server ->
                for (provider in listOf("emby", "jellyfin", "fnos")) {
                    val account = MediaServerAccount("id", "Test", server.url, "", provider, "user")
                    assertEquals("Immivio", account.clientName())
                    MediaServerHttp(account).use {
                        val result = EmbyClient(account, it).homeLatest().getJSONArray("latest")
                        assertEquals(1, result.length())
                        assertEquals(
                            "1",
                            result
                                .getJSONObject(0)
                                .getJSONArray("items")
                                .getJSONObject(0)
                                .getString("id"),
                        )
                    }
                }
                assertEquals(3, calls.count { "ParentId=a" in it })
                assertFalse(calls.any { "ParentId=b" in it })
            }
    }

    @Test
    fun aLateFailureCannotReplaceASuccessOrCrossLeaseBoundaries() {
        val started = CountDownLatch(1)
        val finish = CountDownLatch(1)
        val order = AtomicInteger()
        val source =
            object : StreamSource {
                override val size = 16L

                override fun open() =
                    object : StreamSource.Reader {
                        override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
                            when (order.incrementAndGet()) {
                                1 -> {
                                    started.countDown()
                                    check(finish.await(10, TimeUnit.SECONDS))
                                    throw MediaServerFailure("Server request failed", 404)
                                }
                                3 -> throw MediaServerFailure("Server request failed", 403)
                            }
                            return length
                        }

                        override fun close() {}
                    }
            }
        LocalStreamServer().use { server ->
            val url = server.publish(source, "video.mp4")
            val second = server.publish(source, "second.mp4")
            fun fetch(path: String): Int {
                val c = URL(path).openMediaConnection()
                return try {
                    c.responseCode
                } finally {
                    c.disconnect()
                }
            }
            val first = java.util.concurrent.FutureTask { fetch(url) }
            Thread(first).start()
            try {
                assertTrue(started.await(5, TimeUnit.SECONDS))
                assertEquals(200, fetch(url))
            } finally {
                finish.countDown()
            }
            assertEquals(502, first.get(5, TimeUnit.SECONDS))
            assertNull(server.failure(url))
            assertEquals(502, fetch(second))
            assertEquals("access_denied", server.failure(second)?.reason)
            assertNull(server.failure(url))
            assertEquals(16L, server.progress(url)?.bytes)
            server.revoke(second)
            assertNull(server.failure(second))
        }
    }

    @Test
    fun unknownLengthServerVideoKeepsEveryByteAndRejectsPlaceholderBodies() {
        for (size in listOf(1024, 16384)) {
            val bytes = ByteArray(size) { it.toByte() }
            Fixture { _, _, _ -> Reply(body = bytes, declaredLength = null) }
                .use { origin ->
                    fun source() =
                        HttpRangeStreamSource(
                            MediaServerAccount("id", "test", origin.url, ""),
                            serverVideo = true,
                        ) {
                            MediaStreamLink(URI(origin.url), "video")
                        }
                    if (size == 1024)
                        assertThrows(MediaServerFailure::class.java) { source().close() }
                    else
                        source().use { video ->
                            assertEquals(-1L, video.size)
                            video.withSequentialBody { assertArrayEquals(bytes, it.readBytes()) }
                        }
                }
        }
    }

    @Test
    fun credentialsStayRemovedAfterARedirectReturnsToTheFirstOrigin() {
        var last: Map<String, String>? = null
        var finalUrl = ""
        Fixture { _, _, _ -> Reply(302, "Location: $finalUrl\r\n", byteArrayOf()) }
            .use { cross ->
                Fixture { line, headers, _ ->
                    if (line.startsWith("GET /first "))
                        Reply(302, "Location: " + cross.url + "/other\r\n", byteArrayOf())
                    else {
                        last = headers
                        Reply(body = byteArrayOf(1))
                    }
                }
                    .use { origin ->
                        finalUrl = origin.url + "/last"
                        RemoteMediaHttp().use { http ->
                            val c =
                                http.open(
                                    URI(origin.url + "/first"),
                                    "",
                                    mapOf(
                                        "Authorization" to "fixture",
                                        "Cookie" to "sample",
                                        "X-Emby-Token" to "fixture",
                                    ),
                                )
                            assertEquals(200, c.responseCode)
                            http.release(c)
                        }
                        assertTrue(
                            last!!.keys.none {
                                it in setOf("authorization", "cookie", "x-emby-token")
                            }
                        )
                    }
            }
    }
}
