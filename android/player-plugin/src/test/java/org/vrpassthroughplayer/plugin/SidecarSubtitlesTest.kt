package org.vrpassthroughplayer.plugin

import java.net.HttpURLConnection
import java.net.URL
import org.junit.Assert.*
import org.junit.Test

class SidecarSubtitlesTest {
    @Test
    fun localSubsDirectoriesKeepSameFolderPriorityAndBindLanguagesToTheEpisode() {
        val root = java.nio.file.Files.createTempDirectory("immivio-subs").toFile()
        try {
            root.resolve("Episode 1.srt").writeText("same-folder caption")
            root.resolve("sUbS").mkdir()
            root.resolve("sUbS/Episode 1.en.srt").writeText("shared episode caption")
            val episode = root.resolve("sUbS/episode 1").apply { mkdir() }
            episode.resolve("English.srt").writeText("episode 1")
            episode.resolve("Episode 1.srt").writeText("duplicate title")
            episode.resolve("Empty.srt").createNewFile()
            episode.resolve("Fake.srt").mkdir()
            val other = root.resolve("sUbS/Episode 2").apply { mkdir() }
            other.resolve("English.srt").writeText("episode 2")
            other.resolve("Japanese.ass").writeText("episode 2")
            val one = SidecarSubtitles.forLocal(root.resolve("Episode 1.mkv"))
            assertEquals(
                listOf("Episode 1.srt", "Episode 1.en.srt", "English.srt"),
                one.map { it.title },
            )
            assertEquals("episode 1", java.io.File(java.net.URI(one.last().location)).readText())
            val two = SidecarSubtitles.forLocal(root.resolve("Episode 2.mkv"))
            assertEquals(listOf("English.srt", "Japanese.ass"), two.map { it.title })
            assertEquals("episode 2", java.io.File(java.net.URI(two.first().location)).readText())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun smbDirectoryEntriesUseTrailingSlashAndKeepUsableTracksWhenAnOptionalShareLookupFails() {
        val entries =
            mapOf(
                "" to listOf("clip.srt", "Subs/"),
                "Subs" to listOf("clip.ja.srt", "clip/", "other/"),
                "Subs/clip" to listOf("English.srt", "Japanese.ass", "folder.srt/"),
            )
        val tracks =
            SidecarSubtitles.forDirectoryVideo(
                "clip.mp4",
                list = entries::getValue,
                isDirectory = { directory, name -> entries.getValue(directory).contains("$name/") },
                open = { directory, name ->
                    if (name == "English.srt") throw java.io.IOException("Fixture unreadable")
                    SidecarSubtitles.Track("share/$directory/$name", name)
                },
            )
        assertEquals(listOf("clip.srt", "clip.ja.srt", "Japanese.ass"), tracks.map { it.title })
        assertEquals("share/Subs/clip/Japanese.ass", tracks.last().location)
        val partial =
            SidecarSubtitles.forDirectoryVideo(
                "clip.mp4",
                list = { directory ->
                    if (directory.isEmpty()) entries.getValue(directory)
                    else throw java.io.IOException()
                },
                isDirectory = { _, _ -> true },
                open = { _, name -> SidecarSubtitles.Track(name, name) },
            )
        assertEquals(listOf("clip.srt"), partial.map { it.title })
    }

    @Test
    fun sitestMatchesOnlyTheSelectedPart() {
        val stem = "4k2.com@sivr00434_8k_part1"
        val names =
            listOf(
                "$stem.mp4",
                "$stem.srt",
                "$stem.si.mix.m4a",
                "$stem.si.wav",
                "$stem.clone/",
                "4k2.com@sivr00434_8k_part2.srt",
                "${stem}0.srt",
                "${stem}_old.srt",
            )
        assertEquals(listOf("$stem.srt"), SidecarSubtitles.select("$stem.mp4", names))
    }

    @Test
    fun languageVariantsAndCaseAreSupportedWithExactMatchFirst() {
        assertEquals(
            listOf("Film.SRT", "film.en.ass", "film.zh-CN.vtt"),
            SidecarSubtitles.select(
                "film.mp4",
                listOf("film.zh-CN.vtt", "film.en.ass", "Film.SRT", "film.srt/"),
            ),
        )
        assertTrue(SidecarSubtitles.select(".mp4", listOf(".srt")).isEmpty())
        assertEquals(8, SidecarSubtitles.select("film.mp4", (1..20).map { "film.$it.srt" }).size)
    }

    @Test
    fun subtitleProxyPreservesUtf8AndRevokesOnClose() {
        val bytes = "1\n00:00:01,000 --> 00:00:02,000\n字幕测试\n".toByteArray(Charsets.UTF_8)
        LocalStreamServer().use { server ->
            val location =
                server.publish(
                    object : StreamSource {
                        override val size = bytes.size.toLong()

                        override fun open() =
                            object : StreamSource.Reader {
                                override fun read(
                                    offset: Long,
                                    buffer: ByteArray,
                                    length: Int,
                                ): Int {
                                    val count = minOf(length, bytes.size - offset.toInt())
                                    if (count <= 0) return -1
                                    bytes.copyInto(
                                        buffer,
                                        0,
                                        offset.toInt(),
                                        offset.toInt() + count,
                                    )
                                    return count
                                }

                                override fun close() {}
                            }
                    },
                    "film @中文.srt",
                )
            assertArrayEquals(bytes, URL(location).readBytes())
            server.revoke(location)
            val connection = URL(location).openConnection() as HttpURLConnection
            try {
                assertEquals(404, connection.responseCode)
            } finally {
                connection.disconnect()
            }
        }
    }

    @Test
    fun commonTextFormatsAreDiscoveredWithoutAdvertisingBitmapCompanions() {
        for (extension in listOf("srt", "vtt", "ass", "ssa", "smi", "sami", "sub")) {
            assertEquals(
                listOf("film.$extension"),
                SidecarSubtitles.select("film.mkv", listOf("film.$extension")),
            )
        }
        assertTrue(
            SidecarSubtitles.select(
                    "film.mp4",
                    listOf("film.idx", "film.sup", "film.txt", "film.srt/child"),
                )
                .isEmpty()
        )
    }
}
