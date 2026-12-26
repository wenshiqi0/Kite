package io.github.wenshiqi0.kite.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** Token binding an explicit "load older and continue finding" request to its base version and query. */
data class FindPage(
    val base: TimelineVersion,
    val query: String,
    val includeTools: Boolean,
    val requestId: Long,
)

/**
 * Coordinates in-conversation find, turn indexing, and local bookmarks for a chat workspace.
 *
 * Invariants:
 * - Passive refreshes (`refresh`) never invoke `onJump`, even when matches appear from 0 or the
 *   previous selection disappears, and always preserve the commit-time selected row key.
 * - Explicit continue (`beginContinue` / `finishContinue`) consumes each `requestId` at most once
 *   and only jumps when a matched hit's matched `itemIds` intersect `snapshot.change.prepended`
 *   mapped to `hit.rowKey`.
 * - All Compose state mutations and `onJump` callbacks run on `scope`'s dispatcher (main thread on Android);
 *   scanning executes off-thread on `dispatcher`.
 */
class ChatFindController(
    private val scope: CoroutineScope,
    private val store: BookmarkStore,
    private val onJump: (String) -> Unit,
    private val dispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val debounceMs: Long = DEFAULT_DEBOUNCE_MS,
    private val searchFn: suspend (List<ChatEntry>, String, Boolean) -> List<FindHit> = ::search,
) {
    companion object {
        const val DEFAULT_DEBOUNCE_MS: Long = 120L
    }

    private sealed interface SearchMode {
        data object UserInitiated : SearchMode
        data object Passive : SearchMode
        data class Continue(
            val prepended: Map<String, String>,
            val navigationGeneration: Long,
        ) : SearchMode
    }

    var conversationContext: String by mutableStateOf("")
        private set
    var findOpen: Boolean by mutableStateOf(false)
        private set
    var turnsOpen: Boolean by mutableStateOf(false)
        private set
    var query: String by mutableStateOf("")
        private set
    var includeTools: Boolean by mutableStateOf(false)
        private set
    var hits: List<FindHit> by mutableStateOf(emptyList())
        private set
    var selectedIndex: Int? by mutableStateOf(null)
        private set
    var isSearching: Boolean by mutableStateOf(false)
        private set
    var turns: List<TurnStop> by mutableStateOf(emptyList())
        private set
    var bookmarks: Set<String> by mutableStateOf(emptySet())
        private set
    var isContinuePending: Boolean by mutableStateOf(false)
        private set
    var focusRequestToken: Long by mutableLongStateOf(0L)
        private set

    private var queryStale: Boolean by mutableStateOf(false)

    val trimmedQuery: String get() = query.trim()
    val selectedHit: FindHit? get() = selectedIndex?.let { hits.getOrNull(it) }
    val canStep: Boolean get() = !queryStale && hits.isNotEmpty()
    val hasOpenOverlay: Boolean get() = findOpen || turnsOpen

    private var latestRows: List<ChatEntry> = emptyList()
    private var latestVersion: TimelineVersion? = null
    private var turnsVersion: TimelineVersion? = null

    private var activeSearchJob: Job? = null
    private var activeSearchMode: SearchMode? = null
    private var searchGeneration: Long = 0L
    private var inDebounce: Boolean = false
    private var queuedPassiveRows: List<ChatEntry>? = null

    private var pendingContinue: FindPage? = null
    private var pendingContinueNavGeneration: Long = 0L
    private var nextContinueRequestId: Long = 0L
    private var navigationGeneration: Long = 0L

    private val bookmarkMutex = Mutex()
    private var activeBookmarkJob: Job? = null
    private var contextGeneration: Long = 0L

    fun openFind() {
        findOpen = true
        turnsOpen = false
        focusRequestToken += 1L
    }

    fun closeFind() {
        cancelSearchTaskOnly()
        clearContinueIntent()
        findOpen = false
        query = ""
        hits = emptyList()
        selectedIndex = null
        queryStale = false
        queuedPassiveRows = null
    }

    fun openTurns() {
        turnsOpen = true
    }

    fun closeTurns() {
        turnsOpen = false
    }

    fun close() {
        closeFind()
        turnsOpen = false
    }

    fun resetForContext(context: String) {
        if (context == conversationContext && contextGeneration > 0L) {
            return
        }
        cancelSearchTaskOnly()
        clearContinueIntent()
        navigationGeneration += 1L
        activeBookmarkJob?.cancel()
        activeBookmarkJob = null
        contextGeneration += 1L

        conversationContext = context
        findOpen = false
        turnsOpen = false
        query = ""
        includeTools = false
        hits = emptyList()
        selectedIndex = null
        queryStale = false
        queuedPassiveRows = null
        turns = emptyList()
        bookmarks = emptySet()
        latestRows = emptyList()
        latestVersion = null
        turnsVersion = null

        if (context.isNotEmpty()) {
            loadBookmarksForCurrentContext()
        }
    }

    fun toggleBookmark(key: String) {
        val ctx = conversationContext
        if (ctx.isEmpty() || key.isEmpty()) return
        val gen = contextGeneration
        launchBookmarkOp {
            val updated = store.toggle(ctx, key)
            if (contextGeneration == gen && conversationContext == ctx) {
                bookmarks = updated
            }
        }
    }

    fun setQuery(text: String, includeTools: Boolean) {
        val previousTrimmed = trimmedQuery
        val previousIncludeTools = this.includeTools
        this.query = text
        this.includeTools = includeTools
        val nextTrimmed = text.trim()

        if (nextTrimmed == previousTrimmed && includeTools == previousIncludeTools) {
            if (nextTrimmed.isEmpty()) {
                clearContinueIntent()
                cancelSearchTaskOnly()
                hits = emptyList()
                selectedIndex = null
                queryStale = false
                queuedPassiveRows = null
            }
            return
        }

        clearContinueIntent()
        cancelSearchTaskOnly()
        queuedPassiveRows = null

        if (nextTrimmed.isEmpty()) {
            hits = emptyList()
            selectedIndex = null
            queryStale = false
            return
        }

        hits = emptyList()
        selectedIndex = null
        queryStale = true
        val delayMs = if (nextTrimmed != previousTrimmed) debounceMs.coerceAtLeast(0L) else 0L
        launchSearch(
            mode = SearchMode.UserInitiated,
            needle = nextTrimmed,
            tools = includeTools,
            rowsSnapshot = null,
            delayMs = delayMs,
        )
    }

    fun step(forward: Boolean) {
        if (queryStale || hits.isEmpty()) return
        val next = steppedHitIndex(selectedIndex, hits.size, forward) ?: return
        navigationGeneration += 1L
        if (pendingContinue != null) {
            isContinuePending = false
        }
        selectedIndex = next
        onJump(hits[next].rowKey)
    }

    /**
     * Records an explicit user-initiated navigation (such as jumping to a turn/bookmark,
     * scrolling manually, or jumping to latest) so any pending or in-flight continue-find
     * request yields automatic navigation authority while passive hit refreshes still commit.
     */
    fun noteManualNavigation() {
        navigationGeneration += 1L
        if (pendingContinue != null) {
            isContinuePending = false
        }
    }

    fun refresh(snapshot: TimelineSnapshot) {
        val nextContext = snapshot.change.to.context
        if (conversationContext.isEmpty() && nextContext.isNotEmpty()) {
            conversationContext = nextContext
            contextGeneration += 1L
            loadBookmarksForCurrentContext()
        } else if (conversationContext.isNotEmpty() && nextContext != conversationContext) {
            resetForContext(nextContext)
        }

        val snapshotChanged = turnsVersion == null ||
            snapshot.change.to != turnsVersion ||
            snapshot.change.reset
        if (snapshotChanged) {
            turns = updateTurns(turns, turnsVersion, snapshot)
            turnsVersion = snapshot.change.to
        }
        latestRows = snapshot.rows
        latestVersion = snapshot.change.to

        if (snapshot.change.reset) {
            clearContinueIntent()
            if (activeSearchMode is SearchMode.Continue) {
                cancelSearchTaskOnly()
                queuedPassiveRows = null
            }
        }

        val needle = trimmedQuery
        if (needle.isEmpty()) return

        if (activeSearchJob != null) {
            if (!inDebounce) {
                queuedPassiveRows = snapshot.rows
            }
            return
        }

        launchSearch(
            mode = SearchMode.Passive,
            needle = needle,
            tools = includeTools,
            rowsSnapshot = snapshot.rows,
            delayMs = 0L,
        )
    }

    fun beginContinue(base: TimelineVersion): FindPage? {
        val needle = trimmedQuery
        if (needle.isEmpty() || pendingContinue != null) return null
        if (conversationContext.isNotEmpty() && base.context != conversationContext) return null
        if (conversationContext.isEmpty() && base.context.isNotEmpty()) {
            conversationContext = base.context
            contextGeneration += 1L
            loadBookmarksForCurrentContext()
        }
        val page = FindPage(
            base = base,
            query = needle,
            includeTools = includeTools,
            requestId = ++nextContinueRequestId,
        )
        pendingContinue = page
        pendingContinueNavGeneration = navigationGeneration
        isContinuePending = true
        return page
    }

    fun finishContinue(page: FindPage, snapshot: TimelineSnapshot?) {
        val active = pendingContinue
        if (active == null || active.requestId != page.requestId) {
            return
        }
        val capturedNavGeneration = pendingContinueNavGeneration
        // Always consume single-shot intent immediately so failures or stale results never leak.
        clearContinueIntent()

        if (snapshot == null) return
        if (snapshot.change.to.context != page.base.context ||
            conversationContext != page.base.context
        ) {
            return
        }

        val unseenVersion = turnsVersion == null ||
            snapshot.change.to != turnsVersion ||
            snapshot.change.reset
        if (unseenVersion) {
            turns = updateTurns(turns, turnsVersion, snapshot)
            turnsVersion = snapshot.change.to
            latestRows = snapshot.rows
            latestVersion = snapshot.change.to
        }

        val validAttribution = !snapshot.change.reset &&
            snapshot.change.from == page.base &&
            trimmedQuery == page.query &&
            includeTools == page.includeTools
        val navAuthorized = capturedNavGeneration == navigationGeneration

        if (!validAttribution || snapshot.change.prepended.isEmpty() || !navAuthorized) {
            val needle = trimmedQuery
            if (needle.isNotEmpty() && (unseenVersion || queryStale)) {
                if (activeSearchJob != null) {
                    if (!inDebounce) {
                        queuedPassiveRows = snapshot.rows
                    }
                } else {
                    launchSearch(
                        mode = SearchMode.Passive,
                        needle = needle,
                        tools = includeTools,
                        rowsSnapshot = snapshot.rows,
                        delayMs = 0L,
                    )
                }
            }
            return
        }

        cancelSearchTaskOnly()
        queuedPassiveRows = if (latestVersion != null && latestVersion != snapshot.change.to) {
            latestRows
        } else {
            null
        }
        launchSearch(
            mode = SearchMode.Continue(
                prepended = snapshot.change.prepended.toMap(),
                navigationGeneration = capturedNavGeneration,
            ),
            needle = page.query,
            tools = page.includeTools,
            rowsSnapshot = snapshot.rows,
            delayMs = 0L,
        )
    }

    internal suspend fun awaitIdle() {
        while (true) {
            val search = activeSearchJob
            if (search != null) {
                search.join()
                continue
            }
            val bookmark = activeBookmarkJob
            if (bookmark != null) {
                bookmark.join()
                continue
            }
            break
        }
    }

    private fun clearContinueIntent() {
        pendingContinue = null
        pendingContinueNavGeneration = 0L
        isContinuePending = false
    }

    private fun cancelSearchTaskOnly() {
        searchGeneration += 1L
        activeSearchJob?.cancel()
        activeSearchJob = null
        activeSearchMode = null
        isSearching = false
        inDebounce = false
    }

    private fun loadBookmarksForCurrentContext() {
        val ctx = conversationContext
        if (ctx.isEmpty()) return
        val gen = contextGeneration
        launchBookmarkOp {
            val loaded = store.read(ctx)
            if (contextGeneration == gen && conversationContext == ctx) {
                bookmarks = loaded
            }
        }
    }

    private fun launchBookmarkOp(block: suspend () -> Unit) {
        val job = scope.launch {
            bookmarkMutex.withLock {
                block()
            }
        }
        if (job.isActive) {
            activeBookmarkJob = job
            job.invokeOnCompletion {
                if (activeBookmarkJob === job) {
                    activeBookmarkJob = null
                }
            }
        }
    }

    private fun launchSearch(
        mode: SearchMode,
        needle: String,
        tools: Boolean,
        rowsSnapshot: List<ChatEntry>?,
        delayMs: Long,
    ) {
        val generation = ++searchGeneration
        activeSearchMode = mode
        isSearching = true
        inDebounce = delayMs > 0L

        val job = scope.launch {
            try {
                if (delayMs > 0L) {
                    delay(delayMs)
                }
                if (searchGeneration != generation) return@launch
                inDebounce = false
                val rowsToScan = rowsSnapshot ?: latestRows
                if (rowsSnapshot == null) {
                    queuedPassiveRows = null
                }
                val found = withContext(dispatcher) {
                    searchFn(rowsToScan, needle, tools)
                }
                if (searchGeneration != generation) return@launch

                activeSearchJob = null
                activeSearchMode = null
                isSearching = false
                queryStale = false

                // Capture current selection at commit time so manual steps during an in-flight
                // passive refresh are preserved.
                val currentSelectedKey = selectedHit?.rowKey
                hits = found

                when (mode) {
                    SearchMode.UserInitiated -> {
                        if (found.isEmpty()) {
                            selectedIndex = null
                        } else {
                            selectedIndex = 0
                            onJump(found[0].rowKey)
                        }
                    }
                    SearchMode.Passive -> {
                        selectedIndex = preserveSelectionIndex(found, currentSelectedKey)
                    }
                    is SearchMode.Continue -> {
                        val matchIndex = if (mode.navigationGeneration == navigationGeneration) {
                            found.indexOfFirst { hit ->
                                hit.itemIds.any { itemId -> mode.prepended[itemId] == hit.rowKey }
                            }
                        } else {
                            -1
                        }
                        if (matchIndex >= 0) {
                            selectedIndex = matchIndex
                            onJump(found[matchIndex].rowKey)
                        } else {
                            selectedIndex = preserveSelectionIndex(found, currentSelectedKey)
                        }
                    }
                }

                if (searchGeneration != generation) return@launch

                val nextPassiveRows = queuedPassiveRows
                if (nextPassiveRows != null && trimmedQuery.isNotEmpty()) {
                    queuedPassiveRows = null
                    launchSearch(
                        mode = SearchMode.Passive,
                        needle = trimmedQuery,
                        tools = includeTools,
                        rowsSnapshot = nextPassiveRows,
                        delayMs = 0L,
                    )
                }
            } finally {
                if (searchGeneration == generation) {
                    activeSearchJob = null
                    activeSearchMode = null
                    isSearching = false
                    inDebounce = false
                }
            }
        }
        if (searchGeneration == generation && job.isActive) {
            activeSearchJob = job
        }
    }

    private fun preserveSelectionIndex(found: List<FindHit>, currentSelectedKey: String?): Int? {
        if (found.isEmpty()) return null
        if (currentSelectedKey != null) {
            val preserved = found.indexOfFirst { it.rowKey == currentSelectedKey }
            if (preserved >= 0) return preserved
        }
        return 0
    }
}
