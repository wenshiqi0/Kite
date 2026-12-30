package io.github.wenshiqi0.kite.ui

import android.view.ViewTreeObserver
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.layout.LazyLayoutCacheWindow
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Constraints
import kotlin.math.abs
import kotlin.math.roundToInt

// On a direction change Compose can reuse a prefetched, never-placed AndroidView
// with the previous message's measured height. Cache only rows already displayed.
@OptIn(ExperimentalFoundationApi::class)
internal val ChatHistoryCacheWindow = LazyLayoutCacheWindow(aheadFraction = 0f, behindFraction = .5f)

/**
 * Resolves viewport resizing (exact 0.5 px settled pin, nonzero lag preservation across height &
 * width reflows) and signed detached anchor restoration (exact key-based measure placement +
 * synchronous pre-paint `OnPreDrawListener` `dispatchRawDelta` settle for unmeasured predecessors
 * and width reflows so zero drifted frames are ever painted, §5.8 Items 1 & 2).
 */
@Composable
internal fun ChatViewport(
    state: LazyListState,
    context: String,
    following: () -> Boolean,
    modifier: Modifier = Modifier,
    anchorCorrection: (() -> ChatPlacement?)? = null,
    itemKeyAt: ((Int) -> Any?)? = null,
    anchorEpoch: Any? = null,
    content: @Composable BoxScope.() -> Unit,
) {
    val previous = remember(state, context) { ViewportMeasure() }
    val currentFollowing = rememberUpdatedState(following)
    val currentAnchorCorrection = rememberUpdatedState(anchorCorrection)
    val currentItemKeyAt = rememberUpdatedState(itemKeyAt)
    val anchorEpochState = remember(state, context) { mutableStateOf<Any?>(anchorEpoch) }
    if (anchorEpochState.value != anchorEpoch) {
        anchorEpochState.value = anchorEpoch
    }
    val density = LocalDensity.current.density
    val spacingPx = (CHAT_ROW_SPACING_DP * density).roundToInt()
    val view = LocalView.current

    // Ensure Compose runs measureAndLayout() during ViewRootImpl.performMeasure() (BEFORE
    // dispatchOnPreDraw / dispatchOnDraw) whenever detached timeline epoch changes, so
    // OnPreDrawListener settles unmeasured predecessors before any frame paints (§5.8 Item 1).
    SideEffect {
        if (previous.lastObservedEpoch != anchorEpoch) {
            previous.lastObservedEpoch = anchorEpoch
            if (!currentFollowing.value() && currentAnchorCorrection.value != null) {
                view.requestLayout()
            }
        }
    }

    // Synchronous pre-paint settlement (`OnPreDrawListener` runs AFTER Compose's measureAndLayout()
    // finishes so `dispatchRawDelta` is 100% legal, and BEFORE `performDraw()` / `OnDrawListener`,
    // returning `false` when adjusted so zero drifted frames are ever painted, §5.8 Item 1).
    DisposableEffect(view, state, context, density) {
        val listener = ViewTreeObserver.OnPreDrawListener {
            if (state.isScrollInProgress || previous.preDrawCancelsInRow >= 3) {
                previous.clearPreDraw()
                return@OnPreDrawListener true
            }
            val followingNow = currentFollowing.value()

            // 1. Attached resize settled pin: absorb any post-width-reflow residual before paint.
            if (followingNow && previous.pendingResizePinToBottom) {
                val layout = state.layoutInfo
                val last = layout.visibleItemsInfo.lastOrNull()
                if (layout.totalItemsCount > 0) {
                    if (last == null || last.index < layout.totalItemsCount - 1) {
                        previous.preDrawCancelsInRow += 1
                        state.requestScrollToItem(layout.totalItemsCount - 1)
                        return@OnPreDrawListener false
                    }
                    previous.pendingResizePinToBottom = false
                    val overflow = last.offset + last.size + layout.afterContentPadding - layout.viewportEndOffset
                    if (overflow > 0) {
                        val consumed = state.dispatchRawDelta(overflow.toFloat())
                        if (abs(consumed) >= 0.5f) {
                            previous.preDrawCancelsInRow += 1
                            return@OnPreDrawListener false
                        }
                    }
                } else {
                    previous.pendingResizePinToBottom = false
                }
                previous.preDrawCancelsInRow = 0
                return@OnPreDrawListener true
            }

            // 2. Attached resize nonzero chase lag L preservation across width/height reflows before paint.
            val pendingResizeLag = previous.pendingResizeLagPx
            if (followingNow && pendingResizeLag != null) {
                val layout = state.layoutInfo
                val last = layout.visibleItemsInfo.lastOrNull()
                val tailPx = last?.let {
                    chatTailMeasurementPx(
                        it.index,
                        layout.totalItemsCount,
                        it.offset + it.size,
                        layout.viewportEndOffset,
                        layout.afterContentPadding,
                        density,
                    ).tailDistancePx
                }
                if (tailPx != null) {
                    previous.pendingResizeLagPx = null
                    val deltaPx = tailPx - pendingResizeLag
                    if (deltaPx != 0) {
                        val consumed = state.dispatchRawDelta(deltaPx.toFloat())
                        if (abs(consumed) >= 0.5f) {
                            previous.preDrawCancelsInRow += 1
                            return@OnPreDrawListener false
                        }
                    }
                } else if (layout.totalItemsCount > 0) {
                    previous.preDrawCancelsInRow += 1
                    state.requestScrollToItem(layout.totalItemsCount - 1)
                    return@OnPreDrawListener false
                } else {
                    previous.pendingResizeLagPx = null
                }
                previous.preDrawCancelsInRow = 0
                return@OnPreDrawListener true
            }

            // 3. Detached anchor pre-paint verification & settle (0-frame drift even if a
            //    predecessor was unmeasured or grew after its cached height was recorded, §5.8).
            if (!followingNow && previous.needsPreDrawAnchorSettle) {
                val placement = currentAnchorCorrection.value?.invoke()
                if (placement != null) {
                    if (placement.scrollOffset < 0) {
                        val signedDelta = placement.signedDeltaPx
                        if (signedDelta != null && signedDelta != 0) {
                            previous.needsPreDrawAnchorSettle = false
                            val consumed = state.dispatchRawDelta((-signedDelta).toFloat())
                            if (abs(consumed) >= 0.5f) {
                                previous.preDrawCancelsInRow += 1
                                return@OnPreDrawListener false
                            }
                        } else if (placement.index >= 0) {
                            previous.preDrawCancelsInRow += 1
                            state.requestScrollToItem(placement.index, 0)
                            return@OnPreDrawListener false
                        } else {
                            previous.needsPreDrawAnchorSettle = false
                        }
                    } else {
                        previous.needsPreDrawAnchorSettle = false
                        val safeIndex = placement.index.coerceAtLeast(0)
                        val safeOffset = placement.scrollOffset.coerceAtLeast(0)
                        if (state.firstVisibleItemIndex != safeIndex || state.firstVisibleItemScrollOffset != safeOffset) {
                            previous.preDrawCancelsInRow += 1
                            state.requestScrollToItem(safeIndex, safeOffset)
                            return@OnPreDrawListener false
                        }
                    }
                } else {
                    previous.needsPreDrawAnchorSettle = false
                }
                previous.preDrawCancelsInRow = 0
                return@OnPreDrawListener true
            }

            previous.preDrawCancelsInRow = 0
            true
        }
        val observer = view.viewTreeObserver
        observer.addOnPreDrawListener(listener)
        onDispose {
            if (observer.isAlive) {
                observer.removeOnPreDrawListener(listener)
            } else if (view.viewTreeObserver.isAlive) {
                view.viewTreeObserver.removeOnPreDrawListener(listener)
            }
        }
    }

    Box(
        modifier.layout { measurable, constraints ->
            @Suppress("UNUSED_VARIABLE")
            val observedEpoch = anchorEpochState.value
            val prevConstraints = previous.constraints
            val heightChanged = prevConstraints != null && prevConstraints.maxHeight != constraints.maxHeight
            val widthChanged = prevConstraints != null && prevConstraints.maxWidth != constraints.maxWidth
            val resized = heightChanged || widthChanged
            val deltaHeightPx = if (prevConstraints != null &&
                constraints.maxHeight != Constraints.Infinity &&
                prevConstraints.maxHeight != Constraints.Infinity
            ) {
                constraints.maxHeight - prevConstraints.maxHeight
            } else {
                0
            }
            previous.constraints = constraints
            val correction = currentAnchorCorrection.value
            // Scroll state must not subscribe measurement to the layout it produces.
            if (constraints.maxHeight > 0 && (resized || correction != null)) {
                Snapshot.withoutReadObservation {
                    val layoutInfo = state.layoutInfo
                    if (widthChanged) {
                        // Invalidate all cached row heights on width changes so stale pre-reflow
                        // heights can never produce wrong anchor or resize placements (§5.8).
                        previous.itemSizesByKey.clear()
                    } else {
                        for (item in layoutInfo.visibleItemsInfo) {
                            if (item.size > 0) {
                                previous.itemSizesByKey[item.key] = item.size
                            }
                        }
                    }
                    // Stable-key lookup ONLY (never fall back to index-based previous occupant, §5.8 Item 2).
                    fun resolveMeasuredRowHeightPx(idx: Int): Int? {
                        val key = currentItemKeyAt.value?.invoke(idx) ?: return null
                        return previous.itemSizesByKey[key]
                            ?: if (!widthChanged) layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }?.size else null
                    }
                    if (state.isScrollInProgress) {
                        previous.lastClampGuard = null
                        previous.clearPreDraw()
                    } else if (currentFollowing.value()) {
                        previous.lastClampGuard = null
                        previous.needsPreDrawAnchorSettle = false
                        if (resized) {
                            val lastIdx = layoutInfo.totalItemsCount - 1
                            val lastItem = layoutInfo.visibleItemsInfo.lastOrNull()
                            val tailMeasurement = lastItem?.let {
                                chatTailMeasurementPx(
                                    lastIndex = it.index,
                                    totalItems = layoutInfo.totalItemsCount,
                                    lastBottomPx = it.offset + it.size,
                                    viewportEndPx = layoutInfo.viewportEndOffset,
                                    afterPaddingPx = layoutInfo.afterContentPadding,
                                    density = density,
                                )
                            }
                            val overflowPx = tailMeasurement?.tailDistancePx ?: Int.MAX_VALUE
                            // §5.8: Spec arrival tolerance is 0.5 px (never snap 1–2 px lag).
                            if (lastIdx >= 0 && overflowPx <= CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX) {
                                previous.pendingResizeLagPx = null
                                state.requestScrollToItem(lastIdx)
                                if (widthChanged) {
                                    previous.pendingResizePinToBottom = true
                                }
                            } else {
                                previous.pendingResizePinToBottom = false
                                if (deltaHeightPx != 0) {
                                    val result = normalizeSignedPlacement(
                                        index = state.firstVisibleItemIndex,
                                        signedOffset = state.firstVisibleItemScrollOffset - deltaHeightPx,
                                        spacingPx = spacingPx,
                                        sizeAt = ::resolveMeasuredRowHeightPx,
                                    )
                                    if (result.exact) {
                                        state.requestScrollToItem(result.placement.index, result.placement.scrollOffset)
                                    }
                                }
                                // Always verify exact pre-resize nonzero chase lag L synchronously in
                                // OnPreDrawListener (0-cost no-op if already exact; corrects any width
                                // reflow or stale cached predecessor height before paint).
                                if (tailMeasurement?.tailDistancePx != null) {
                                    previous.pendingResizeLagPx = tailMeasurement.tailDistancePx
                                }
                            }
                        }
                    } else if (correction != null) {
                        previous.pendingResizeLagPx = null
                        previous.pendingResizePinToBottom = false
                        val placement = correction()
                        if (placement != null) {
                            val currentIdx = state.firstVisibleItemIndex
                            val currentOff = state.firstVisibleItemScrollOffset
                            // Always arm pre-paint verification so stale cached predecessor heights
                            // (e.g. same-key content growth before anchor deletion) never cause drift.
                            previous.needsPreDrawAnchorSettle = true
                            if (placement.scrollOffset < 0) {
                                // Only walk backward using EXACT stable-key measured predecessor heights.
                                val normalized = normalizeSignedPlacement(
                                    index = placement.index,
                                    signedOffset = placement.scrollOffset,
                                    spacingPx = spacingPx,
                                    sizeAt = ::resolveMeasuredRowHeightPx,
                                )
                                if (normalized.exact) {
                                    val target = normalized.placement
                                    val guard = ViewportClampGuard(target.index, target.scrollOffset, currentIdx, currentOff, layoutInfo.totalItemsCount)
                                    if ((currentIdx != target.index || currentOff != target.scrollOffset) && previous.lastClampGuard != guard) {
                                        previous.lastClampGuard = guard
                                        state.requestScrollToItem(target.index, target.scrollOffset)
                                    }
                                }
                            } else {
                                val safeIndex = placement.index.coerceAtLeast(0)
                                val safeOffset = placement.scrollOffset.coerceAtLeast(0)
                                val guard = ViewportClampGuard(safeIndex, safeOffset, currentIdx, currentOff, layoutInfo.totalItemsCount)
                                if ((currentIdx != safeIndex || currentOff != safeOffset) && previous.lastClampGuard != guard) {
                                    previous.lastClampGuard = guard
                                    state.requestScrollToItem(safeIndex, safeOffset)
                                }
                            }
                        } else {
                            previous.lastClampGuard = null
                            previous.needsPreDrawAnchorSettle = false
                        }
                    }
                }
            }
            val placeable = measurable.measure(constraints)
            layout(placeable.width, placeable.height) { placeable.place(0, 0) }
        },
        content = content,
    )
}

internal data class NormalizedSignedPlacement(
    val placement: ChatPlacement,
    val exact: Boolean,
)

/**
 * Converts a signed `(index, signedOffset)` placement into a non-negative `requestScrollToItem`
 * placement using ONLY exact stable-key measured predecessor heights from [sizeAt] (never guessing
 * unmeasured heights, §5.8). Returns `exact = false` if any required predecessor is unmeasured.
 */
internal fun normalizeSignedPlacement(
    index: Int,
    signedOffset: Int,
    spacingPx: Int,
    sizeAt: (Int) -> Int?,
): NormalizedSignedPlacement {
    var idx = index.coerceAtLeast(0)
    var off = signedOffset
    while (off < 0 && idx > 0) {
        val prevIdx = idx - 1
        val prevSize = sizeAt(prevIdx)?.takeIf { it > 0 }
            ?: return NormalizedSignedPlacement(ChatPlacement(idx, 0), exact = false)
        idx = prevIdx
        off += prevSize + spacingPx
    }
    return NormalizedSignedPlacement(ChatPlacement(idx, off.coerceAtLeast(0)), exact = off >= 0)
}

private data class ViewportClampGuard(
    val targetIndex: Int,
    val targetOffset: Int,
    val currentIndex: Int,
    val currentOffset: Int,
    val totalItems: Int,
)

private class ViewportMeasure {
    var constraints: Constraints? = null
    var lastClampGuard: ViewportClampGuard? = null
    val itemSizesByKey = HashMap<Any, Int>()
    var lastObservedEpoch: Any? = null
    var pendingResizeLagPx: Int? = null
    var pendingResizePinToBottom: Boolean = false
    var needsPreDrawAnchorSettle: Boolean = false
    var preDrawCancelsInRow: Int = 0

    fun clearPreDraw() {
        pendingResizeLagPx = null
        pendingResizePinToBottom = false
        needsPreDrawAnchorSettle = false
        preDrawCancelsInRow = 0
    }
}
