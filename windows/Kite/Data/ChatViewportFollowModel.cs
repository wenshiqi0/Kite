namespace Kite;

/// <summary>§5.8 Canonical chat viewport follow mode.</summary>
internal enum ChatFollowMode
{
    Attached,
    Detached,
}

/// <summary>§5.8 Stable detached reading anchor keyed by conversation context and surviving row ID.</summary>
internal sealed record TranscriptScrollAnchor(
    string Context,
    string RowId,
    double SignedViewportY);

/// <summary>§5.8 Measured DIP viewport state for follow-zone and smoothing math.</summary>
internal readonly record struct ViewportMetrics(
    double ExtentHeight,
    double ViewportHeight,
    double PresentedOffset,
    bool TailRealized,
    double DpiScale = 1.0)
{
    public double MaxOffset => Math.Max(0.0, ExtentHeight - ViewportHeight);
    public double ClampedOffset => Math.Clamp(PresentedOffset, 0.0, MaxOffset);
    public double DistanceToBottom => TailRealized ? Math.Max(0.0, MaxOffset - ClampedOffset) : double.PositiveInfinity;
    public bool CanScroll => MaxOffset > 0.0;
    public bool IsValid => ViewportHeight > 0.0;
}

internal readonly record struct ScrollFrameStep(
    bool ShouldApplyOffset,
    double NextOffset,
    bool KeepScheduling);

internal readonly record struct ExplicitReturnDecision(
    bool Accepted,
    bool AtomicJump,
    double TargetOffset,
    bool StartAnimation);

internal readonly record struct SendFollowIntent(
    string Context,
    long NavigationGeneration);

/// <summary>
/// §5.8 Cross-client chat viewport follow state machine and smooth auto-follow physics:
/// - Enter follow zone: D &lt;= 24 DIP; Leave follow zone: D &gt; 48 DIP; (24, 48] preserves eligibility.
/// - Zero-threshold immediate detach on any upward user input (even 0.1 DIP inside D &lt;= 24).
/// - Detached zero-perception downward accumulation (0.0 DIP / 0 px anchor drift).
/// - Attached smooth auto-follow: dt = clamp(elapsedMs, 0, 33.333), advance = min(e, 96) * (1 - exp(-dt / 64)).
/// - Explicit short-distance return (&lt;= min(320, V)): 180 ms real wall-clock cubic ease-out 1 - (1 - t)^3.
/// </summary>
internal sealed class ChatViewportFollowController
{
    public const double EnterFollowThreshold = 24.0;
    public const double LeaveFollowThreshold = 48.0;
    public const double SmoothTimeConstantMs = 64.0;
    public const double MaxSmoothErrorStep = 96.0;
    public const double MaxFrameDtMs = 100.0 / 3.0;
    public const double ArrivalTolerancePx = 0.5;
    public const double ExplicitShortDistanceMax = 320.0;
    public const double ExplicitShortDurationMs = 180.0;
    public const double DiscreteGestureIdleTimeoutMs = 80.0;

    private double? explicitStartOffset;
    private double explicitTargetOffset;
    private double explicitElapsedMs;

    public ChatFollowMode Mode { get; private set; } = ChatFollowMode.Attached;
    public string Context { get; private set; } = "";
    public long NavigationGeneration { get; private set; }
    public bool ReattachEligible { get; private set; }
    public bool UserGestureActive { get; private set; }
    public bool SelectionActive { get; private set; }
    public bool IsSmoothFollowing { get; private set; }
    public bool IsExplicitReturning => explicitStartOffset.HasValue;
    public bool IsAnimating => IsSmoothFollowing || IsExplicitReturning;
    public double? LastDiscreteGestureTimeMs { get; private set; }
    public TranscriptScrollAnchor? Anchor { get; private set; }
    public bool ShowScrollToLatestPill { get; private set; }

    public static double ArrivalToleranceDip(double dpiScale) =>
        ArrivalTolerancePx / Math.Max(0.5, dpiScale);

    public static double OnePhysicalPixelDip(double dpiScale) =>
        1.0 / Math.Max(0.5, dpiScale);

    public void ResetForSession(string conversationContext)
    {
        Context = conversationContext ?? "";
        Mode = ChatFollowMode.Attached;
        NavigationGeneration++;
        ReattachEligible = false;
        UserGestureActive = false;
        SelectionActive = false;
        IsSmoothFollowing = false;
        explicitStartOffset = null;
        explicitTargetOffset = 0.0;
        explicitElapsedMs = 0.0;
        LastDiscreteGestureTimeMs = null;
        Anchor = null;
        ShowScrollToLatestPill = false;
    }

    public SendFollowIntent CaptureSendIntent() => new(Context, NavigationGeneration);

    public void SetAnchor(TranscriptScrollAnchor? anchor)
    {
        Anchor = anchor;
    }

    /// <summary>
    /// §5.8 Zero-threshold immediate upward detach; cancels any active follow or explicit return from current offset.
    /// When ALREADY <see cref="ChatFollowMode.Detached"/> inside an active gesture with <see cref="ReattachEligible"/>
    /// armed (entered D &lt;= 24), reversing upward within the same gesture preserves eligibility while D &lt;= 48
    /// and clears it once D &gt; 48; from <see cref="ChatFollowMode.Attached"/>, any upward input immediately detaches
    /// with <see cref="ReattachEligible"/> = false.
    /// </summary>
    public void OnUserUpwardInput(
        double currentPresentedOffset,
        bool isDiscreteInput = false,
        double? nowMs = null,
        ViewportMetrics? metrics = null)
    {
        _ = currentPresentedOffset;
        CancelAnimations();
        bool preserveIntraGestureEligibility = Mode == ChatFollowMode.Detached
            && UserGestureActive
            && ReattachEligible
            && metrics is { TailRealized: true } m
            && m.DistanceToBottom <= LeaveFollowThreshold;

        Mode = ChatFollowMode.Detached;
        ReattachEligible = preserveIntraGestureEligibility;
        UserGestureActive = true;
        NavigationGeneration++;
        if (isDiscreteInput && nowMs.HasValue)
        {
            LastDiscreteGestureTimeMs = nowMs.Value;
        }
        else if (!isDiscreteInput)
        {
            LastDiscreteGestureTimeMs = null;
        }
    }

    /// <summary>
    /// §5.8 Downward user scroll input updates directional 24/48 hysteresis eligibility without premature attach,
    /// and advances <see cref="NavigationGeneration"/> so any in-flight delayed send confirmation cannot override manual reading.
    /// </summary>
    public void OnUserDownwardInput(ViewportMetrics metrics, bool isDiscreteInput = false, double? nowMs = null)
    {
        CancelAnimations();
        UserGestureActive = true;
        NavigationGeneration++;
        if (isDiscreteInput && nowMs.HasValue)
        {
            LastDiscreteGestureTimeMs = nowMs.Value;
        }
        else if (!isDiscreteInput)
        {
            LastDiscreteGestureTimeMs = null;
        }

        if (Mode == ChatFollowMode.Detached)
        {
            UpdateDirectionalHysteresis(metrics);
        }
        UpdatePillVisibility(metrics);
    }

    /// <summary>Processes a signed user scroll delta (negative = upward toward older; positive = downward toward latest).</summary>
    public void OnUserScrollDelta(double deltaY, ViewportMetrics metrics, bool isDiscreteInput = false, double? nowMs = null)
    {
        if (deltaY < 0.0)
        {
            OnUserUpwardInput(metrics.PresentedOffset, isDiscreteInput, nowMs, metrics);
            UpdatePillVisibility(metrics);
        }
        else if (deltaY > 0.0)
        {
            OnUserDownwardInput(metrics, isDiscreteInput, nowMs);
        }
    }

    /// <summary>Updates directional reattach eligibility during an active gesture when distance changes.</summary>
    public void UpdateDirectionalHysteresis(ViewportMetrics metrics)
    {
        if (Mode != ChatFollowMode.Detached) return;
        if (!metrics.TailRealized)
        {
            ReattachEligible = false;
            return;
        }

        double d = metrics.DistanceToBottom;
        if (d <= EnterFollowThreshold)
        {
            ReattachEligible = true;
        }
        else if (d > LeaveFollowThreshold)
        {
            ReattachEligible = false;
        }
        // 24 < D <= 48 strictly preserves existing ReattachEligible.
    }

    /// <summary>Completes an active user scroll gesture (native gesture end or 80 ms discrete wheel/keyboard idle).</summary>
    public bool OnUserGestureEnded(ViewportMetrics metrics)
    {
        UserGestureActive = false;
        LastDiscreteGestureTimeMs = null;
        bool transitionedToAttached = false;

        if (Mode == ChatFollowMode.Detached)
        {
            if (!metrics.TailRealized || metrics.DistanceToBottom > LeaveFollowThreshold)
            {
                ReattachEligible = false;
            }

            if (ReattachEligible && !SelectionActive)
            {
                Mode = ChatFollowMode.Attached;
                ReattachEligible = false;
                Anchor = null;
                transitionedToAttached = true;
            }
        }

        UpdatePillVisibility(metrics);
        return transitionedToAttached;
    }

    /// <summary>Fires discrete wheel/keyboard gesture completion once &gt;= 80 ms elapsed without further input.</summary>
    public bool TickDiscreteGestureTimeout(double nowMs, ViewportMetrics metrics)
    {
        if (!UserGestureActive || !LastDiscreteGestureTimeMs.HasValue) return false;
        if (nowMs - LastDiscreteGestureTimeMs.Value < DiscreteGestureIdleTimeoutMs) return false;
        return OnUserGestureEnded(metrics);
    }

    /// <summary>§5.8 Text selection / inspection immediately detaches and cancels follow animations.</summary>
    public void OnSelectionOrInspectStarted()
    {
        CancelAnimations();
        SelectionActive = true;
        Mode = ChatFollowMode.Detached;
        ReattachEligible = false;
        NavigationGeneration++;
    }

    /// <summary>Ending text selection clears selection state but NEVER auto-reattaches.</summary>
    public void OnSelectionEnded()
    {
        SelectionActive = false;
    }

    /// <summary>§4.6 / §5.8 Explicit turn jump, find match jump, or history navigation immediately detaches.</summary>
    public void OnExplicitHistoryNavigation()
    {
        CancelAnimations();
        Mode = ChatFollowMode.Detached;
        ReattachEligible = false;
        UserGestureActive = false;
        LastDiscreteGestureTimeMs = null;
        NavigationGeneration++;
    }

    /// <summary>
    /// §5.8 Passive layout update / content growth / shrink / clamp:
    /// - NEVER promotes Detached -&gt; Attached (even when transiently non-scrollable).
    /// - NEVER demotes Attached -&gt; Detached (even on &gt; 48 DIP single-step growth).
    /// - Clears armed <see cref="ReattachEligible"/> immediately if passive growth pushes D &gt; 48 or tail becomes unrealized
    ///   (so D=20 -&gt; D=55 -&gt; D=35 never leaves stale eligibility armed).
    /// </summary>
    public void OnPassiveLayoutOrClamp(ViewportMetrics metrics)
    {
        if (Mode == ChatFollowMode.Detached && ReattachEligible && metrics.IsValid)
        {
            if (!metrics.TailRealized || metrics.DistanceToBottom > LeaveFollowThreshold)
            {
                ReattachEligible = false;
            }
        }
        UpdatePillVisibility(metrics);
    }

    /// <summary>
    /// §5.8 Explicit return to latest (clicking "回到最新" or confirmed send submission).
    /// Delayed send confirmations pass <paramref name="requiredContext"/> and <paramref name="requiredGeneration"/>
    /// so any intervening manual navigation or session switch cleanly rejects stale reattach.
    /// </summary>
    public ExplicitReturnDecision RequestExplicitReturnToLatest(
        ViewportMetrics metrics,
        bool reducedMotion,
        string? requiredContext = null,
        long? requiredGeneration = null)
    {
        if (requiredContext is not null && requiredContext != Context)
        {
            return new ExplicitReturnDecision(Accepted: false, AtomicJump: false, TargetOffset: metrics.PresentedOffset, StartAnimation: false);
        }
        if (requiredGeneration.HasValue && requiredGeneration.Value != NavigationGeneration)
        {
            return new ExplicitReturnDecision(Accepted: false, AtomicJump: false, TargetOffset: metrics.PresentedOffset, StartAnimation: false);
        }

        CancelAnimations();
        Mode = ChatFollowMode.Attached;
        ReattachEligible = false;
        UserGestureActive = false;
        SelectionActive = false;
        LastDiscreteGestureTimeMs = null;
        Anchor = null;
        ShowScrollToLatestPill = false;
        NavigationGeneration++;

        double target = metrics.MaxOffset;
        double tol = ArrivalToleranceDip(metrics.DpiScale);
        double shortThreshold = Math.Min(ExplicitShortDistanceMax, Math.Max(0.0, metrics.ViewportHeight));

        if (reducedMotion || !metrics.TailRealized || metrics.DistanceToBottom > shortThreshold)
        {
            return new ExplicitReturnDecision(Accepted: true, AtomicJump: true, TargetOffset: target, StartAnimation: false);
        }

        if (metrics.DistanceToBottom <= tol)
        {
            return new ExplicitReturnDecision(Accepted: true, AtomicJump: true, TargetOffset: target, StartAnimation: false);
        }

        explicitStartOffset = metrics.ClampedOffset;
        explicitTargetOffset = target;
        explicitElapsedMs = 0.0;
        return new ExplicitReturnDecision(Accepted: true, AtomicJump: false, TargetOffset: target, StartAnimation: true);
    }

    /// <summary>
    /// §5.8 Confirmed send helper: executes <paramref name="sendAsync"/> after capturing (Context, NavigationGeneration),
    /// and triggers explicit return to latest ONLY if send succeeds and no intervening navigation/session switch occurred.
    /// </summary>
    public async Task<ExplicitReturnDecision> ExecuteSendAndReturnOnConfirmAsync(
        Func<Task<bool>> sendAsync,
        Func<ViewportMetrics> metricsProvider,
        Func<bool> reducedMotionProvider)
    {
        var intent = CaptureSendIntent();
        bool confirmed;
        try
        {
            confirmed = await sendAsync();
        }
        catch
        {
            return new ExplicitReturnDecision(Accepted: false, AtomicJump: false, TargetOffset: metricsProvider().PresentedOffset, StartAnimation: false);
        }

        if (!confirmed)
        {
            return new ExplicitReturnDecision(Accepted: false, AtomicJump: false, TargetOffset: metricsProvider().PresentedOffset, StartAnimation: false);
        }

        return RequestExplicitReturnToLatest(
            metricsProvider(),
            reducedMotionProvider(),
            requiredContext: intent.Context,
            requiredGeneration: intent.NavigationGeneration);
    }

    /// <summary>
    /// §5.8 Live Reduced Motion toggle: if enabled while Attached, immediately snaps to bottom and stops animation;
    /// if Detached, preserves anchor untouched with zero scroll action.
    /// </summary>
    public ScrollFrameStep OnReducedMotionChanged(bool reducedMotion, ViewportMetrics metrics)
    {
        if (!reducedMotion) return new ScrollFrameStep(false, metrics.PresentedOffset, IsAnimating);
        if (Mode != ChatFollowMode.Attached || UserGestureActive || SelectionActive)
        {
            CancelAnimations();
            return new ScrollFrameStep(false, metrics.PresentedOffset, false);
        }

        bool wasAnimating = IsAnimating;
        CancelAnimations();
        double target = metrics.MaxOffset;
        bool needsPin = wasAnimating || Math.Abs(target - metrics.PresentedOffset) > 0.0;
        return new ScrollFrameStep(needsPin, target, KeepScheduling: false);
    }

    /// <summary>
    /// §5.8 Per-display-frame step:
    /// - Explicit short-distance return uses real wall-clock elapsed time over exact 180 ms cubic ease-out 1 - (1 - t)^3.
    /// - Attached smooth auto-follow clamps dt to 33.333 ms and applies min(e, 96) * (1 - exp(-dt / 64)).
    /// </summary>
    public ScrollFrameStep StepAnimationFrame(double elapsedMs, ViewportMetrics metrics, bool reducedMotion)
    {
        if (Mode != ChatFollowMode.Attached || UserGestureActive || SelectionActive)
        {
            CancelAnimations();
            return new ScrollFrameStep(false, metrics.PresentedOffset, false);
        }

        double target = metrics.MaxOffset;
        double tol = ArrivalToleranceDip(metrics.DpiScale);

        if (reducedMotion)
        {
            CancelAnimations();
            bool snap = Math.Abs(target - metrics.PresentedOffset) > 0.0;
            return new ScrollFrameStep(snap, target, false);
        }

        double wallDt = Math.Max(0.0, elapsedMs);

        if (explicitStartOffset.HasValue)
        {
            explicitTargetOffset = target;
            // Real wall-clock duration so dropped frames never stretch the 180 ms return curve.
            explicitElapsedMs += wallDt;
            double t = Math.Clamp(explicitElapsedMs / ExplicitShortDurationMs, 0.0, 1.0);
            double eased = 1.0 - Math.Pow(1.0 - t, 3.0);
            double next = explicitStartOffset.Value + (explicitTargetOffset - explicitStartOffset.Value) * eased;
            next = Math.Clamp(next, 0.0, explicitTargetOffset);

            if (t >= 1.0 || explicitTargetOffset - next <= tol)
            {
                explicitStartOffset = null;
                explicitElapsedMs = 0.0;
                return new ScrollFrameStep(true, explicitTargetOffset, false);
            }

            return new ScrollFrameStep(true, next, true);
        }

        double dt = Math.Clamp(wallDt, 0.0, MaxFrameDtMs);
        double e = Math.Max(0.0, target - metrics.ClampedOffset);
        if (e <= tol)
        {
            IsSmoothFollowing = false;
            return e > 0.0
                ? new ScrollFrameStep(true, target, false)
                : new ScrollFrameStep(false, metrics.PresentedOffset, false);
        }

        double advance = Math.Min(e, MaxSmoothErrorStep) * (1.0 - Math.Exp(-dt / SmoothTimeConstantMs));
        double nextOffset = Math.Min(target, metrics.ClampedOffset + advance);
        if (target - nextOffset <= tol)
        {
            IsSmoothFollowing = false;
            return new ScrollFrameStep(true, target, false);
        }

        IsSmoothFollowing = true;
        return new ScrollFrameStep(true, nextOffset, true);
    }

    /// <summary>§5.8 Pure anchor offset recovery for Detached state (0.0 DIP drift before first paint).</summary>
    public static double ComputeRestoredOffsetForAnchor(
        TranscriptScrollAnchor anchor,
        double newRowContentTop,
        double newMaxOffset) =>
        Math.Clamp(newRowContentTop - anchor.SignedViewportY, 0.0, Math.Max(0.0, newMaxOffset));

    /// <summary>
    /// §5.8 Pure window/viewport resize offset calculation:
    /// - Detached: restores exact anchor (0.0 drift).
    /// - Attached &amp; settled: stays pinned at newMaxOffset.
    /// - Attached &amp; mid-follow: preserves existing lag distance cleanly.
    /// </summary>
    public double ComputeOffsetForViewportResize(
        ViewportMetrics beforeResize,
        double newMaxOffset,
        double? restoredAnchorRowContentTop,
        bool reducedMotion)
    {
        double clampedMax = Math.Max(0.0, newMaxOffset);
        if (Mode == ChatFollowMode.Detached)
        {
            if (Anchor is not null && restoredAnchorRowContentTop.HasValue)
            {
                return ComputeRestoredOffsetForAnchor(Anchor, restoredAnchorRowContentTop.Value, clampedMax);
            }
            return Math.Clamp(beforeResize.PresentedOffset, 0.0, clampedMax);
        }

        if (reducedMotion || (!IsAnimating && beforeResize.DistanceToBottom <= ArrivalToleranceDip(beforeResize.DpiScale)))
        {
            return clampedMax;
        }

        double existingLag = double.IsFinite(beforeResize.DistanceToBottom) ? beforeResize.DistanceToBottom : 0.0;
        return Math.Clamp(clampedMax - existingLag, 0.0, clampedMax);
    }

    public void CancelAnimations()
    {
        IsSmoothFollowing = false;
        explicitStartOffset = null;
        explicitTargetOffset = 0.0;
        explicitElapsedMs = 0.0;
    }

    private void UpdatePillVisibility(ViewportMetrics metrics)
    {
        // §5.8: Transient invalid measurements retain existing visibility and never mutate Mode.
        if (!metrics.IsValid) return;

        if (Mode == ChatFollowMode.Attached)
        {
            ShowScrollToLatestPill = false;
            return;
        }

        double onePx = OnePhysicalPixelDip(metrics.DpiScale);
        ShowScrollToLatestPill = !metrics.TailRealized || metrics.DistanceToBottom >= onePx;
    }
}
