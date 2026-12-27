package org.vrpassthroughplayer.plugin

import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL

/** Resolve each redirect separately. A system Wi-Fi proxy must never receive loopback tokens. */
internal class ProxyPolicy(private val route: (URL) -> Proxy? = { null }) {
    fun proxyFor(url: URL): Proxy? = if (url.isLocalMediaHttp()) Proxy.NO_PROXY else route(url)

    fun openConnection(url: URL): HttpURLConnection =
        (proxyFor(url)?.let { url.openConnection(it) } ?: url.openConnection()) as HttpURLConnection
}

internal object NetworkProxy {
    val playback = ProxyPolicy()
}
