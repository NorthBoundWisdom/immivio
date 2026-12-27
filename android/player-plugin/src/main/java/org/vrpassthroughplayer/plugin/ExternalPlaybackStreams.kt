package org.vrpassthroughplayer.plugin

import android.net.Uri
import java.io.Closeable
import java.io.File
import java.net.URI
import java.util.UUID
import org.json.JSONObject

/**
 * External credentials and temporary provider locators stay in Android memory, behind opaque ids.
 */
internal class ExternalPlaybackStreams(private val server: () -> LocalStreamServer) : Closeable {
    private val requests = LinkedHashMap<String, ExternalPlaybackRequest>()
    @Volatile private var closed = false

    @Synchronized
    fun receive(request: ExternalPlaybackRequest, startMs: Int): String {
        check(!closed)
        val stable = request.scheme == "file"
        val uri =
            if (stable) Uri.fromFile(File(URI(request.uri)).canonicalFile).toString()
            else "externalvideo://${UUID.randomUUID()}/video"
        if (!stable) {
            requests[uri] = request
            while (requests.size > 8) requests.remove(requests.keys.first())
        }
        val title =
            request.title.ifBlank {
                if (stable) File(URI(request.uri)).name else "Video"
            }
        return JSONObject()
            .put("uri", uri)
            .put("title", title)
            .put("start_ms", startMs)
            .put("action", request.action.substringAfterLast('.'))
            .put("source_scheme", request.scheme)
            .put("loopback", request.loopback)
            .put("temporary", !stable)
            .toString()
    }

    /**
     * Playback worker only. Existing RemoteMediaHttp strips sensitive headers on cross-origin
     * redirects.
     */
    fun playable(uri: String): String? {
        if (!uri.startsWith("externalvideo://")) return null
        val request =
            synchronized(this) {
                check(!closed)
                requests[uri]
            } ?: error("External video expired; open it again")
        if (request.scheme == "content") return request.uri
        return publish(request, uri)
    }

    fun publish(request: ExternalPlaybackRequest, uri: String): String {
        val address = URI(request.uri)
        val local =
            synchronized(this) {
                check(!closed)
                server()
            }
        val source =
            HttpRangeStreamSource(
                MediaServerAccount("external-video", "External video", "http://127.0.0.1", ""),
                externalVideo = true,
            ) {
                MediaStreamLink(address, uri, remote = true, headers = request.headers)
            } // Read on like any other film. 1 MiB per request meant a new connection and the
        // server's wait for each: 3 MB/s (XFSTEWBB).
        return try {
            synchronized(this) {
                check(!closed)
                local.publish(source, "video.mp4")
            }
        } catch (failure: Exception) {
            source.close()
            throw failure
        }
    }

    @Synchronized
    fun release(uri: String) {
        requests.remove(uri)
    }

    @Synchronized
    override fun close() {
        closed = true
        requests.clear()
    }
}
