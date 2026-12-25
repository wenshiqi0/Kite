package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.layout.LazyLayoutCacheWindow
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.unit.Constraints

// On a direction change Compose can reuse a prefetched, never-placed AndroidView
// with the previous message's measured height. Cache only rows already displayed.
@OptIn(ExperimentalFoundationApi::class)
internal val ChatHistoryCacheWindow = LazyLayoutCacheWindow(aheadFraction = 0f, behindFraction = .5f)

/** Resolve viewport resizing, tail follow, and optional one-shot anchor correction before drawing. */
@Composable
internal fun ChatViewport(
    state: LazyListState,
    context: String,
    following: () -> Boolean,
    modifier: Modifier = Modifier,
    anchorCorrection: (() -> ChatPlacement?)? = null,
    content: @Composable BoxScope.() -> Unit,
) {
    val previous = remember(state, context) { ViewportMeasure() }
    val currentFollowing = rememberUpdatedState(following)
    val currentAnchorCorrection = rememberUpdatedState(anchorCorrection)
    Box(
        modifier.layout { measurable, constraints ->
            val resized = previous.constraints?.let {
                it.maxHeight != constraints.maxHeight || it.maxWidth != constraints.maxWidth
            } == true
            previous.constraints = constraints
            val correction = currentAnchorCorrection.value
            // Scroll state must not subscribe measurement to the layout it produces.
            if (constraints.maxHeight > 0 && (resized || correction != null)) {
                Snapshot.withoutReadObservation {
                    if (!state.isScrollInProgress) {
                        if (currentFollowing.value()) {
                            if (resized) {
                                val last = state.layoutInfo.totalItemsCount - 1
                                if (last >= 0) state.requestScrollToItem(last)
                            }
                        } else if (correction != null) {
                            val placement = correction()
                            if (placement != null) {
                                state.requestScrollToItem(placement.index, placement.scrollOffset)
                            }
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

private class ViewportMeasure {
    var constraints: Constraints? = null
}
