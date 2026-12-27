package org.vrpassthroughplayer.plugin

import java.io.File
import java.net.URI
import java.util.Locale

/** Validated, transient input. Never serialize this object into diagnostics or history. */
internal class ExternalPlaybackRequest
private constructor(
    val action: String,
    val uri: String,
    val title: String,
    val mime: String,
    val headers: Map<String, String>,
    val scheme: String,
    val loopback: Boolean,
    val startMs: Int = 0,
) {
    companion object {
        val headerNames =
            setOf(
                "user-agent",
                "referer",
                "cookie",
                "authorization",
                "accept",
                "accept-language",
                "x-emby-token",
                "x-mediabrowser-token",
            )

        fun parse(
            action: String?,
            raw: String?,
            title: String?,
            mime: String?,
            readGranted: Boolean,
            privateRoots: List<File> = emptyList(),
            headers: Map<String, String> = emptyMap(),
            startMs: Int = 0,
        ): ExternalPlaybackRequest {
            val request = parse(action, raw, title, mime, headers, privateRoots)
            require(request.scheme != "content" || readGranted)
            require(
                if (request.scheme in setOf("http", "https")) mime?.startsWith("video/") == true
                else
                    mime.isNullOrEmpty() ||
                        mime.startsWith("video/") ||
                        mime == "application/octet-stream"
            )
            return ExternalPlaybackRequest(
                request.action,
                request.uri,
                request.title,
                request.mime,
                request.headers,
                request.scheme,
                request.loopback,
                startMs.coerceAtLeast(0),
            )
        }

        fun parse(
            action: String?,
            text: String?,
            title: String? = null,
            mime: String? = null,
            headers: Map<String, String> = emptyMap(),
            privateRoots: List<File> = emptyList(),
        ): ExternalPlaybackRequest {
            require(
                action == android.content.Intent.ACTION_VIEW ||
                    action == android.content.Intent.ACTION_SEND
            ) {
                "UNSUPPORTED_ACTION"
            }
            require(text != null && text.length in 1..8192 && text.none { it.isISOControl() }) {
                "INVALID_URI"
            }
            val value =
                try {
                    URI(text)
                } catch (_: Exception) {
                    throw IllegalArgumentException("INVALID_URI")
                }
            val scheme = value.scheme?.lowercase(Locale.ROOT)
            require(scheme in setOf("file", "content", "http", "https")) { "UNSUPPORTED_SCHEME" }
            if (action == android.content.Intent.ACTION_SEND) {
                require(
                    scheme == "content" &&
                        mime?.matches(Regex("video/[A-Za-z0-9.*+_-]+", RegexOption.IGNORE_CASE)) ==
                            true
                ) {
                    "INVALID_SHARED_VIDEO"
                }
            }
            require(value.rawUserInfo == null && value.rawFragment == null) {
                "URI_CREDENTIALS_NOT_SUPPORTED"
            }
            if (scheme == "http" || scheme == "https") {
                require(!value.host.isNullOrBlank() && value.port in -1..65535) { "INVALID_URI" }
            } else if (scheme == "content") {
                require(!value.rawAuthority.isNullOrBlank() && !value.rawPath.isNullOrEmpty()) {
                    "INVALID_URI"
                }
            } else {
                require(
                    value.rawAuthority.isNullOrEmpty() &&
                        !value.path.isNullOrEmpty() &&
                        value.query == null &&
                        value.fragment == null
                ) {
                    "INVALID_FILE_URI"
                }
                require(value.path.none { it.isISOControl() }) { "INVALID_FILE_URI" }
                val file =
                    try {
                        File(value).canonicalFile
                    } catch (_: Exception) {
                        throw IllegalArgumentException("INVALID_FILE_URI")
                    }
                require(
                    privateRoots.none { root ->
                        val base = root.canonicalFile.toPath()
                        file.toPath().startsWith(base)
                    }
                ) {
                    "PRIVATE_FILE_DENIED"
                }
            }
            require(
                headers.size <= ExternalPlaybackContract.MAX_ENTRIES &&
                    (headers.isEmpty() || scheme in setOf("http", "https"))
            )
            val cleanHeaders = linkedMapOf<String, String>()
            headers.forEach { (key, content) ->
                val name = key.lowercase(Locale.ROOT)
                require(name in headerNames) { "UNSUPPORTED_HEADER" }
                require(
                    content.length <= 8192 &&
                        content.none { it == '\r' || it == '\n' || it == '\u0000' }
                ) {
                    "INVALID_HEADER"
                }
                require(!cleanHeaders.containsKey(name)) { "DUPLICATE_HEADER" }
                cleanHeaders[name] = content
            }
            val host =
                value.host?.removePrefix("[")?.removeSuffix("]")?.lowercase(Locale.ROOT).orEmpty()
            val loopback =
                host == "localhost" ||
                    host == "::1" ||
                    host == "0:0:0:0:0:0:0:1" ||
                    host.matches(Regex("127\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}"))
            val cleanTitle =
                title?.takeUnless { it.contains("://") }.orEmpty().filterNot { it.isISOControl() }
            val titleEnd =
                cleanTitle.offsetByCodePoints(
                    0,
                    minOf(256, cleanTitle.codePointCount(0, cleanTitle.length)),
                )
            return ExternalPlaybackRequest(
                action,
                text,
                cleanTitle.substring(0, titleEnd),
                mime.orEmpty().take(128),
                cleanHeaders.toMap(),
                scheme!!,
                loopback,
            )
        }
    }

    // Prevent accidental URL/token disclosure through logging, exceptions or data-class output.
    override fun toString() = "ExternalPlaybackRequest(scheme=$scheme, loopback=$loopback)"
}

/** Contract evidence for diagnostics: names and value kinds only, never values. */
internal object ExternalPlaybackContract {
    const val MAX_ENTRIES = 64

    fun startMs(values: List<Any?>): Int =
        values
            .firstNotNullOfOrNull { value ->
                when (value) {
                    is Int -> value.toLong()
                    is Long -> value
                    else -> null
                }
            }
            ?.coerceIn(0, Int.MAX_VALUE.toLong())
            ?.toInt() ?: 0

    /**
     * File managers rarely send a title; the provider's display name keeps VR format markers in the
     * name.
     */
    fun title(given: String?, scheme: String, displayName: () -> String?): String? =
        given?.takeIf { it.isNotBlank() }
            ?: if (scheme != "content") given
            else runCatching(displayName).getOrNull()?.takeIf { it.isNotBlank() } ?: given

    const val REDACTED = "<redacted>"
    private val namePattern = Regex("[A-Za-z0-9._-]{1,48}")

    /** Names can carry URLs or tokens too: only short, segmented identifiers are kept. */
    fun safeName(name: String?): String =
        name?.takeIf {
            it.matches(namePattern) && it.split('.', '_', '-').all { part -> part.length <= 24 }
        } ?: REDACTED

    fun kind(value: Any?): String =
        when (value) {
            null -> "null"
            is String -> "string"
            is Int -> "int"
            is Long -> "long"
            is Boolean -> "boolean"
            is Float -> if (value.isFinite()) "float" else "non_finite"
            is Double -> if (value.isFinite()) "double" else "non_finite"
            is Short,
            is Byte -> "short"
            is Char -> "char"
            is Array<*> -> if (value.isArrayOf<String>()) "string_array" else "array"
            is IntArray -> "int_array"
            is LongArray -> "long_array"
            is ByteArray -> "byte_array"
            is android.os.Bundle -> "bundle"
            is android.net.Uri -> "uri"
            is List<*> -> "list"
            is android.os.Parcelable -> "parcelable"
            is java.io.Serializable -> "serializable"
            else -> "other"
        }

    class Headers(
        val accepted: Map<String, String>,
        val received: List<String>,
        val dropped: List<String>,
    )

    /**
     * Bundle and MX-style string-array headers share one rule: unknown names are dropped and named.
     */
    fun headers(pairs: List<Pair<String?, String?>>): Headers {
        require(pairs.size <= MAX_ENTRIES) { "INVALID_HEADER" }
        val accepted = linkedMapOf<String, String>()
        val received = mutableListOf<String>()
        val dropped = mutableListOf<String>()
        for ((name, value) in pairs) {
            require(name != null) { "INVALID_HEADER" }
            val lower = name.lowercase(Locale.ROOT)
            received += safeName(lower)
            if (lower !in ExternalPlaybackRequest.headerNames) {
                dropped += safeName(lower)
                continue
            }
            accepted[name] = value ?: throw IllegalArgumentException("INVALID_HEADER")
        }
        return Headers(accepted, received, dropped)
    }

    fun stringArrayPairs(values: Array<String?>): List<Pair<String?, String?>> {
        require(values.size % 2 == 0 && values.size <= MAX_ENTRIES * 2) { "INVALID_HEADER" }
        return values.toList().chunked(2).map { it[0] to it[1] }
    }
}

/** Own at most four leases, one pending delivery, and no persistent URI rights. */
internal class ExternalPlaybackLeases(
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 }
) {
    private class Lease(
        val title: String,
        val target: String,
        val origin: String,
        val cleanup: () -> Unit,
        val created: Long,
        val request: ExternalPlaybackRequest? = null,
        var claimed: Boolean = false,
    )

    private val leases = LinkedHashMap<String, Lease>()
    private var pending = ""

    fun offer(title: String, target: String, cleanup: () -> Unit): String =
        offerOrigin(title, target, "", cleanup)

    @Synchronized
    fun offerOrigin(title: String, target: String, origin: String, cleanup: () -> Unit): String =
        offerRequest(title, target, origin, null, cleanup)

    @Synchronized fun request(uri: String) = leases[uri]?.takeIf { it.claimed }?.request

    @Synchronized
    fun offerRequest(
        title: String,
        target: String,
        origin: String,
        request: ExternalPlaybackRequest?,
        cleanup: () -> Unit,
    ): String {
        release(pending)
        leases.keys
            .toList()
            .filter {
                !leases.getValue(it).claimed && clock() - leases.getValue(it).created > 60000
            }
            .forEach(::release)
        if (leases.size >= 4) {
            cleanup()
            error("External playback busy")
        }
        val key = "externalvideo://${java.util.UUID.randomUUID()}/video"
        leases[key] = Lease(title, target, origin, cleanup, clock(), request)
        pending = key
        return key
    }

    @Synchronized
    fun claim(): Pair<String, String>? {
        val key = pending
        pending = ""
        val lease = leases[key] ?: return null
        if (clock() - lease.created !in 0..60000) {
            release(key)
            return null
        }
        lease.claimed = true
        return key to lease.title
    }

    @Synchronized
    fun target(uri: String): String =
        leases[uri]?.takeIf { it.claimed }?.target ?: error("External playback expired")

    @Synchronized
    fun release(uri: String) {
        if (pending == uri) pending = ""
        leases.remove(uri)?.let { runCatching { it.cleanup() } }
    }

    @Synchronized
    fun belongsTo(uri: String, root: String, uuid: String): Boolean {
        val origin = leases[uri]?.origin ?: return false
        val parsed = runCatching { URI(origin) }.getOrNull() ?: return false
        if (parsed.scheme == "file") return UsbAccessPolicy.inside(root, parsed.path)
        if (
            parsed.scheme == "content" &&
                parsed.authority == "com.android.externalstorage.documents" &&
                uuid.isNotEmpty()
        ) {
            val path = parsed.path.orEmpty()
            for (marker in listOf("/document/", "/tree/")) {
                if (path.contains(marker))
                    return path.substringAfter(marker).substringBefore(':').equals(uuid, true)
            }
        }
        return false
    }

    @Synchronized
    fun expire() {
        leases.keys
            .toList()
            .filter {
                !leases.getValue(it).claimed && clock() - leases.getValue(it).created >= 60000
            }
            .forEach(::release)
    }

    @Synchronized
    fun close() {
        leases.keys.toList().forEach(::release)
    }
}
