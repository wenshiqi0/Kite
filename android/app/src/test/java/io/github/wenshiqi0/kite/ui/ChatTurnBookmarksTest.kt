package io.github.wenshiqi0.kite.ui

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatTurnBookmarksTest {

    @Test
    fun isolatesSameSessionNameAndUserItemIdAcrossHosts() = runBlocking {
        val store = InMemoryBookmarkStore()
        // Opaque conversation contexts for two hosts sharing the same session name and turn ID.
        val hostAContext = "host-alpha\u001fshared-session"
        val hostBContext = "host-beta\u001fshared-session"
        val turnKey = "message:u-1"

        assertEquals(emptySet<String>(), store.read(""))
        assertEquals(emptySet<String>(), store.toggle("", turnKey))
        assertEquals(emptySet<String>(), store.toggle(hostAContext, ""))

        assertEquals(setOf(turnKey), store.toggle(hostAContext, turnKey))
        assertEquals(setOf(turnKey), store.read(hostAContext))
        assertEquals(emptySet<String>(), store.read(hostBContext))

        assertEquals(setOf(turnKey, "message:u-2"), store.toggle(hostBContext, turnKey).let {
            store.toggle(hostBContext, "message:u-2")
        })
        assertEquals(setOf(turnKey), store.read(hostAContext))
        assertEquals(setOf(turnKey, "message:u-2"), store.read(hostBContext))

        // Removing on host A never affects host B.
        assertEquals(emptySet<String>(), store.toggle(hostAContext, turnKey))
        assertEquals(emptySet<String>(), store.read(hostAContext))
        assertEquals(setOf(turnKey, "message:u-2"), store.read(hostBContext))
    }

    @Test
    fun enforcesPerConversationAndLruConversationCapacityBounds() = runBlocking {
        val store = InMemoryBookmarkStore(
            maxConversations = 2,
            maxBookmarksPerConversation = 3,
        )
        val convA = "host-1/conv-a"
        val convB = "host-1/conv-b"
        val convC = "host-2/conv-c"

        // Per-conversation eviction drops oldest bookmark first while preserving insertion order.
        store.toggle(convA, "message:u1")
        store.toggle(convA, "message:u2")
        store.toggle(convA, "message:u3")
        val afterFourth = store.toggle(convA, "message:u4")
        assertEquals(listOf("message:u2", "message:u3", "message:u4"), afterFourth.toList())

        // Add convB, then touch convA so convB becomes LRU.
        store.toggle(convB, "message:b1")
        store.toggle(convA, "message:u2") // removes u2, refreshes convA to MRU
        assertEquals(listOf("message:u3", "message:u4"), store.read(convA).toList())

        // Adding convC evicts LRU convB while keeping convA and convC.
        store.toggle(convC, "message:c1")
        assertEquals(emptySet<String>(), store.read(convB))
        assertEquals(setOf("message:u3", "message:u4"), store.read(convA))
        assertEquals(setOf("message:c1"), store.read(convC))
    }

    @Test
    fun defaultBoundsCapAt64ConversationsAnd64BookmarksEach() = runBlocking {
        val store = InMemoryBookmarkStore()
        for (i in 1..70) {
            store.toggle("ctx-0", "message:u$i")
        }
        val firstConv = store.read("ctx-0")
        assertEquals(DEFAULT_MAX_BOOKMARKS_PER_CONVERSATION, firstConv.size)
        assertFalse("message:u1" in firstConv)
        assertFalse("message:u6" in firstConv)
        assertTrue("message:u7" in firstConv)
        assertTrue("message:u70" in firstConv)

        for (c in 1..70) {
            store.toggle("ctx-$c", "message:u1")
        }
        assertEquals(emptySet<String>(), store.read("ctx-0"))
        assertEquals(emptySet<String>(), store.read("ctx-6"))
        assertEquals(setOf("message:u1"), store.read("ctx-7"))
        assertEquals(setOf("message:u1"), store.read("ctx-70"))
    }

    @Test
    fun codecRoundTripsSpecialCharactersSimulatesRestartAndHandlesCorruption() = runBlocking {
        val store = InMemoryBookmarkStore(maxConversations = 4, maxBookmarksPerConversation = 4)
        val specialContext = "host:1\u001f对话/line1\nline2 😀"
        val specialKey = "message:id:with\ncolon:🚀"

        store.toggle(specialContext, specialKey)
        store.toggle(specialContext, "message:u2")
        val encoded = store.exportEncoded()
        assertTrue(encoded != null && encoded.contains(specialKey))

        // Simulate app restart into a fresh store instance.
        val reloaded = InMemoryBookmarkStore(maxConversations = 4, maxBookmarksPerConversation = 4)
        reloaded.importEncoded(encoded)
        assertEquals(listOf(specialKey, "message:u2"), reloaded.read(specialContext).toList())

        // Removing all bookmarks clears persisted representation to null.
        reloaded.toggle(specialContext, specialKey)
        reloaded.toggle(specialContext, "message:u2")
        assertNull(reloaded.exportEncoded())

        // Corrupt/truncated payloads never throw and safely decode to empty.
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode(null))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode(""))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("v2\n1\n"))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("v1\n1\n99:short\n"))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("v1\nabc\n"))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("v1\n1\n3:abc\n-1\n"))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("v1\n1\n2147483647:abc\n"))
        assertEquals(emptyList<Pair<String, List<String>>>(), BookmarkCodec.decode("${encoded}trailing"))
    }

    @Test
    fun concurrentTogglesRemainSerializedAndConsistent() = runBlocking {
        val store = InMemoryBookmarkStore()
        val ctx = "host-1/concurrent"
        val jobs = (1..20).map { i ->
            async {
                store.toggle(ctx, "message:u$i")
            }
        }
        jobs.awaitAll()
        assertEquals(20, store.read(ctx).size)
    }
}
