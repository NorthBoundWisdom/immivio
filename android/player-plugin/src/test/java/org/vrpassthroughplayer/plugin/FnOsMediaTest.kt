package org.vrpassthroughplayer.plugin

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FnOsMediaTest {
    @Test
    fun mediaAddressAndNumberedEpisodePages() {
        assertEquals("http://192.168.1.8:8005", MediaServerAccount.address("192.168.1.8", "fnos"))
        assertEquals(
            "https://nas.example/videos",
            MediaServerAccount.address("https://nas.example/videos", "fnos"),
        )
        assertEquals("http://nas:9000", MediaServerAccount.address("http://nas:9000", "fnos"))
        assertEquals(
            "http://192.168.1.8",
            MediaServerAccount.address("http://192.168.1.8", "jellyfin"),
        )
        val seasons =
            JSONArray()
                .put(
                    JSONObject()
                        .put("Id", "season-a")
                        .put("Name", "Season 1")
                        .put("Type", "Season")
                        .put("PrimaryImageTag", "season-art")
                        .put("PrimaryImageItemId", "poster-owner")
                )
        val episodes =
            JSONArray(
                (1..51).map {
                    JSONObject().put("Id", "e$it").put("Name", "Episode $it").put("Type", "Episode")
                }
            )
        MediaServerClientTest.Fixture { request, headers, _ ->
                val route = request.substringAfter(' ').substringBefore(' ')
                val items =
                    when {
                        route.startsWith("/Shows/show/Seasons?") -> seasons
                        route.startsWith("/Shows/show/Episodes?") &&
                            "SeasonId=season-a" in route &&
                            "Limit=49" in route -> {
                            val start =
                                Regex("StartIndex=([0-9]+)").find(route)!!.groupValues[1].toInt()
                            JSONArray(episodes.objects().drop(start).take(49))
                        }
                        else -> null
                    }
                val allowed =
                    headers["x-emby-authorization"].orEmpty().contains("Token=\"fixture\"")
                MediaServerClientTest.Reply(
                    if (allowed && items != null) 200 else 400,
                    body = JSONObject().put("Items", items).toString().toByteArray(),
                )
            }
            .use { server ->
                val account =
                    MediaServerAccount("vr", "fnOS", server.url, "fixture", "fnos", "viewer")
                MediaServerHttp(account).use { http ->
                    val client = mediaClient(account, http)
                    val query =
                        JSONObject()
                            .put("mode", "folders")
                            .put("parent_type", "Series")
                            .put("parent_id", "show")
                    val season = client.browse(query).getJSONArray("entries").getJSONObject(0)
                    assertEquals("Season", season.getString("type"))
                    assertTrue(season.getBoolean("has_cover"))
                    val seasonCover = client.cover("season-a", season.getJSONObject("cover_art"))
                    assertEquals("/Items/poster-owner/Images/Primary", seasonCover.path)
                    assertTrue("tag=season-art" in seasonCover.query)
                    val invalidArt = JSONObject(season.getJSONObject("cover_art").toString())
                    for (tag in listOf("", "  ", "x".repeat(257))) {
                        assertThrows(MediaServerFailure::class.java) {
                            client.cover("season-a", invalidArt.put("tag", tag))
                        }
                    }
                    query
                        .put("parent_type", "Season")
                        .put("parent_id", season.getString("id"))
                        .put("series_id", season.getString("series_id"))
                    val first = client.browse(query)
                    val last = client.browse(query.put("page", 2))
                    assertEquals(49, first.getInt("total"))
                    assertEquals(51, last.getInt("total"))
                    assertEquals(48, first.getJSONArray("entries").length())
                    assertEquals(3, last.getJSONArray("entries").length())
                    val episode = last.getJSONArray("entries").getJSONObject(0)
                    assertEquals("medialib://vr/scene/e49", episode.getString("uri"))
                    assertEquals("season-a", episode.getString("season_id"))
                    assertEquals("/Items/e49/Images/Primary", client.cover("e49").path)
                }
            }
    }

    @Test
    fun librariesAndOrphanSeasonsUseNativeFolderQueries() {
        val requests = java.util.concurrent.CopyOnWriteArrayList<String>()
        MediaServerClientTest.Fixture { request, _, _ ->
                requests.add(request)
                val body =
                    """{"Items":[{"Id":"season","Type":"Season","SeriesId":"../bad"}],"TotalRecordCount":1}"""
                MediaServerClientTest.Reply(body = body.toByteArray())
            }
            .use { server ->
                val account =
                    MediaServerAccount("vr", "NAS", server.url, "fixture", "fnos", "viewer")
                MediaServerHttp(account).use { http ->
                    val client = mediaClient(account, http)
                    val query = JSONObject().put("mode", "library").put("library_id", "library")
                    for (kind in listOf("", "homevideos", "mixed", "mixedcontent")) {
                        val entry =
                            client
                                .browse(query.put("collection_type", kind))
                                .getJSONArray("entries")
                                .getJSONObject(0)
                        assertFalse(entry.has("series_id"))
                        assertTrue(requests.last().contains("Recursive=false"))
                    }
                    client.browse(query.put("collection_type", "movies"))
                    assertTrue(requests.last().contains("GroupItemsIntoCollections=false"))
                    query
                        .put("mode", "folders")
                        .put("parent_id", "season")
                        .put("parent_type", "Season")
                    for (series in listOf(null, "../bad")) {
                        client.browse(query.put("series_id", series))
                        assertTrue(requests.last().contains("Users/viewer/Items?"))
                        assertTrue(requests.last().contains("ParentId=season"))
                        assertTrue(requests.last().contains("Recursive=false"))
                    }
                }
            }
    }

    @Test
    fun postersSubtitlesAndProgressRoundTrip() {
        val ticks = java.util.concurrent.atomic.AtomicLong(240000000)
        val reports = java.util.concurrent.CopyOnWriteArrayList<String>()
        val publicInfo =
            """{"Id":"nas","Version":"1","ProductName":"Jellyfin Server","OperatingSystem":"fnOS"}"""
        val sources =
            """[{"Id":"source","Protocol":"File","Size":32,"MediaStreams":[{"Index":1,"Type":"Subtitle","IsExternal":true,"Codec":"srt","DisplayTitle":"English"},{"Index":2,"Type":"Subtitle","IsExternal":true,"Codec":"subrip","DisplayTitle":"中文"}]}]"""
        val poster = byteArrayOf(1, 2, 3)
        val fixture = MediaServerClientTest.Fixture { request, headers, body ->
            val target = java.net.URI(request.split(' ')[1])
            val path = target.path.removePrefix("/proxy/")
            val auth = headers["x-emby-authorization"].orEmpty()
            val movie =
                """{"Id":"film","Name":"Example","Type":"Movie","ImageTags":{"Thumb":"art"},"UserData":{"PlaybackPositionTicks":${ticks.get()}}}"""
            val json =
                when {
                    path == "System/Info/Public" -> publicInfo
                    path == "Users/AuthenticateByName" &&
                        !auth.contains("Token=") &&
                        JSONObject(body).getString("Pw") == "password" ->
                        """{"AccessToken":"fixture","User":{"Id":"viewer"}}"""
                    !auth.startsWith("MediaBrowser ") || !auth.contains("Token=\"fixture\"") ->
                        return@Fixture MediaServerClientTest.Reply(401, body = byteArrayOf())
                    path == "Users/viewer/Views" ->
                        """{"Items":[{"Id":"movies","Name":"Movies","CollectionType":"movies","Type":"CollectionFolder"}]}"""
                    path == "Users/viewer/Items" -> """{"Items":[$movie],"TotalRecordCount":1}"""
                    path == "Users/viewer/Items/film" -> movie
                    path == "Items/film/PlaybackInfo" ->
                        """{"PlaySessionId":"session","MediaSources":$sources}"""
                    path == "Items/film/Images/Thumb" &&
                        target.query.contains("tag=art") &&
                        headers["x-emby-token"] == "fixture" ->
                        return@Fixture MediaServerClientTest.Reply(body = poster)
                    path == "Videos/film/stream" && headers["range"] == "bytes=0-0" ->
                        return@Fixture MediaServerClientTest.Reply(
                            206,
                            "Content-Range: bytes 0-0/32\r\n",
                            byteArrayOf(1),
                        )
                    path.matches(Regex("Videos/film/source/Subtitles/[12]/Stream.srt")) ->
                        return@Fixture MediaServerClientTest.Reply(
                            body = "1\n00:00:01,000 --> 00:00:02,000\nCaption\n".toByteArray()
                        )
                    path.startsWith("Sessions/Playing") -> {
                        val data = JSONObject(body)
                        if (
                            data.optString("ItemId") != "film" ||
                                data.optString("MediaSourceId") != "source" ||
                                data.optString("PlaySessionId") != "session"
                        )
                            return@Fixture MediaServerClientTest.Reply(400, body = byteArrayOf())
                        ticks.set(data.getLong("PositionTicks"))
                        reports.add(path)
                        "{}"
                    }
                    else -> return@Fixture MediaServerClientTest.Reply(404, body = byteArrayOf())
                }
            MediaServerClientTest.Reply(body = json.toByteArray())
        }
        fixture.use {
            val anonymous = MediaServerAccount("vr", "NAS", fixture.url + "/proxy", "", "fnos")
            val account =
                MediaServerHttp(anonymous).use {
                    EmbyClient(anonymous, it).login("user", "password")
                }
            MediaServerHttp(account).use { http ->
                val client = mediaClient(account, http)
                assertEquals("1", client.probe())
                val home = client.home(JSONObject())
                assertEquals(
                    24000,
                    home.getJSONArray("resume").getJSONObject(0).getInt("position_ms"),
                )
                assertEquals(
                    "libraries",
                    home.getJSONObject("capabilities").getString("home_layout"),
                )
                assertEquals(
                    "movies",
                    home.getJSONArray("libraries").getJSONObject(0).getString("collection_type"),
                )
                val item =
                    client
                        .browse(
                            JSONObject(
                                """{"mode":"library","collection_type":"movies","library_id":"movies"}"""
                            )
                        )
                        .getJSONArray("entries")
                        .getJSONObject(0)
                assertTrue(item.getBoolean("has_cover"))
                assertEquals(24000, item.getInt("position_ms"))
                for (row in listOf(item, client.detail("film"))) {
                    assertArrayEquals(
                        poster,
                        http.bytes(client.cover("film", row.getJSONObject("cover_art")), 1024),
                    )
                }
                val stream = client.stream("film")
                HttpRangeStreamSource(account) { stream }.use { assertEquals(32L, it.size) }
                val tracks =
                    SidecarSubtitles.forServer(http, stream.subtitles) { source, name ->
                        source.close()
                        name
                    }
                assertEquals(listOf("English", "中文"), tracks.map { it.title })
                MediaServerPlaybackReporter({ true }).use { reporter ->
                    val initial = MediaServerPlaybackState(24000, false, true)
                    reporter.observe("1", account, stream.playback!!, initial)
                    reporter.awaitIdle()
                    reporter.observe(
                        "1",
                        account,
                        stream.playback,
                        initial.copy(positionMs = 42321, paused = true),
                    )
                    reporter.awaitIdle()
                    reporter.stop("1")
                    reporter.awaitIdle()
                }
                assertEquals(
                    listOf(
                        "Sessions/Playing",
                        "Sessions/Playing/Progress",
                        "Sessions/Playing/Stopped",
                    ),
                    reports,
                )
                assertEquals(42321, client.detail("film").getInt("position_ms"))
            }
        }
    }

    @Test
    fun legacyPlaybackUpdatesTheEpisodeReturnedByContinueWatching() {
        val ticks = java.util.concurrent.atomic.AtomicLong()
        val reports = java.util.concurrent.CopyOnWriteArrayList<String>()
        val episode =
            JSONObject(
                """{"Type":"Episode","Id":"ep3","Name":"Pilot","SeriesName":"Show","SeriesId":"show","ParentIndexNumber":2,"IndexNumber":3,"RunTimeTicks":36000000000}"""
            )
        MediaServerClientTest.Fixture { request, headers, _ ->
                val target = java.net.URI(request.split(' ')[1])
                val method = request.substringBefore(' ')
                val query =
                    target.rawQuery.orEmpty().split('&').associate {
                        it.substringBefore('=') to
                            java.net.URLDecoder.decode(it.substringAfter('='), "UTF-8")
                    }
                val items = JSONArray()
                if (headers["x-emby-token"] != "fixture")
                    return@Fixture MediaServerClientTest.Reply(401, body = byteArrayOf())
                when (target.path) {
                    "/Users/viewer/Views" ->
                        items.put(
                            JSONObject("""{"Id":"tv","Name":"TV","Type":"CollectionFolder"}""")
                        )
                    "/Users/viewer/Items/Resume" ->
                        if (ticks.get() > 0)
                            items.put(
                                JSONObject(episode.toString())
                                    .put(
                                        "UserData",
                                        JSONObject().put("PlaybackPositionTicks", ticks.get()),
                                    )
                            )
                    "/Shows/NextUp" ->
                        if (query["UserId"] == "viewer" && query["DisableFirstEpisode"] == "true")
                            items.put(
                                JSONObject(episode.toString())
                                    .put("Id", "ep4")
                                    .put("IndexNumber", 4)
                            )
                    "/Users/viewer/PlayingItems/ep3",
                    "/Users/viewer/PlayingItems/ep3/Progress" -> {
                        if (
                            query["mediaSourceId"] != "source/A" ||
                                query["playSessionId"] != "session"
                        )
                            return@Fixture MediaServerClientTest.Reply(400, body = byteArrayOf())
                        reports.add("$method ${target.path}")
                        if (method == "DELETE" || target.path.endsWith("/Progress"))
                            ticks.set(query.getValue("positionTicks").toLong())
                        return@Fixture MediaServerClientTest.Reply(204, body = byteArrayOf())
                    }
                    else -> return@Fixture MediaServerClientTest.Reply(404, body = byteArrayOf())
                }
                MediaServerClientTest.Reply(
                    body = JSONObject().put("Items", items).toString().toByteArray()
                )
            }
            .use { server ->
                val account =
                    MediaServerAccount("vr", "NAS", server.url, "fixture", "fnos", "viewer")
                fun home() =
                    MediaServerHttp(account).use { mediaClient(account, it).home(JSONObject()) }
                assertEquals(0, home().getJSONArray("resume").length())
                val context = MediaServerPlaybackContext("ep3", "source/A", "session")
                MediaServerPlaybackReporter({ true }).use { reporter ->
                    val playing = MediaServerPlaybackState(1000, false, true)
                    reporter.observe("1", account, context, playing)
                    reporter.awaitIdle()
                    reporter.observe("1", account, context, playing.copy(positionMs = 42000))
                    reporter.pause()
                    reporter.awaitIdle()
                    assertEquals(420000000L, ticks.get())
                    reporter.observe(
                        "1",
                        account,
                        context,
                        playing.copy(positionMs = 42321, paused = true),
                    )
                    reporter.stop("1")
                    reporter.awaitIdle()
                }
                assertEquals(
                    listOf(
                        "POST /Users/viewer/PlayingItems/ep3",
                        "POST /Users/viewer/PlayingItems/ep3/Progress",
                        "DELETE /Users/viewer/PlayingItems/ep3",
                    ),
                    reports,
                )
                val reopened = home()
                val row = reopened.getJSONArray("resume").getJSONObject(0)
                assertEquals(42321, row.getInt("position_ms"))
                assertEquals("S02E03 · Show · Pilot", row.getString("title"))
                assertEquals("medialib://vr/scene/ep3", row.getString("uri"))
                assertEquals(
                    "ep4",
                    reopened.getJSONArray("next_up").getJSONObject(0).getString("id"),
                )
            }
    }

    @Test
    fun wrongProductRejectedBeforeSendingPassword() {
        val requests = java.util.concurrent.CopyOnWriteArrayList<String>()
        MediaServerClientTest.Fixture { request, _, _ ->
                requests.add(request)
                MediaServerClientTest.Reply(
                    body =
                        """{"Id":"other","ProductName":"Jellyfin Server","Version":"10","OperatingSystem":"Linux"}"""
                            .toByteArray()
                )
            }
            .use { fixture ->
                val account = MediaServerAccount("vr", "NAS", fixture.url, "", "fnos")
                MediaServerHttp(account).use { http ->
                    assertThrows(MediaServerFailure::class.java) {
                        EmbyClient(account, http).login("user", "pw")
                    }
                }
                assertEquals(1, requests.size)
                assertTrue(requests.single().contains("/System/Info/Public"))
            }
    }
}
