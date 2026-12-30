package io.github.wenshiqi0.kite.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.exp
import kotlin.math.roundToInt

internal const val CHAT_ROW_SPACING_DP = 8f
internal const val CHAT_TAIL_SPACER_DP = 8f

// Unified cross-client §5.8 chat viewport constants (dp / ms / physical px).
internal const val CHAT_FOLLOW_ENTER_DP = 24f
internal const val CHAT_FOLLOW_LEAVE_DP = 48f
internal const val CHAT_FOLLOW_TAU_MS = 64.0
internal const val CHAT_FOLLOW_MAX_ERROR_DP = 96.0
internal const val CHAT_FOLLOW_MAX_DT_MS = 100.0 / 3.0 // 33⅓ ms
internal const val CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX = 0.5f
internal const val CHAT_EXPLICIT_RETURN_DURATION_MS = 180
internal const val CHAT_EXPLICIT_RETURN_MAX_DISTANCE_DP = 320f
internal const val CHAT_DISCRETE_INPUT_IDLE_MS = 80L

/** Interior row overflow is only a lower bound, never a measurement of the tail. */
internal data class ChatTailMeasurement(
    val lowerBoundDp: Float,
    val tailDistanceDp: Float?,
    val valid: Boolean = true,
    val tailDistancePx: Int? = null,
) {
    fun canResumeFollow(scrolling: Boolean, canForward: Boolean): Boolean =
        valid && !scrolling && !canForward && tailDistanceDp?.let { it <= CHAT_FOLLOW_ENTER_DP } == true

    /**
     * Exact physical-pixel check (§5.8 Minor fix): compares integer `tailDistancePx >= 1` when
     * supplied (or rounded physical pixels `roundToInt(tail * density) >= 1`) so a real 1 px gap
     * at density 3 (0.33333334 dp -> 0.999939 px float product) never hides `回到最新`.
     */
    fun hasContentBelowFold(density: Float): Boolean {
        if (!valid) return false
        val px = tailDistancePx
        if (px != null) return px >= 1
        val safeDensity = density.coerceAtLeast(0.5f)
        val tail = tailDistanceDp
        return if (tail != null) {
            (tail * safeDensity).roundToInt() >= 1
        } else {
            true
        }
    }
}

internal fun chatTailMeasurement(
    lastIndex: Int,
    totalItems: Int,
    lastBottomDp: Float,
    viewportEndDp: Float,
    afterPaddingDp: Float,
    density: Float = 1f,
): ChatTailMeasurement {
    if (totalItems <= 0 || lastIndex !in 0 until totalItems) {
        return ChatTailMeasurement(0f, null, valid = false, tailDistancePx = null)
    }
    val lower = (lastBottomDp + afterPaddingDp - viewportEndDp).coerceAtLeast(0f)
    val tail = when {
        lastIndex == totalItems - 1 -> lower
        lastIndex == totalItems - 2 -> (lastBottomDp + afterPaddingDp + CHAT_ROW_SPACING_DP + CHAT_TAIL_SPACER_DP - viewportEndDp).coerceAtLeast(0f)
        else -> null
    }
    val tailPx = tail?.let { (it * density.coerceAtLeast(0.5f)).roundToInt().coerceAtLeast(0) }
    return ChatTailMeasurement(lower, tail, valid = true, tailDistancePx = tailPx)
}

/** Exact integer-pixel measurement overload avoiding float dp->px round-trip loss (§5.8). */
internal fun chatTailMeasurementPx(
    lastIndex: Int,
    totalItems: Int,
    lastBottomPx: Int,
    viewportEndPx: Int,
    afterPaddingPx: Int,
    density: Float,
): ChatTailMeasurement {
    if (totalItems <= 0 || lastIndex !in 0 until totalItems) {
        return ChatTailMeasurement(0f, null, valid = false, tailDistancePx = null)
    }
    val safeDensity = density.coerceAtLeast(0.5f)
    val lowerPx = (lastBottomPx + afterPaddingPx - viewportEndPx).coerceAtLeast(0)
    val tailPx = when {
        lastIndex == totalItems - 1 -> lowerPx
        lastIndex == totalItems - 2 -> {
            val spacerAndGapPx = ((CHAT_ROW_SPACING_DP + CHAT_TAIL_SPACER_DP) * safeDensity).roundToInt()
            (lowerPx + spacerAndGapPx).coerceAtLeast(0)
        }
        else -> null
    }
    return ChatTailMeasurement(
        lowerBoundDp = lowerPx / safeDensity,
        tailDistanceDp = tailPx?.let { it / safeDensity },
        valid = true,
        tailDistancePx = tailPx,
    )
}

/**
 * Pure §5.8 exponential smooth auto-follow advance in logical dp:
 * - `dt = clamp(elapsedMs, 0, 33⅓)`
 * - `advance = min(remainingDp, 96) * (1 - exp(-dt / 64))`
 * - Arrives cleanly when remaining physical error `<= 0.5 px` or under Reduced Motion.
 */
internal fun computeSmoothFollowAdvanceDp(
    remainingDp: Double,
    elapsedMs: Double,
    density: Float,
    reduceMotion: Boolean,
): Double {
    if (remainingDp <= 0.0) return 0.0
    val safeDensity = density.coerceAtLeast(0.5f).toDouble()
    val toleranceDp = CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX.toDouble() / safeDensity
    if (reduceMotion || remainingDp <= toleranceDp) return remainingDp
    val dt = elapsedMs.coerceIn(0.0, CHAT_FOLLOW_MAX_DT_MS)
    if (dt <= 0.0) return 0.0
    val advance = minOf(remainingDp, CHAT_FOLLOW_MAX_ERROR_DP) * (1.0 - exp(-dt / CHAT_FOLLOW_TAU_MS))
    val nextRemaining = remainingDp - advance
    return if (nextRemaining <= toleranceDp) remainingDp else minOf(remainingDp, advance)
}

/** Cubic ease-out `1 - (1 - t)^3` for §5.8 explicit short-distance return (`180 ms`). */
internal fun computeExplicitReturnProgress(elapsedMs: Double): Double {
    val t = (elapsedMs / CHAT_EXPLICIT_RETURN_DURATION_MS.toDouble()).coerceIn(0.0, 1.0)
    val inv = 1.0 - t
    return 1.0 - inv * inv * inv
}

/** Returns true when an explicit return should animate (`180 ms`) vs perform a single atomic jump. */
internal fun shouldUseSmoothExplicitReturn(
    tailDistanceDp: Float?,
    viewportHeightDp: Float,
    reduceMotion: Boolean,
): Boolean {
    if (reduceMotion || tailDistanceDp == null || tailDistanceDp <= 0f || viewportHeightDp <= 0f) return false
    val maxSmoothDp = minOf(CHAT_EXPLICIT_RETURN_MAX_DISTANCE_DP, viewportHeightDp)
    return tailDistanceDp <= maxSmoothDp
}

/** Immutable confirmed submission event emitted ONLY after prompt/answer succeeds (§5.8 F7). */
internal data class ConfirmedSubmissionEvent(
    val sequence: Long,
    val conversationContext: String,
    val initiatedNavigationGeneration: Long,
)

/**
 * Generation & context guard for delayed confirmed-send receipts (§5.8 F7).
 * Never hijacks scroll if the user switched conversations (including A->B->A) or manually
 * navigated while in flight.
 */
internal fun shouldApplyConfirmedSubmissionReturn(
    event: ConfirmedSubmissionEvent?,
    currentContext: String,
    currentNavigationGeneration: Long,
    lastHandledSequence: Long,
): Boolean {
    if (event == null || event.sequence <= lastHandledSequence) return false
    if (currentContext.isEmpty() || event.conversationContext != currentContext) return false
    return event.initiatedNavigationGeneration == currentNavigationGeneration
}

/**
 * Production coroutine coordinator for discrete wheel/keyboard `80 ms` idle gesture settle (§5.8 Blocker 3).
 * Never silently strands `discreteInputPendingEnd`: if a touch gesture takes over, promotes cleanly to
 * continuous gesture; if programmatic scroll intervened, cancels cleanly.
 */
internal class DiscreteGestureIdleCoordinator(
    private val scope: CoroutineScope,
    private val idleTimeoutMs: Long = CHAT_DISCRETE_INPUT_IDLE_MS,
) {
    private var job: Job? = null

    fun schedule(
        isContinuousTouchActive: () -> Boolean,
        isProgrammaticScroll: () -> Boolean,
        onPromoteToContinuous: () -> Unit,
        onIdleEnd: () -> Unit,
    ) {
        job?.cancel()
        job = scope.launch {
            delay(idleTimeoutMs)
            when {
                isProgrammaticScroll() -> Unit
                isContinuousTouchActive() -> onPromoteToContinuous()
                else -> onIdleEnd()
            }
        }
    }

    fun cancel() {
        job?.cancel()
        job = null
    }
}

/**
 * Production send-confirmation runner (§5.8 F7 & Blocker 6): captures `(context, navigationGeneration)`
 * before invoking [submit] and emits [ConfirmedSubmissionEvent] ONLY if [submit] succeeds.
 * Propagates `CancellationException` and real submission errors to `CoreController` (never swallows).
 */
internal suspend fun executeConfirmedSubmission(
    conversationContext: String,
    navigationGeneration: Long,
    nextSequence: () -> Long,
    submit: suspend () -> Boolean,
): ConfirmedSubmissionEvent? {
    if (conversationContext.isEmpty()) return null
    return if (submit()) ConfirmedSubmissionEvent(nextSequence(), conversationContext, navigationGeneration) else null
}

/** Dual-state viewport follow mode (§5.8). */
internal enum class ChatFollowMode {
    ATTACHED,
    DETACHED,
}

/**
 * Canonical cross-client §5.8 chat viewport follow state machine:
 * - Enter follow zone: `D <= 24 dp` (armed ONLY on genuine downward user scroll movement — passive
 *   layout contraction `D = 60 -> 20` during a gesture can NEVER arm eligibility, Blocker 2!).
 * - Leave follow zone: `D > 48 dp` (clears reattach eligibility immediately, including on passive
 *   movement `D = 20 -> 55 -> 35`; `24 < D <= 48` preserves current eligibility within a gesture).
 * - Zero-threshold immediate upward detach from `ATTACHED` (even `0.1 dp` inside `D <= 24`).
 * - Single-counted upward delta (no pre+post double counting, Blocker 1).
 * - Monotonic navigation generation delegate (surviving A->B->A recreation, Blocker 6).
 */
internal class ChatViewportFollowStateMachine(
    initialMode: ChatFollowMode = ChatFollowMode.ATTACHED,
    private val onAdvanceNavigationGeneration: (() -> Long)? = null,
    initialNavigationGeneration: Long = 0L,
) {
    var mode: ChatFollowMode = initialMode
        private set

    val isAttached: Boolean
        get() = mode == ChatFollowMode.ATTACHED

    var reattachEligible: Boolean = false
        private set

    var activeUserGesture: Boolean by mutableStateOf(false)
        private set

    var movedTowardLatestInGesture: Boolean = false
        private set

    var discreteInputPendingEnd: Boolean = false
        private set

    var navigationGeneration: Long = initialNavigationGeneration
        private set

    var latestButtonVisible: Boolean = false
        private set

    private fun advanceGeneration() {
        navigationGeneration = onAdvanceNavigationGeneration?.invoke() ?: (navigationGeneration + 1L)
    }

    /**
     * Immediate zero-threshold detach on ANY intentional upward user input BEFORE native movement (§5.8 F1).
     * Must be called ONCE per user scroll event (in `onPreScroll` or `onPreviewKeyEvent`, never double-counted).
     */
    fun onUpwardUserInput(
        deltaTowardOlderDp: Float = 0.1f,
        isDiscrete: Boolean = false,
        measurement: ChatTailMeasurement? = null,
        density: Float = 1f,
    ): Boolean {
        if (deltaTowardOlderDp <= 0f) return false
        val wasAttached = mode == ChatFollowMode.ATTACHED
        // Preserve directional hysteresis within ANY active gesture (touch or discrete 80ms wheel)
        // when already Detached with eligibility armed and remaining inside D <= 48 (§5.8 Blocker 1).
        val preserveInGestureHysteresis = !wasAttached &&
            activeUserGesture &&
            reattachEligible &&
            measurement != null &&
            measurement.valid &&
            measurement.tailDistanceDp != null &&
            (measurement.tailDistanceDp + deltaTowardOlderDp) <= CHAT_FOLLOW_LEAVE_DP
        mode = ChatFollowMode.DETACHED
        activeUserGesture = true
        discreteInputPendingEnd = isDiscrete
        if (!preserveInGestureHysteresis) {
            reattachEligible = false
            movedTowardLatestInGesture = false
        }
        advanceGeneration()
        if (measurement != null) {
            updateLatestButton(measurement, density)
        }
        return wasAttached
    }

    /**
     * Records intentional downward user scroll movement toward latest messages (§5.8 F2).
     * Call on genuine user downward movement (`onPostScroll` consumed < 0, or discrete PageDown/wheel)
     * with the resulting measured tail distance — this is the ONLY path that arms `reattachEligible`.
     */
    fun onDownwardUserInput(
        deltaTowardLatestDp: Float,
        measurement: ChatTailMeasurement? = null,
        density: Float = 1f,
        isDiscrete: Boolean = false,
        armEligibilityFromMeasurement: Boolean = true,
    ) {
        if (deltaTowardLatestDp <= 0f) return
        activeUserGesture = true
        movedTowardLatestInGesture = true
        discreteInputPendingEnd = isDiscrete
        advanceGeneration()
        if (measurement != null && measurement.valid) {
            if (mode == ChatFollowMode.DETACHED) {
                val d = measurement.tailDistanceDp
                when {
                    d == null || d > CHAT_FOLLOW_LEAVE_DP -> reattachEligible = false
                    armEligibilityFromMeasurement && d <= CHAT_FOLLOW_ENTER_DP -> reattachEligible = true
                }
            }
            updateLatestButton(measurement, density)
        }
    }

    /** Called when a continuous touch takes over while a discrete wheel/key 80ms timer was pending (§5.8 Blocker 3). */
    fun promoteDiscreteToContinuousGesture() {
        discreteInputPendingEnd = false
    }

    /** Immediate detach on text selection, inspection, find jump, turn jump, or load-older navigation. */
    fun onManualDetach() {
        mode = ChatFollowMode.DETACHED
        reattachEligible = false
        activeUserGesture = false
        movedTowardLatestInGesture = false
        discreteInputPendingEnd = false
        advanceGeneration()
    }

    /** Marks a programmatic scroll (find/turn jump, prepend anchor restore, auto-follow) so it never triggers reattach. */
    fun onProgrammaticNavigation() {
        activeUserGesture = false
        movedTowardLatestInGesture = false
        reattachEligible = false
        discreteInputPendingEnd = false
    }

    /**
     * Observes layout geometry on every scroll/layout frame.
     * Passive layout contraction (`D = 60 -> 20`) can NEVER arm `reattachEligible` (Blocker 2);
     * passive growth (`D > 48` or unmeasured tail) immediately clears `reattachEligible`.
     */
    fun observeLayout(
        measurement: ChatTailMeasurement?,
        isUserScrolling: Boolean,
        hasEntries: Boolean,
        density: Float = 1f,
        programmaticScroll: Boolean = false,
        overscrollBounce: Boolean = false,
    ): Boolean {
        if (programmaticScroll) {
            updateLatestButton(measurement, density)
            return false
        }

        if (mode == ChatFollowMode.ATTACHED) {
            reattachEligible = false
            latestButtonVisible = false
            if (!isUserScrolling && !discreteInputPendingEnd) {
                activeUserGesture = false
                movedTowardLatestInGesture = false
            }
            return false
        }

        // Detached: passive observation can ONLY clear eligibility (never arm from passive shrink!).
        if (overscrollBounce) {
            reattachEligible = false
        } else if (measurement != null && measurement.valid) {
            val d = measurement.tailDistanceDp
            if (d == null || d > CHAT_FOLLOW_LEAVE_DP) {
                reattachEligible = false
            }
        }

        var reattached = false
        if (activeUserGesture && !isUserScrolling && !discreteInputPendingEnd) {
            reattached = finishUserGesture(measurement, hasEntries, overscrollBounce)
        }

        updateLatestButton(measurement, density)
        return reattached
    }

    /**
     * Completes a user gesture (native drag/fling end, or 80 ms quiet timeout after discrete wheel/keyboard input).
     * Returns `true` iff the state machine transitioned `DETACHED -> ATTACHED`.
     */
    fun onUserGestureEnded(
        measurement: ChatTailMeasurement?,
        hasEntries: Boolean,
        density: Float = 1f,
        overscrollBounce: Boolean = false,
    ): Boolean {
        discreteInputPendingEnd = false
        val reattached = finishUserGesture(measurement, hasEntries, overscrollBounce)
        updateLatestButton(measurement, density)
        return reattached
    }

    /** Explicit `回到最新` click or confirmed send submission (already checked by generation guard). */
    fun onExplicitReturnToLatest() {
        mode = ChatFollowMode.ATTACHED
        reattachEligible = false
        activeUserGesture = false
        movedTowardLatestInGesture = false
        discreteInputPendingEnd = false
        latestButtonVisible = false
    }

    /** Resets cleanly on conversation switch (`Attached`, aligned to bottom). */
    fun resetForConversation() {
        mode = ChatFollowMode.ATTACHED
        reattachEligible = false
        activeUserGesture = false
        movedTowardLatestInGesture = false
        discreteInputPendingEnd = false
        latestButtonVisible = false
        advanceGeneration()
    }

    private fun finishUserGesture(
        measurement: ChatTailMeasurement?,
        hasEntries: Boolean,
        overscrollBounce: Boolean,
    ): Boolean {
        if (mode != ChatFollowMode.DETACHED) {
            activeUserGesture = false
            movedTowardLatestInGesture = false
            reattachEligible = false
            return false
        }
        val d = measurement?.takeIf { it.valid }?.tailDistanceDp
        if (overscrollBounce || d == null || d > CHAT_FOLLOW_LEAVE_DP) {
            reattachEligible = false
        }
        val canAttach = activeUserGesture &&
            !overscrollBounce &&
            movedTowardLatestInGesture &&
            reattachEligible &&
            hasEntries &&
            d != null &&
            d <= CHAT_FOLLOW_LEAVE_DP

        activeUserGesture = false
        movedTowardLatestInGesture = false
        reattachEligible = false

        if (canAttach) {
            mode = ChatFollowMode.ATTACHED
            latestButtonVisible = false
            return true
        }
        return false
    }

    private fun updateLatestButton(measurement: ChatTailMeasurement?, density: Float) {
        if (mode == ChatFollowMode.ATTACHED) {
            latestButtonVisible = false
            return
        }
        if (measurement == null || !measurement.valid) {
            return
        }
        latestButtonVisible = measurement.hasContentBelowFold(density)
    }
}

/** Legacy compatibility data holder used by snapshotFlow observers in KiteWorkspace. */
internal data class ChatTailSample(
    val following: Boolean,
    val scrolling: Boolean,
    val touching: Boolean,
    val dragging: Boolean,
    val canForward: Boolean,
    val measurement: ChatTailMeasurement?,
)

internal fun shouldShowLatestIndicator(
    followTail: Boolean,
    previousVisible: Boolean,
    tailDistanceDp: Float?,
    lowerBoundDp: Float = 0f,
    density: Float = 1f,
    measurementValid: Boolean = true,
): Boolean {
    if (followTail) return false
    if (!measurementValid) return previousVisible
    val safeDensity = density.coerceAtLeast(0.5f)
    return if (tailDistanceDp != null) {
        (tailDistanceDp * safeDensity).roundToInt() >= 1
    } else {
        (lowerBoundDp * safeDensity).roundToInt() >= 1 || previousVisible
    }
}

class ChatTailMargin {
    companion object {
        const val ENTER_DP = CHAT_FOLLOW_ENTER_DP
        const val LEAVE_DP = CHAT_FOLLOW_LEAVE_DP
        const val SHOW_DP = CHAT_FOLLOW_LEAVE_DP
        const val HIDE_DP = CHAT_FOLLOW_ENTER_DP
    }

    var distanceDp: Float = 0f
        private set
    var visible: Boolean = false
        private set

    fun scrolled(earlierDp: Float, density: Float = 1f) {
        distanceDp = (distanceDp + earlierDp).coerceAtLeast(0f)
        if ((distanceDp * density.coerceAtLeast(0.5f)).roundToInt() >= 1) visible = true
    }

    internal fun observe(measurement: ChatTailMeasurement, density: Float = 1f) {
        if (!measurement.valid) return
        val tail = measurement.tailDistanceDp
        if (tail != null) {
            observeTail(tail, density)
        } else {
            distanceDp = maxOf(distanceDp, measurement.lowerBoundDp)
            visible = true
        }
    }

    fun observeTail(distance: Float, density: Float = 1f) {
        distanceDp = distance.coerceAtLeast(0f)
        visible = (distanceDp * density.coerceAtLeast(0.5f)).roundToInt() >= 1
    }

    fun reset() {
        distanceDp = 0f
        visible = false
    }
}

internal class ChatTailFollowGate {
    private val machine = ChatViewportFollowStateMachine()

    fun onProgrammaticNavigation() {
        machine.onProgrammaticNavigation()
    }

    fun observe(
        following: Boolean,
        scrolling: Boolean,
        canForward: Boolean,
        measurement: ChatTailMeasurement?,
        hasEntries: Boolean,
        programmaticScroll: Boolean = false,
        movedTowardLatest: Boolean = false,
        density: Float = 1f,
    ): Boolean {
        if (following) {
            if (!machine.isAttached) machine.onExplicitReturnToLatest()
            return false
        }
        if (machine.isAttached) {
            machine.onManualDetach()
        }
        if (programmaticScroll) {
            machine.onProgrammaticNavigation()
            return false
        }
        if (scrolling && movedTowardLatest) {
            machine.onDownwardUserInput(1f, measurement, density)
        }
        return machine.observeLayout(
            measurement = measurement,
            isUserScrolling = scrolling,
            hasEntries = hasEntries,
            density = density,
            programmaticScroll = programmaticScroll,
        )
    }

    fun reset() {
        machine.resetForConversation()
    }
}
