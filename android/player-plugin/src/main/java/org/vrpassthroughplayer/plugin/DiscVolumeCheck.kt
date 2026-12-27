package org.vrpassthroughplayer.plugin

import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile
import java.net.URL

internal object DiscVolumeCheck {
    data class Read(
        val bytes: ByteArray,
        val status: Int = 0,
        val total: Long = -1,
        val error: String = "",
    )

    private fun failure(error: Throwable) = error.javaClass.simpleName.ifEmpty { "error" }

    internal fun file(target: File, offset: Long, length: Int): Read =
        try {
            RandomAccessFile(target, "r").use { file ->
                val total = runCatching { file.length() }.getOrDefault(-1L)
                if (offset >= total && total >= 0) return Read(ByteArray(0), total = total)
                file.seek(offset)
                Read(
                    fill(length) { buffer, at, count -> file.read(buffer, at, count) },
                    total = total,
                )
            }
        } catch (error: Exception) {
            Read(ByteArray(0), error = failure(error))
        }

    internal fun http(url: String, offset: Long, length: Int, timeoutMs: Int): Read {
        val connection = URL(url).openMediaConnection()
        return try {
            connection.connectTimeout = timeoutMs
            connection.readTimeout = timeoutMs
            connection.instanceFollowRedirects = true
            connection.setRequestProperty("Range", "bytes=$offset-${offset + length - 1}")
            connection.setRequestProperty("Accept-Encoding", "identity")
            val status = connection.responseCode
            val total =
                connection.getHeaderField("Content-Range")?.substringAfterLast('/')?.toLongOrNull()
                    ?: if (status == 200) connection.contentLengthLong else -1L
            if (status != 206 && status != 200) return Read(ByteArray(0), status, total)
            // A 200 ignores the range; skip to the requested offset ourselves.
            val bytes =
                connection.inputStream.use { input ->
                    if (status == 200 && !skip(input, offset)) ByteArray(0)
                    else fill(length) { buffer, at, count -> input.read(buffer, at, count) }
                }
            Read(bytes, status, total)
        } catch (error: Exception) {
            Read(ByteArray(0), error = failure(error))
        } finally {
            connection.disconnect()
        }
    }

    private fun skip(input: InputStream, count: Long): Boolean {
        var left = count
        val scratch = ByteArray(8192)
        while (left > 0) {
            val read = input.read(scratch, 0, minOf(scratch.size.toLong(), left).toInt())
            if (read < 0) return false
            left -= read
        }
        return true
    }

    private inline fun fill(length: Int, read: (ByteArray, Int, Int) -> Int): ByteArray {
        val buffer = ByteArray(length)
        var filled = 0
        while (filled < length) {
            val count = read(buffer, filled, length - filled)
            if (count < 0) break
            filled += count
        }
        return if (filled == length) buffer else buffer.copyOf(filled)
    }
}
