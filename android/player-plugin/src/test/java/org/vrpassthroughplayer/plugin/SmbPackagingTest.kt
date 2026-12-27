package org.vrpassthroughplayer.plugin

import org.codelibs.jcifs.smb.config.PropertyConfiguration
import org.codelibs.jcifs.smb.context.BaseContext
import org.codelibs.jcifs.smb.impl.NtlmPasswordAuthenticator
import org.codelibs.jcifs.smb.impl.SmbFile
import org.junit.Assert.*
import org.junit.Test

class SmbPackagingTest {
    @Test
    fun deprecatedHttpTlsAdaptersAreUnavailable() {
        for (prefix in listOf("org.codelibs.jcifs.smb", "org.codelibs.jcifs.smb1")) {
            for (adapter in listOf("http.NtlmHttpURLConnection", "http.Handler", "https.Handler")) {
                assertThrows(ClassNotFoundException::class.java) {
                    Class.forName("$prefix.$adapter")
                }
            }
        }
    }

    @Test
    fun smbContextAndUrlHandlerStillWorkWithTheFilteredJar() {
        val base = BaseContext(PropertyConfiguration(SmbClientPolicy.properties(false)))
        val context = base.withCredentials(NtlmPasswordAuthenticator("", "fixture", "fixture-only"))
        try {
            val literal = "Film #2?100%2F.mp4"
            SmbClientPolicy.file("smb://127.0.0.1/fixture/$literal", context).use {
                assertEquals(literal, it.name)
                assertEquals("/fixture/$literal", it.url.path)
                assertNull(it.url.query)
                assertNull(it.url.ref)
            }
            SmbFile("smb://127.0.0.1/fixture/sample.mp4", context).use { file ->
                assertEquals("sample.mp4", file.name)
                assertEquals("fixture", file.share)
                assertEquals("smb://127.0.0.1/fixture/sample.mp4", file.url.toString())
            }
        } finally {
            context.close()
            base.close()
        }
    }
}
