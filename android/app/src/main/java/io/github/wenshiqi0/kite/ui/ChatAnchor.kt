package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.lazy.LazyListLayoutInfo

/** Visible content-row anchor measured as signed pixels from the viewport top edge. */
data class ChatAnchor(val key: String, val yPx: Int)

/**
 * Target LazyColumn item index and signed scroll offset to restore a [ChatAnchor].
 * When `scrollOffset < 0` (e.g. surviving neighbor at `yPx > beforePaddingPx`, §5.8 Blocker 4),
 * [signedDeltaPx] carries the exact signed viewport-Y pixel correction (`anchor.yPx - currentY`)
 * so [ChatViewport] preserves the signed offset end-to-end without clamping to `0`.
 */
data class ChatPlacement(
    val index: Int,
    val scrollOffset: Int,
    val signedDeltaPx: Int? = null,
)

/** Pure geometry record for a visible LazyColumn item, allowing JVM-only anchor testing. */
data class VisibleChatItem(
    val index: Int,
    val key: Any,
    val offset: Int,
    val size: Int,
)

/** Signed top-edge pixel offset of a visible item relative to the list viewport top edge. */
fun itemTopPx(itemOffset: Int, viewportStartOffset: Int): Int =
    itemOffset - viewportStartOffset

/**
 * Converts a captured [anchor] into a LazyColumn placement using the row's current index,
 * leading auxiliary item count (e.g. error card, welcome card, load-older button), and the
 * list's top content padding in pixels. Returns `null` when the target row no longer exists.
 */
fun resolveAnchor(
    anchor: ChatAnchor,
    rowIndex: Int?,
    leadingRows: Int,
    beforePaddingPx: Int,
): ChatPlacement? {
    if (rowIndex == null || rowIndex < 0 || leadingRows < 0) return null
    return ChatPlacement(
        index = leadingRows + rowIndex,
        scrollOffset = beforePaddingPx - anchor.yPx,
    )
}

/**
 * Captures the first visible content row (skipping auxiliary rows such as `history:older`,
 * error cards, or `conversation-tail`) whose key exists in [contentRowIndex].
 * Rows that intersect the visible viewport (`offset + size > viewportStartOffset`) are preferred,
 * preserving negative `yPx` when the first visible row is partially clipped at the top edge.
 */
fun captureVisibleAnchor(
    visibleItems: List<VisibleChatItem>,
    viewportStartOffset: Int,
    contentRowIndex: (String) -> Int?,
): ChatAnchor? {
    var fallback: ChatAnchor? = null
    for (item in visibleItems) {
        val key = item.key as? String ?: continue
        if (contentRowIndex(key) == null) continue
        val candidate = ChatAnchor(key, itemTopPx(item.offset, viewportStartOffset))
        if (item.offset + item.size > viewportStartOffset) {
            return candidate
        }
        if (fallback == null) fallback = candidate
    }
    return fallback
}

/** Convenience overload reading visible items from Compose [LazyListLayoutInfo]. */
fun captureVisibleAnchor(
    layoutInfo: LazyListLayoutInfo,
    contentRowIndex: (String) -> Int?,
): ChatAnchor? = captureVisibleAnchor(
    visibleItems = layoutInfo.visibleItemsInfo.map { VisibleChatItem(it.index, it.key, it.offset, it.size) },
    viewportStartOffset = layoutInfo.viewportStartOffset,
    contentRowIndex = contentRowIndex,
)

/**
 * Captures all content rows intersecting the viewport in display order so that recovery can fall
 * back to the nearest surviving visible neighbor if the primary anchor row is deleted.
 */
fun captureVisibleAnchors(
    visibleItems: List<VisibleChatItem>,
    viewportStartOffset: Int,
    contentRowIndex: (String) -> Int?,
): List<ChatAnchor> = buildList {
    for (item in visibleItems) {
        val key = item.key as? String ?: continue
        if (contentRowIndex(key) == null) continue
        if (item.offset + item.size > viewportStartOffset) {
            add(ChatAnchor(key, itemTopPx(item.offset, viewportStartOffset)))
        }
    }
}

/** Convenience overload reading visible content anchors from Compose [LazyListLayoutInfo]. */
fun captureVisibleAnchors(
    layoutInfo: LazyListLayoutInfo,
    contentRowIndex: (String) -> Int?,
): List<ChatAnchor> = captureVisibleAnchors(
    visibleItems = layoutInfo.visibleItemsInfo.map { VisibleChatItem(it.index, it.key, it.offset, it.size) },
    viewportStartOffset = layoutInfo.viewportStartOffset,
    contentRowIndex = contentRowIndex,
)

/**
 * Resolves the first surviving anchor in [anchors] (primary first, then visible neighbors).
 * Returns `null` if none of the anchored rows exist anymore.
 */
fun resolveSurvivingAnchor(
    anchors: List<ChatAnchor>,
    rowIndexOf: (String) -> Int?,
    leadingRows: Int,
    beforePaddingPx: Int,
): Pair<ChatAnchor, ChatPlacement>? {
    for (anchor in anchors) {
        val placement = resolveAnchor(anchor, rowIndexOf(anchor.key), leadingRows, beforePaddingPx)
        if (placement != null) return anchor to placement
    }
    return null
}

/**
 * Returns a [ChatPlacement] only when explicit pre-measure correction is needed.
 * Returns `null` when:
 * - the user has moved since capture (`userMoved == true`),
 * - the target row no longer exists,
 * - or the target row is already at its exact index and `yPx` in [visibleItems].
 */
fun anchorCorrectionNeeded(
    anchor: ChatAnchor,
    rowIndex: Int?,
    leadingRows: Int,
    beforePaddingPx: Int,
    visibleItems: List<VisibleChatItem>,
    viewportStartOffset: Int,
    userMoved: Boolean = false,
): ChatPlacement? {
    if (userMoved) return null
    val placement = resolveAnchor(anchor, rowIndex, leadingRows, beforePaddingPx) ?: return null
    val current = visibleItems.firstOrNull { it.key == anchor.key }
    if (current != null) {
        val currentY = itemTopPx(current.offset, viewportStartOffset)
        if (current.index == placement.index && currentY == anchor.yPx) {
            return null
        }
        // Preserve exact signed viewport-Y offset even when `scrollOffset < 0` (e.g. surviving neighbor
        // below top padding: `y = 120 px`, `padding = 30 px` -> `scrollOffset = -90 px`, Blocker 4).
        // When an item above `current` was just deleted (`current.index != placement.index`),
        // LazyColumn will initially place `current` at the deleted item's slot (`placement.index`),
        // so compute the delta against that slot's viewport Y to achieve 0 px drift on the very first frame.
        if (placement.scrollOffset < 0) {
            val expectedYBeforeCorrection = if (current.index == placement.index) {
                currentY
            } else {
                visibleItems.firstOrNull { it.index == placement.index }
                    ?.let { itemTopPx(it.offset, viewportStartOffset) }
                    ?: currentY
            }
            return placement.copy(signedDeltaPx = anchor.yPx - expectedYBeforeCorrection)
        }
    }
    return placement
}

/**
 * Tracks a captured reading anchor across prepends, leading-row changes, or viewport resizes.
 * Any user gesture cancels pending compensation, and each capture is consumed at most once so
 * automatic key retention and explicit scroll correction never double-compensate.
 */
class ChatAnchorTracker {
    private var pendingAnchors: List<ChatAnchor> = emptyList()
    private var capturedGestureGen: Long = 0L
    private var gestureGen: Long = 0L

    val hasPending: Boolean get() = pendingAnchors.isNotEmpty()
    val primaryAnchor: ChatAnchor? get() = pendingAnchors.firstOrNull()

    /** Records user scroll/drag interaction and cancels any pending anchor compensation. */
    fun onUserMoved() {
        gestureGen++
        pendingAnchors = emptyList()
    }

    /** Captures visible content rows in display order as primary anchor plus neighbor fallbacks. */
    fun capture(
        visibleItems: List<VisibleChatItem>,
        viewportStartOffset: Int,
        contentRowIndex: (String) -> Int?,
    ): ChatAnchor? {
        val anchors = captureVisibleAnchors(visibleItems, viewportStartOffset, contentRowIndex)
        pendingAnchors = anchors
        capturedGestureGen = gestureGen
        return anchors.firstOrNull()
    }

    /** Captures visible content rows directly from Compose [LazyListLayoutInfo]. */
    fun capture(
        layoutInfo: LazyListLayoutInfo,
        contentRowIndex: (String) -> Int?,
    ): ChatAnchor? = capture(
        visibleItems = layoutInfo.visibleItemsInfo.map { VisibleChatItem(it.index, it.key, it.offset, it.size) },
        viewportStartOffset = layoutInfo.viewportStartOffset,
        contentRowIndex = contentRowIndex,
    )

    /** Captures a single explicit anchor. Passing `null` clears any pending anchor. */
    fun capture(anchor: ChatAnchor?) {
        pendingAnchors = if (anchor == null) emptyList() else listOf(anchor)
        capturedGestureGen = gestureGen
    }

    /**
     * Resolves and consumes a one-shot pre-measure placement correction if needed.
     * Returns `null` (and clears pending state) when no anchor is pending, the user moved since
     * capture, no anchored row survives, or the surviving anchor is already at its target index
     * and signed pixel offset.
     */
    fun consumeCorrection(
        rowIndexOf: (String) -> Int?,
        leadingRows: Int,
        beforePaddingPx: Int,
        visibleItems: List<VisibleChatItem>,
        viewportStartOffset: Int,
    ): ChatPlacement? {
        val anchors = pendingAnchors
        pendingAnchors = emptyList()
        if (anchors.isEmpty() || capturedGestureGen != gestureGen) return null
        val (anchor, placement) = resolveSurvivingAnchor(
            anchors = anchors,
            rowIndexOf = rowIndexOf,
            leadingRows = leadingRows,
            beforePaddingPx = beforePaddingPx,
        ) ?: return null
        val current = visibleItems.firstOrNull { it.key == anchor.key }
        if (current != null &&
            current.index == placement.index &&
            itemTopPx(current.offset, viewportStartOffset) == anchor.yPx
        ) {
            return null
        }
        return placement
    }

    /** Convenience overload consuming a correction against Compose [LazyListLayoutInfo]. */
    fun consumeCorrection(
        rowIndexOf: (String) -> Int?,
        leadingRows: Int,
        layoutInfo: LazyListLayoutInfo,
    ): ChatPlacement? = consumeCorrection(
        rowIndexOf = rowIndexOf,
        leadingRows = leadingRows,
        beforePaddingPx = layoutInfo.beforeContentPadding,
        visibleItems = layoutInfo.visibleItemsInfo.map { VisibleChatItem(it.index, it.key, it.offset, it.size) },
        viewportStartOffset = layoutInfo.viewportStartOffset,
    )

    /** Clears pending anchors (e.g., on session switch or when returning to tail follow). */
    fun clear() {
        pendingAnchors = emptyList()
    }
}
