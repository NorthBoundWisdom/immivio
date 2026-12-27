package org.vrpassthroughplayer.plugin

internal object MediaServerConnectTrace {
    private val ipv4 = Regex("(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})")

    /** Never the host itself: a class, or a NAS vendor's own service domain. */
    fun hostKind(host: String?): String {
        val h = host.orEmpty().lowercase().trim('[', ']').trimEnd('.')
        if (h.isEmpty()) return ""
        ipv4.matchEntire(h)?.let { m ->
            val (a, b) = m.destructured.toList().take(2).map { it.toInt() }
            return when {
                a == 127 -> "loopback"
                a == 10 || (a == 172 && b in 16..31) || (a == 192 && b == 168) -> "ipv4_private"
                a == 100 && b in 64..127 -> "ipv4_cgnat"
                a == 169 && b == 254 -> "ipv4_link_local"
                else -> "ipv4_public"
            }
        }
        if (h.contains(':')) return "ipv6"
        return when {
            // ZSpace (极空间) remote access: https://remote-access-<port>.zconnect.cn behind a ZSpace
            // sign-in.
            h == "zconnect.cn" || h.endsWith(".zconnect.cn") -> "zspace_remote"
            h == "zspace.cn" || h.endsWith(".zspace.cn") -> "zspace_site"
            h == "localhost" -> "loopback"
            !h.contains('.') ||
                h.endsWith(".local") ||
                h.endsWith(".lan") ||
                h.endsWith(".home") ||
                h.endsWith(".internal") -> "local_name"
            else -> "domain"
        }
    }

    private val addressLike =
        Regex(
            """[A-Za-z][A-Za-z0-9+.-]*://\S+|\b\d{1,3}(\.\d{1,3}){3}(:\d+)?\b|\b[0-9A-Fa-f]{24,}\b"""
        )

    /**
     * What a server said when it refused a sign-in, safe to log: one line, at most 200 characters,
     * with the typed user name and password, addresses and long hex strings (ids, tokens) replaced.
     */
    fun serverDetail(raw: String, secrets: List<String>): String {
        val text =
            hideSecrets(
                raw.map { if (it.isISOControl() || it.isWhitespace()) ' ' else it }
                    .joinToString(""),
                secrets,
            )
        return text.replace(addressLike, "<address>").replace(Regex(" {2,}"), " ").trim().take(200)
    }

    /**
     * The typed user name and password replaced, longest first, so a password that contains the
     * user name goes whole.
     */
    fun hideSecrets(raw: String, secrets: List<String>): String {
        var text = raw
        secrets
            .filter { it.isNotBlank() }
            .sortedByDescending { it.length }
            .forEach { text = text.replace(it, "<hidden>", ignoreCase = true) }
        return text
    }

    fun transportCategory(name: String): String =
        when {
            name.isEmpty() -> ""
            name == "UnknownHostException" -> "DNS"
            name == "SocketTimeoutException" -> "TIMEOUT"
            name == "ConnectException" || name == "NoRouteToHostException" -> "REFUSED"
            name.startsWith("SSL") || name.contains("Certificate") -> "TLS"
            else -> "NETWORK"
        }
}
