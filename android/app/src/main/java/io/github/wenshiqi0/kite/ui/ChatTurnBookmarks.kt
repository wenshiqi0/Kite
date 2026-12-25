package io.github.wenshiqi0.kite.ui

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

const val DEFAULT_BOOKMARK_PREFS_NAME = "kite_chat_bookmarks"
const val DEFAULT_MAX_BOOKMARK_CONVERSATIONS = 64
const val DEFAULT_MAX_BOOKMARKS_PER_CONVERSATION = 64

/** Device-local, offline bookmark storage keyed by opaque `conversationContext` and stable row keys. */
interface BookmarkStore {
    suspend fun read(context: String): Set<String>
    suspend fun toggle(context: String, key: String): Set<String>
}

/**
 * Pure-Kotlin bounded LRU/ordered bookmark ledger storing only opaque conversation context IDs
 * and stable row keys (never prose or search queries).
 */
internal class BoundedBookmarkLedger(
    maxConversations: Int = DEFAULT_MAX_BOOKMARK_CONVERSATIONS,
    maxBookmarksPerConversation: Int = DEFAULT_MAX_BOOKMARKS_PER_CONVERSATION,
) {
    private val maxConversations = maxConversations.coerceAtLeast(1)
    private val maxBookmarksPerConversation = maxBookmarksPerConversation.coerceAtLeast(1)
    private val entries = LinkedHashMap<String, ArrayList<String>>()

    fun read(context: String): Set<String> {
        if (context.isEmpty()) return emptySet()
        val list = entries[context] ?: return emptySet()
        return LinkedHashSet(list)
    }

    fun toggle(context: String, key: String): Set<String> {
        if (context.isEmpty()) return emptySet()
        if (key.isEmpty()) return read(context)
        val existing = entries.remove(context) ?: ArrayList()
        val index = existing.indexOf(key)
        if (index >= 0) {
            existing.removeAt(index)
        } else {
            existing.add(key)
            trimKeys(existing)
        }
        if (existing.isNotEmpty()) {
            entries[context] = existing
            trimConversations()
        }
        return LinkedHashSet(existing)
    }

    fun isEmpty(): Boolean = entries.isEmpty()

    fun snapshotOrdered(): List<Pair<String, List<String>>> =
        entries.entries.map { (ctx, keys) -> ctx to keys.toList() }

    fun restore(ordered: List<Pair<String, List<String>>>) {
        entries.clear()
        for ((ctx, rawKeys) in ordered) {
            if (ctx.isEmpty()) continue
            val deduped = ArrayList<String>()
            val seen = HashSet<String>()
            for (k in rawKeys) {
                if (k.isNotEmpty() && seen.add(k)) {
                    deduped.add(k)
                }
            }
            trimKeys(deduped)
            if (deduped.isNotEmpty()) {
                entries.remove(ctx)
                entries[ctx] = deduped
            }
        }
        trimConversations()
    }

    private fun trimKeys(keys: MutableList<String>) {
        val excess = keys.size - maxBookmarksPerConversation
        if (excess > 0) {
            keys.subList(0, excess).clear()
        }
    }

    private fun trimConversations() {
        val iterator = entries.entries.iterator()
        while (entries.size > maxConversations && iterator.hasNext()) {
            iterator.next()
            iterator.remove()
        }
    }
}

/**
 * Pure-Kotlin length-prefixed serializer for bounded bookmark records.
 * Handles arbitrary characters (including `\u001F`, newlines, Unicode, and colons) safely and
 * rejects malformed/truncated payloads without throwing.
 */
internal object BookmarkCodec {
    private const val HEADER = "v1\n"

    fun encode(records: List<Pair<String, List<String>>>): String? {
        if (records.isEmpty()) return null
        val out = StringBuilder()
        out.append(HEADER)
        out.append(records.size).append('\n')
        for ((context, keys) in records) {
            out.append(context.length).append(':').append(context).append('\n')
            out.append(keys.size).append('\n')
            for (key in keys) {
                out.append(key.length).append(':').append(key).append('\n')
            }
        }
        return out.toString()
    }

    fun decode(encoded: String?): List<Pair<String, List<String>>> {
        if (encoded.isNullOrEmpty() || !encoded.startsWith(HEADER)) return emptyList()
        var pos = HEADER.length

        fun readIntLine(): Int? {
            val nl = encoded.indexOf('\n', pos)
            if (nl < 0) return null
            val value = encoded.substring(pos, nl).toIntOrNull() ?: return null
            if (value < 0) return null
            pos = nl + 1
            return value
        }

        fun readLengthPrefixedLine(): String? {
            val colon = encoded.indexOf(':', pos)
            if (colon < 0) return null
            val length = encoded.substring(pos, colon).toIntOrNull() ?: return null
            if (length < 0) return null
            val start = colon + 1
            if (length > encoded.length - start - 1) return null
            val end = start + length
            if (encoded[end] != '\n') return null
            pos = end + 1
            return encoded.substring(start, end)
        }

        val convCount = readIntLine() ?: return emptyList()
        if (convCount > 4096) return emptyList()
        val result = ArrayList<Pair<String, List<String>>>(minOf(convCount, 64))
        repeat(convCount) {
            val context = readLengthPrefixedLine() ?: return emptyList()
            val keyCount = readIntLine() ?: return emptyList()
            if (keyCount > 4096) return emptyList()
            val keys = ArrayList<String>(minOf(keyCount, 64))
            repeat(keyCount) {
                val key = readLengthPrefixedLine() ?: return emptyList()
                keys.add(key)
            }
            result.add(context to keys)
        }
        if (pos != encoded.length) return emptyList()
        return result
    }
}

/** Pure-Kotlin in-memory bookmark store for JVM unit tests and deterministic simulations. */
class InMemoryBookmarkStore(
    maxConversations: Int = DEFAULT_MAX_BOOKMARK_CONVERSATIONS,
    maxBookmarksPerConversation: Int = DEFAULT_MAX_BOOKMARKS_PER_CONVERSATION,
) : BookmarkStore {
    private val mutex = Mutex()
    private val ledger = BoundedBookmarkLedger(maxConversations, maxBookmarksPerConversation)

    override suspend fun read(context: String): Set<String> = mutex.withLock {
        ledger.read(context)
    }

    override suspend fun toggle(context: String, key: String): Set<String> = mutex.withLock {
        ledger.toggle(context, key)
    }

    internal suspend fun exportEncoded(): String? = mutex.withLock {
        BookmarkCodec.encode(ledger.snapshotOrdered())
    }

    internal suspend fun importEncoded(encoded: String?) = mutex.withLock {
        ledger.restore(BookmarkCodec.decode(encoded))
    }
}

/**
 * Android device-local persistent bookmark store backed by an isolated private SharedPreferences file.
 * Never writes to M1 migration sources (e.g. `hosts`), never persists message text or queries,
 * and commits asynchronously via `apply()`.
 */
class SharedPrefsBookmarkStore(
    context: Context,
    private val prefsName: String = DEFAULT_BOOKMARK_PREFS_NAME,
    maxConversations: Int = DEFAULT_MAX_BOOKMARK_CONVERSATIONS,
    maxBookmarksPerConversation: Int = DEFAULT_MAX_BOOKMARKS_PER_CONVERSATION,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : BookmarkStore {
    companion object {
        private const val STORAGE_KEY = "turn_bookmarks_v1"
    }

    private val appContext = context.applicationContext ?: context
    private val mutex = Mutex()
    private val ledger = BoundedBookmarkLedger(maxConversations, maxBookmarksPerConversation)
    private var preferences: SharedPreferences? = null
    private var loaded = false

    override suspend fun read(context: String): Set<String> {
        if (context.isEmpty()) return emptySet()
        return mutex.withLock {
            withContext(ioDispatcher) {
                ensureLoadedLocked()
                ledger.read(context)
            }
        }
    }

    override suspend fun toggle(context: String, key: String): Set<String> {
        if (context.isEmpty()) return emptySet()
        return mutex.withLock {
            withContext(ioDispatcher) {
                ensureLoadedLocked()
                val updated = ledger.toggle(context, key)
                persistLocked()
                updated
            }
        }
    }

    private fun ensureLoadedLocked() {
        if (loaded) return
        val prefs = preferences ?: appContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE).also {
            preferences = it
        }
        val raw = prefs.getString(STORAGE_KEY, null)
        ledger.restore(BookmarkCodec.decode(raw))
        loaded = true
    }

    private fun persistLocked() {
        val prefs = preferences ?: return
        val encoded = BookmarkCodec.encode(ledger.snapshotOrdered())
        prefs.edit {
            if (encoded == null) remove(STORAGE_KEY) else putString(STORAGE_KEY, encoded)
        }
    }
}
