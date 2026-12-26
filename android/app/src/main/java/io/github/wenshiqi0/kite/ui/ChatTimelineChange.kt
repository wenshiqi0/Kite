package io.github.wenshiqi0.kite.ui

/** Monotonic client-local version identifying a published timeline snapshot. */
data class TimelineVersion(
    val context: String,
    val revision: ULong,
    val generation: Long,
)

/** Row-index edit range (`start until endExclusive`) before and after a single timeline mutation step. */
data class RowEdit(
    val oldRows: IntRange,
    val newRows: IntRange,
)

/** Explicit change summary published alongside a timeline snapshot for derived indices and search. */
data class TimelineChange(
    val from: TimelineVersion?,
    val to: TimelineVersion,
    val reset: Boolean,
    val edits: List<RowEdit>,
    val tailOnly: Boolean,
    /** Newly prepended Item IDs mapped to their final ChatEntry.key (including merged boundary work groups). */
    val prepended: Map<String, String>,
)

/** Frozen read-only timeline rows paired with the accumulated change summary since the caller's base version. */
data class TimelineSnapshot(
    val rows: List<ChatEntry>,
    val change: TimelineChange,
)
