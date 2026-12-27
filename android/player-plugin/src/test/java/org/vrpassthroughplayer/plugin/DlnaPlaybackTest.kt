package org.vrpassthroughplayer.plugin

import java.net.URI
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DlnaPlaybackTest {
    private fun xml(body: String) =
        """<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:s="http://www.sec.co.kr/" xmlns:p="http://www.pv.com/pvns/">$body</DIDL-Lite>"""

    private fun item(body: String) = """<item id="v_1"><dc:title>Movie</dc:title>$body</item>"""

    private fun escape(s: String) =
        s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    private fun soap(
        didl: String,
        total: Int = Regex("<(?:item|container) ").findAll(didl).count(),
        update: Int = 1,
        returned: Int = Regex("<(?:item|container) ").findAll(didl).count(),
    ) =
        """<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1"><u:Result>${escape(didl)}</u:Result><NumberReturned>$returned</NumberReturned><TotalMatches>$total</TotalMatches><UpdateID>$update</UpdateID></u:BrowseResponse></s:Body></s:Envelope>"""

    private val description =
        """<root><device><friendlyName>PT server</friendlyName><UDN>uuid:pt</UDN><serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>/control/cds</controlURL></service></serviceList></device></root>"""

    private inner class CaptionFixture : java.io.Closeable {
        var mode = "full"
        var parentCaptions = true
        var parentAvailable = true
        var parentFault: String? = null
        var parentInMetadata = false
        var header = false
        var downloadAvailable = true
        var includeOther = false
        var unrelatedCount = 0
        var directoryVideoId = "v_1"
        var directoryResource = "/movie.mp4"
        var foreignResource = ""
        val requests = mutableListOf<String>()
        val payload = "1\n00:00:00,000 --> 00:00:02,000\nFixture subtitle\n".toByteArray()
        val fixture = MediaServerClientTest.Fixture { request, _, body ->
            when {
                request.startsWith("HEAD ") -> {
                    requests.add("head")
                    MediaServerClientTest.Reply(
                        headers = if (header) "CaptionInfo.sec: /movie.srt\r\n" else "",
                        body = byteArrayOf(),
                    )
                }
                request.startsWith("GET ") ->
                    MediaServerClientTest.Reply(if (downloadAvailable) 200 else 404, body = payload)
                else -> {
                    val metadata = body.contains("BrowseMetadata")
                    val id = Regex("<ObjectID>(.*?)</ObjectID>").find(body)!!.groupValues[1]
                    requests.add((if (metadata) "metadata:" else "children:") + id)
                    val fault = parentFault
                    if (!metadata && fault != null)
                        MediaServerClientTest.Reply(
                            500,
                            body =
                                ("""<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">$fault</UPnPError></detail></s:Fault></s:Body></s:Envelope>""")
                                    .toByteArray(),
                        )
                    else if (metadata && mode == "refused")
                        MediaServerClientTest.Reply(
                            500,
                            body =
                                """<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>600</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>"""
                                    .toByteArray(),
                        )
                    else if ((!metadata && !parentAvailable) || (metadata && mode == "http_error"))
                        MediaServerClientTest.Reply(503, body = byteArrayOf())
                    else {
                        fun video(
                            id: String = "v_1",
                            captions: Boolean = true,
                            path: String = "/movie.mp4",
                        ): String =
                            """<item id="${escape(id)}"${if (metadata && parentInMetadata) " parentID=\"0\"" else ""}><dc:title>Movie</dc:title><res protocolInfo="http-get:*:video/mp4:*">${escape(path)}</res>${if (captions) "<res protocolInfo=\"http-get:*:text/srt:*\">/${if (id == "v_1") "movie" else "other"}.srt</res>" else ""}</item>"""
                        val entries =
                            if (!metadata && id == "unrelated")
                                (0 until unrelatedCount).joinToString("") {
                                    """<item id="unrelated-$it"><dc:title>Other $it</dc:title><res protocolInfo="http-get:*:video/mp4:*">/other-$it.mp4</res></item>"""
                                }
                            else if (metadata)
                                when (mode) {
                                    "empty" -> ""
                                    "omits" -> video(captions = false)
                                    "changed_uri" -> video(path = "/movie.mp4?token=new")
                                    "foreign_host" -> video(path = foreignResource)
                                    "blank_video_address" ->
                                        item("<res protocolInfo=\"http-get:*:video/mp4:*\"> </res>")
                                    "no_address" -> item("")
                                    "no_video_resource" ->
                                        item(
                                            "<res protocolInfo=\"http-get:*:text/srt:*\">/movie.srt</res>"
                                        )
                                    "unrecognized_video" ->
                                        item(
                                            "<res protocolInfo=\"http-get:*:VIDEO/MP4:*\">/private-name?token=secret-value</res>"
                                        )
                                    "wrong_id" -> video(id = "other")
                                    "image" ->
                                        item(
                                            "<class>object.item.imageItem.photo</class><res protocolInfo=\"http-get:*:image/jpeg:*\">/photo.jpg</res>"
                                        )
                                    "audio" ->
                                        item(
                                            "<class>object.item.audioItem.musicTrack</class><res protocolInfo=\"http-get:*:audio/mpeg:*\">/song.mp3</res>"
                                        )
                                    else -> video(captions = parentCaptions)
                                }
                            else
                                (if (mode == "removed_video") ""
                                else video(directoryVideoId, parentCaptions, directoryResource)) +
                                    if (includeOther) video(id = "other") else ""
                        val response =
                            if (metadata && mode == "bad_count") soap(xml(entries), returned = 0)
                            else if (metadata && mode == "declared_empty")
                                soap(xml(""), returned = 1)
                            else if (metadata && mode == "declared_empty_result")
                                soap("", returned = 1)
                            else if (metadata && mode == "declared_two_empty")
                                soap(xml(""), returned = 2)
                            else soap(xml(entries))
                        MediaServerClientTest.Reply(body = response.toByteArray())
                    }
                }
            }
        }
        var state =
            JSONObject()
                .put(
                    "servers",
                    JSONArray()
                        .put(
                            DlnaClient.Server(
                                    "id",
                                    "Fixture",
                                    fixture.url + "/description.xml",
                                    fixture.url + "/cds",
                                )
                                .json()
                        ),
                )
                .toString()

        fun library() = DlnaLibrary({ state }, { state = it })

        fun browse(library: DlnaLibrary) =
            library.browse("id", "0").getJSONObject(0).getString("uri")

        fun tracks(library: DlnaLibrary, uri: String) =
            SidecarSubtitles.forDlna(library.subtitles(uri)) { source, name ->
                val bytes = ByteArray(payload.size)
                source.open().use { assertEquals(payload.size, it.read(0, bytes, bytes.size)) }
                assertArrayEquals(payload, bytes)
                source.close()
                name
            }

        override fun close() = fixture.close()
    }

    @Test
    fun stableIdentityResolvesFreshUrlAfterHistoryEviction() {
        CaptionFixture().use { f ->
            val library = f.library()
            assertEquals(f.fixture.url + "/movie.mp4", library.playable("dlna://id/v_1"))
            f.unrelatedCount = 300
            library.browse("id", "unrelated")
            f.mode = "changed_uri"
            assertEquals(
                f.fixture.url + "/movie.mp4?token=new",
                f.library().playable("dlna://id/v_1"),
            )
        }
    }

    @Test
    fun mediaOnAnUnreachableHostOpensThroughTheServerHost() {
        CaptionFixture().use { f ->
            val port = URI(f.fixture.url).port
            // Browsing reaches 127.0.0.1; the fixture listens only there, so 127.0.0.2 refuses,
            // like the proxy-adapter address (198.18.x.x) a server PC with a TUN proxy advertises.
            f.mode = "foreign_host"
            f.foreignResource = "http://127.0.0.2:$port/movie.mp4?token=new"
            val library = f.library()
            assertEquals(f.fixture.url + "/movie.mp4?token=new", library.playable("dlna://id/v_1"))
        }
        val server =
            DlnaClient.Server(
                "s",
                "S",
                "http://192.168.1.5:9000/d.xml",
                "http://192.168.1.5:9000/cds",
            )
        assertEquals(
            "http://192.168.1.5:8090/media/a%20b.mp4?x=1",
            DlnaClient.serverHostAddress(server, "http://198.18.0.1:8090/media/a%20b.mp4?x=1"),
        )
        assertNull(DlnaClient.serverHostAddress(server, "http://192.168.1.5:8090/a.mp4"))
        assertTrue(DlnaClient.proxyAdapter("198.19.255.1"))
        assertFalse(DlnaClient.proxyAdapter("198.20.0.1"))
    }

    @Test
    fun incompleteMetadataRechecksTheListedObjectAndUsesItsCurrentResource() {
        CaptionFixture().use { f ->
            val library = f.library()
            f.browse(library)
            for (mode in listOf("empty", "no_video_resource", "wrong_id")) {
                f.mode = mode
                f.directoryResource = "/movie.mp4?token=$mode"
                f.requests.clear()
                assertEquals(f.fixture.url + f.directoryResource, library.playable("dlna://id/v_1"))
                assertEquals(listOf("metadata:v_1", "children:0"), f.requests)
            }
        }
    }

    @Test
    fun historyKeepsTheKnownParentWhenCompleteMetadataOmitsIt() {
        CaptionFixture().use { f ->
            val library = f.library()
            f.browse(library)
            f.mode = "changed_uri"
            f.requests.clear()
            val fresh = library.playable("dlna://id/v_1")
            assertEquals(f.fixture.url + "/movie.mp4?token=new", fresh)
            assertEquals(listOf("metadata:v_1"), f.requests)
            library.subtitles(fresh) // Pins the played item in the same bank used after restart.
            f.unrelatedCount = 300
            library.browse("id", "unrelated")
            f.mode = "empty"
            f.directoryResource = "/movie.mp4?token=replay"
            f.requests.clear()
            assertEquals(f.fixture.url + f.directoryResource, f.library().playable("dlna://id/v_1"))
            assertEquals(listOf("metadata:v_1", "children:0"), f.requests)
        }
    }

    @Test
    fun parentLookupRequiresTheSameServerAndExactLiveObject() {
        CaptionFixture().use { f ->
            val data = JSONObject(f.state)
            val servers = data.getJSONArray("servers")
            servers.put(JSONObject(servers.getJSONObject(0).toString()).put("id", "other-server"))
            f.state = data.toString()
            val library = f.library()
            f.directoryVideoId = "v/+ &%20中"
            f.browse(library)
            f.mode = "empty"
            val path = "v%2F%2B%20%26%2520%E4%B8%AD"
            val requested = "metadata:v/+ &amp;%20中"
            f.requests.clear()
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://other-server/$path")
                    }
                    .message,
            )
            assertEquals(listOf(requested), f.requests)
            assertEquals(f.fixture.url + f.directoryResource, library.playable("dlna://id/$path"))
            f.directoryVideoId = "different" // Same URL and title, different item.
            f.requests.clear()
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/$path")
                    }
                    .message,
            )
            assertEquals(listOf(requested, "children:0"), f.requests)
        }
    }

    @Test
    fun invalidMetadataCountsAndUnavailableParentResourcesStayFailures() {
        CaptionFixture().use { f ->
            val library = f.library()
            f.browse(library)
            f.requests.clear()
            f.mode = "bad_count"
            assertEquals(
                "DLNA server unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
            assertEquals(listOf("metadata:v_1"), f.requests)

            f.mode = "empty"
            f.directoryResource = "file:///movie.mp4"
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
            f.parentAvailable = false
            assertEquals(f.fixture.url + "/movie.mp4", library.playable("dlna://id/v_1"))
            library.clearPlaybackReferences()
            f.requests.clear()
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
            assertEquals(listOf("metadata:v_1"), f.requests)
        }
    }

    /**
     * XF423SD8: XBVR lists 1051 films, then answers the question about any one of them with
     * UPnP 600.
     */
    @Test
    fun aServerThatRefusesSingleItemsPlaysFromItsListing() {
        CaptionFixture().use { f ->
            val library = f.library()
            f.mode = "refused"
            // Nothing known about the film: the refusal stands, and nothing else is asked.
            assertThrows(java.io.FileNotFoundException::class.java) {
                library.playable("dlna://id/v_1")
            }
            assertEquals(listOf("metadata:v_1"), f.requests)
            f.browse(library)
            f.directoryResource = "/movie.mp4?token=fresh"
            f.requests.clear()
            assertEquals(
                f.fixture.url + "/movie.mp4?token=fresh",
                library.playable("dlna://id/v_1"),
            )
            assertEquals(
                "The folder gives the current address",
                listOf("metadata:v_1", "children:0"),
                f.requests,
            )
            f.parentAvailable = false
            assertEquals(
                "else the one listed last",
                f.fixture.url + "/movie.mp4?token=fresh",
                library.playable("dlna://id/v_1"),
            )
            assertEquals(
                "After a restart, the one kept on disk",
                f.fixture.url + "/movie.mp4",
                f.library().playable("dlna://id/v_1"),
            )
            // Gone from a folder that does answer: not played from memory.
            f.parentAvailable = true
            f.directoryVideoId = "different"
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
        }
        // A server that is gone is not a refusal.
        CaptionFixture().use { f ->
            val library = f.library()
            f.browse(library)
            f.close()
            assertThrows(java.io.IOException::class.java) { library.playable("dlna://id/v_1") }
        }
    }

    @Test
    fun declaredButEmptyMetadataConfirmsTheObjectOnlyThroughAKnownParent() {
        CaptionFixture().use { f ->
            val library = f.library()
            for (mode in listOf("declared_empty", "declared_empty_result")) {
                // Without a known parent the original count failure stands and nothing else is
                // requested.
                library.clearPlaybackReferences()
                f.mode = mode
                f.requests.clear()
                assertEquals(
                    "DLNA server unavailable",
                    assertThrows(DlnaClient.EmptyMetadataResponse::class.java) {
                            library.playable("dlna://id/v_1")
                        }
                        .message,
                )
                assertEquals(listOf("metadata:v_1"), f.requests)

                f.mode = "full"
                f.browse(library)
                f.mode = mode
                f.directoryResource = "/movie.mp4?token=$mode"
                f.requests.clear()
                assertEquals(f.fixture.url + f.directoryResource, library.playable("dlna://id/v_1"))
                assertEquals(listOf("metadata:v_1", "children:0"), f.requests)
                f.directoryResource = "/movie.mp4"
            }
            f.mode = "declared_empty"
            f.directoryVideoId = "different"
            f.requests.clear()
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
            assertEquals(listOf("metadata:v_1", "children:0"), f.requests)
            f.directoryVideoId = "v_1"
            f.directoryResource = "file:///movie.mp4"
            assertEquals(
                "DLNA item unavailable",
                assertThrows(IllegalStateException::class.java) {
                        library.playable("dlna://id/v_1")
                    }
                    .message,
            )
            f.directoryResource = "/movie.mp4"
            f.parentAvailable = false
            assertTrue(library.playable("dlna://id/v_1").startsWith(f.fixture.url + "/movie.mp4"))
            f.parentAvailable = true
            // Other count mismatches keep failing before any parent request.
            for (mode in listOf("declared_two_empty", "bad_count")) {
                f.mode = mode
                f.requests.clear()
                assertEquals(
                    "DLNA server unavailable",
                    assertThrows(IllegalStateException::class.java) {
                            library.playable("dlna://id/v_1")
                        }
                        .message,
                )
                assertEquals(listOf("metadata:v_1"), f.requests)
            }
        }
    }

    @Test
    fun playedSubtitleReferenceSurvivesBrowsingAnotherDirectoryAndRestart() {
        CaptionFixture().use { f ->
            val library = f.library()
            val uri = f.browse(library)
            assertEquals(1, f.tracks(library, uri).size)
            f.unrelatedCount = 300
            assertEquals(300, library.browse("id", "unrelated").length())
            f.mode = "omits"
            assertEquals(1, f.tracks(f.library(), uri).size)
            f.parentCaptions = false
            assertTrue(f.library().subtitles(uri).isEmpty())
            f.parentCaptions = true
            assertEquals(1, f.tracks(f.library(), uri).size)
        }
    }

    @Test
    fun playedSubtitleReferenceSurvivesInMemoryBrowseCacheEviction() {
        CaptionFixture().use { f ->
            val library = f.library()
            val uri = f.browse(library)
            assertEquals(1, f.tracks(library, uri).size)
            f.unrelatedCount = DlnaClient.MAX_BROWSE_ITEMS
            assertEquals(DlnaClient.MAX_BROWSE_ITEMS, library.browse("id", "unrelated").length())
            f.mode = "omits"
            assertEquals(1, f.tracks(library, uri).size)
        }
    }

    @Test
    fun playbackReferenceBankIsBoundedAndRefreshesExistingItemsBeforeEviction() {
        MediaServerClientTest.Fixture { _, _, body ->
                assertTrue(body.contains("BrowseMetadata"))
                val id = Regex("<ObjectID>(.*?)</ObjectID>").find(body)!!.groupValues[1]
                MediaServerClientTest.Reply(
                    body =
                        soap(
                                xml(
                                    """<item id="$id"><res protocolInfo="http-get:*:video/mp4:*">/$id.mp4</res><res protocolInfo="http-get:*:text/srt:*">/$id.srt</res></item>"""
                                )
                            )
                            .toByteArray()
                )
            }
            .use { fixture ->
                val server = DlnaClient.Server("id", "Fixture", fixture.url, fixture.url).json()
                val references = JSONArray()
                for (id in 0..32) references.put(
                    JSONObject()
                        .put("uri", fixture.url + "/$id.mp4")
                        .put("object_id", "$id")
                        .put("server", server)
                )
                var state = JSONObject().put("references", references).toString()
                val library = DlnaLibrary({ state }, { state = it })
                for (id in 0..31) assertEquals(1, library.subtitles(fixture.url + "/$id.mp4").size)
                assertEquals(1, library.subtitles(fixture.url + "/0.mp4").size)
                assertEquals(1, library.subtitles(fixture.url + "/32.mp4").size)
                val bank = JSONObject(state).getJSONArray("playback_references")
                assertEquals(32, bank.length())
                val ids =
                    (0 until bank.length()).map { bank.getJSONObject(it).getString("object_id") }
                assertFalse(ids.contains("1"))
                assertTrue(ids.contains("0"))
                assertEquals("32", ids.last())
            }
    }
}
