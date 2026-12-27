package org.vrpassthroughplayer.plugin

import java.io.File
import java.net.URI

/**
 * Text subtitles associated with a video. Keep discovery separate from media filtering: SRT/ASS
 * files should become CC tracks, not playable library entries.
 */
internal object SidecarSubtitles {
    data class Track(
        val location: String,
        val title: String,
        val identity: String = title,
        val language: String = "",
    )

    fun candidates(names: Collection<String>): List<String> =
        names
            .filter {
                '/' !in it && '\\' !in it && supported(it)
            }
            .sortedBy { it.lowercase() }
            .take(128)

    fun supported(name: String): Boolean =
        name.substringAfterLast('.', "").lowercase() in extensions

    private const val automaticTrackLimit = 8 // MPV startup accepts eight external tracks.
    // .sub is ambiguous: MPV's detected codec decides whether it is text or bitmap.
    private val extensions = setOf("srt", "ass", "ssa", "vtt", "smi", "sami", "sub")

    fun supportedFile(name: String): Boolean =
        name.length in 1..1024 &&
            !name.startsWith('.') &&
            name.none { it == '/' || it == '\\' || it.code < 32 } &&
            name.substringAfterLast('.', "").lowercase() in extensions

    /** Manual discovery has no basename restriction or automatic-track limit. */
    fun files(names: Collection<String>): List<String> =
        names
            .filter(::supportedFile)
            .distinct()
            .sortedWith(compareBy<String> { it.lowercase() }.thenBy { it })

    fun select(video: String, names: Collection<String>): List<String> =
        ranked(video, names).take(automaticTrackLimit)

    private fun ranked(video: String, names: Collection<String>): List<String> {
        val stem = video.substringBeforeLast('.')
        if (stem.isEmpty()) return emptyList()
        return names
            .filter {
                '/' !in it &&
                    '\\' !in it &&
                    it.startsWith("$stem.", ignoreCase = true) &&
                    it.substringAfterLast('.', "").lowercase() in extensions
            }
            .sortedWith(
                compareBy(
                    { !it.substringBeforeLast('.').equals(stem, ignoreCase = true) },
                    {
                        when (it.substringAfterLast('.').lowercase()) {
                            "srt" -> 0
                            "ass" -> 1
                            else -> 2
                        }
                    },
                    { it.lowercase() },
                )
            )
    }

    fun forLocal(video: File, skip: (Track) -> Boolean = { false }): List<Track> {
        val root = video.parentFile ?: return emptyList()
        fun folder(path: String) = if (path.isEmpty()) root else File(root, path)
        fun withinParent(file: File): Boolean =
            file.canonicalFile == File(file.parentFile!!.canonicalFile, file.name)
        return forDirectoryVideo(
            video.name,
            skip = skip,
            list = { folder(it).list()?.toList().orEmpty() },
            isDirectory = { parent, name ->
                val file = File(folder(parent), name)
                file.isDirectory && withinParent(file)
            },
            open = { parent, name ->
                val file = File(folder(parent), name)
                if (
                    file.isFile &&
                        file.canRead() &&
                        file.length() > 0 &&
                        (parent.isEmpty() || withinParent(file))
                )
                    Track(file.toURI().toString(), name)
                else null
            },
        )
    }

    fun forDirectoryVideo(
        video: String,
        list: (String) -> List<String>,
        isDirectory: (String, String) -> Boolean,
        skip: (Track) -> Boolean = { false },
        open: (String, String) -> Track?,
    ): List<Track> {
        val stem = video.substringBeforeLast('.')
        if (!validEntry(stem)) return emptyList()
        val root = list("")
        val tracks = mutableListOf<Track>()
        val titles = hashSetOf<String>()
        fun append(parent: String, names: List<String>) {
            for (name in names) {
                if (tracks.size >= automaticTrackLimit) break
                if (!validEntry(name) || name.lowercase() in titles) continue
                val track = runCatching { open(parent, name) }.getOrNull() ?: continue
                if (skip(track)) continue
                tracks.add(track)
                titles.add(name.lowercase())
            }
        }
        fun directory(parent: String, entries: List<String>, name: String): String? {
            val matches =
                entries
                    .map { it.removeSuffix("/") }
                    .distinct()
                    .filter {
                        it.equals(name, ignoreCase = true) &&
                            (isDirectory(parent, it) ||
                                entries.contains("$it/") && isDirectory(parent, "$it/"))
                    }
            return matches.firstOrNull { it == name } ?: matches.singleOrNull()
        }
        append("", ranked(video, root))
        if (tracks.size == automaticTrackLimit) return tracks
        runCatching {
            val subs = directory("", root, "Subs") ?: return tracks
            val entries = list(subs)
            append(subs, ranked(video, entries))
            if (tracks.size == automaticTrackLimit) return tracks
            val episode = directory(subs, entries, stem) ?: return tracks
            val path = "$subs/$episode"
            append(path, candidates(list(path)))
        }
        return tracks
    }

    private fun validEntry(name: String): Boolean =
        name.isNotBlank() &&
            name != "." &&
            name != ".." &&
            name.none { it == '/' || it == '\\' || it.isISOControl() }

    fun forServer(
        http: MediaServerHttp,
        captions: List<MediaSubtitleLink>,
        publish: (StreamSource, String) -> String,
    ): List<Track> =
        captions.take(8).mapIndexedNotNull { index, caption ->
            runCatching {
                require(caption.extension in extensions)
                val bytes = http.bytes(caption.url, 4 * 1024 * 1024, textSubtitle = true)
                require(bytes.isNotEmpty())
                validate(bytes)
                val source = Bytes(bytes)
                try {
                    Track(
                        publish(source, "subtitle-$index.${caption.extension}"),
                        caption.title,
                        SubtitleCopies.key("${caption.url.path}:${caption.title}"),
                        caption.language,
                    )
                } catch (error: Exception) {
                    source.close()
                    throw error
                }
            }
                .getOrNull()
        }

    fun forDlna(
        captions: List<MediaSubtitleLink>,
        publish: (StreamSource, String) -> String,
    ): List<Track> =
        captions.take(8).mapIndexedNotNull { index, caption ->
            runCatching {
                require(caption.extension in extensions)
                val bytes = download(caption.url)
                validate(bytes)
                val source = Bytes(bytes)
                try {
                    Track(
                        publish(source, "subtitle-$index.${caption.extension}"),
                        caption.title,
                        SubtitleCopies.key("${caption.url.path}:${caption.title}"),
                        caption.language,
                    )
                } catch (error: Exception) {
                    source.close()
                    throw error
                }
            }
                .getOrNull()
        }

    private fun validate(bytes: ByteArray) {
        require(bytes.isNotEmpty())
        val prefix =
            bytes
                .copyOf(minOf(256, bytes.size))
                .toString(Charsets.UTF_8)
                .trimStart('\uFEFF', ' ', '\r', '\n', '\t')
                .lowercase()
        require(
            !prefix.startsWith("<html") &&
                !prefix.startsWith("<!doctype html") &&
                !prefix.startsWith("{") &&
                !prefix.startsWith("[{")
        )
    }

    private fun download(url: URI): ByteArray {
        var current = url
        repeat(4) {
            val connection = current.toURL().openMediaConnection()
            connection.connectTimeout = 3000
            connection.readTimeout = 5000
            connection.instanceFollowRedirects = false
            try {
                val status = connection.responseCode
                if (status in listOf(301, 302, 303, 307, 308)) {
                    current =
                        DlnaClient.httpUri(
                            connection.getHeaderField("Location").orEmpty(),
                            current.toString(),
                        ) ?: error("Invalid subtitle redirect")
                } else {
                    require(status == 200 && connection.contentLengthLong <= 4 * 1024 * 1024)
                    return connection.inputStream.use { input ->
                        val output = java.io.ByteArrayOutputStream()
                        val buffer = ByteArray(8192)
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            require(output.size() + count <= 4 * 1024 * 1024)
                            output.write(buffer, 0, count)
                        }
                        output.toByteArray()
                    }
                }
            } finally {
                connection.disconnect()
            }
        }
        error("Too many subtitle redirects")
    }

    private class Bytes(data: ByteArray) : StreamSource {
        override val size = data.size.toLong()
        @Volatile private var bytes: ByteArray? = data

        override fun close() {
            bytes = null
        }

        override fun open(): StreamSource.Reader {
            check(bytes != null)
            return object : StreamSource.Reader {
                private var closed = false

                override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
                    check(!closed)
                    val data = bytes ?: error("Subtitle stream closed")
                    require(offset >= 0 && length in 1..buffer.size)
                    if (offset >= data.size) return -1
                    val count = minOf(length, data.size - offset.toInt())
                    data.copyInto(buffer, 0, offset.toInt(), offset.toInt() + count)
                    return count
                }

                override fun close() {
                    closed = true
                }
            }
        }
    }
}
