package io.github.wenshiqi0.kite.ui

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/**
 * Unit tests for docs/spec/client-interaction.md §5.8 (F1–F3, F5–F8):
 * 24/48 dp follow-zone hysteresis, zero-threshold immediate upward detach,
 * transient non-scrollability isolation, 64 ms smooth follow math,
 * explicit 180 ms cubic ease-out return, confirmed-send generation guard,
 * and Reduced Motion switching.
 */
class ChatTailMarginTest {
    private fun tailAt(distanceDp: Float): ChatTailMeasurement =
        chatTailMeasurement(101, 102, 590f + distanceDp, 600f, 10f)

    @Test
    fun f1_zeroThresholdUpwardInputDetachesImmediatelyEvenInsideFollowZone() {
        // Attached at D=0: even 0.1 dp upward input immediately detaches.
        val machine = ChatViewportFollowStateMachine(ChatFollowMode.ATTACHED)
        assertTrue(machine.isAttached)
        assertTrue(machine.onUpwardUserInput(deltaTowardOlderDp = 0.1f, isDiscrete = false, measurement = tailAt(0.1f)))
        assertFalse("0.1 dp upward drag inside D <= 24 must detach immediately", machine.isAttached)
        assertFalse(machine.reattachEligible)
        assertFalse(machine.onUserGestureEnded(tailAt(0.1f), hasEntries = true))
        assertFalse("Releasing at D=0.1 after upward drag must stay Detached", machine.isAttached)

        // Discrete keyboard/wheel upward input (PageUp / ↑ / Home) from Attached at D=12 detaches immediately.
        machine.onExplicitReturnToLatest()
        assertTrue(machine.isAttached)
        val genBefore = machine.navigationGeneration
        assertTrue(machine.onUpwardUserInput(deltaTowardOlderDp = 0.1f, isDiscrete = true, measurement = tailAt(12f)))
        assertFalse(machine.isAttached)
        assertTrue("Upward detach must advance navigationGeneration", machine.navigationGeneration > genBefore)

        // Manual detach (selection / inspection / find jump) and downward manual scroll also advance generation.
        machine.onExplicitReturnToLatest()
        val gen2 = machine.navigationGeneration
        machine.onManualDetach()
        assertFalse(machine.isAttached)
        assertTrue(machine.navigationGeneration > gen2)
        val gen3 = machine.navigationGeneration
        machine.onDownwardUserInput(deltaTowardLatestDp = 30f, measurement = tailAt(80f))
        assertTrue("Downward manual scroll must also advance navigationGeneration", machine.navigationGeneration > gen3)
    }

    @Test
    fun f2_directionalHysteresisBoundaries23_99_24_24_01_48_48_01AndDiscrete80msSettle() {
        // 1. Scrolling down to 24.01 dp NEVER arms reattach eligibility.
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(50f, measurement = tailAt(24.01f))
            assertFalse("D=24.01 must NOT arm reattachEligible", m.reattachEligible)
            assertFalse(m.onUserGestureEnded(tailAt(24.01f), hasEntries = true))
            assertFalse(m.isAttached)
        }

        // 2. Scrolling down to exact 24.00 dp arms eligibility and reattaches on gesture end.
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(50f, measurement = tailAt(24.0f))
            assertTrue("D=24.0 must arm reattachEligible", m.reattachEligible)
            assertTrue(m.onUserGestureEnded(tailAt(24.0f), hasEntries = true))
            assertTrue(m.isAttached)
        }

        // 3. Scrolling down to 23.99 dp then pulling back inside same gesture to 48.00 dp PRESERVES eligibility and reattaches!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(80f, measurement = tailAt(23.99f))
            assertTrue(m.reattachEligible)
            // Pull back inside same non-discrete gesture to 48.00 dp (24 < 48.00 <= 48 preserves eligibility).
            m.onUpwardUserInput(deltaTowardOlderDp = 24.01f, isDiscrete = false, measurement = tailAt(23.99f))
            assertFalse(m.observeLayout(tailAt(48.0f), isUserScrolling = true, hasEntries = true))
            assertTrue("D=48.0 inside same gesture must preserve reattachEligible", m.reattachEligible)
            assertTrue(m.onUserGestureEnded(tailAt(48.0f), hasEntries = true))
            assertTrue(m.isAttached)
        }

        // 4. Scrolling down to 23.99 dp then pulling back inside same gesture to 48.01 dp CLEARS eligibility -> stays Detached!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(80f, measurement = tailAt(23.99f))
            assertTrue(m.reattachEligible)
            m.onUpwardUserInput(deltaTowardOlderDp = 24.02f, isDiscrete = false, measurement = tailAt(23.99f))
            assertFalse(m.observeLayout(tailAt(48.01f), isUserScrolling = true, hasEntries = true))
            assertFalse("D=48.01 must clear reattachEligible", m.reattachEligible)
            assertFalse(m.onUserGestureEnded(tailAt(48.01f), hasEntries = true))
            assertFalse(m.isAttached)
        }

        // 5. Blocker 1: Single-counted upward reversal D=20 -> 35 (delta 15) MUST stay eligible
        //    for BOTH touch (isDiscrete = false) AND discrete wheel (isDiscrete = true) inside the active gesture!
        for (discrete in listOf(false, true)) {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(60f, measurement = tailAt(20f), isDiscrete = discrete)
            assertTrue("D=20 must arm eligibility (discrete=$discrete)", m.reattachEligible)
            assertTrue("activeUserGesture must stay true during gesture (discrete=$discrete)", m.activeUserGesture)
            // Single upward reversal delta of 15 dp from D=20 -> 35 <= 48 preserves eligibility.
            m.onUpwardUserInput(deltaTowardOlderDp = 15f, isDiscrete = discrete, measurement = tailAt(20f))
            assertFalse(m.observeLayout(tailAt(35f), isUserScrolling = !discrete, hasEntries = true))
            assertTrue("D=20->35 upward reversal must preserve reattachEligible (discrete=$discrete)", m.reattachEligible)
            assertTrue(m.onUserGestureEnded(tailAt(35f), hasEntries = true))
            assertTrue(m.isAttached)
            assertFalse("activeUserGesture must clear once gesture ends (discrete=$discrete)", m.activeUserGesture)

            // Reversing past D=48 (D=20 -> 49) MUST clear eligibility for both touch and discrete wheel!
            val mPast = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            mPast.onDownwardUserInput(60f, measurement = tailAt(20f), isDiscrete = discrete)
            assertTrue(mPast.reattachEligible)
            mPast.onUpwardUserInput(deltaTowardOlderDp = 29f, isDiscrete = discrete, measurement = tailAt(20f))
            assertFalse(mPast.observeLayout(tailAt(49f), isUserScrolling = !discrete, hasEntries = true))
            assertFalse("D=20->49 reversal past 48dp must clear eligibility (discrete=$discrete)", mPast.reattachEligible)
            assertFalse(mPast.onUserGestureEnded(tailAt(49f), hasEntries = true))
            assertFalse(mPast.isAttached)
        }

        // 5b. Blocker 2: Downward keyboard press without post-movement scroll progress MUST NOT arm eligibility!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.observeLayout(tailAt(20f), isUserScrolling = false, hasEntries = true)
            m.onDownwardUserInput(
                deltaTowardLatestDp = 1f,
                measurement = null,
                isDiscrete = true,
                armEligibilityFromMeasurement = false,
            )
            assertFalse("Pre-movement keyboard down without scroll progress must NOT arm eligibility (Blocker 2)", m.reattachEligible)
            assertFalse(m.onUserGestureEnded(tailAt(20f), hasEntries = true))
            assertFalse(m.isAttached)
        }

        // 5c. Blocker 3: Active discrete gesture while Attached sets activeUserGesture=true (gating auto-follow)
        //     and clears cleanly when the 80ms quiet window finishes!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.ATTACHED)
            m.onDownwardUserInput(10f, measurement = null, isDiscrete = true, armEligibilityFromMeasurement = false)
            assertTrue("Discrete input while Attached must keep activeUserGesture=true so auto-follow stays gated", m.activeUserGesture)
            assertTrue(m.discreteInputPendingEnd)
            assertFalse(m.onUserGestureEnded(tailAt(0f), hasEntries = true))
            assertFalse("80ms settle clears activeUserGesture so auto-follow resumes cleanly", m.activeUserGesture)
            assertTrue(m.isAttached)
        }

        // 6. Blocker 2: Passive contraction D=60 -> 20 during a gesture WITHOUT genuine downward progress MUST NOT arm eligibility!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(10f, measurement = tailAt(60f))
            assertFalse("D=60 must not arm eligibility", m.reattachEligible)
            // Passive layout contraction moves D from 60 -> 20 with no downward user movement.
            assertFalse(m.observeLayout(tailAt(20f), isUserScrolling = true, hasEntries = true))
            assertFalse("Passive contraction D=60->20 must NEVER arm eligibility (Blocker 2)", m.reattachEligible)
            assertFalse(m.onUserGestureEnded(tailAt(20f), hasEntries = true))
            assertFalse(m.isAttached)
        }

        // 7. Blocker 2b: Passive expansion D=20 -> 55 -> 35 clears eligibility upon exceeding 48!
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(40f, measurement = tailAt(20f))
            assertTrue(m.reattachEligible)
            assertFalse(m.observeLayout(tailAt(55f), isUserScrolling = true, hasEntries = true))
            assertFalse("Crossing D=55 > 48 must clear reattachEligible", m.reattachEligible)
            assertFalse(m.observeLayout(tailAt(35f), isUserScrolling = true, hasEntries = true))
            assertFalse(m.onUserGestureEnded(tailAt(35f), hasEntries = true))
            assertFalse(m.isAttached)
        }

        // 8. Blocker 3: Production DiscreteGestureIdleCoordinator real 80ms timer + promotion on touch takeover + cancel.
        runBlocking {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            val coord = DiscreteGestureIdleCoordinator(this, idleTimeoutMs = CHAT_DISCRETE_INPUT_IDLE_MS)
            m.onDownwardUserInput(40f, measurement = tailAt(10f), isDiscrete = true)
            assertTrue(m.discreteInputPendingEnd)
            var ended = false
            coord.schedule(
                isContinuousTouchActive = { false },
                isProgrammaticScroll = { false },
                onPromoteToContinuous = { m.promoteDiscreteToContinuousGesture() },
                onIdleEnd = { ended = m.onUserGestureEnded(tailAt(10f), hasEntries = true) },
            )
            delay(30)
            assertFalse("Before 80ms quiet window, discrete gesture must not have settled", ended)
            assertFalse(m.isAttached)
            delay(85)
            assertTrue("After 80ms quiet window, production timer settles and reattaches", ended)
            assertTrue(m.isAttached)
            assertFalse(m.discreteInputPendingEnd)

            // Touch takeover promotes discrete gesture instead of silently leaving discreteInputPendingEnd stuck!
            m.onUpwardUserInput(20f, isDiscrete = true, measurement = tailAt(20f))
            assertTrue(m.discreteInputPendingEnd)
            coord.schedule(
                isContinuousTouchActive = { true },
                isProgrammaticScroll = { false },
                onPromoteToContinuous = { m.promoteDiscreteToContinuousGesture() },
                onIdleEnd = { m.onUserGestureEnded(tailAt(20f), hasEntries = true) },
            )
            delay(105)
            assertFalse("Touch takeover must clear discreteInputPendingEnd (Blocker 3)", m.discreteInputPendingEnd)
        }

        // 9. Overscroll bounce and programmatic scroll NEVER reattach.
        run {
            val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
            m.onDownwardUserInput(40f, measurement = tailAt(10f))
            assertFalse(m.observeLayout(tailAt(0f), isUserScrolling = false, hasEntries = true, overscrollBounce = true))
            assertFalse(m.isAttached)

            m.onProgrammaticNavigation()
            assertFalse(m.observeLayout(tailAt(0f), isUserScrolling = false, hasEntries = true, programmaticScroll = true))
            assertFalse(m.observeLayout(tailAt(0f), isUserScrolling = false, hasEntries = true, programmaticScroll = false))
            assertFalse(m.isAttached)
        }
    }

    @Test
    fun f3_transientNonScrollabilityShrinkGrowthAndLatestButtonVisibility() {
        val m = ChatViewportFollowStateMachine(ChatFollowMode.DETACHED)
        val density = 3f

        // Detached with 120 dp content below fold -> latest pill visible.
        m.observeLayout(tailAt(120f), isUserScrolling = false, hasEntries = true, density = density)
        assertTrue(m.latestButtonVisible)
        assertFalse(m.isAttached)

        // Content shrinks so viewport becomes transiently non-scrollable (D = 0) -> pill hides, mode STAYS Detached!
        assertFalse(m.observeLayout(tailAt(0f), isUserScrolling = false, hasEntries = true, density = density))
        assertFalse("Latest pill hides when D < 1px", m.latestButtonVisible)
        assertFalse("Transient non-scrollability MUST NOT auto-reattach", m.isAttached)

        // Exact 1 physical px gap at density 3 (1 / 3f = 0.33333334 dp) MUST show latest pill (Minor fix).
        val onePx = chatTailMeasurementPx(101, 102, lastBottomPx = 1801, viewportEndPx = 1800, afterPaddingPx = 0, density = density)
        assertEquals(1, onePx.tailDistancePx)
        assertFalse(m.observeLayout(onePx, isUserScrolling = false, hasEntries = true, density = density))
        assertTrue("Exact 1 physical px gap at density 3 must keep latest pill visible", m.latestButtonVisible)
        assertFalse(m.isAttached)

        // New content arrives below fold (>= 1px -> 0.5dp * 3 = 1.5px >= 1px) -> stays Detached, pill reappears!
        assertFalse(m.observeLayout(tailAt(0.5f), isUserScrolling = false, hasEntries = true, density = density))
        assertTrue("Latest pill reappears when >= 1 physical px sits below fold", m.latestButtonVisible)
        assertFalse(m.isAttached)

        // Transient invalid layout frame preserves existing pill visibility without changing mode.
        val invalid = chatTailMeasurement(20, 0, 100f, 600f, 10f)
        assertFalse(invalid.valid)
        assertFalse(m.observeLayout(invalid, isUserScrolling = false, hasEntries = true, density = density))
        assertTrue("Invalid transient layout must preserve latestButtonVisible", m.latestButtonVisible)
        assertFalse(m.isAttached)

        // In Attached mode, a sudden > 48 dp content jump NEVER detaches!
        val attached = ChatViewportFollowStateMachine(ChatFollowMode.ATTACHED)
        attached.observeLayout(tailAt(320f), isUserScrolling = false, hasEntries = true, density = density)
        assertTrue("Passive growth > 48 dp while Attached must never detach", attached.isAttached)
        assertFalse(attached.latestButtonVisible)
    }

    @Test
    fun f5_smooth64msFollowCurveIsMonotonicZeroOvershootAndCappedAt96DpAnd33Ms() {
        val density = 3f
        // Check exact single-step values across 24 / 96 / 320 / 2,000 dp errors.
        val dt = 1000.0 / 60.0
        val factor = 1.0 - kotlin.math.exp(-dt / 64.0)
        assertEquals(24.0 * factor, computeSmoothFollowAdvanceDp(24.0, dt, density, reduceMotion = false), 1e-6)
        assertEquals(96.0 * factor, computeSmoothFollowAdvanceDp(96.0, dt, density, reduceMotion = false), 1e-6)
        assertEquals(96.0 * factor, computeSmoothFollowAdvanceDp(320.0, dt, density, reduceMotion = false), 1e-6)
        assertEquals(96.0 * factor, computeSmoothFollowAdvanceDp(2000.0, dt, density, reduceMotion = false), 1e-6)

        // Dropped frame (dt = 250ms) clamps dt to 33⅓ ms -> no teleport.
        val maxFactor = 1.0 - kotlin.math.exp(-(100.0 / 3.0) / 64.0)
        assertEquals(96.0 * maxFactor, computeSmoothFollowAdvanceDp(2000.0, 250.0, density, reduceMotion = false), 1e-6)

        // Blocker 5: Penultimate row measurable D = 36 dp advances exact 8.25 dp at 60 Hz (not 22.01 dp!).
        val penult = chatTailMeasurementPx(
            lastIndex = 100,
            totalItems = 102,
            lastBottomPx = (600 * 3) + (20 * 3), // 20 dp overflow + 16 dp spacing/spacer = 36 dp
            viewportEndPx = 600 * 3,
            afterPaddingPx = 0,
            density = 3f,
        )
        assertEquals(36f, penult.tailDistanceDp!!, 0.01f)
        val penultAdvance = computeSmoothFollowAdvanceDp(penult.tailDistanceDp!!.toDouble(), dt, density, reduceMotion = false)
        assertEquals(36.0 * factor, penultAdvance, 1e-3) // ~8.25 dp!
        assertTrue("Penultimate row D=36 dp must advance ~8.25 dp, not 22.01 dp (actual=$penultAdvance)", penultAdvance in 8.0..8.6)

        // Blocker 4: Signed negative scrollOffset (e.g. surviving neighbor at y=120 px with 30 px padding -> -90 px)
        // must be preserved with exact signedDeltaPx instead of clamping to 0!
        val survivingNeighbor = ChatAnchor(key = "message:row-1", yPx = 120)
        val placement = anchorCorrectionNeeded(
            anchor = survivingNeighbor,
            rowIndex = 0,
            leadingRows = 0,
            beforePaddingPx = 30,
            visibleItems = listOf(VisibleChatItem(index = 0, key = "message:row-1", offset = 30, size = 100)),
            viewportStartOffset = 0,
            userMoved = false,
        )
        assertNotNull(placement)
        assertEquals(-90, placement!!.scrollOffset)
        assertEquals("Signed pixel delta must preserve +90 px downward restoration (Blocker 4)", 90, placement.signedDeltaPx)
        // Measure-safe normalization converts (index=1, signedOffset=-90) using exact measured prev row height 150 + 24 -> (0, 84).
        val normalizedExact = normalizeSignedPlacement(index = 1, signedOffset = -90, spacingPx = 24, sizeAt = { if (it == 0) 150 else null })
        assertTrue("Measured predecessor must normalize with exact=true", normalizedExact.exact)
        assertEquals(ChatPlacement(0, 84), normalizedExact.placement)
        // Unmeasured predecessor MUST NOT substitute a guessed 100px fallback height (returns exact=false, Blocker 4).
        val normalizedUnmeasured = normalizeSignedPlacement(index = 1, signedOffset = -90, spacingPx = 24, sizeAt = { null })
        assertFalse("Unmeasured predecessor must return exact=false so post-measure dispatchRawDelta settles exact signedDeltaPx", normalizedUnmeasured.exact)

        // Simulate full monotonic convergence for 24, 96, 320, and 2,000 dp jumps.
        for (initialError in listOf(24.0, 96.0, 320.0, 2000.0)) {
            var remaining = initialError
            var frames = 0
            while (remaining > 0.0 && frames < 400) {
                val adv = computeSmoothFollowAdvanceDp(remaining, dt, density, reduceMotion = false)
                assertTrue("Advance must be strictly positive (error=$initialError frame=$frames)", adv > 0.0)
                assertTrue("Zero overshoot allowed (adv=$adv remaining=$remaining)", adv <= remaining + 1e-9)
                remaining -= adv
                frames++
            }
            assertEquals("Must settle cleanly to 0 residual for error=$initialError", 0.0, remaining, 1e-9)
            assertTrue("Smooth follow must animate over multiple frames for error=$initialError (frames=$frames)", frames >= 3)
        }
    }

    @Test
    fun f6_midAnimationCancelAndF8_reduceMotionSwitching() {
        val density = 3f
        val dt = 1000.0 / 60.0
        val machine = ChatViewportFollowStateMachine(ChatFollowMode.ATTACHED)
        var presented = 0.0
        val target = 320.0

        // Run 4 frames of smooth follow, then user scrolls upward by 0.1 dp -> immediate stop.
        repeat(4) {
            assertTrue(machine.isAttached)
            presented += computeSmoothFollowAdvanceDp(target - presented, dt, density, reduceMotion = false)
        }
        val posAtCancel = presented
        assertTrue(posAtCancel in 40.0..150.0)
        assertTrue(machine.onUpwardUserInput(0.1f))
        assertFalse(machine.isAttached)
        // Once detached, no further auto-follow advance occurs.
        val nextAdvance = if (machine.isAttached) computeSmoothFollowAdvanceDp(target - presented, dt, density, reduceMotion = false) else 0.0
        assertEquals(0.0, nextAdvance, 0.0)
        assertEquals(posAtCancel, presented, 0.0)

        // F8: Reduced Motion toggled mid-animation snaps immediately when Attached, leaves Detached untouched.
        assertEquals(320.0, computeSmoothFollowAdvanceDp(320.0, dt, density, reduceMotion = true), 0.0)
        assertFalse(shouldUseSmoothExplicitReturn(tailDistanceDp = 120f, viewportHeightDp = 600f, reduceMotion = true))
    }

    @Test
    fun f7_explicitReturn180msCubicEaseOutAndConfirmedSendGenerationGuard() {
        // Explicit return curve 1 - (1 - t)^3 over 180 ms.
        assertEquals(0.0, computeExplicitReturnProgress(0.0), 1e-9)
        assertEquals(0.875, computeExplicitReturnProgress(90.0), 1e-9) // 1 - 0.5^3 = 0.875
        assertEquals(1.0, computeExplicitReturnProgress(180.0), 1e-9)
        assertEquals(1.0, computeExplicitReturnProgress(250.0), 1e-9)

        // Distance <= min(320, V) uses smooth 180ms; > min(320, V), unmeasured, or Reduced Motion uses atomic jump.
        assertTrue(shouldUseSmoothExplicitReturn(tailDistanceDp = 320f, viewportHeightDp = 600f, reduceMotion = false))
        assertFalse(shouldUseSmoothExplicitReturn(tailDistanceDp = 320.1f, viewportHeightDp = 600f, reduceMotion = false))
        assertTrue(shouldUseSmoothExplicitReturn(tailDistanceDp = 240f, viewportHeightDp = 240f, reduceMotion = false))
        assertFalse(shouldUseSmoothExplicitReturn(tailDistanceDp = 240.1f, viewportHeightDp = 240f, reduceMotion = false))
        assertFalse(shouldUseSmoothExplicitReturn(tailDistanceDp = null, viewportHeightDp = 600f, reduceMotion = false))
        assertFalse(shouldUseSmoothExplicitReturn(tailDistanceDp = 100f, viewportHeightDp = 600f, reduceMotion = true))

        // Production executeConfirmedSubmission + A -> B -> A global monotonic generation guard (Blockers 6 & F7).
        runBlocking {
            var globalGen = 1L
            var seq = 0L
            fun bumpGen(): Long { globalGen += 1L; return globalGen }

            val convA1 = ChatViewportFollowStateMachine(onAdvanceNavigationGeneration = ::bumpGen, initialNavigationGeneration = bumpGen())
            val startGenA1 = convA1.navigationGeneration

            // 1. Failed send MUST propagate exceptions and CancellationException to CoreController (never swallowed, Blocker 6)!
            var caughtError: Throwable? = null
            try {
                executeConfirmedSubmission("h1/A", startGenA1, { ++seq }) {
                    throw IllegalStateException("network offline")
                }
            } catch (e: IllegalStateException) {
                caughtError = e
            }
            assertNotNull("Submission failure must propagate to CoreController instead of being swallowed (Blocker 6)", caughtError)

            var caughtCancel: CancellationException? = null
            try {
                executeConfirmedSubmission("h1/A", startGenA1, { ++seq }) {
                    throw CancellationException("user cancelled")
                }
            } catch (c: CancellationException) {
                caughtCancel = c
            }
            assertNotNull("CancellationException must propagate cleanly (Blocker 6)", caughtCancel)

            val rejectedEvent = executeConfirmedSubmission("h1/A", startGenA1, { ++seq }) { false }
            assertNull("Rejected submission returning false must emit null event", rejectedEvent)
            assertFalse(shouldApplyConfirmedSubmissionReturn(rejectedEvent, "h1/A", globalGen, lastHandledSequence = 0L))

            // 2. Confirmed send on A succeeds while user switched A -> B -> A (globalGen bumped twice!).
            val delayedReceiptA = executeConfirmedSubmission("h1/A", startGenA1, { ++seq }) { true }
            assertNotNull(delayedReceiptA)
            val convB = ChatViewportFollowStateMachine(onAdvanceNavigationGeneration = ::bumpGen, initialNavigationGeneration = bumpGen())
            val convA2 = ChatViewportFollowStateMachine(onAdvanceNavigationGeneration = ::bumpGen, initialNavigationGeneration = bumpGen())
            assertTrue("A -> B -> A must advance global navigationGeneration monotonically", convA2.navigationGeneration > convB.navigationGeneration && convB.navigationGeneration > startGenA1)
            assertFalse(
                "Delayed receipt from A after A -> B -> A must be rejected by monotonic global generation (Blocker 6)",
                shouldApplyConfirmedSubmissionReturn(delayedReceiptA, currentContext = "h1/A", currentNavigationGeneration = convA2.navigationGeneration, lastHandledSequence = 0L),
            )

            // 3. Confirmed send while staying on A2 with unchanged generation succeeds once and ignores duplicates!
            val freshReceiptA2 = executeConfirmedSubmission("h1/A", convA2.navigationGeneration, { ++seq }) { true }
            assertTrue(shouldApplyConfirmedSubmissionReturn(freshReceiptA2, "h1/A", convA2.navigationGeneration, lastHandledSequence = 0L))
            assertFalse(shouldApplyConfirmedSubmissionReturn(freshReceiptA2, "h1/A", convA2.navigationGeneration, lastHandledSequence = freshReceiptA2!!.sequence))
        }
    }

    @Test
    fun penultimateContentAndActualSpacerMeasureSameTailDistance() {
        val content = chatTailMeasurement(100, 102, 680f, 600f, 10f)
        val spacer = chatTailMeasurement(101, 102, 696f, 600f, 10f)
        assertEquals(106f, content.tailDistanceDp!!, 0f)
        assertEquals(content.tailDistanceDp, spacer.tailDistanceDp)
        assertNull(chatTailMeasurement(99, 102, 680f, 600f, 10f).tailDistanceDp)
        assertNull(chatTailMeasurement(100, 103, 680f, 600f, 10f).tailDistanceDp)
    }

    @Test
    fun compatibilityFollowGateEnforces24DpHysteresisAndRejectsPassiveClamps() {
        val gate = ChatTailFollowGate()
        val atTail = tailAt(0f)
        val insideEnter = tailAt(24f)
        val outsideEnter = tailAt(24.01f)

        assertFalse(gate.observe(true, false, false, atTail, true))
        // Detach without user scroll -> passive clamp to tail must NOT auto-resume.
        assertFalse(gate.observe(false, false, false, atTail, true))
        // Scrolling down to 24.01 dp does NOT resume.
        assertFalse(gate.observe(false, scrolling = true, canForward = true, measurement = outsideEnter, hasEntries = true, movedTowardLatest = true))
        assertFalse(gate.observe(false, scrolling = false, canForward = true, measurement = outsideEnter, hasEntries = true))
        // Scrolling down to 24.0 dp DOES resume on release.
        assertFalse(gate.observe(false, scrolling = true, canForward = true, measurement = insideEnter, hasEntries = true, movedTowardLatest = true))
        assertTrue(gate.observe(false, scrolling = false, canForward = true, measurement = insideEnter, hasEntries = true))
    }
}
