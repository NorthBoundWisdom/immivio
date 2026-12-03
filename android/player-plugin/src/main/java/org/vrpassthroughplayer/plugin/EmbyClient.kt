package org.vrpassthroughplayer.plugin

import java.net.URI
import java.net.URLEncoder
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal fun mediaId(id: String): String {
    mediaRequire(id.matches(Regex("[A-Za-z0-9-]{1,64}")), "Invalid media identity")
    return id
}

internal fun mediaQuery(values: Map<String, Any>): String =
    values.entries.joinToString("&") {
        URLEncoder.encode(it.key, "UTF-8") + "=" + URLEncoder.encode(it.value.toString(), "UTF-8")
    }

internal fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }

private val moviePartMarker =
    Regex(
        """(?:^|[ ._-])(?:cd|part|pt|disc|disk)[ ._-]?([0-9]{1,9})(?=[ ._-]|$)""",
        RegexOption.IGNORE_CASE,
    )

private fun moviePartNumber(name: String): Int? =
    moviePartMarker.findAll(name).lastOrNull()?.groupValues?.get(1)?.toInt()

/** User-scoped Emby/Jellyfin APIs mapped to the common VR browsing contract. */
internal class EmbyClient(
    private val account: MediaServerAccount,
    private val http: MediaServerHttp,
) : MediaLibraryClient {
    private fun user() = mediaId(account.userId)

    private fun get(
        path: String,
        args: Map<String, Any> = emptyMap(),
        body: JSONObject? = null,
        method: String = if (body == null) "GET" else "POST",
    ): JSONObject {
        val raw =
            String(
                http.bytes(
                    account.endpoint(path + if (args.isEmpty()) "" else "?" + mediaQuery(args)),
                    4 * 1024 * 1024,
                    body,
                    method = method,
                ),
                Charsets.UTF_8,
            )
        return if (raw.isBlank()) JSONObject() else JSONObject(raw)
    }

    override fun capabilities(): JSONObject =
        MediaLibraryPresentation.capabilities(
                facets = listOf("genres", "tags", "performers", "studios"),
                navigation = listOf("genres", "tags", "folders"),
                filters = listOf("watched", "min_rating"),
                favoriteScope = "server",
                tree = true,
                excludes = if (account.provider == "emby") listOf("tags") else emptyList(),
                unclassified = listOf("genres", "tags"),
            )
            .apply { if (account.provider == "fnos") put("home_layout", "libraries") }

    fun login(username: String, password: String): MediaServerAccount {
        if (account.provider == "fnos")
            mediaRequire(
                MediaServerDiscovery.isFnOs(get("System/Info/Public")),
                "Wrong server type",
            )
        val auth =
            get(
                "Users/AuthenticateByName",
                body = JSONObject().put("Username", username).put("Pw", password),
            )
        val token = auth.getString("AccessToken")
        mediaRequire(token.isNotBlank(), "Server authentication required")
        return account.copy(
            key = token,
            userId = mediaId(auth.getJSONObject("User").getString("Id")),
            username = username,
        )
    }

    override fun probe(): String {
        val info = get("System/Info/Public")
        if (account.provider == "fnos") {
            mediaRequire(MediaServerDiscovery.isFnOs(info), "Wrong server type")
            get("Users/${user()}/Views").getJSONArray("Items")
            return info.optString("Version")
        }
        val product = info.optString("ProductName").lowercase()
        mediaRequire(
            !(account.provider == "emby" && product.contains("jellyfin")) &&
                !(account.provider == "jellyfin" && product.contains("emby")),
            "Wrong server type",
        )
        get(
            "Users/${user()}/Items",
            mapOf("Limit" to 1, "Recursive" to true, "IncludeItemTypes" to "Movie,Episode,Video"),
        )
        return info.optString("Version")
    }

    override fun home(request: JSONObject): JSONObject {
        val libraries =
            get("Users/${user()}/Views").getJSONArray("Items").objects().filter {
                it.optString("CollectionType") !in
                    setOf(
                        "music",
                        "books",
                        "games",
                        "livetv",
                        "channels",
                    )
            }
        val requested = request.optString("library_id")
        mediaRequire(
            requested.isBlank() || libraries.any { it.getString("Id") == requested },
            "Video unavailable",
        )
        val library =
            if (requested.isNotBlank()) requested
            else libraries.singleOrNull()?.getString("Id").orEmpty()
        val q = JSONObject().put("library_id", library).put("page", 1).put("sort", "created_at")
        val home =
            JSONObject()
                .put("capabilities", capabilities())
                .put("libraries", JSONArray(libraries.map(::summary)))
                .put("library_id", library)
        if (account.provider == "fnos") {
            // The fnOS home is a server-wide library chooser.
            val args = mapOf("Limit" to 16, "MediaTypes" to "Video", "EnableUserData" to true)
            val items = "Users/${user()}/Items"
            val resume =
                fnOsHomeItems("$items/Resume", args)?.filter(::inProgress)
                    ?: fnOsHomeItems(
                            items,
                            browseArgs(JSONObject()).apply {
                                putAll(args)
                                put("SortBy", "DatePlayed")
                            },
                        )
                        ?.filter(::inProgress)
                        ?.takeIf { it.isNotEmpty() }
            // An empty dedicated resume response is authoritative. A sample of ordinary
            // library items cannot establish that the user's history was cleared.
            if (resume != null) home.put("resume", JSONArray(resume))
            val next =
                fnOsHomeItems(
                    "Shows/NextUp",
                    args + mapOf("UserId" to user(), "DisableFirstEpisode" to true),
                )
            if (next != null)
                home.put(
                    "next_up",
                    JSONArray(
                        next.filter {
                            it.optString("type") == "Episode" && !it.optBoolean("watched")
                        }
                    ),
                )
            return home
                .put("recent", JSONArray())
                .put("total", libraries.size)
                .put("library_id", "")
        }
        val recent = browse(q)
        val args =
            browseArgs(q).apply {
                put("Filters", "IsResumable")
                put("Limit", 4)
                put("SortBy", "DatePlayed")
            }
        val resume =
            get("Users/${user()}/Items", args).getJSONArray("Items").objects().map(::summary)
        return home
            .put("total", recent.optInt("total"))
            .put("recent", JSONArray(recent.getJSONArray("entries").objects().take(4)))
            .put("resume", JSONArray(resume))
    }

    private fun fnOsHomeItems(path: String, args: Map<String, Any>): List<JSONObject>? =
        try {
            get(path, args).getJSONArray("Items").objects().map(::summary).filterNot {
                it.optBoolean("container")
            }
        } catch (e: MediaServerFailure) {
            if (e.code in setOf("Request cancelled", "Server authentication required")) throw e
            null
        } catch (_: org.json.JSONException) {
            null
        }

    private fun inProgress(item: JSONObject): Boolean {
        val position = item.optLong("position_ms")
        val duration = item.optLong("duration_ms")
        return position > 0 && (duration <= 0 || position < duration - 1000)
    }

    private fun browseArgs(request: JSONObject): LinkedHashMap<String, Any> {
        val page = request.optInt("page", 1).coerceIn(1, 100000)
        val library = account.provider == "fnos" && request.optString("mode") == "library"
        val collection = request.optString("collection_type").lowercase()
        val folders =
            request.optString("mode") == "folders" ||
                (library &&
                    collection in setOf("", "homevideos", "mixed", "mixedcontent", "photos"))
        val args =
            linkedMapOf<String, Any>(
                "Recursive" to !folders,
                "StartIndex" to (page - 1) * 48,
                "Limit" to 48,
                "EnableTotalRecordCount" to true,
                "Fields" to
                    "MediaSources,MediaStreams,Overview,People,Genres,Studios,Chapters,Tags,ParentId,ChildCount,PrimaryImageAspectRatio",
                "SortBy" to
                    (mapOf(
                        "title" to "SortName",
                        "date" to "PremiereDate",
                        "duration" to "Runtime",
                        "rating100" to "CommunityRating",
                    )[request.optString("sort")] ?: "DateCreated"),
                "SortOrder" to
                    if (request.optString("direction") == "ASC") "Ascending" else "Descending",
            )
        if (folders) args["ExcludeItemTypes"] = "Audio,AudioBook,Book,Game,Photo"
        else if (library) {
            if (collection == "movies") args["GroupItemsIntoCollections"] = false
            args["IncludeItemTypes"] =
                when (collection) {
                    "tvshows" -> "Series"
                    "movies" -> "Movie,Video"
                    else -> "Movie,Series,Video,BoxSet"
                }
        } else args["IncludeItemTypes"] = "Movie,Episode,Video"
        val parent = request.optString("parent_id").ifBlank { request.optString("library_id") }
        if (parent.isNotBlank()) args["ParentId"] = mediaId(parent)
        val q = request.optString("q").take(200)
        if (q.isNotBlank()) args["SearchTerm"] = q
        if (request.has("watched")) args["IsPlayed"] = request.getBoolean("watched")
        if (request.optBoolean("favorites")) args["Filters"] = "IsFavorite"
        if (request.optInt("min_rating") > 0)
            args["MinCommunityRating"] = request.getInt("min_rating") / 10.0
        for ((local, remote) in
            listOf(
                "genres" to "Genres",
                "tags" to "Tags",
                "exclude_tags" to "ExcludeTags",
                "performers" to "PersonIds",
                "studios" to "StudioIds",
            )) {
            val values = request.optJSONArray(local) ?: continue
            mediaRequire(values.length() <= 100)
            if (values.length() > 0) {
                if (local == "exclude_tags")
                    mediaRequire(
                        account.provider == "emby",
                        "Server query unsupported",
                    )
                val terms = (0 until values.length()).map { values.getString(it) }.distinct()
                mediaRequire(
                    terms.all { it.isNotBlank() && it.length <= 256 && !it.contains('|') },
                    "Server query unsupported",
                )
                args[remote] = terms.joinToString(if (local == "performers") "," else "|")
            }
        }
        return args
    }

    override fun browse(request: JSONObject): JSONObject {
        val page = request.optInt("page", 1).coerceIn(1, 100000)
        if (
            account.provider == "fnos" &&
                request.optString("mode") == "folders" &&
                request.optString("parent_type") in setOf("Series", "Season")
        ) {
            val seasons = request.optString("parent_type") == "Series"
            val id = if (seasons) request.optString("parent_id") else request.optString("series_id")
            val series = runCatching { mediaId(id) }.getOrNull()
            if (series != null) return fnosChildren(request, page, seasons, series)
            // A season opened outside its series can still be listed by its own ParentId.
        }
        val args = browseArgs(request)
        val missing = request.optString("unclassified")
        if (missing.isNotBlank()) {
            mediaRequire(missing in setOf("genres", "tags"), "Server query unsupported")
            return unclassified(args, missing, page)
        }
        val result = get("Users/${user()}/Items", args)
        return JSONObject()
            .put(
                "entries",
                JSONArray(result.getJSONArray("Items").objects().map(::summary)),
            )
            .put("total", result.getInt("TotalRecordCount"))
            .put("page", page)
    }

    private fun fnosChildren(
        request: JSONObject,
        page: Int,
        seasons: Boolean,
        series: String,
    ): JSONObject {
        val parent = mediaId(request.getString("parent_id"))
        val args = linkedMapOf<String, Any>("UserId" to user())
        val start = (page - 1) * 48
        if (!seasons) {
            args["SeasonId"] = parent
            args["StartIndex"] = start
            // fnOS reports the size of this page as its total. A lookahead keeps the next page
            // reachable.
            args["Limit"] = 49
        }
        val path = if (seasons) "Seasons" else "Episodes"
        val result = get("Shows/$series/$path", args)
        val items = result.getJSONArray("Items").objects()
        // The seasons endpoint returns all seasons even when sent a limit and offset.
        val window = if (seasons) items.drop(start) else items
        val total =
            if (seasons) items.size
            else maxOf(result.optInt("TotalRecordCount"), start + items.size)
        val entries =
            window.take(48).map { item ->
                summary(item).put("series_id", series).apply {
                    if (!seasons) put("season_id", parent)
                }
            }
        return JSONObject().put("entries", JSONArray(entries)).put("total", total).put("page", page)
    }

    // No shared native 'has no genre/tag' predicate: scan bounded pages, retaining only the
    // requested result page. Closing this request's HTTP scope also cancels the scan.
    private fun unclassified(
        args: LinkedHashMap<String, Any>,
        kind: String,
        page: Int,
    ): JSONObject {
        args["Limit"] = 128
        args["Fields"] = "MediaSources,MediaStreams,Genres,Tags,ParentId,PrimaryImageAspectRatio"
        val out = JSONArray()
        var matched = 0
        var offset = 0
        val start = (page - 1) * 48
        while (true) {
            args["StartIndex"] = offset
            val result = get("Users/${user()}/Items", args)
            val items = result.getJSONArray("Items").objects()
            for (item in items) {
                val node = summary(item)
                if (node.getJSONArray(kind).length() == 0) {
                    if (matched in start until start + 48) out.put(node)
                    matched++
                }
            }
            offset += items.size
            if (items.isEmpty() || offset >= result.optInt("TotalRecordCount", offset)) break
        }
        return JSONObject().put("entries", out).put("total", matched).put("page", page)
    }

    override fun candidates(request: JSONObject): JSONObject {
        val kind = request.optString("kind")
        val path =
            mapOf(
                "genres" to "Genres",
                "tags" to "Tags",
                "performers" to "Persons",
                "studios" to "Studios",
            )[kind] ?: throw MediaServerFailure("Server query unsupported")
        val page = request.optInt("page", 1).coerceIn(1, 100000)
        val args =
            linkedMapOf<String, Any>(
                "UserId" to user(),
                "Recursive" to true,
                "IncludeItemTypes" to "Movie,Episode,Video",
                "StartIndex" to (page - 1) * 48,
                "Limit" to 48,
                "SortBy" to "SortName",
                "SortOrder" to "Ascending",
                "Fields" to "ItemCounts",
            )
        val parent = request.optString("library_id")
        if (parent.isNotBlank()) args["ParentId"] = mediaId(parent)
        val q = request.optString("q").take(200)
        if (q.isNotBlank()) args["SearchTerm"] = q
        val result = get(path, args)
        val nodes =
            result.getJSONArray("Items").objects().map { data ->
                val name = data.getString("Name").take(256)
                JSONObject()
                    .put(
                        "id",
                        if (kind in setOf("genres", "tags")) name else data.getString("Id"),
                    )
                    .put("name", name)
                    .put("count", if (data.has("ChildCount")) data.optInt("ChildCount") else -1)
            }
        return JSONObject()
            .put("entries", JSONArray(nodes))
            .put("total", result.optInt("TotalRecordCount", nodes.size))
            .put("page", page)
    }

    override fun favorite(request: JSONObject): JSONObject {
        val id = mediaId(request.getString("scene_id"))
        val selected = request.getBoolean("favorite")
        val data =
            get("Users/${user()}/FavoriteItems/$id", method = if (selected) "POST" else "DELETE")
        return JSONObject()
            .put("scene_id", id)
            .put("favorite", data.optBoolean("IsFavorite", selected))
    }

    private fun item(id: String) = get("Users/${user()}/Items/${mediaId(id)}")

    private fun facets(
        data: JSONObject,
        objects: String,
        strings: String,
        nameIdentity: Boolean,
    ): JSONArray {
        val nodes =
            (data.optJSONArray(objects) ?: JSONArray()).objects().take(100).mapNotNull {
                val name = it.optString("Name").take(256)
                val id = if (nameIdentity) name else it.optString("Id")
                if (name.isBlank() || id.isBlank()) null
                else JSONObject().put("id", id).put("name", name)
            }
        if (nodes.isNotEmpty()) return JSONArray(nodes)
        val values = data.optJSONArray(strings) ?: JSONArray()
        return JSONArray(
            (0 until minOf(100, values.length()))
                .map {
                    values.getString(it).take(256)
                }
                .filter { it.isNotBlank() }
                .map { JSONObject().put("id", it).put("name", it) }
        )
    }

    private fun summary(data: JSONObject): JSONObject {
        val id = mediaId(data.getString("Id"))
        val sources = data.optJSONArray("MediaSources") ?: JSONArray()
        val source = if (sources.length() == 1) sources.getJSONObject(0) else JSONObject()
        val path =
            if (sources.length() > 1) ""
            else
                source
                    .optString("Path")
                    .ifBlank { source.optString("FileName") }
                    .ifBlank { data.optString("Path") }
        val video =
            (source.optJSONArray("MediaStreams")
                    ?: data.optJSONArray("MediaStreams")
                    ?: JSONArray())
                .objects()
                .firstOrNull { it.optString("Type") == "Video" }
        val container =
            data.optBoolean("IsFolder") ||
                data.optString("Type") in
                    setOf(
                        "CollectionFolder",
                        "Folder",
                        "Series",
                        "Season",
                        "BoxSet",
                        "Playlist",
                    )
        val userData = data.optJSONObject("UserData") ?: JSONObject()
        val result =
            JSONObject()
                .put("id", id)
                .put("kind", if (container) "container" else "video")
                .put("container", container)
                .put("title", data.optString("Name", "Video").take(256))
                .put("duration_ms", data.optLong("RunTimeTicks").coerceAtLeast(0) / 10000)
                .put("basename", path.substringAfterLast('/').substringAfterLast('\\'))
                .put("width", video?.optInt("Width") ?: 0)
                .put("height", video?.optInt("Height") ?: 0)
                .put("description", data.optString("Overview").take(2000))
                .put("rating", (data.optDouble("CommunityRating", 0.0) * 10).toInt())
                .put("year", data.optInt("ProductionYear"))
                .put("type", data.optString("Type"))
                .put("part_count", data.optInt("PartCount", 1))
                .put("child_count", data.optInt("ChildCount", -1))
                .put("favorite", userData.optBoolean("IsFavorite"))
                .put("watched", userData.optBoolean("Played"))
                .put(
                    "position_ms",
                    userData.optLong("PlaybackPositionTicks").coerceAtLeast(0) / 10000,
                )
                .put("genres", facets(data, "GenreItems", "Genres", true))
                .put("tags", facets(data, "TagItems", "Tags", true))
                .put("performers", facets(data, "People", "", false))
                .put("studios", facets(data, "Studios", "", false))
                .put(
                    "has_cover",
                    !container || data.optJSONObject("ImageTags")?.has("Primary") == true,
                )
        if (account.provider == "fnos") {
            if (data.optString("Type") == "Episode") {
                val season = data.optInt("ParentIndexNumber", -1)
                val episode = data.optInt("IndexNumber", -1)
                val number =
                    if (episode < 0) ""
                    else
                        (if (season < 0) "" else "S" + season.toString().padStart(2, '0')) +
                            "E" +
                            episode.toString().padStart(2, '0')
                result.put(
                    "title",
                    listOf(number, data.optString("SeriesName"), result.getString("title"))
                        .filter { it.isNotBlank() }
                        .distinct()
                        .joinToString(" · ")
                        .take(256),
                )
            }
            val artwork = fnOsArtwork(data, id)
            if (artwork != null) result.put("cover_art", artwork).put("has_cover", true)
            result.put("collection_type", data.optString("CollectionType"))
            if (userData.has("PlaybackPositionTicks") || userData.has("Played"))
                result.put("server_position", true)
            runCatching { mediaId(data.optString("SeriesId")) }
                .getOrNull()
                ?.let { result.put("series_id", it) }
        }
        if (!container) result.put("uri", MediaLibraryUri.scene(account.id, id))
        return result
    }

    override fun detail(id: String): JSONObject {
        val data = item(id)
        val markers =
            (data.optJSONArray("Chapters") ?: JSONArray()).objects().take(500).map {
                JSONObject()
                    .put("title", it.optString("Name").take(150))
                    .put("position_ms", it.optLong("StartPositionTicks").coerceAtLeast(0) / 10000)
            }
        val detail = playableDetail(data).put("markers", JSONArray(markers))
        if (
            account.provider in setOf("jellyfin", "emby") &&
                (data.optInt("PartCount") > 1 ||
                    moviePartNumber(detail.optString("basename")) != null)
        ) {
            try {
                val parts = movieParts(data)
                if (parts.size > 1) detail.put("parts", JSONArray(parts))
            } catch (failure: MediaServerFailure) {
                detail.put("parts_error", failure.code)
            } catch (_: org.json.JSONException) {
                detail.put("parts_error", "Invalid server response")
            }
        }
        return detail
    }

    private fun movieParts(primary: JSONObject): List<JSONObject> {
        val id = mediaId(primary.getString("Id"))
        val additional =
            get(
                    "Videos/$id/AdditionalParts",
                    mapOf("UserId" to user(), "Fields" to "Path,MediaSources"),
                )
                .getJSONArray("Items")
                .objects()
        val entries =
            (listOf(primary) + additional)
                .distinctBy { it.getString("Id") }
                .map { data ->
                    val part = summary(data)
                    val number =
                        moviePartNumber(part.optString("basename"))
                            ?: moviePartNumber(part.optString("title"))
                    part.put("part_number", number)
                }
        // The primary file can be unnumbered even when the other discs are numbered.
        val firstNumber =
            entries
                .mapNotNull { if (it.has("part_number")) it.getInt("part_number") else null }
                .minOrNull()
        if (!entries.first().has("part_number") && firstNumber != null && firstNumber > 1) {
            entries.first().put("part_number", 1)
        }
        return entries.sortedBy { it.optInt("part_number", Int.MAX_VALUE) }
    }

    private fun direct(source: JSONObject): Boolean =
        source.optBoolean("SupportsDirectPlay", true) &&
            source.optString("Protocol", "File") == "File" &&
            !source.optBoolean("IsRemote") &&
            !source.optBoolean("RequiresOpening")

    private fun playableDetail(data: JSONObject): JSONObject {
        val result = summary(data)
        val sources =
            (data.optJSONArray("MediaSources") ?: JSONArray()).objects().filter(::direct).take(16)
        if (sources.size <= 1) return result
        val versions = sources.mapNotNull { source ->
            val sourceId = source.optString("Id")
            if (sourceId.isBlank() || sourceId.length > 256 || sourceId.any { it.isISOControl() })
                return@mapNotNull null
            val name =
                source
                    .optString("Name")
                    .ifBlank {
                        source.optString("Path").substringAfterLast('/').substringAfterLast('\\')
                    }
                    .ifBlank { sourceId }
                    .take(150)
            val video =
                (source.optJSONArray("MediaStreams") ?: JSONArray()).objects().firstOrNull {
                    it.optString("Type") == "Video"
                }
            JSONObject()
                .put("id", result.getString("id"))
                .put("source_id", sourceId)
                .put("version_name", name)
                .put("uri", MediaLibraryUri.scene(account.id, result.getString("id"), sourceId))
                .put("title", result.getString("title") + " · " + name)
                .put(
                    "basename",
                    source.optString("Path").substringAfterLast('/').substringAfterLast('\\'),
                )
                .put("width", video?.optInt("Width") ?: 0)
                .put("height", video?.optInt("Height") ?: 0)
                .put("duration_ms", source.optLong("RunTimeTicks").coerceAtLeast(0) / 10000)
                .apply {
                    if (result.optBoolean("server_position")) {
                        put("position_ms", result.getLong("position_ms"))
                        put("server_position", true)
                    }
                }
        }
        return result.put("versions", JSONArray(versions))
    }

    private fun fnOsArtwork(data: JSONObject, id: String): JSONObject? {
        fun image(owner: String, type: String, tag: String): JSONObject? {
            if (tag.isBlank() || tag.length > 256 || runCatching { mediaId(owner) }.isFailure)
                return null
            return JSONObject().put("id", owner).put("type", type).put("tag", tag)
        }
        val tags = data.optJSONObject("ImageTags")
        return image(id, "Primary", tags?.optString("Primary").orEmpty())
            ?: image(
                data.optString("PrimaryImageItemId").ifBlank { id },
                "Primary",
                data.optString("PrimaryImageTag"),
            )
            ?: image(id, "Thumb", tags?.optString("Thumb").orEmpty())
            ?: image(id, "Backdrop", data.optJSONArray("BackdropImageTags")?.optString(0).orEmpty())
            ?: image(data.optString("SeriesId"), "Primary", data.optString("SeriesPrimaryImageTag"))
    }

    override fun cover(id: String, artwork: JSONObject): URI {
        if (account.provider != "fnos") return cover(id)
        val owner = mediaId(artwork.getString("id"))
        val type = artwork.getString("type")
        val tag = artwork.getString("tag")
        mediaRequire(
            type in setOf("Primary", "Thumb", "Backdrop") && tag.isNotBlank() && tag.length <= 256
        )
        val args = mapOf("maxWidth" to 512, "quality" to 85, "tag" to tag)
        return account.endpoint("Items/$owner/Images/$type?" + mediaQuery(args))
    }

    override fun cover(id: String): URI =
        account.endpoint("Items/${mediaId(id)}/Images/Primary?maxWidth=512&quality=85")

    override fun stream(id: String): MediaStreamLink = stream(id, "")

    override fun stream(id: String, sourceId: String): MediaStreamLink {
        val request = linkedMapOf<String, Any>("UserId" to user())
        if (sourceId.isNotEmpty()) request["MediaSourceId"] = sourceId
        val data = get("Items/${mediaId(id)}/PlaybackInfo", request)
        val sources =
            data.optJSONArray("MediaSources") ?: throw MediaServerFailure("Video unavailable")
        // Direct play preserves the file and enables true byte seeking through our proxy.
        val source =
            sources.objects().firstOrNull {
                direct(it) && (sourceId.isEmpty() || it.optString("Id") == sourceId)
            } ?: throw MediaServerFailure("Original stream unavailable")
        val selectedId = source.getString("Id")
        mediaRequire(selectedId.length in 1..256)
        val args =
            mapOf(
                "Static" to true,
                "MediaSourceId" to selectedId,
                "PlaySessionId" to
                    data.optString("PlaySessionId").ifBlank {
                        UUID.randomUUID().toString().replace("-", "")
                    },
            )
        return MediaStreamLink(
            account.endpoint("Videos/${mediaId(id)}/stream?" + mediaQuery(args)),
            selectedId + ":" + source.optLong("Size") + ":" + source.optString("ETag"),
            runCatching { subtitleLinks(id, source) }.getOrDefault(emptyList()),
            runCatching { audioLinks(source) }.getOrDefault(emptyList()),
            playback =
                MediaServerPlaybackContext(
                    id,
                    selectedId,
                    args.getValue("PlaySessionId").toString(),
                ),
        )
    }

    private fun audioLinks(source: JSONObject): List<MediaAudioLink> {
        val video = source.optString("Path").substringAfterLast('/').substringAfterLast('\\')
        if (video.isBlank()) return emptyList()
        val files =
            (source.optJSONArray("MediaStreams") ?: JSONArray())
                .objects()
                .filter {
                    it.optString("Type") == "Audio" &&
                        it.optBoolean("IsExternal") &&
                        it.optString("DeliveryUrl").isNotBlank()
                }
                .associateBy {
                    it.optString("Path").substringAfterLast('/').substringAfterLast('\\')
                }
        return SidecarAudio.select(video, files.keys).mapNotNull { name ->
            val item = files.getValue(name)
            val url = account.endpoint("").resolve(item.getString("DeliveryUrl"))
            if (!account.accepts(url)) return@mapNotNull null
            MediaAudioLink(
                url,
                source.getString("Id") + ":audio:" + item.optInt("Index"),
                SidecarAudio.title(video, name),
            )
        }
    }

    private fun subtitleLinks(id: String, source: JSONObject): List<MediaSubtitleLink> {
        val sourceId = source.getString("Id")
        mediaRequire(sourceId != "." && sourceId != "..")
        val segment = URLEncoder.encode(sourceId, "UTF-8").replace("+", "%20")
        val textCodecs =
            setOf(
                "srt",
                "subrip",
                "ass",
                "ssa",
                "vtt",
                "webvtt",
                "smi",
                "sami",
                "subviewer",
                "microdvd",
                "mov_text",
            )
        return (source.optJSONArray("MediaStreams") ?: JSONArray())
            .objects()
            .filter {
                it.optString("Type") == "Subtitle" &&
                    it.optBoolean("IsExternal") &&
                    it.optInt(
                        "Index",
                        -1,
                    ) >= 0 &&
                    (it.optBoolean("IsTextSubtitleStream") ||
                        it.optString("Codec").lowercase() in textCodecs)
            }
            .distinctBy { it.getInt("Index") }
            .take(8)
            .map { caption ->
                val index = caption.getInt("Index")
                val title =
                    caption
                        .optString("DisplayTitle")
                        .ifBlank { caption.optString("Title") }
                        .ifBlank { caption.optString("Language").ifBlank { "SRT ${index + 1}" } }
                        .take(150)
                MediaSubtitleLink(
                    account.endpoint("Videos/${mediaId(id)}/$segment/Subtitles/$index/Stream.srt"),
                    title,
                )
            }
    }
}
