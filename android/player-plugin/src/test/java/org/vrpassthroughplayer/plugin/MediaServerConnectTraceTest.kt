package org.vrpassthroughplayer.plugin

import org.junit.Assert.*
import org.junit.Test
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Fixture
import org.vrpassthroughplayer.plugin.MediaServerClientTest.Reply

class MediaServerConnectTraceTest {
    @Test
    fun hostKindsNeverCarryTheHost() {
        val kinds =
            mapOf(
                "192.168.3.7" to "ipv4_private",
                "10.0.0.2" to "ipv4_private",
                "172.20.1.1" to "ipv4_private",
                "100.80.1.1" to "ipv4_cgnat",
                "8.8.4.4" to "ipv4_public",
                "127.0.0.1" to "loopback",
                "[fd00::12]" to "ipv6",
                "remote-access-8096.zconnect.cn" to "zspace_remote",
                "www.zspace.cn" to "zspace_site",
                "nas" to "local_name",
                "nas.local" to "local_name",
                "my-emby.example.org" to "domain",
                "" to "",
            )
        for ((host, kind) in kinds) assertEquals(host, kind, MediaServerConnectTrace.hostKind(host))
    }

    private fun login(
        provider: String,
        handle: (String, Map<String, String>, String) -> Reply,
    ): Pair<MediaServerFailure?, List<String>> {
        val steps = ArrayList<String>()
        Fixture(handle = handle).use { fixture ->
            val account = MediaServerAccount("device", "Test", fixture.url, "", provider)
            val error = runCatching {
                MediaServerHttp(account).use {
                    EmbyClient(account, it).login("user", "pw", steps::add)
                }
            }
                .exceptionOrNull()
            return (error as MediaServerFailure?) to steps
        }
    }

    @Test
    fun aClientNameTheUserTypedIsWhatTheServerSees() {
        // A shared server that admits only listed client names: the user may type one; blank stays
        // Immivio.
        assertEquals("", MediaServerAccount.clientName("  "))
        assertEquals("", MediaServerAccount.clientName(" Immivio "))
        assertEquals("My Player", MediaServerAccount.clientName(" My Player "))
        for (bad in listOf("a\"b", "a\\b", "播放器", "a\nb", "x".repeat(41))) assertEquals(
            bad,
            "Invalid client name",
            runCatching { MediaServerAccount.clientName(bad) }.exceptionOrNull()?.message,
        )
        val stored =
            MediaServerAccount("device", "Test", "http://nas", "k", "emby", client = "My Player")
        assertEquals("My Player", stored.json(true).getString("client"))
        assertFalse(stored.copy(client = "").json(true).has("client"))

        val token = Reply(body = """{"AccessToken":"t","User":{"Id":"u1"}}""".toByteArray())
        for (provider in listOf("emby", "jellyfin", "fnos")) {
            val info =
                Reply(
                    body =
                        (if (provider == "fnos")
                                """{"Id":"1","ProductName":"Jellyfin Server","OperatingSystem":"fnOS"}"""
                            else """{"Id":"1","Version":"4.8","ServerName":"NAS"}""")
                            .toByteArray()
                )
            val seen = java.util.concurrent.CopyOnWriteArrayList<String>()
            Fixture { request, headers, _ ->
                headers
                    .filterKeys { it == "authorization" || it == "x-emby-authorization" }
                    .values
                    .forEach { seen.add(it.substringAfter("Client=\"").substringBefore('"')) }
                if (request.contains("System/Info/Public")) info else token
            }
                .use { fixture ->
                    val account =
                        MediaServerAccount(
                            "device",
                            "Test",
                            fixture.url,
                            "",
                            provider,
                            client = "My Player",
                        )
                    val signed =
                        MediaServerHttp(account).use { EmbyClient(account, it).login("user", "pw") }
                    assertEquals(provider, "My Player", signed.client)
                    MediaServerHttp(signed).use { it.bytes(signed.endpoint("after"), 1024) }
                }
            assertTrue(provider, seen.isNotEmpty() && seen.all { it == "My Player" })
        }
    }

    @Test
    fun aServerThatRefusesTheAppSaysSoInItsOwnWords() {
        // xtcloud (2026-12-17): a shared Emby that admits only the clients its group announcement
        // lists
        // answers 403 in plain text already on the public info, so the right password never got a
        // chance.
        val plain = "Content-Type: text/plain\r\n"
        val listed =
            login("emby") { _, _, _ -> Reply(403, plain, "请使用群公告中允许的客户端进行访问".toByteArray()) }
        assertEquals("Server refused access", listed.first?.code)
        assertEquals(403, listed.first?.httpStatus)
        assertEquals("请使用群公告中允许的客户端进行访问", listed.first?.serverMessage)
        assertEquals(listOf("info"), listed.second)
        // At sign-in: the typed user name never comes back on screen; JSON messages are read too.
        val info = Reply(body = """{"Id":"1","Version":"4.9","ServerName":"NAS"}""".toByteArray())
        val disabled =
            login("jellyfin") { request, _, _ ->
                if (request.contains("System/Info/Public")) info
                else
                    Reply(
                        403,
                        "Content-Type: application/json\r\n",
                        """{"message":"Account user is disabled"}""".toByteArray(),
                    )
            }
        assertEquals("Server refused access", disabled.first?.code)
        assertEquals("Account <hidden> is disabled", disabled.first?.serverMessage)
        assertEquals(listOf("info", "auth"), disabled.second)

        // A proxy's block page, an empty body or a 401 keep the old reading.
        for (reply in
            listOf(
                Reply(403, "Content-Type: text/html\r\n", "<html>blocked</html>".toByteArray()),
                Reply(403, plain, byteArrayOf()),
                Reply(401, plain, "Invalid".toByteArray()),
            )) {
            val other =
                login("emby") { request, _, _ ->
                    if (request.contains("System/Info/Public")) info else reply
                }
            assertEquals("Server authentication required", other.first?.code)
            assertEquals("", other.first?.serverMessage)
        }
        assertEquals("", refusalMessage("text/plain", "x".repeat(161)))
        assertEquals("a b", refusalMessage("text/plain", " a\r\n b "))
        assertEquals("quoted", refusalMessage("application/json", "\"quoted\""))
    }
}
