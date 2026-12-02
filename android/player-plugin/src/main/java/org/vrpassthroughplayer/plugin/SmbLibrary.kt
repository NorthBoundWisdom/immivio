package org.vrpassthroughplayer.plugin

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.File
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.codelibs.jcifs.smb.CIFSContext
import org.codelibs.jcifs.smb.config.PropertyConfiguration
import org.codelibs.jcifs.smb.context.BaseContext
import org.codelibs.jcifs.smb.impl.NtlmPasswordAuthenticator
import org.codelibs.jcifs.smb.impl.SmbFile
import org.codelibs.jcifs.smb.impl.SmbRandomAccessFile
import org.json.JSONArray
import org.json.JSONObject

/**
 * SMB2/3 shares through CodeLibs JCIFS. Servers are saved in app-private storage; passwords are
 * AES-GCM encrypted with a non-exportable Android Keystore key. Calls block: use a worker. Playback
 * URIs are smb://<server id>/<share>/<path>; [stream] turns them into a loopback HTTP URL so MPV
 * can seek.
 */
internal class SmbLibrary(
    private val context: Context,
    private val streams: () -> LocalStreamServer,
) {
    private object TransportCleanup {
        // Bound concurrent transport cleanup and queue size. Saturation applies backpressure
        // to readers instead of leaking contexts or starting unbounded close threads.
        val executor =
            java.util.concurrent.ThreadPoolExecutor(
                0,
                2,
                30,
                TimeUnit.SECONDS,
                java.util.concurrent.ArrayBlockingQueue(16),
                { task -> Thread(task, "ImmivioSmbClose").apply { isDaemon = true } },
                java.util.concurrent.ThreadPoolExecutor.CallerRunsPolicy(),
            )
    }

    data class Server(
        val id: String,
        val name: String,
        val host: String,
        val domain: String,
        val user: String,
        val password: String,
    )

    @Volatile private var closed = false
    private val store = File(context.filesDir, "smb_servers.json")
    private val contexts = HashMap<String, SmbConnection<CIFSContext>>()

    @Synchronized
    fun servers(): List<Server> {
        if (!store.isFile) return emptyList()
        val array = JSONArray(store.readText())
        return (0 until array.length())
            .map { array.getJSONObject(it) }
            .map {
                Server(
                    it.getString("id"),
                    it.optString("name"),
                    it.getString("host"),
                    it.optString("domain"),
                    it.optString("user"),
                    it.optString("password_sealed").takeIf(String::isNotEmpty)?.let(::unseal) ?: "",
                )
            }
    }

    /** Public view: never includes passwords. */
    fun serversJson(): JSONArray =
        JSONArray().apply {
            for (s in servers()) put(
                JSONObject()
                    .put("id", s.id)
                    .put("name", s.name)
                    .put("host", s.host)
                    .put("user", s.user)
                    .put("has_password", s.password.isNotEmpty())
            )
        }

    /** Adds or replaces (same id) a server. An empty password keeps the saved one. */
    @Synchronized
    fun save(request: JSONObject): String {
        val host = SmbClientPolicy.address(request.getString("host"))
        val id = request.optString("id").ifEmpty { UUID.randomUUID().toString() }
        val previous = servers().firstOrNull { it.id == id }
        val password = request.optString("password").ifEmpty { previous?.password ?: "" }
        val updated =
            servers().filter { it.id != id } +
                Server(
                    id,
                    request.optString("name").ifEmpty { host },
                    host,
                    request.optString("domain"),
                    request.optString("user"),
                    password,
                )
        write(updated)
        synchronized(contexts) { contexts.remove(id) }?.close()
        return id
    }

    @Synchronized
    fun remove(id: String) {
        write(servers().filter { it.id != id })
        synchronized(contexts) { contexts.remove(id) }?.close()
    }

    private fun write(list: List<Server>) {
        val array = JSONArray()
        for (s in list) array.put(
            JSONObject()
                .put("id", s.id)
                .put("name", s.name)
                .put("host", s.host)
                .put("domain", s.domain)
                .put("user", s.user)
                .put("password_sealed", if (s.password.isEmpty()) "" else seal(s.password))
        )
        val temporary = File(store.parentFile, store.name + ".tmp")
        temporary.writeText(array.toString())
        check(temporary.renameTo(store)) { "SMB server list write failed" }
    }

    private fun server(id: String) =
        servers().firstOrNull { it.id == id } ?: error("Unknown SMB server")

    private fun cifs(server: Server): CIFSContext = connection(server).get()

    private fun connection(server: Server): SmbConnection<CIFSContext> =
        synchronized(contexts) {
            check(!closed) { "SMB library closed" }
            contexts.getOrPut(server.id) {
                SmbConnection(
                    create = {
                        val base =
                            BaseContext(
                                PropertyConfiguration(
                                    SmbClientPolicy.properties(server.user.isEmpty())
                                )
                            )
                        if (server.user.isEmpty()) base.withGuestCredentials()
                        else
                            base.withCredentials(
                                NtlmPasswordAuthenticator(
                                    server.domain,
                                    server.user,
                                    server.password,
                                )
                            )
                    },
                    dispose = { current ->
                        // JCIFS transport close may block. A request deadline must not wait on it.
                        TransportCleanup.executor.execute { runCatching { current.close() } }
                    },
                )
            }
        }

    fun retire(id: String) {
        synchronized(contexts) { contexts[id] }?.retireCurrent()
    }

    fun close() {
        val previous =
            synchronized(contexts) {
                closed = true
                contexts.values.toList().also { contexts.clear() }
            }
        previous.forEach { it.close() }
    }

    /** path "" lists shares; otherwise "share/dir/...". Folders first, then video files. */
    fun browse(id: String, path: String): JSONArray {
        val server = server(id)
        val clean = path.trim('/')
        val url = "smb://${server.host}/" + if (clean.isEmpty()) "" else "$clean/"
        return connection(server).read { current ->
            val entries = JSONArray()
            SmbFile(url, current).use { directory ->
                val children = directory.listFiles()
                try {
                    for (child in
                        children.sortedWith(
                            compareBy({ !it.isDirectory }, { it.name.lowercase() })
                        )) {
                        if (Thread.currentThread().isInterrupted)
                            throw java.io.InterruptedIOException("SMB listing cancelled")
                        val name = child.name.trimEnd('/')
                        if (name.endsWith("$")) continue // administrative shares
                        val childPath = if (clean.isEmpty()) name else "$clean/$name"
                        if (child.isDirectory)
                            entries.put(
                                JSONObject()
                                    .put("id", childPath)
                                    .put("title", name)
                                    .put("container", true)
                                    .put("modified", child.lastModified().takeIf { it > 0 } ?: -1)
                                    .put("delete_uri", "smb://$id/$childPath")
                                    .put(
                                        "can_delete",
                                        clean.isNotEmpty() && child.attributes and 0x401 == 0,
                                    )
                                    .put(
                                        "delete_reason",
                                        "File deletion unavailable for this source",
                                    )
                            )
                        else if (MediaKinds.supported(name))
                            entries.put(
                                JSONObject()
                                    .put("id", childPath)
                                    .put("title", name)
                                    .put("kind", "video")
                                    .put("container", false)
                                    .put("size", child.length())
                                    .put("uri", "smb://$id/$childPath")
                                    .put("modified", child.lastModified().takeIf { it > 0 } ?: -1)
                                    .put(
                                        "can_delete",
                                        child.attributes and
                                            org.codelibs.jcifs.smb.SmbConstants.ATTR_READONLY ==
                                            0 &&
                                            runCatching {
                                                MediaDeletePolicy.smbPath(childPath)
                                            }
                                                .isSuccess,
                                    )
                                    .put("delete_reason", "File is read-only")
                            )
                    }
                } finally {
                    children.forEach { runCatching { it.close() } }
                }
            }
            entries
        }
    }

    fun renameFile(request: JSONObject, prepare: Boolean): JSONObject {
        val rest = request.getString("uri").removePrefix("smb://")
        val id = rest.substringBefore('/')
        val server = server(id)
        val path = MediaDeletePolicy.smbPath(rest.substringAfter('/'))
        val parent = path.substringBeforeLast('/')
        val context = cifs(server)
        val names =
            SmbFile("smb://${server.host}/$parent/", context).use {
                it.list().map { name -> name.trimEnd('/') }
            }
        val bundle =
            RenameBundle(path.substringAfterLast('/'), request.getString("new_name"), names)
        val expected = HashMap<String, Pair<Long, Long>>()
        val fingerprint = bundle.fingerprint { name ->
            MediaDeletePolicy.smbPath("$parent/$name", true)
            SmbFile("smb://${server.host}/$parent/$name", context).use { child ->
                check(child.isFile && child.attributes and 0x401 == 0) { "File is read-only" }
                (child.length() to child.lastModified()).also { expected[name] = it }
            }
        }
        SmbFile(
                "smb://${server.host}/$path",
                context,
            )
            .use {
                MediaDeletePolicy.unchanged(
                    it.length(),
                    it.lastModified(),
                    request.getLong("size"),
                    request.getLong("modified"),
                )
            }
        if (prepare)
            return JSONObject()
                .put("preview", true)
                .put("plan", fingerprint)
                .put("moves", bundle.preview())
        check(fingerprint == request.optString("plan")) {
            "Folder changed; check its contents again"
        }
        return bundle
            .execute(
                inspect = { move ->
                    fun state(name: String): Pair<Boolean, Boolean> =
                        SmbFile("smb://${server.host}/$parent/$name", context).use { child ->
                            val exists = child.exists()
                            exists to
                                (exists &&
                                    child.isFile &&
                                    (child.length() to child.lastModified()) ==
                                        expected.getValue(move.from))
                        }

                    val old = state(move.from)
                    val new = state(move.to)
                    if (old.second && !new.first) 0 else if (new.second && !old.first) 1 else -1
                }
            ) { from, to ->
                SmbFile("smb://${server.host}/$parent/$from", context).use { source ->
                    SmbFile(
                            "smb://${server.host}/$parent/$to",
                            context,
                        )
                        .use { destination -> source.renameTo(destination) }
                }
            }
            .put("new_uri", "smb://$id/$parent/${bundle.moves[0].to}")
            .put("new_title", bundle.moves[0].to)
    }

    fun deleteFile(request: JSONObject, inspect: Boolean, prepare: Boolean = false): JSONObject {
        val uri = request.getString("uri")
        require(uri.startsWith("smb://"))
        val rest = uri.removePrefix("smb://")
        val server = server(rest.substringBefore('/'))
        val folder = request.optBoolean("folder")
        val path = MediaDeletePolicy.smbPath(rest.substringAfter('/'), folder)
        SmbFile("smb://${server.host}/$path", cifs(server)).use { file ->
            if (inspect) return JSONObject().put("exists", file.exists())
            if (folder) {
                val entries = ArrayList<DeleteTree.Entry>()
                fun visit(current: SmbFile, relative: String, depth: Int) {
                    check(depth <= 64 && entries.size < DeleteTree.LIMIT) {
                        "Folder too large to delete"
                    }
                    check(current.attributes and 0x401 == 0) { "Folder contains unsupported links" }
                    val directory = current.isDirectory
                    if (relative.isNotEmpty()) MediaDeletePolicy.smbPath("$path/$relative", true)
                    entries.add(
                        DeleteTree.Entry(
                            relative,
                            directory,
                            if (directory) 0 else current.length(),
                            current.lastModified(),
                        )
                    )
                    if (directory) {
                        val children = current.listFiles()
                        try {
                            children.forEach { child ->
                                val name = child.name.trimEnd('/')
                                require(
                                    name.isNotEmpty() &&
                                        name !in
                                            setOf(
                                                ".",
                                                "..",
                                            ) &&
                                        !name.contains('/')
                                )
                                visit(
                                    child,
                                    if (relative.isEmpty()) name else "$relative/$name",
                                    depth + 1,
                                )
                            }
                        } finally {
                            children.forEach { it.close() }
                        }
                    }
                }
                check(file.isDirectory) { "Folder changed; check its contents again" }
                visit(file, "", 0)
                val plan = DeleteTree(entries)
                if (prepare) return plan.summary()
                plan.verify(request)
                var removed = 0
                for (entry in
                    entries.sortedByDescending {
                        it.path.count { c -> c == '/' } * 2 + if (it.path.isEmpty()) -1 else 0
                    }) {
                    val childPath = path + if (entry.path.isEmpty()) "" else "/${entry.path}"
                    try {
                        SmbFile("smb://${server.host}/$childPath", cifs(server)).use { child ->
                            check(child.attributes and 0x401 == 0)
                            org.codelibs.jcifs.smb.impl.SingleMediaDelete.delete(
                                child,
                                entry.folder,
                            )
                        }
                    } catch (_: Exception) {
                        return JSONObject()
                            .put("state", "uncertain")
                            .put("partial", removed > 0)
                            .put(
                                "error",
                                if (removed > 0) "Some contents were deleted; check the folder"
                                else "Delete result needs checking",
                            )
                    }
                    removed++
                }
                return JSONObject().put("deleted", true)
            }
            check(
                file.isFile &&
                    file.attributes and org.codelibs.jcifs.smb.SmbConstants.ATTR_READONLY == 0
            ) {
                "File is read-only"
            }
            MediaDeletePolicy.unchanged(
                file.length(),
                file.lastModified(),
                request.getLong("size"),
                request.getLong("modified"),
            )
            org.codelibs.jcifs.smb.impl.SingleMediaDelete.delete(file)
        }
        // A fresh locator bypasses JCIFS's positive existence cache.
        SmbFile(
                "smb://${server.host}/$path",
                cifs(server),
            )
            .use { check(!it.exists()) { "Delete result needs checking" } }
        return JSONObject().put("deleted", true)
    }

    /**
     * Sibling "<stem>*.m4a" tracks of an smb:// video, each as a loopback stream (see
     * [SidecarAudio]).
     */
    fun sidecarAudio(uri: String): List<SidecarAudio.Track> {
        val rest = uri.removePrefix("smb://")
        val server = server(rest.substringBefore('/'))
        val path = rest.substringAfter('/')
        val folder = path.substringBeforeLast('/', "")
        if (folder.isEmpty() && !server.host.contains('/')) return emptyList()
        val video = path.substringAfterLast('/')
        val names =
            connection(server).read { current ->
                SmbFile(
                        "smb://${server.host}/" + if (folder.isEmpty()) "" else "$folder/",
                        current,
                    )
                    .use { directory ->
                        directory.list().map { it.trimEnd('/') }
                    }
            }
        return SidecarAudio.select(video, names).map {
            SidecarAudio.Track(
                stream(
                    "smb://${rest.substringBefore('/')}/" +
                        listOf(
                                folder,
                                it,
                            )
                            .filter(String::isNotEmpty)
                            .joinToString("/")
                ),
                SidecarAudio.title(video, it),
            )
        }
    }

    fun subtitleCandidates(uri: String): org.json.JSONArray {
        val rest = uri.removePrefix("smb://")
        val id = rest.substringBefore('/')
        val server = server(id)
        val path = rest.substringAfter('/')
        val folder = path.substringBeforeLast('/', "")
        if (folder.isEmpty() && !server.host.contains('/')) return org.json.JSONArray()
        val names =
            connection(server).read { current ->
                SmbFile(
                        "smb://${server.host}/" + if (folder.isEmpty()) "" else "$folder/",
                        current,
                    )
                    .use { it.list().toList() }
            }
        return org.json.JSONArray(
            SidecarSubtitles.candidates(names).map { name ->
                org.json
                    .JSONObject()
                    .put("title", name)
                    .put(
                        "subtitle_uri",
                        "smb://$id/" +
                            listOf(folder, name).filter(String::isNotEmpty).joinToString("/"),
                    )
            }
        )
    }

    fun sidecarSubtitles(uri: String): List<SidecarSubtitles.Track> {
        val rest = uri.removePrefix("smb://")
        val id = rest.substringBefore('/')
        val server = server(id)
        val path = rest.substringAfter('/')
        val folder = path.substringBeforeLast('/', "")
        if (folder.isEmpty() && !server.host.contains('/')) return emptyList()
        val directory = "smb://${server.host}/" + if (folder.isEmpty()) "" else "$folder/"
        return smbSubtitleTracks(path.substringAfterLast('/'), directory, connection(server)) {
            source,
            name ->
            streams().publish(source, name)
        }
    }

    /** smb://<server id>/<share>/<path> -> loopback HTTP URL with Range support. */
    fun stream(uri: String): String {
        val rest = uri.removePrefix("smb://")
        val server = server(rest.substringBefore('/'))
        val path = rest.substringAfter('/')
        val url = "smb://${server.host}/$path"
        val connection = connection(server)
        return streams().publish(smbStreamSource(url, connection), path.substringAfterLast('/'))
    }

    /**
     * SMB hosts seen within [timeoutMs]: mDNS _smb._tcp (NAS, macOS, Samba) plus WS-Discovery,
     * which Windows uses instead of mDNS for its file shares. [{name, host}]
     */
    fun discover(timeoutMs: Long = 2500): JSONArray {
        val windows = java.util.concurrent.FutureTask { wsDiscovery(timeoutMs.toInt()) }
        val scan =
            java.util.concurrent.FutureTask {
                SmbLanScan.hosts(DlnaClient.lanInterfaces(), timeoutMs.toInt())
            }
        Thread(windows, "ImmivioSmbWsd").apply { isDaemon = true }.start()
        Thread(scan, "ImmivioSmbScan").apply { isDaemon = true }.start()
        val found = mdns(timeoutMs)
        val hosts = runCatching { scan.get(1000, TimeUnit.MILLISECONDS) }.getOrDefault(emptyList())
        scan.cancel(true)
        val names = SmbLanScan.names(hosts, 600)
        val seen =
            (0 until found.length()).map { found.getJSONObject(it).getString("host") }.toHashSet()
        val wsd = runCatching { windows.get(500, TimeUnit.MILLISECONDS) }.getOrDefault(emptyList())
        windows.cancel(true)
        for ((host, name) in wsd + hosts.map { it to (names[it] ?: it) }) if (seen.add(host))
            found.put(JSONObject().put("name", name).put("host", host))
        return found
    }

    /**
     * WS-Discovery Probe (UDP 3702): Windows computers answer with their address; the share list
     * itself is read over SMB once the user connects. Pairs of (host, display name).
     */
    private fun wsDiscovery(timeoutMs: Int): List<Pair<String, String>> {
        val result = LinkedHashMap<String, String>()
        val probe =
            ("""<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" """ +
                    """xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" """ +
                    """xmlns:wsdp="http://schemas.xmlsoap.org/ws/2006/02/devprof" xmlns:pub="http://schemas.microsoft.com/windows/pub/2005/07">""" +
                    """<soap:Header><wsa:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</wsa:To>""" +
                    """<wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</wsa:Action>""" +
                    """<wsa:MessageID>urn:uuid:${UUID.randomUUID()}</wsa:MessageID></soap:Header>""" +
                    """<soap:Body><wsd:Probe><wsd:Types>wsdp:Device pub:Computer</wsd:Types></wsd:Probe></soap:Body></soap:Envelope>""")
                .toByteArray()
        runCatching {
            java.net.MulticastSocket().use { socket ->
                socket.soTimeout = 300
                val group = java.net.InetAddress.getByName("239.255.255.250")
                for (lan in DlnaClient.lanInterfaces().ifEmpty { listOf(null) }) {
                    if (lan != null) runCatching { socket.networkInterface = lan }
                    repeat(2) {
                        runCatching {
                            socket.send(
                                java.net.DatagramPacket(
                                    probe,
                                    probe.size,
                                    group,
                                    3702,
                                )
                            )
                        }
                    }
                }
                val deadline = System.currentTimeMillis() + timeoutMs
                val buffer = ByteArray(16384)
                while (System.currentTimeMillis() < deadline) {
                    val packet = java.net.DatagramPacket(buffer, buffer.size)
                    try {
                        socket.receive(packet)
                    } catch (_: java.net.SocketTimeoutException) {
                        continue
                    }
                    val text = String(packet.data, 0, packet.length)
                    // Only computers (pub:Computer) host Windows file shares; printers etc. also
                    // answer.
                    if (!text.contains("Computer")) continue
                    val host = packet.address.hostAddress ?: continue
                    val name =
                        Regex("pub:Computer>([^<]+)<")
                            .find(text)
                            ?.groupValues
                            ?.get(1)
                            ?.substringBefore('/')
                            ?.trim()
                    result.putIfAbsent(host, name?.takeIf { it.isNotEmpty() } ?: host)
                }
            }
        }
        return result.map { it.key to it.value }
    }

    /** mDNS _smb._tcp hosts seen within [timeoutMs]: [{name, host}]. */
    private fun mdns(timeoutMs: Long): JSONArray {
        val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
        val found = JSONArray()
        val seen = HashSet<String>()
        val pending = mutableListOf<NsdServiceInfo>()
        val listener =
            object : NsdManager.DiscoveryListener {
                override fun onServiceFound(info: NsdServiceInfo) {
                    synchronized(pending) { pending.add(info) }
                }

                override fun onServiceLost(info: NsdServiceInfo) {}

                override fun onDiscoveryStarted(type: String) {}

                override fun onDiscoveryStopped(type: String) {}

                override fun onStartDiscoveryFailed(type: String, code: Int) {}

                override fun onStopDiscoveryFailed(type: String, code: Int) {}
            }
        nsd.discoverServices("_smb._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        Thread.sleep(timeoutMs)
        try {
            nsd.stopServiceDiscovery(listener)
        } catch (_: Throwable) {}
        for (info in synchronized(pending) { pending.toList() }) {
            val latch = CountDownLatch(1)
            @Suppress("DEPRECATION")
            nsd.resolveService(
                info,
                object : NsdManager.ResolveListener {
                    override fun onResolveFailed(service: NsdServiceInfo, code: Int) {
                        latch.countDown()
                    }

                    override fun onServiceResolved(service: NsdServiceInfo) {
                        @Suppress("DEPRECATION") val host = service.host?.hostAddress
                        if (host != null && seen.add(host))
                            synchronized(found) {
                                found.put(
                                    JSONObject()
                                        .put(
                                            "name",
                                            service.serviceName,
                                        )
                                        .put("host", host)
                                )
                            }
                        latch.countDown()
                    }
                },
            )
            latch.await(2, TimeUnit.SECONDS)
        }
        return found
    }

    private fun key(): SecretKey {
        val keystore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keystore.getEntry(KEY, null) as? KeyStore.SecretKeyEntry)?.let {
            return it.secretKey
        }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply {
                init(
                    KeyGenParameterSpec.Builder(
                            KEY,
                            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                        )
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .build()
                )
            }
            .generateKey()
    }

    private fun seal(text: String): String {
        val cipher =
            Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        return Base64.encodeToString(cipher.iv + cipher.doFinal(text.toByteArray()), Base64.NO_WRAP)
    }

    private fun unseal(sealed: String): String =
        try {
            val bytes = Base64.decode(sealed, Base64.NO_WRAP)
            val cipher =
                Cipher.getInstance("AES/GCM/NoPadding").apply {
                    init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, 12))
                }
            String(cipher.doFinal(bytes, 12, bytes.size - 12))
        } catch (_: Throwable) {
            ""
        } // Key lost (e.g. backup restore): the user re-enters the password.

    companion object {
        private const val KEY = "quest_player_smb"
    }
}

internal fun smbSubtitleTracks(
    video: String,
    directory: String,
    connection: SmbConnection<CIFSContext>,
    publish: (StreamSource, String) -> String,
): List<SidecarSubtitles.Track> {
    fun folder(path: String) = directory + if (path.isEmpty()) "" else "$path/"
    val listed = mutableMapOf<String, List<String>>()
    return SidecarSubtitles.forDirectoryVideo(
        video,
        list = { path ->
            connection
                .read { current ->
                    SmbFile(folder(path), current).use { it.list().toList() }
                }
                .also { listed[path] = it }
        },
        isDirectory = { parent, name -> listed[parent].orEmpty().contains("$name/") },
        open = { path, name ->
            val source = smbStreamSource(folder(path) + name, connection)
            if (source.size <= 0) null else SidecarSubtitles.Track(publish(source, name), name)
        },
    )
}

private fun smbStreamSource(url: String, connection: SmbConnection<CIFSContext>): StreamSource {
    val size = connection.read { current -> SmbFile(url, current).use { it.length() } }
    return object : StreamSource {
        override val size = size

        override fun open(): StreamSource.Reader =
            SmbRecoveringReader(connection) { current ->
                val file = SmbFile(url, current)
                val reader =
                    try {
                        SmbRandomAccessFile(file, "r")
                    } catch (error: Exception) {
                        runCatching { file.close() }
                        throw error
                    }
                object : StreamSource.Reader {
                    override fun read(offset: Long, buffer: ByteArray, length: Int): Int {
                        reader.seek(offset)
                        return reader.read(buffer, 0, length)
                    }

                    override fun close() {
                        try {
                            reader.close()
                        } finally {
                            file.close()
                        }
                    }
                }
            }
    }
}
