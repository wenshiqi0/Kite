package io.github.wenshiqi0.kite.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import io.github.wenshiqi0.kite.core.ConversationDeltaInfo
import io.github.wenshiqi0.kite.core.ConversationEditInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole

/** Presentation projection; the original Rust conversation and call IDs stay intact. */
sealed interface ChatEntry {
    val key: String
    data class Message(val message: ItemInfo) : ChatEntry {
        override val key = "message:${message.id}"
    }
    data class Work(val messages: List<ItemInfo>, val stableKey: String? = null) : ChatEntry {
        val calls = messages.filter { it.tool != null }
        override val key = stableKey ?: ("work:" + messages.first { it.tool != null }.id)
    }
}

/** Commentary is user-facing text; only adjacent tool calls share a collapsed row. */
fun chatEntries(messages: List<ItemInfo>): List<ChatEntry> = buildList {
    val work = mutableListOf<ItemInfo>()
    fun flush() {
        if (work.isNotEmpty()) add(ChatEntry.Work(work.toList()))
        work.clear()
    }
    messages.forEach { message ->
        if (message.tool != null) work.add(message)
        else { flush(); add(ChatEntry.Message(message)) }
    }
    flush()
}

/** Complete presentation data. Compose virtualizes rows; this store never evicts them. */
class ChatTimelineState internal constructor(private val maxChangeHistory: Int) {
    constructor() : this(DEFAULT_CHANGE_HISTORY_LIMIT)

    private val messageItems = mutableStateListOf<ItemInfo>()
    val messages: List<ItemInfo> get() = messageItems

    private val rowItems = mutableStateListOf<ChatEntry>()
    val rows: List<ChatEntry> get() = rowItems

    var context by mutableStateOf("")
        private set
    var revision by mutableStateOf(0uL)
        private set
    var appliedContext = ""
        private set

    private var nextGeneration = 0L
    var version by mutableStateOf(TimelineVersion("", 0uL, 0L))
        private set

    // Logical row index = stored index + rowOffset, allowing O(1) index shifts on head prepend.
    private val rowByMessage = mutableMapOf<String, Int>()
    private val rowByKey = mutableMapOf<String, Int>()
    private val duplicateMessageIds = mutableSetOf<String>()
    private var rowOffset = 0

    private val changeHistory = ArrayDeque<ChangeRecord>()

    /** Number of items projected during the most recent `apply`, for deterministic fast-path tests. */
    internal var lastProjectedItemCount: Int = 0
        private set

    fun prepareContext(next: String) {
        if (context == next) return
        Snapshot.withMutableSnapshot {
            context = next
            appliedContext = ""
            revision = 0uL
            messageItems.clear()
            rowItems.clear()
            rowByMessage.clear()
            rowByKey.clear()
            duplicateMessageIds.clear()
            rowOffset = 0
            changeHistory.clear()
            lastProjectedItemCount = 0
            nextGeneration += 1L
            version = TimelineVersion(next, 0uL, nextGeneration)
        }
    }

    fun rowIndexOf(key: String): Int? {
        val stored = rowByKey[key] ?: return null
        val logical = stored + rowOffset
        return logical.takeIf { it in rowItems.indices && rowItems[it].key == key }
    }

    fun snapshotSince(from: TimelineVersion?): TimelineSnapshot {
        val currentVersion = version
        val frozenRows = rowItems.toList()
        if (from == currentVersion) {
            return TimelineSnapshot(
                rows = frozenRows,
                change = TimelineChange(
                    from = from,
                    to = currentVersion,
                    reset = false,
                    edits = emptyList(),
                    tailOnly = false,
                    prepended = emptyMap(),
                ),
            )
        }
        val startIndex = if (from == null) -1 else changeHistory.indexOfFirst { it.from == from }
        if (startIndex < 0) {
            // Missing baseline or evicted version gap: force derived index rebuild with empty prepended map.
            return TimelineSnapshot(
                rows = frozenRows,
                change = TimelineChange(
                    from = from,
                    to = currentVersion,
                    reset = true,
                    edits = emptyList(),
                    tailOnly = false,
                    prepended = emptyMap(),
                ),
            )
        }

        var anyReset = false
        val combinedEdits = mutableListOf<RowEdit>()
        var allTailOnly = true
        var commonTailKey: String? = null
        var hasNonNoOp = false
        val prependedIds = LinkedHashSet<String>()

        for (i in startIndex until changeHistory.size) {
            val record = changeHistory[i]
            if (record.reset) {
                anyReset = true
                allTailOnly = false
                prependedIds.clear()
            }
            if (record.clearsPrepended) {
                prependedIds.clear()
            }
            combinedEdits.addAll(record.edits)
            if (!record.isNoOp) {
                hasNonNoOp = true
                val key = record.tailOnlyKey
                if (key == null) {
                    allTailOnly = false
                } else if (commonTailKey == null) {
                    commonTailKey = key
                } else if (commonTailKey != key) {
                    allTailOnly = false
                }
            }
            if (!record.reset && !record.clearsPrepended && record.prependedItemIds.isNotEmpty()) {
                prependedIds.addAll(record.prependedItemIds)
            }
        }

        val tailOnly = !anyReset &&
            hasNonNoOp &&
            allTailOnly &&
            commonTailKey != null &&
            frozenRows.lastOrNull()?.let {
                it is ChatEntry.Message &&
                    it.key == commonTailKey &&
                    it.message.role == ItemRole.ASSISTANT
            } == true

        val prepended = if (anyReset || prependedIds.isEmpty()) {
            emptyMap()
        } else {
            buildMap(prependedIds.size) {
                for (id in prependedIds) {
                    val stored = rowByMessage[id] ?: continue
                    val logical = stored + rowOffset
                    if (logical in frozenRows.indices) {
                        put(id, frozenRows[logical].key)
                    }
                }
            }
        }

        return TimelineSnapshot(
            rows = frozenRows,
            change = TimelineChange(
                from = from,
                to = currentVersion,
                reset = anyReset,
                edits = combinedEdits,
                tailOnly = tailOnly,
                prepended = prepended,
            ),
        )
    }

    internal suspend fun synchronize(read: suspend (String, ULong) -> ConversationDeltaInfo) {
        // A -> B -> A can leave the same context but a different (empty)
        // mirror. The queued refresh for the new selection owns that mirror.
        val base = version
        val delta = read(appliedContext, base.revision)
        if (version != base || delta.context != base.context) return
        try {
            apply(delta)
        } catch (_: IllegalArgumentException) {
            val replacement = read("", 0uL)
            if (version == base && replacement.context == base.context && replacement.reset) {
                apply(replacement)
            }
        }
    }

    fun apply(delta: ConversationDeltaInfo) {
        require(delta.context == context)
        if (!delta.reset && delta.revision <= revision && appliedContext == context) return
        validateBatch(delta.edits, initialCount = if (delta.reset) 0uL else messageItems.size.toULong())

        Snapshot.withMutableSnapshot {
            val previousVersion = version
            if (delta.reset) {
                val next = mutableListOf<ItemInfo>()
                for (edit in delta.edits) {
                    val at = edit.at.toInt()
                    val remove = edit.remove.toInt()
                    if (remove > 0) next.subList(at, at + remove).clear()
                    if (edit.items.isNotEmpty()) next.addAll(at, edit.items)
                }
                val stepEdits = mutableListOf<RowEdit>()
                var projectedCount = 0
                // A full transport resync of this context retains unchanged display rows.
                if (next != messageItems) {
                    messageItems.clear()
                    messageItems.addAll(next)
                    projectedCount = messageItems.size
                    val projected = preserveWorkKeys(chatEntries(messageItems), rowItems)
                    replaceRows(projected)?.let(stepEdits::add)
                }
                lastProjectedItemCount = projectedCount
                revision = delta.revision
                appliedContext = delta.context
                nextGeneration += 1L
                val newVersion = TimelineVersion(context, revision, nextGeneration)
                version = newVersion
                recordChange(
                    ChangeRecord(
                        from = previousVersion,
                        to = newVersion,
                        reset = true,
                        edits = stepEdits,
                        tailOnlyKey = null,
                        isNoOp = false,
                        prependedItemIds = emptyList(),
                        clearsPrepended = true,
                    ),
                )
            } else {
                val isEmptyBatch = delta.edits.all { it.remove == 0uL && it.items.isEmpty() }
                if (isEmptyBatch) {
                    lastProjectedItemCount = 0
                    revision = delta.revision
                    appliedContext = delta.context
                    nextGeneration += 1L
                    val newVersion = TimelineVersion(context, revision, nextGeneration)
                    version = newVersion
                    recordChange(
                        ChangeRecord(
                            from = previousVersion,
                            to = newVersion,
                            reset = false,
                            edits = emptyList(),
                            tailOnlyKey = null,
                            isNoOp = true,
                            prependedItemIds = emptyList(),
                            clearsPrepended = false,
                        ),
                    )
                    return@withMutableSnapshot
                }

                val stepEdits = mutableListOf<RowEdit>()
                var allTailOnly = true
                var stepTailKey: String? = null
                val prependedIds = mutableListOf<String>()
                var clearsPrepended = false
                var projectedCount = 0

                for (edit in delta.edits) {
                    val at = edit.at.toInt()
                    val remove = edit.remove.toInt()
                    val added = edit.items
                    if (remove == 0 && added.isEmpty()) continue
                    val outcome = splice(at, remove, added)
                    projectedCount += outcome.projectedItems
                    outcome.rowEdit?.let(stepEdits::add)
                    if (outcome.clearsPrepended) {
                        clearsPrepended = true
                        prependedIds.clear()
                    }
                    if (outcome.prependedItemIds.isNotEmpty()) {
                        prependedIds.addAll(outcome.prependedItemIds)
                    }
                    val tailKey = outcome.tailOnlyKey
                    if (tailKey == null) {
                        allTailOnly = false
                    } else if (stepTailKey == null) {
                        stepTailKey = tailKey
                    } else if (stepTailKey != tailKey) {
                        allTailOnly = false
                    }
                }

                val deltaTailKey = if (
                    allTailOnly &&
                    stepTailKey != null &&
                    rowItems.lastOrNull()?.let {
                        it is ChatEntry.Message &&
                            it.key == stepTailKey &&
                            it.message.role == ItemRole.ASSISTANT
                    } == true
                ) {
                    stepTailKey
                } else {
                    null
                }

                lastProjectedItemCount = projectedCount
                revision = delta.revision
                appliedContext = delta.context
                nextGeneration += 1L
                val newVersion = TimelineVersion(context, revision, nextGeneration)
                version = newVersion
                recordChange(
                    ChangeRecord(
                        from = previousVersion,
                        to = newVersion,
                        reset = false,
                        edits = stepEdits,
                        tailOnlyKey = deltaTailKey,
                        isNoOp = false,
                        prependedItemIds = prependedIds,
                        clearsPrepended = clearsPrepended,
                    ),
                )
            }
        }
    }

    private fun validateBatch(edits: List<ConversationEditInfo>, initialCount: ULong) {
        var count = initialCount
        val maxInt = Int.MAX_VALUE.toULong()
        for (edit in edits) {
            require(edit.at <= count) { "edit.at (${edit.at}) exceeds item count ($count)" }
            require(edit.remove <= count - edit.at) {
                "edit.remove (${edit.remove}) exceeds remaining items (${count - edit.at})"
            }
            val remaining = count - edit.remove
            val added = edit.items.size.toULong()
            require(added <= maxInt - remaining) {
                "resulting item count overflows Int.MAX_VALUE"
            }
            count = remaining + added
        }
    }

    private fun recordChange(record: ChangeRecord) {
        if (maxChangeHistory <= 0) return
        while (changeHistory.size >= maxChangeHistory) {
            changeHistory.removeFirst()
        }
        changeHistory.addLast(record)
    }

    private fun working(m: ItemInfo) = m.tool != null

    private fun rowMessages(row: ChatEntry): List<ItemInfo> =
        if (row is ChatEntry.Message) listOf(row.message) else (row as ChatEntry.Work).messages

    private fun hasIdConflict(added: List<ItemInfo>): Boolean {
        if (added.isEmpty()) return false
        if (added.size == 1) return added[0].id in rowByMessage
        val seen = HashSet<String>(added.size * 2)
        for (item in added) {
            val id = item.id
            if (id in rowByMessage || !seen.add(id)) return true
        }
        return false
    }

    private fun rebuildIndexes() {
        rowOffset = 0
        rowByMessage.clear()
        rowByKey.clear()
        duplicateMessageIds.clear()
        for (i in rowItems.indices) {
            val row = rowItems[i]
            rowByKey[row.key] = i
            for (m in rowMessages(row)) {
                if (rowByMessage.put(m.id, i) != null) {
                    duplicateMessageIds.add(m.id)
                }
            }
        }
    }

    private fun preserveWorkKeys(projected: List<ChatEntry>, old: List<ChatEntry>): List<ChatEntry> {
        val anchors = old.filterIsInstance<ChatEntry.Work>().associateBy { it.key.removePrefix("work:") }
        return projected.map { row ->
            if (row !is ChatEntry.Work) {
                row
            } else {
                val anchor = row.messages.firstNotNullOfOrNull { anchors[it.id] }
                if (anchor == null) {
                    row
                } else {
                    val stable = if (anchor.key == row.key) anchor.stableKey else anchor.key
                    if (stable == row.stableKey) row else row.copy(stableKey = stable)
                }
            }
        }
    }

    private fun replaceRows(next: List<ChatEntry>): RowEdit? {
        val oldSize = rowItems.size
        var head = 0
        while (head < minOf(oldSize, next.size) && rowItems[head] == next[head]) head++
        var tail = 0
        while (tail < minOf(oldSize - head, next.size - head) &&
            rowItems[oldSize - 1 - tail] == next[next.lastIndex - tail]
        ) tail++
        val oldEnd = oldSize - tail
        val newEnd = next.size - tail
        if (head == oldEnd && head == newEnd) {
            return null
        }
        if (oldEnd > head) rowItems.subList(head, oldEnd).clear()
        if (newEnd > head) rowItems.addAll(head, next.subList(head, newEnd))
        rebuildIndexes()
        return RowEdit(head until oldEnd, head until newEnd)
    }

    private fun splice(at: Int, remove: Int, added: List<ItemInfo>): SpliceOutcome {
        val previousSize = messageItems.size

        // 1. O(1) in-place single-item replacement (same ID, same message/tool kind, non-duplicate ID).
        if (remove == 1 && added.size == 1) {
            val old = messageItems[at]
            val next = added[0]
            if (old.id == next.id &&
                working(old) == working(next) &&
                old.id !in duplicateMessageIds
            ) {
                val stored = rowByMessage[old.id]
                val rowIndex = if (stored != null) stored + rowOffset else -1
                if (rowIndex in rowItems.indices) {
                    val row = rowItems[rowIndex]
                    if (row is ChatEntry.Message && !working(next) && row.message.id == old.id) {
                        messageItems[at] = next
                        val updated = ChatEntry.Message(next)
                        rowItems[rowIndex] = updated
                        val tailKey = if (
                            rowIndex == rowItems.lastIndex &&
                            old.role == ItemRole.ASSISTANT &&
                            next.role == ItemRole.ASSISTANT
                        ) {
                            updated.key
                        } else {
                            null
                        }
                        return SpliceOutcome(
                            rowEdit = RowEdit(rowIndex until (rowIndex + 1), rowIndex until (rowIndex + 1)),
                            tailOnlyKey = tailKey,
                            prependedItemIds = emptyList(),
                            clearsPrepended = false,
                            projectedItems = 1,
                        )
                    } else if (row is ChatEntry.Work && working(next) && row.messages.any { it.id == old.id }) {
                        messageItems[at] = next
                        rowItems[rowIndex] = row.copy(
                            messages = row.messages.map { if (it.id == next.id) next else it },
                        )
                        return SpliceOutcome(
                            rowEdit = RowEdit(rowIndex until (rowIndex + 1), rowIndex until (rowIndex + 1)),
                            tailOnlyKey = null,
                            prependedItemIds = emptyList(),
                            clearsPrepended = false,
                            projectedItems = 1,
                        )
                    }
                }
            }
        }

        // 2. O(K) head-prepend fast path: existing history, at == 0, remove == 0, non-empty, no ID conflicts.
        if (at == 0 && remove == 0 && added.isNotEmpty() && previousSize > 0) {
            if (!hasIdConflict(added)) {
                return prependFastPath(added)
            }
            // ID conflict detected: exit fast path, rebuild safely, and clear prepend attribution.
            messageItems.addAll(0, added)
            val rowEdit = replaceRows(preserveWorkKeys(chatEntries(messageItems), rowItems))
            return SpliceOutcome(
                rowEdit = rowEdit,
                tailOnlyKey = null,
                prependedItemIds = emptyList(),
                clearsPrepended = true,
                projectedItems = messageItems.size,
            )
        }

        // 3. O(K) tail-append fast path (including initial load into an empty timeline).
        if (at == previousSize && remove == 0 && added.isNotEmpty() && !hasIdConflict(added)) {
            return appendFastPath(added)
        }

        // 4. General fallback rebuild keeping unchanged prefix/suffix row object identities.
        if (remove > 0) messageItems.subList(at, at + remove).clear()
        if (added.isNotEmpty()) messageItems.addAll(at, added)
        val rowEdit = replaceRows(preserveWorkKeys(chatEntries(messageItems), rowItems))
        return SpliceOutcome(
            rowEdit = rowEdit,
            tailOnlyKey = null,
            prependedItemIds = emptyList(),
            clearsPrepended = false,
            projectedItems = messageItems.size,
        )
    }

    private fun prependFastPath(added: List<ItemInfo>): SpliceOutcome {
        val leadingEntries = chatEntries(added)
        messageItems.addAll(0, added)

        val leadingTail = leadingEntries.lastOrNull()
        val existingHead = rowItems.firstOrNull()
        val mergedBoundary = leadingTail is ChatEntry.Work && existingHead is ChatEntry.Work
        val shift: Int
        val rowEdit: RowEdit

        if (mergedBoundary) {
            val merged = ChatEntry.Work(
                messages = leadingTail.messages + existingHead.messages,
                stableKey = existingHead.key,
            )
            shift = leadingEntries.size - 1
            rowItems[0] = merged
            if (shift > 0) {
                rowItems.addAll(0, leadingEntries.subList(0, shift))
            }
            rowEdit = RowEdit(0 until 1, 0 until leadingEntries.size)
        } else {
            shift = leadingEntries.size
            rowItems.addAll(0, leadingEntries)
            rowEdit = RowEdit(0 until 0, 0 until leadingEntries.size)
        }

        rowOffset += shift
        for (localRow in leadingEntries.indices) {
            val row = rowItems[localRow]
            val stored = localRow - rowOffset
            rowByKey[row.key] = stored
            val newlyAddedMessages = if (mergedBoundary && localRow == leadingEntries.lastIndex) {
                leadingTail.messages
            } else {
                rowMessages(row)
            }
            for (m in newlyAddedMessages) {
                rowByMessage[m.id] = stored
            }
        }

        return SpliceOutcome(
            rowEdit = rowEdit,
            tailOnlyKey = null,
            prependedItemIds = added.map { it.id },
            clearsPrepended = false,
            projectedItems = added.size,
        )
    }

    private fun appendFastPath(added: List<ItemInfo>): SpliceOutcome {
        val addedEntries = chatEntries(added)
        messageItems.addAll(added)

        val oldRowCount = rowItems.size
        val existingTail = rowItems.lastOrNull()
        val addedHead = addedEntries.firstOrNull()
        val mergedBoundary = existingTail is ChatEntry.Work && addedHead is ChatEntry.Work

        val rowEdit: RowEdit
        if (mergedBoundary) {
            val tailIndex = oldRowCount - 1
            val merged = ChatEntry.Work(
                messages = existingTail.messages + addedHead.messages,
                stableKey = existingTail.stableKey,
            )
            rowItems[tailIndex] = merged
            val storedTail = tailIndex - rowOffset
            rowByKey[merged.key] = storedTail
            for (m in addedHead.messages) {
                rowByMessage[m.id] = storedTail
            }
            if (addedEntries.size > 1) {
                val remainder = addedEntries.subList(1, addedEntries.size)
                rowItems.addAll(remainder)
                for (offset in remainder.indices) {
                    val logical = oldRowCount + offset
                    val stored = logical - rowOffset
                    val row = remainder[offset]
                    rowByKey[row.key] = stored
                    for (m in rowMessages(row)) {
                        rowByMessage[m.id] = stored
                    }
                }
            }
            rowEdit = RowEdit(tailIndex until oldRowCount, tailIndex until rowItems.size)
        } else {
            rowItems.addAll(addedEntries)
            for (offset in addedEntries.indices) {
                val logical = oldRowCount + offset
                val stored = logical - rowOffset
                val row = addedEntries[offset]
                rowByKey[row.key] = stored
                for (m in rowMessages(row)) {
                    rowByMessage[m.id] = stored
                }
            }
            rowEdit = RowEdit(oldRowCount until oldRowCount, oldRowCount until rowItems.size)
        }

        return SpliceOutcome(
            rowEdit = rowEdit,
            tailOnlyKey = null,
            prependedItemIds = emptyList(),
            clearsPrepended = false,
            projectedItems = added.size,
        )
    }

    private data class SpliceOutcome(
        val rowEdit: RowEdit?,
        val tailOnlyKey: String?,
        val prependedItemIds: List<String>,
        val clearsPrepended: Boolean,
        val projectedItems: Int,
    )

    private data class ChangeRecord(
        val from: TimelineVersion,
        val to: TimelineVersion,
        val reset: Boolean,
        val edits: List<RowEdit>,
        val tailOnlyKey: String?,
        val isNoOp: Boolean,
        val prependedItemIds: List<String>,
        val clearsPrepended: Boolean,
    )

    companion object {
        internal const val DEFAULT_CHANGE_HISTORY_LIMIT = 128
    }
}
