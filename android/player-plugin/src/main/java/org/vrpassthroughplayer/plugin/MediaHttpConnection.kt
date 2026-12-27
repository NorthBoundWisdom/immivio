package org.vrpassthroughplayer.plugin

import java.net.HttpURLConnection
import java.net.URL

/** LocalStreamServer publishes final HTTP bodies on this literal address. */
internal fun URL.isLocalMediaHttp(): Boolean =
    host.trimEnd('.').trim('[', ']').lowercase().let {
        it == "localhost" ||
            it == "::1" ||
            it == "0:0:0:0:0:0:0:1" ||
            it.matches(Regex("""127(\.\d{1,3}){3}"""))
    }

internal fun URL.openMediaConnection(): HttpURLConnection =
    NetworkProxy.playback.openConnection(this)
