package org.vrpassthroughplayer.plugin

import android.content.Intent
import android.net.Uri
import android.os.Build

internal class ExternalPlaybackIntentReader(private val source: Intent) {
    private val headerKeys = listOf("headers", "android.media.intent.extra.HTTP_HEADERS")
    private val positionKeys = listOf("position", "extra_position", "start_position", "startfrom")

    private fun text(key: String): String? = runCatching { source.getStringExtra(key) }.getOrNull()

    @Suppress("DEPRECATION")
    private fun value(key: String): Any? = runCatching { source.extras?.get(key) }.getOrNull()

    fun title() =
        listOf(text("title"), text(Intent.EXTRA_TITLE), text("forcename")).firstOrNull {
            !it.isNullOrBlank()
        }

    fun position(): Number? =
        (value("position") ?: value("extra_position"))?.let { it as? Int ?: it as? Long }

    fun startMs(): Int = ExternalPlaybackContract.startMs(positionKeys.map(::value))

    @Suppress("DEPRECATION")
    fun mediaUri(): Uri? =
        when (source.action) {
            Intent.ACTION_VIEW -> source.data
            Intent.ACTION_SEND ->
                if (Build.VERSION.SDK_INT >= 34)
                    source.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else source.getParcelableExtra<android.os.Parcelable>(Intent.EXTRA_STREAM) as? Uri
            else -> null
        }

    private fun headerPairs(key: String): List<Pair<String?, String?>>? {
        val bundle = runCatching { source.getBundleExtra(key) }.getOrNull()
        if (bundle != null) {
            // Do not read unknown values or traverse arbitrary Parcelable/Serializable objects.
            val names = bundle.keySet().toList()
            require(names.size <= ExternalPlaybackContract.MAX_ENTRIES) { "INVALID_HEADER" }
            return names.map { name ->
                name to
                    if (
                        name?.lowercase(java.util.Locale.ROOT) in
                            ExternalPlaybackRequest.headerNames
                    )
                        runCatching { bundle.getString(name) }.getOrNull()
                    else ""
            }
        }
        val values = runCatching { source.getStringArrayExtra(key) }.getOrNull() ?: return null
        return ExternalPlaybackContract.stringArrayPairs(values)
    }

    fun headers(): ExternalPlaybackContract.Headers =
        ExternalPlaybackContract.headers(headerKeys.flatMap { headerPairs(it).orEmpty() })

    companion object {
        fun read(source: Intent, roots: List<java.io.File>): ExternalPlaybackRequest {
            require(source.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0)
            require((source.clipData?.itemCount ?: 0) <= 1)
            val reader = ExternalPlaybackIntentReader(source)
            return ExternalPlaybackRequest.parse(
                source.action,
                reader.mediaUri()?.toString(),
                reader.title(),
                source.type,
                source.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0,
                roots,
                reader.headers().accepted,
                reader.startMs(),
            )
        }
    }
}
