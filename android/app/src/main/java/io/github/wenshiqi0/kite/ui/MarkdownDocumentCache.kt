package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import java.util.Collections

/**
 * Cache key distinguishing raw normalized Markdown, effective parsed Markdown (e.g. temporary
 * streaming strong stabilization), and attachment link permission.
 */
data class MarkdownKey(
    val raw: String,
    val effective: String,
    val allowAttachments: Boolean,
)

/** Snapshot of cache counters and current occupancy for verification and diagnostics. */
data class MarkdownCacheStats(
    val finalizedHits: Int,
    val streamingHits: Int,
    val promotions: Int,
    val blockHits: Int,
    val blocksParsed: Int,
    val fullDocumentParses: Int,
    val finalizedEntries: Int,
    val finalizedBytes: Long,
    val streamingEntries: Int,
    val streamingBytes: Long,
    val blockEntries: Int,
    val blockBytes: Long,
)

/**
 * Thread-safe, pure-Kotlin three-tier bounded LRU cache for incremental Markdown parsing:
 * 1. Finalized document cache ([maxEntries], [maxBytes])
 * 2. Streaming document cache (isolated from finalized so rapid streaming cannot evict history)
 * 3. Stable top-level block cache (keyed by block slice + `allowAttachments`)
 *
 * The supplied `parse` lambda is never invoked while holding the internal cache lock.
 */
class MarkdownDocumentCache<T : Any>(
    val maxEntries: Int,
    val maxBytes: Long,
) {
    init {
        require(maxEntries >= 0) { "maxEntries must be >= 0" }
        require(maxBytes >= 0L) { "maxBytes must be >= 0" }
    }

    private data class BlockKey(val slice: String, val allowAttachments: Boolean)

    private class BoundedLru<K : Any, V : Any>(
        private val maxEntries: Int,
        private val maxBytes: Long,
    ) {
        private data class Entry<V>(val value: V, val cost: Long)

        private val map = LinkedHashMap<K, Entry<V>>(16, 0.75f, true)
        var bytes: Long = 0L
            private set
        val size: Int
            get() = map.size

        fun get(key: K): V? = map[key]?.value

        fun containsKey(key: K): Boolean = map.containsKey(key)

        fun put(key: K, value: V, cost: Long) {
            if (maxEntries <= 0 || maxBytes <= 0L || cost > maxBytes) return
            val previous = map.put(key, Entry(value, cost))
            if (previous != null) bytes -= previous.cost
            bytes += cost
            trim()
        }

        fun clear() {
            map.clear()
            bytes = 0L
        }

        private fun trim() {
            val iterator = map.entries.iterator()
            while (iterator.hasNext() && (map.size > maxEntries || bytes > maxBytes)) {
                val eldest = iterator.next()
                bytes -= eldest.value.cost
                iterator.remove()
            }
        }
    }

    private val lock = Any()
    private val finalizedCache = BoundedLru<MarkdownKey, List<T>>(
        maxEntries = maxEntries,
        maxBytes = maxBytes,
    )
    private val streamingCache = BoundedLru<MarkdownKey, List<T>>(
        maxEntries = minOf(maxEntries, 32),
        maxBytes = maxBytes,
    )
    private val blockCache = BoundedLru<BlockKey, T>(
        maxEntries = minOf(maxEntries.toLong() * 8L, 4096L).toInt(),
        maxBytes = maxBytes,
    )

    private var finalizedHits = 0
    private var streamingHits = 0
    private var promotions = 0
    private var blockHits = 0
    private var blocksParsed = 0
    private var fullDocumentParses = 0

    fun document(key: MarkdownKey, streaming: Boolean, parse: (String) -> T): List<T> {
        synchronized(lock) {
            finalizedCache.get(key)?.let { hit ->
                finalizedHits++
                return hit
            }
            streamingCache.get(key)?.let { hit ->
                streamingHits++
                if (!streaming) {
                    finalizedCache.put(key, hit, keyCost(key))
                    promotions++
                }
                return hit
            }
        }

        if (key.raw.isEmpty() && key.effective.isEmpty()) {
            return emptyList()
        }

        val appendedClosingStrong = when {
            key.effective == key.raw -> false
            key.effective.length == key.raw.length + 2 &&
                key.effective.startsWith(key.raw) &&
                key.effective.endsWith("**") -> true
            else -> return storeFullDocument(key, streaming, parse)
        }

        val split = splitMarkdown(key.raw, streaming = streaming || appendedClosingStrong)
        if (split.requiresFullDocumentParse ||
            (appendedClosingStrong && split.openTail.isEmpty()) ||
            (split.stableBlocks.isEmpty() && split.openTail.isEmpty())
        ) {
            return storeFullDocument(key, streaming, parse)
        }

        val assembled = ArrayList<T>(split.stableBlocks.size + if (split.openTail.isNotEmpty()) 1 else 0)
        var localBlockHits = 0
        var localBlocksParsed = 0

        for (range in split.stableBlocks) {
            val slice = key.raw.substring(range)
            val blockKey = BlockKey(slice, key.allowAttachments)
            val cachedBlock = synchronized(lock) { blockCache.get(blockKey) }
            if (cachedBlock != null) {
                assembled.add(cachedBlock)
                localBlockHits++
            } else {
                val parsedBlock = parse(slice)
                val canonical = synchronized(lock) {
                    blockCache.get(blockKey) ?: parsedBlock.also {
                        blockCache.put(blockKey, it, textCost(slice))
                    }
                }
                assembled.add(canonical)
                localBlocksParsed++
            }
        }

        if (split.openTail.isNotEmpty()) {
            val effectiveTail = if (appendedClosingStrong) "${split.openTail}**" else split.openTail
            assembled.add(parse(effectiveTail))
            localBlocksParsed++
        }

        val immutable = Collections.unmodifiableList(assembled)
        return synchronized(lock) {
            blockHits += localBlockHits
            blocksParsed += localBlocksParsed
            if (streaming) {
                streamingCache.get(key) ?: immutable.also {
                    streamingCache.put(key, it, keyCost(key))
                }
            } else {
                finalizedCache.get(key) ?: immutable.also {
                    finalizedCache.put(key, it, keyCost(key))
                }
            }
        }
    }

    fun prewarm(key: MarkdownKey, parse: (String) -> T) {
        if (key.raw.isEmpty() && key.effective.isEmpty()) return
        if (containsFinalized(key)) return
        document(key, streaming = false, parse = parse)
    }

    fun containsFinalized(key: MarkdownKey): Boolean = synchronized(lock) {
        finalizedCache.containsKey(key)
    }

    fun clearStreaming() {
        synchronized(lock) {
            streamingCache.clear()
        }
    }

    fun clearAll() {
        synchronized(lock) {
            finalizedCache.clear()
            streamingCache.clear()
            blockCache.clear()
            resetStatsLocked()
        }
    }

    fun resetStats() {
        synchronized(lock) {
            resetStatsLocked()
        }
    }

    fun statsSnapshot(): MarkdownCacheStats = synchronized(lock) {
        MarkdownCacheStats(
            finalizedHits = finalizedHits,
            streamingHits = streamingHits,
            promotions = promotions,
            blockHits = blockHits,
            blocksParsed = blocksParsed,
            fullDocumentParses = fullDocumentParses,
            finalizedEntries = finalizedCache.size,
            finalizedBytes = finalizedCache.bytes,
            streamingEntries = streamingCache.size,
            streamingBytes = streamingCache.bytes,
            blockEntries = blockCache.size,
            blockBytes = blockCache.bytes,
        )
    }

    private fun storeFullDocument(key: MarkdownKey, streaming: Boolean, parse: (String) -> T): List<T> {
        val parsed = Collections.unmodifiableList(listOf(parse(key.effective)))
        return synchronized(lock) {
            fullDocumentParses++
            if (streaming) {
                streamingCache.get(key) ?: parsed.also {
                    streamingCache.put(key, it, keyCost(key))
                }
            } else {
                finalizedCache.get(key) ?: parsed.also {
                    finalizedCache.put(key, it, keyCost(key))
                }
            }
        }
    }

    private fun resetStatsLocked() {
        finalizedHits = 0
        streamingHits = 0
        promotions = 0
        blockHits = 0
        blocksParsed = 0
        fullDocumentParses = 0
    }

    private fun keyCost(key: MarkdownKey): Long {
        val rawCost = textCost(key.raw)
        val effectiveCost = if (key.effective == key.raw) 0L else textCost(key.effective)
        return rawCost + effectiveCost
    }

    private fun textCost(text: String): Long = maxOf(2L, text.length.toLong() * 2L)
}

internal const val MAX_PREWARM_RUNS: Int = 32
internal const val MAX_PREWARM_CHARS: Int = 128_000
internal const val MAX_PREWARM_SCANNED_RUNS: Int = 64
internal const val MAX_PREWARM_SCANNED_CHARS: Int = 256_000

internal data class PrewarmBudget(
    val maxWarmedRuns: Int = MAX_PREWARM_RUNS,
    val maxWarmedChars: Int = MAX_PREWARM_CHARS,
    val maxScannedRuns: Int = MAX_PREWARM_SCANNED_RUNS,
    val maxScannedChars: Int = MAX_PREWARM_SCANNED_CHARS,
    val maxScannedItems: Int = maxOf(maxScannedRuns * 4, 256),
    val maxScannedBlocks: Int = maxOf(maxScannedRuns * 4, 256),
)

internal data class PrewarmOutcome(
    val scannedRuns: Int,
    val scannedChars: Int,
    val warmedRuns: Int,
    val warmedChars: Int,
    val skippedOversizedRuns: Int,
    val cacheHitRuns: Int,
    val scannedBlocks: Int = 0,
)

/**
 * Pure-Kotlin bounded prewarm planner/executor for nearby non-streaming transcript items.
 *
 * Guarantees:
 * - Lazy block/run traversal never materializes full `itemContentRuns` or copies `ItemInfo.text`
 *   before checking `maxScannedBlocks` / `maxScannedRuns` / `maxScannedChars`.
 * - Every visited run (including non-candidate runs) consumes `scannedRuns` and every inspected
 *   blank or duplicate text consumes `scannedChars` before skipping, so 100% cache-hit, blank,
 *   multi-block, and non-candidate bursts remain strictly bounded.
 * - Any run whose raw or normalized length exceeds remaining `maxWarmedChars - warmedChars`
 *   is skipped BEFORE normalization (for raw length) and BEFORE parsing (for normalized length),
 *   never truncated into a corrupted cached entry.
 * - Total newly parsed characters per call are strictly `<= budget.maxWarmedChars`.
 */
internal suspend fun runBoundedPrewarm(
    items: List<ItemInfo>,
    budget: PrewarmBudget = PrewarmBudget(),
    onCheckActive: suspend () -> Unit = {},
    buildKey: (markdown: String, allowAttachments: Boolean) -> MarkdownKey,
    prewarmKey: (MarkdownKey) -> Boolean,
): PrewarmOutcome {
    if (items.isEmpty()) {
        return PrewarmOutcome(0, 0, 0, 0, 0, 0, 0)
    }

    val seenRaw = HashSet<Pair<String, Boolean>>()
    val seenKeys = HashSet<MarkdownKey>()
    var scannedItems = 0
    var scannedBlocks = 0
    var scannedRuns = 0
    var scannedChars = 0
    var warmedRuns = 0
    var warmedChars = 0
    var skippedOversizedRuns = 0
    var cacheHitRuns = 0

    fun isBudgetExhausted(): Boolean =
        warmedRuns >= budget.maxWarmedRuns ||
            warmedChars >= budget.maxWarmedChars ||
            scannedRuns >= budget.maxScannedRuns ||
            scannedChars >= budget.maxScannedChars ||
            scannedBlocks >= budget.maxScannedBlocks

    // Bounded attachment classification: checks and charges `mime.length + name.length` against
    // `maxScannedChars` BEFORE invoking `isInlineFile` / `attachmentPreviewKind`.
    // Returns `true` for inline file, `false` for non-inline media, or `null` if scan budget exceeded.
    fun classifyInlineAttachmentBounded(block: BlockInfo.Attachment): Boolean? {
        val metaCost = block.file.mime.length + block.file.name.length
        if (metaCost > budget.maxScannedChars - scannedChars) {
            return null
        }
        scannedChars += metaCost
        return isInlineFile(block.file)
    }

    // Returns `true` for inline content, `false` for non-inline, or `null` if scan budget exceeded.
    fun classifyInlineContentBounded(block: BlockInfo): Boolean? = when (block) {
        is BlockInfo.Text -> true
        is BlockInfo.Attachment -> classifyInlineAttachmentBounded(block)
        else -> false
    }

    outer@ for (item in items) {
        onCheckActive()
        if (scannedItems >= budget.maxScannedItems || isBudgetExhausted()) {
            break
        }
        scannedItems++
        val blocks = item.blocks
        if (item.role == ItemRole.ERROR || blocks.isEmpty()) {
            continue
        }
        if (item.role == ItemRole.USER) {
            val singleText = blocks.singleOrNull() as? BlockInfo.Text
            if (singleText != null && singleText.text.length > budget.maxWarmedChars - warmedChars) {
                // O(1) reject for oversized single-block USER messages before any envelope scan or copy.
                scannedRuns++
                scannedBlocks++
                skippedOversizedRuns++
                continue
            }
            val globalResult = checkGlobalInstructionsBounded(
                message = item,
                maxBlocks = budget.maxScannedBlocks - scannedBlocks,
                maxChars = minOf(budget.maxScannedChars - scannedChars, budget.maxWarmedChars - warmedChars),
            )
            when (globalResult.status) {
                BoundedGlobalInstructionsCheck.IS_GLOBAL -> {
                    scannedRuns++
                    scannedChars = minOf(budget.maxScannedChars, scannedChars + globalResult.charsInspected)
                    scannedBlocks = minOf(budget.maxScannedBlocks, scannedBlocks + globalResult.blocksInspected)
                    continue
                }
                BoundedGlobalInstructionsCheck.BUDGET_EXCEEDED -> {
                    scannedRuns++
                    scannedChars = minOf(budget.maxScannedChars, scannedChars + globalResult.charsInspected)
                    scannedBlocks = minOf(budget.maxScannedBlocks, scannedBlocks + globalResult.blocksInspected)
                    skippedOversizedRuns++
                    continue
                }
                BoundedGlobalInstructionsCheck.NOT_GLOBAL -> {
                    // Charge any non-trivial leading whitespace / multi-block header probe work.
                    if (globalResult.charsInspected > 64) {
                        scannedChars = minOf(budget.maxScannedChars, scannedChars + globalResult.charsInspected)
                    }
                    if (globalResult.blocksInspected > 1) {
                        scannedBlocks = minOf(budget.maxScannedBlocks, scannedBlocks + globalResult.blocksInspected - 1)
                    }
                }
            }
        }

        var blockIdx = 0
        while (blockIdx < blocks.size) {
            onCheckActive()
            if (isBudgetExhausted()) {
                break@outer
            }

            // Charge run traversal budget for EVERY visited run (including non-candidate runs).
            scannedRuns++
            val startIdx = blockIdx
            val first = blocks[startIdx]
            val firstIsInline = classifyInlineContentBounded(first) ?: break@outer

            if (!firstIsInline) {
                scannedBlocks++
                blockIdx++
                if (first is BlockInfo.Attachment) {
                    // Advance past contiguous non-inline media attachments and intervening blank text
                    // while strictly respecting block and char traversal budgets.
                    while (blockIdx < blocks.size) {
                        if (scannedBlocks >= budget.maxScannedBlocks || scannedChars >= budget.maxScannedChars) {
                            break@outer
                        }
                        val next = blocks[blockIdx]
                        if (next is BlockInfo.Attachment) {
                            val nextInline = classifyInlineAttachmentBounded(next) ?: break@outer
                            if (!nextInline) {
                                scannedBlocks++
                                blockIdx++
                                continue
                            }
                            break
                        }
                        if (next is BlockInfo.Text) {
                            val remainingScanChars = budget.maxScannedChars - scannedChars
                            if (next.text.length > remainingScanChars) {
                                break@outer
                            }
                            if (next.text.isBlank()) {
                                var look = blockIdx
                                var lookBlocks = 0
                                var lookChars = 0
                                var foundNextMedia = false
                                while (look < blocks.size) {
                                    val candidate = blocks[look]
                                    if (candidate is BlockInfo.Text) {
                                        if (scannedBlocks + lookBlocks >= budget.maxScannedBlocks ||
                                            candidate.text.length > remainingScanChars - lookChars
                                        ) {
                                            break@outer
                                        }
                                        if (!candidate.text.isBlank()) break
                                        lookBlocks++
                                        lookChars += candidate.text.length
                                        look++
                                    } else {
                                        if (candidate is BlockInfo.Attachment) {
                                            val candidateInline = classifyInlineAttachmentBounded(candidate) ?: break@outer
                                            if (!candidateInline) {
                                                foundNextMedia = true
                                            }
                                        }
                                        break
                                    }
                                }
                                if (foundNextMedia) {
                                    scannedBlocks += lookBlocks
                                    scannedChars += lookChars
                                    blockIdx = look
                                    continue
                                }
                            }
                        }
                        break
                    }
                }
                continue
            }

            // Lazily group one inline content run (matching `itemContentRuns` semantics) within budget,
            // computing the EXACT emitted Markdown length before allocating or copying any strings.
            val remainingWarmChars = budget.maxWarmedChars - warmedChars
            var endIdx = startIdx
            var exactMarkdownLen = 0
            var hasAttachments = false
            var fileIndex = 0
            var previousFile = false
            var oversizedRun = false

            while (endIdx < blocks.size) {
                val block = blocks[endIdx]
                if (endIdx > startIdx) {
                    if (blocks[endIdx - 1] is BlockInfo.Text && block is BlockInfo.Text) {
                        break
                    }
                    val blockIsInline = classifyInlineContentBounded(block) ?: break@outer
                    if (!blockIsInline) break
                }
                if (scannedBlocks >= budget.maxScannedBlocks) {
                    break@outer
                }
                scannedBlocks++
                val blockEmittedLen = when (block) {
                    is BlockInfo.Text -> {
                        previousFile = false
                        block.text.length
                    }
                    is BlockInfo.Attachment -> {
                        hasAttachments = true
                        val len = inlineAttachmentMarkdownLength(
                            fileName = block.file.name,
                            fileIndex = fileIndex++,
                            previousFile = previousFile,
                        )
                        previousFile = true
                        len
                    }
                    else -> 0
                }
                endIdx++
                if (blockEmittedLen > remainingWarmChars - exactMarkdownLen) {
                    oversizedRun = true
                    break
                }
                exactMarkdownLen += blockEmittedLen
            }

            if (oversizedRun) {
                // Skip any remaining blocks belonging to this oversized run within block/char budget
                // without ever concatenating or copying the run's text.
                while (endIdx < blocks.size) {
                    val block = blocks[endIdx]
                    if (endIdx > startIdx && blocks[endIdx - 1] is BlockInfo.Text && block is BlockInfo.Text) {
                        break
                    }
                    val blockIsInline = classifyInlineContentBounded(block) ?: break@outer
                    if (!blockIsInline) break
                    if (scannedBlocks >= budget.maxScannedBlocks) {
                        break@outer
                    }
                    scannedBlocks++
                    endIdx++
                }
                blockIdx = endIdx
                skippedOversizedRuns++
                continue
            }
            blockIdx = endIdx

            val remainingScanChars = budget.maxScannedChars - scannedChars
            if (exactMarkdownLen > remainingScanChars) {
                break@outer
            }

            val markdown = if (!hasAttachments && endIdx == startIdx + 1) {
                (first as BlockInfo.Text).text
            } else {
                inlineFileMarkdown(blocks.subList(startIdx, endIdx))
            }

            // Account for assembled/inspected characters BEFORE any skip decision so discarded
            // allocations can never accumulate outside `maxScannedChars`.
            if (markdown.length > remainingScanChars) {
                scannedChars = budget.maxScannedChars
                break@outer
            }
            if (markdown.length > remainingWarmChars) {
                scannedChars += markdown.length
                skippedOversizedRuns++
                continue
            }
            if (markdown.isBlank()) {
                scannedChars += markdown.length
                continue
            }
            if (!seenRaw.add(markdown to hasAttachments)) {
                scannedChars += markdown.length
                continue
            }

            val key = buildKey(markdown, hasAttachments)
            scannedChars += key.effective.length

            if (!seenKeys.add(key)) continue
            if (key.effective.length > remainingWarmChars) {
                skippedOversizedRuns++
                continue
            }

            if (prewarmKey(key)) {
                warmedRuns++
                warmedChars += key.effective.length
            } else {
                cacheHitRuns++
            }
        }
    }

    return PrewarmOutcome(
        scannedRuns = scannedRuns,
        scannedChars = scannedChars,
        warmedRuns = warmedRuns,
        warmedChars = warmedChars,
        skippedOversizedRuns = skippedOversizedRuns,
        cacheHitRuns = cacheHitRuns,
        scannedBlocks = scannedBlocks,
    )
}
