package io.github.wenshiqi0.kite.data

import io.github.wenshiqi0.kite.core.AttachmentInfo
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MessageAttachmentCacheTest {
    @get:Rule val temp = TemporaryFolder()
    private val video = AttachmentInfo("a".repeat(32), "clip.mp4", "video/mp4", 0uL, false)

    @Test fun repeatedCoversNeverPopulateTheOriginalCache() = runBlocking {
        val cache = MessageAttachmentCache(temp.newFolder(), temp.newFolder())
        val cover = cache.cover("chat", video) { byteArrayOf(1) }
        assertFalse(cover.original)
        assertEquals(cover, cache.cover("chat", video) { error("duplicate thumbnail download") })
        val original = cache.original("chat", video.id, video.size, false) { byteArrayOf(2) }
        assertNotEquals(cover.file, original)
        assertArrayEquals(byteArrayOf(1), cover.file.readBytes())
        assertArrayEquals(byteArrayOf(2), original.readBytes())
        assertEquals(original, cache.original("chat", video.id, video.size, false) { error("duplicate full download") })
        val other = cache.cover("other", video) { byteArrayOf(3) }
        assertArrayEquals(byteArrayOf(3), other.file.readBytes())
        cover.file.writeBytes(byteArrayOf(4))
        assertEquals(AttachmentCover(original, true), cache.cover("chat", video) { error("offline") })
    }

    @Test fun openingAnAttachmentDoesNotWaitForThumbnails() = runBlocking {
        val cache = MessageAttachmentCache(temp.newFolder(), temp.newFolder())
        val started = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        val cover = async {
            cache.cover("chat", video) { started.complete(Unit); finish.await(); byteArrayOf(1) }
        }
        try {
            withTimeout(5000) {
                started.await()
                val original = cache.original("chat", video.id, video.size, false) { byteArrayOf(2) }
                assertArrayEquals(byteArrayOf(2), original.readBytes())
            }
        } finally { finish.complete(Unit) }
        assertArrayEquals(byteArrayOf(1), cover.await().file.readBytes())
    }
}
