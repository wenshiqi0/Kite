using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Kite;

/// <summary>
/// §5.7 Incremental Unicode Extended Grapheme Cluster boundary cache with monotonic 1-cluster extensible lookahead.
/// Never splits UTF-16 surrogates, combining marks (é), variation selectors, skin-tone modifiers (👋🏽),
/// ZWJ sequences (👨‍👩‍👧‍👦), or regional indicator flag pairs (🇨🇳) during active streaming,
/// and never retracts an already-confirmed preceding cluster when a trailing incomplete cluster extends.
/// </summary>
internal sealed class StreamingGraphemeCache
{
    private string cachedText = "";
    private readonly List<int> clusterEnds = new();

    public string Text => cachedText;
    public int TotalClusters => clusterEnds.Count;

    public void Update(string nextText)
    {
        nextText ??= "";
        if (ReferenceEquals(nextText, cachedText) || string.Equals(nextText, cachedText, StringComparison.Ordinal))
        {
            return;
        }

        if (nextText.Length > cachedText.Length && nextText.StartsWith(cachedText, StringComparison.Ordinal))
        {
            // Pure append: rewind at most 2 clusters so newly arriving combining marks, ZWJ,
            // skin-tone modifiers, or second regional indicators merge atomically in O(delta) time.
            int keepClusters = Math.Max(0, clusterEnds.Count - 2);
            if (keepClusters < clusterEnds.Count)
            {
                clusterEnds.RemoveRange(keepClusters, clusterEnds.Count - keepClusters);
            }
            int startOffset = keepClusters > 0 ? clusterEnds[keepClusters - 1] : 0;
            AppendClustersFrom(nextText, startOffset);
            cachedText = nextText;
            return;
        }

        clusterEnds.Clear();
        AppendClustersFrom(nextText, 0);
        cachedText = nextText;
    }

    /// <summary>
    /// Cluster count safe to reveal immediately on an existing snapshot or atomic non-append rewrite:
    /// strips ONLY structurally broken trailing fragments (dangling UTF-16 high surrogate, trailing ZWJ/ZWNJ,
    /// lone odd regional indicator, lone CR) without dropping a valid ordinary final grapheme like "!" or "好".
    /// </summary>
    public int GetCompleteClusterCount(bool isStreaming)
    {
        int total = clusterEnds.Count;
        if (!isStreaming || total == 0) return total;

        int complete = total;
        while (complete > 0 && IsIncompleteTrailingCluster(complete - 1))
        {
            complete--;
        }
        return complete;
    }

    /// <summary>
    /// §5.7 / W-C9 safe cluster count during active streaming:
    /// - ALWAYS holds back truly incomplete trailing fragments (lone UTF-16 high surrogate, trailing ZWJ/ZWNJ,
    ///   odd regional indicator, lone CR) until completed or finalized.
    /// - Holds back trailing variation-selector clusters only until <paramref name="allowIdleRelease"/> (100 ms idle).
    /// - Ordinary complete clusters (including 1-grapheme replies like "好", "✅", "\nHello", "  Ok") are
    ///   immediately safe to reveal so they never hide or stall.
    /// </summary>
    public int GetSafeClusterCount(bool isStreaming, bool allowIdleRelease = false)
    {
        int total = clusterEnds.Count;
        if (!isStreaming || total == 0) return total;

        int safe = total;
        while (safe > 0 && IsIncompleteTrailingCluster(safe - 1))
        {
            safe--;
        }
        if (safe == total && safe > 0 && !allowIdleRelease && IsSoftIdleHeldTrailingCluster(safe - 1))
        {
            safe--;
        }
        return safe;
    }

    public int GetCharOffsetForClusterCount(int clusterCount)
    {
        if (clusterCount <= 0) return 0;
        if (clusterCount >= clusterEnds.Count) return cachedText.Length;
        return clusterEnds[clusterCount - 1];
    }

    public string SliceClusters(int clusterCount)
    {
        int end = GetCharOffsetForClusterCount(clusterCount);
        if (end <= 0) return "";
        if (end >= cachedText.Length) return cachedText;
        return cachedText[..end];
    }

    /// <summary>
    /// §5.7 Display-safe slice during active streaming: if an already-committed cluster (e.g. "👨" from an
    /// existing snapshot "AB👨") is extended by a trailing ZWJ (\u200D), ZWNJ (\u200C), or dangling high surrogate,
    /// trims the trailing incomplete code unit so neither a dangling ZWJ/ZWNJ nor a half surrogate is ever exposed,
    /// while preserving the already-committed prefix ("AB👨") without retracting it.
    /// </summary>
    public string SliceClustersForDisplay(int clusterCount, bool isStreaming)
    {
        int end = GetCharOffsetForClusterCount(clusterCount);
        if (end <= 0) return "";
        if (isStreaming && clusterCount > 0 && clusterCount <= clusterEnds.Count)
        {
            int clusterStart = clusterCount == 1 ? 0 : clusterEnds[clusterCount - 2];
            while (end > clusterStart)
            {
                char last = cachedText[end - 1];
                if (char.IsHighSurrogate(last) || last == '\u200D' || last == '\u200C' || (end - clusterStart == 1 && last == '\r'))
                {
                    end--;
                    continue;
                }
                if (end - clusterStart == 2 && IsSingleRegionalIndicatorCluster(cachedText.AsSpan(clusterStart, 2)))
                {
                    end = clusterStart;
                }
                break;
            }
        }
        if (end <= 0) return "";
        if (end >= cachedText.Length) return cachedText;
        return cachedText[..end];
    }

    private void AppendClustersFrom(string text, int startOffset)
    {
        int offset = startOffset;
        ReadOnlySpan<char> span = text.AsSpan();
        while (offset < text.Length)
        {
            int len = StringInfo.GetNextTextElementLength(span[offset..]);
            if (len <= 0) len = 1;
            offset += len;
            clusterEnds.Add(offset);
        }
    }

    private ReadOnlySpan<char> GetClusterSpan(int index)
    {
        int start = index == 0 ? 0 : clusterEnds[index - 1];
        int end = clusterEnds[index];
        return cachedText.AsSpan(start, end - start);
    }

    private bool IsIncompleteTrailingCluster(int index)
    {
        ReadOnlySpan<char> cluster = GetClusterSpan(index);
        if (cluster.Length == 0) return false;
        if (char.IsHighSurrogate(cluster[^1])) return true;
        if (cluster[^1] is '\u200D' or '\u200C') return true;
        if (cluster.Length == 1 && cluster[0] == '\r') return true;
        if (IsSingleRegionalIndicatorCluster(cluster)) return true;
        return false;
    }

    private bool IsSoftIdleHeldTrailingCluster(int index)
    {
        ReadOnlySpan<char> cluster = GetClusterSpan(index);
        if (cluster.Length == 0) return false;
        return cluster[^1] is '\uFE0E' or '\uFE0F';
    }

    private static bool IsSingleRegionalIndicatorCluster(ReadOnlySpan<char> cluster)
    {
        if (cluster.Length != 2) return false;
        if (!char.IsSurrogatePair(cluster[0], cluster[1])) return false;
        int codePoint = char.ConvertToUtf32(cluster[0], cluster[1]);
        return codePoint is >= 0x1F1E6 and <= 0x1F1FF;
    }
}

internal readonly record struct StreamingRevealStep(
    bool Changed,
    int RevealedGraphemes,
    int RevealedDelta,
    bool KeepScheduling);

/// <summary>
/// §5.7 Message-scoped strict single-grapheme streaming reveal pacer:
/// - Segments each text block independently with its own <see cref="StreamingGraphemeCache"/> while
///   sharing one single message-wide grapheme budget across all blocks (zero cross-block boundary fusion).
/// - Active streaming invariant: revealedGraphemes(N) - revealedGraphemes(N-1) in {0, 1} per committed frame.
/// - Adaptive tempo curve: B &lt;= 8 -&gt; 24 ms/grapheme, smoothstep ramp to display period P at B &gt;= 64.
/// - Fractional credit: credit += min(1, elapsedMs / T); reveal strictly 1 grapheme when credit &gt;= 1 (credit -= 1).
/// - Monotonic committed cursor (never retracts revealed graphemes on pure appends); immediate 100% flush on
///   completion, selection, or Reduced Motion; preserves ordinary final graphemes on snapshots &amp; rewrites.
/// </summary>
internal sealed class StrictSingleGraphemePacer
{
    public const double BaseIntervalMs = 24.0;
    public const double RampStartBacklog = 8.0;
    public const double RampSpan = 56.0; // B = 8..64
    public const double IdleReleaseMs = 100.0;
    public const double WatchdogFlushMs = 500.0;

    private readonly List<StreamingGraphemeCache> blockCaches = new();
    private string currentItemId = "";
    private bool isStreaming;
    private bool selectionActive;
    private bool reducedMotion;
    private bool wasIdle = true;
    private bool wasOffscreen;
    private bool accumulatedWhileOffscreen;
    private double credit;
    private double idleSinceLastAppendMs;
    private double stalledVisibleMs;

    public string CurrentItemId => currentItemId;
    public bool IsStreaming => isStreaming;
    public bool SelectionActive => selectionActive;
    public int BlockCount => blockCaches.Count;
    public int TotalGraphemes => SumTotalClusters();
    public int SafeGraphemes => ComputeSafeTotalClusters(isStreaming, allowIdleRelease: idleSinceLastAppendMs >= IdleReleaseMs);
    public int RevealedGraphemes { get; private set; }
    public int PendingSafeGraphemes => Math.Max(0, SafeGraphemes - RevealedGraphemes);
    public bool HasSoftHeldCluster =>
        isStreaming
        && idleSinceLastAppendMs < IdleReleaseMs
        && ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: true)
            > ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: false);
    public bool HasPendingWork => PendingSafeGraphemes > 0 || HasSoftHeldCluster;
    public string FullText => blockCaches.Count switch
    {
        0 => "",
        1 => blockCaches[0].Text,
        _ => string.Concat(blockCaches.Select(c => c.Text)),
    };
    public string VisibleText => blockCaches.Count switch
    {
        0 => "",
        1 => blockCaches[0].SliceClustersForDisplay(RevealedGraphemes, isStreaming),
        _ => string.Concat(GetVisibleBlocks()),
    };

    /// <summary>Exact §5.7 smoothstep tempo curve T(B, P).</summary>
    public static double ComputeTargetIntervalMs(int pendingSafeGraphemes, double framePeriodMs)
    {
        double p = framePeriodMs > 0.0 ? framePeriodMs : (1000.0 / 60.0);
        double u = Math.Clamp((pendingSafeGraphemes - RampStartBacklog) / RampSpan, 0.0, 1.0);
        double w = u * u * (3.0 - 2.0 * u);
        return Math.Max(BaseIntervalMs, p) * (1.0 - w) + p * w;
    }

    public bool Bind(
        string itemId,
        string fullText,
        bool streaming,
        bool isNewActiveStreamingItem,
        bool preferReducedMotion) =>
        BindBlocks(itemId, [fullText ?? ""], streaming, isNewActiveStreamingItem, preferReducedMotion);

    /// <summary>
    /// W-C8 (§5.7): Preserves the monotonic revealed cursor across a live-&gt;persisted trailing row ID swap
    /// whose new text starts with the already-revealed prefix (never blanking or replaying from 0).
    /// </summary>
    public void CarryCursorFromIdSwap(
        string newItemId,
        IReadOnlyList<string> blockTexts,
        int priorRevealedGraphemes,
        string priorVisibleText,
        bool streaming,
        bool preferReducedMotion)
    {
        currentItemId = newItemId ?? "";
        selectionActive = false;
        reducedMotion = preferReducedMotion;
        credit = 0.0;
        wasIdle = true;
        wasOffscreen = false;
        accumulatedWhileOffscreen = false;
        idleSinceLastAppendMs = 0.0;
        stalledVisibleMs = 0.0;
        isStreaming = streaming;
        UpdateBlockCaches(blockTexts ?? Array.Empty<string>());

        if (!streaming)
        {
            RevealedGraphemes = SumTotalClusters();
            return;
        }
        if (reducedMotion)
        {
            RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
            return;
        }
        string nextFull = FullText;
        if (priorRevealedGraphemes > 0
            && !string.IsNullOrEmpty(priorVisibleText)
            && nextFull.StartsWith(priorVisibleText, StringComparison.Ordinal))
        {
            RevealedGraphemes = Math.Min(priorRevealedGraphemes, ComputeCompleteTotalClusters(isStreaming: true));
        }
        else
        {
            RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
        }
    }

    public bool BindBlocks(
        string itemId,
        IReadOnlyList<string> blockTexts,
        bool streaming,
        bool isNewActiveStreamingItem,
        bool preferReducedMotion)
    {
        itemId ??= "";
        blockTexts ??= Array.Empty<string>();
        reducedMotion = preferReducedMotion;

        bool sameItem = itemId.Length > 0 && itemId == currentItemId;
        int prevRevealed = RevealedGraphemes;
        var prevBlockTexts = blockCaches.Select(c => c.Text).ToArray();

        if (!sameItem)
        {
            currentItemId = itemId;
            selectionActive = false;
            credit = 0.0;
            wasIdle = true;
            wasOffscreen = false;
            idleSinceLastAppendMs = 0.0;
            stalledVisibleMs = 0.0;
            isStreaming = streaming;
            UpdateBlockCaches(blockTexts);

            if (!streaming)
            {
                RevealedGraphemes = SumTotalClusters();
            }
            else if (reducedMotion)
            {
                // §5.7: Reduced Motion during active streaming flushes all complete clusters while
                // still withholding broken trailing fragments (lone RI, dangling high surrogate, ZWJ/ZWNJ).
                RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
            }
            else if (isNewActiveStreamingItem)
            {
                // §5.7: New active streaming assistant message starts from 0 even on first delta.
                RevealedGraphemes = 0;
            }
            else
            {
                // §5.7: Existing history or opening an already-streaming thread renders full snapshot
                // with no replay (preserving ordinary trailing graphemes while excluding broken fragments).
                RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
            }
            return true;
        }

        bool isPureAppend = IsPureMultiBlockAppend(prevBlockTexts, blockTexts);
        isStreaming = streaming;
        UpdateBlockCaches(blockTexts);

        if (!streaming)
        {
            RevealedGraphemes = SumTotalClusters();
            credit = 0.0;
            wasIdle = true;
            wasOffscreen = false;
            accumulatedWhileOffscreen = false;
            stalledVisibleMs = 0.0;
        }
        else if (selectionActive || reducedMotion)
        {
            // §5.7: Selection & Reduced Motion during active streaming share sanitized complete-cluster
            // cursor accounting so incomplete trailing fragments are neither exposed nor over-counted.
            int complete = ComputeCompleteTotalClusters(isStreaming: true);
            RevealedGraphemes = isPureAppend ? Math.Max(RevealedGraphemes, complete) : complete;
            int total = SumTotalClusters();
            if (RevealedGraphemes > total) RevealedGraphemes = total;
            credit = 0.0;
            wasIdle = true;
            stalledVisibleMs = 0.0;
        }
        else if (!isPureAppend)
        {
            // §5.7: Non-append rewrite or shrink replaces atomically without truncating ordinary final graphemes.
            RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
            credit = 0.0;
            wasIdle = true;
            stalledVisibleMs = 0.0;
        }
        else
        {
            // Pure append: committed cursor is strictly monotonic and never retracts already-revealed graphemes!
            int total = SumTotalClusters();
            if (RevealedGraphemes > total)
            {
                RevealedGraphemes = total;
            }
        }

        bool textChanged = prevBlockTexts.Length != blockTexts.Count;
        if (!textChanged)
        {
            for (int i = 0; i < blockTexts.Count; i++)
            {
                if (!string.Equals(prevBlockTexts[i], blockTexts[i] ?? "", StringComparison.Ordinal))
                {
                    textChanged = true;
                    break;
                }
            }
        }
        if (textChanged)
        {
            idleSinceLastAppendMs = 0.0;
            if (isStreaming && wasOffscreen)
            {
                accumulatedWhileOffscreen = true;
            }
        }
        return RevealedGraphemes != prevRevealed || textChanged;
    }

    /// <summary>
    /// §5.7 Offscreen -&gt; onscreen transition: while offscreen, text accumulates silently without frame
    /// animation; on becoming visible again, accumulated safe text reveals immediately (no replay),
    /// and subsequent new input resumes single-grapheme pacing.
    /// </summary>
    public bool SetVisible(bool isVisible)
    {
        if (!isStreaming)
        {
            wasOffscreen = false;
            accumulatedWhileOffscreen = false;
            stalledVisibleMs = 0.0;
            return false;
        }
        if (!isVisible)
        {
            wasOffscreen = true;
            stalledVisibleMs = 0.0;
            credit = 0.0;
            wasIdle = true;
            return false;
        }
        if (!wasOffscreen) return false;

        wasOffscreen = false;
        bool hadOffscreenAccumulation = accumulatedWhileOffscreen;
        accumulatedWhileOffscreen = false;
        stalledVisibleMs = 0.0;
        credit = 0.0;
        wasIdle = true;
        if (!hadOffscreenAccumulation) return false;

        int target = Math.Max(RevealedGraphemes, ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: true));
        if (target <= RevealedGraphemes) return false;
        RevealedGraphemes = target;
        return true;
    }

    /// <summary>
    /// §5.7 M5 Watchdog: if backlog &gt; 0 and no grapheme has been committed for &gt;= 500 ms while visible,
    /// immediately flush all safe accumulated graphemes so liveness always beats pacing.
    /// </summary>
    public bool FlushWatchdogIfStalled(double elapsedSinceLastCommitMs, bool isVisible)
    {
        if (!isStreaming || !isVisible || selectionActive || elapsedSinceLastCommitMs < WatchdogFlushMs)
        {
            return false;
        }
        idleSinceLastAppendMs = Math.Max(idleSinceLastAppendMs, elapsedSinceLastCommitMs);
        int safe = ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: true);
        if (safe <= RevealedGraphemes) return false;
        RevealedGraphemes = safe;
        credit = 0.0;
        wasIdle = true;
        stalledVisibleMs = 0.0;
        return true;
    }

    /// <summary>§5.7 Releases any soft-held trailing variation selector after &gt;= 100 ms idle with no new bytes.</summary>
    public bool AdvanceIdleTime(double idleMs)
    {
        if (!isStreaming || idleMs <= 0.0) return false;
        int before = SafeGraphemes;
        idleSinceLastAppendMs += idleMs;
        return SafeGraphemes > before;
    }

    public IReadOnlyList<string> GetVisibleBlocks()
    {
        var result = new string[blockCaches.Count];
        int remaining = Math.Max(0, RevealedGraphemes);
        int lastNonEmpty = blockCaches.Count - 1;
        while (lastNonEmpty > 0 && blockCaches[lastNonEmpty].TotalClusters == 0) lastNonEmpty--;
        for (int i = 0; i < blockCaches.Count; i++)
        {
            var cache = blockCaches[i];
            int take = Math.Min(remaining, cache.TotalClusters);
            result[i] = cache.SliceClustersForDisplay(take, isStreaming && i == lastNonEmpty);
            remaining -= take;
        }
        return result;
    }

    public bool OnSelectionStarted()
    {
        selectionActive = true;
        credit = 0.0;
        wasIdle = true;
        stalledVisibleMs = 0.0;
        int target = Math.Max(RevealedGraphemes, ComputeCompleteTotalClusters(isStreaming));
        if (RevealedGraphemes == target) return false;
        RevealedGraphemes = target;
        return true;
    }

    /// <summary>Clears selection pause so subsequent streaming appends resume single-grapheme pacing.</summary>
    public void OnSelectionEnded()
    {
        selectionActive = false;
        credit = 0.0;
        wasIdle = true;
        stalledVisibleMs = 0.0;
    }

    public bool SetReducedMotion(bool preferReducedMotion)
    {
        reducedMotion = preferReducedMotion;
        credit = 0.0;
        wasIdle = true;
        stalledVisibleMs = 0.0;
        if (!reducedMotion) return false;
        int target = Math.Max(RevealedGraphemes, ComputeCompleteTotalClusters(isStreaming));
        if (RevealedGraphemes == target) return false;
        RevealedGraphemes = target;
        return true;
    }

    public void Reset()
    {
        currentItemId = "";
        isStreaming = false;
        selectionActive = false;
        credit = 0.0;
        wasIdle = true;
        wasOffscreen = false;
        accumulatedWhileOffscreen = false;
        idleSinceLastAppendMs = 0.0;
        stalledVisibleMs = 0.0;
        RevealedGraphemes = 0;
        blockCaches.Clear();
    }

    public StreamingRevealStep AdvanceFrame(double elapsedMs, double framePeriodMs, bool preferReducedMotion, bool isVisible = true)
    {
        reducedMotion = preferReducedMotion;
        int before = RevealedGraphemes;

        if (!isStreaming)
        {
            RevealedGraphemes = SumTotalClusters();
            credit = 0.0;
            wasIdle = true;
            wasOffscreen = false;
            accumulatedWhileOffscreen = false;
            stalledVisibleMs = 0.0;
            int delta = RevealedGraphemes - before;
            return new StreamingRevealStep(delta != 0, RevealedGraphemes, delta, KeepScheduling: false);
        }

        if (selectionActive || reducedMotion)
        {
            int target = Math.Max(RevealedGraphemes, ComputeCompleteTotalClusters(isStreaming: true));
            RevealedGraphemes = target;
            credit = 0.0;
            wasIdle = true;
            stalledVisibleMs = 0.0;
            int delta = RevealedGraphemes - before;
            return new StreamingRevealStep(delta != 0, RevealedGraphemes, delta, KeepScheduling: false);
        }

        if (!isVisible)
        {
            wasOffscreen = true;
            credit = 0.0;
            wasIdle = true;
            stalledVisibleMs = 0.0;
            return new StreamingRevealStep(false, RevealedGraphemes, 0, KeepScheduling: false);
        }

        if (wasOffscreen)
        {
            // §5.7 Offscreen -> onscreen reveals accumulated safe text immediately (no replay) ONLY when
            // new text actually accumulated while offscreen; transient mount/layout invisibility resumes
            // normal single-grapheme pacing without flushing a newly created row in one shot.
            wasOffscreen = false;
            bool hadOffscreenAccumulation = accumulatedWhileOffscreen;
            accumulatedWhileOffscreen = false;
            if (hadOffscreenAccumulation)
            {
                credit = 0.0;
                wasIdle = true;
                stalledVisibleMs = 0.0;
                int flushedTarget = Math.Max(RevealedGraphemes, ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: true));
                RevealedGraphemes = flushedTarget;
                int flushedDelta = RevealedGraphemes - before;
                return new StreamingRevealStep(flushedDelta > 0, RevealedGraphemes, flushedDelta, KeepScheduling: HasSoftHeldCluster);
            }
        }

        double positiveElapsed = Math.Max(0.0, elapsedMs);
        idleSinceLastAppendMs += positiveElapsed;
        bool allowIdleRelease = idleSinceLastAppendMs >= IdleReleaseMs;

        int safe = ComputeSafeTotalClusters(isStreaming: true, allowIdleRelease: allowIdleRelease);
        int pending = Math.Max(0, safe - RevealedGraphemes);
        if (pending == 0)
        {
            credit = 0.0;
            wasIdle = true;
            stalledVisibleMs = 0.0;
            return new StreamingRevealStep(false, RevealedGraphemes, 0, KeepScheduling: !allowIdleRelease && HasSoftHeldCluster);
        }

        double p = framePeriodMs > 0.0 ? framePeriodMs : (1000.0 / 60.0);
        // §5.7: Restarting from idle initializes elapsed time with 1 display period.
        double dt = wasIdle ? p : positiveElapsed;
        wasIdle = false;

        double targetInterval = ComputeTargetIntervalMs(pending, p);
        credit += Math.Min(1.0, dt / targetInterval);

        int revealedDelta = 0;
        if (credit >= 1.0)
        {
            RevealedGraphemes += 1;
            credit -= 1.0;
            revealedDelta = 1;
            stalledVisibleMs = 0.0;
        }
        else
        {
            stalledVisibleMs += positiveElapsed;
            if (stalledVisibleMs >= WatchdogFlushMs)
            {
                revealedDelta = safe - RevealedGraphemes;
                RevealedGraphemes = safe;
                credit = 0.0;
                wasIdle = true;
                stalledVisibleMs = 0.0;
            }
        }

        bool morePending = RevealedGraphemes < safe || (!allowIdleRelease && HasSoftHeldCluster);
        if (!morePending)
        {
            credit = 0.0;
            wasIdle = true;
        }

        return new StreamingRevealStep(revealedDelta > 0, RevealedGraphemes, revealedDelta, KeepScheduling: morePending);
    }

    private void UpdateBlockCaches(IReadOnlyList<string> blockTexts)
    {
        while (blockCaches.Count < blockTexts.Count)
        {
            blockCaches.Add(new StreamingGraphemeCache());
        }
        if (blockCaches.Count > blockTexts.Count)
        {
            blockCaches.RemoveRange(blockTexts.Count, blockCaches.Count - blockTexts.Count);
        }
        for (int i = 0; i < blockTexts.Count; i++)
        {
            blockCaches[i].Update(blockTexts[i] ?? "");
        }
    }

    private static bool IsPureMultiBlockAppend(string[] prevBlocks, IReadOnlyList<string> nextBlocks)
    {
        if (nextBlocks.Count < prevBlocks.Length) return false;
        if (prevBlocks.Length == 0) return true;
        // All blocks before the previous last block must match verbatim.
        for (int i = 0; i < prevBlocks.Length - 1; i++)
        {
            if (!string.Equals(nextBlocks[i] ?? "", prevBlocks[i], StringComparison.Ordinal)) return false;
        }
        // Previous last block must be a prefix of the corresponding next block.
        string prevLast = prevBlocks[^1];
        string nextAtPrevLast = nextBlocks[prevBlocks.Length - 1] ?? "";
        return nextAtPrevLast.Length >= prevLast.Length && nextAtPrevLast.StartsWith(prevLast, StringComparison.Ordinal);
    }

    private int SumTotalClusters()
    {
        int total = 0;
        for (int i = 0; i < blockCaches.Count; i++) total += blockCaches[i].TotalClusters;
        return total;
    }

    private int ComputeCompleteTotalClusters(bool isStreaming)
    {
        if (blockCaches.Count == 0) return 0;
        if (!isStreaming) return SumTotalClusters();

        int lastNonEmpty = blockCaches.Count - 1;
        while (lastNonEmpty > 0 && blockCaches[lastNonEmpty].TotalClusters == 0) lastNonEmpty--;

        int total = 0;
        for (int i = 0; i < lastNonEmpty; i++) total += blockCaches[i].TotalClusters;
        total += blockCaches[lastNonEmpty].GetCompleteClusterCount(isStreaming: true);
        return total;
    }

    private int ComputeSafeTotalClusters(bool isStreaming, bool allowIdleRelease = false)
    {
        if (blockCaches.Count == 0) return 0;
        if (!isStreaming) return SumTotalClusters();

        int lastNonEmpty = blockCaches.Count - 1;
        while (lastNonEmpty > 0 && blockCaches[lastNonEmpty].TotalClusters == 0) lastNonEmpty--;

        int safe = 0;
        for (int i = 0; i < lastNonEmpty; i++) safe += blockCaches[i].TotalClusters;
        safe += blockCaches[lastNonEmpty].GetSafeClusterCount(isStreaming: true, allowIdleRelease: allowIdleRelease);
        // Never allow safe count to fall below already-revealed monotonic cursor on active stream.
        return Math.Max(RevealedGraphemes, safe);
    }
}

internal enum MarkdownBlockKind
{
    Paragraph,
    Heading,
    CodeFence,
    ThematicBreak,
    ListItem,
    BlockQuote,
    TableRow,
}

internal enum MarkdownInlineKind
{
    Text,
    Bold,
    Italic,
    Code,
    Link,
}

internal readonly record struct MarkdownInlineSpan(
    MarkdownInlineKind Kind,
    string Text,
    string? Target = null);

internal sealed record ParsedMarkdownBlock(
    string RawText,
    MarkdownBlockKind Kind,
    int HeadingLevel,
    string CodeLanguage,
    string CodeBody,
    IReadOnlyList<MarkdownInlineSpan> Inlines);

internal sealed record IncrementalMarkdownResult(
    string Source,
    string StablePrefix,
    string OpenTail,
    IReadOnlyList<ParsedMarkdownBlock> StableBlocks,
    IReadOnlyList<ParsedMarkdownBlock> TailBlocks,
    bool UsedReferenceFallback,
    int ReusedStableBlocks,
    int ParsedStableBlocks,
    string ConfigKey = "default",
    bool HasTemporaryStreamingTransform = false,
    bool HasNonHttpLink = false)
{
    public int TotalBlockCount => StableBlocks.Count + TailBlocks.Count;
}

/// <summary>O(1) bounded LRU cache so hot frozen prefix blocks in active streaming documents are never evicted by FIFO thrashing.</summary>
internal sealed class BoundedLruCache<TKey, TValue> where TKey : notnull
{
    private readonly int capacity;
    private readonly Dictionary<TKey, LinkedListNode<(TKey Key, TValue Value)>> map;
    private readonly LinkedList<(TKey Key, TValue Value)> lru = new();

    public BoundedLruCache(int capacity, IEqualityComparer<TKey> comparer)
    {
        this.capacity = Math.Max(1, capacity);
        map = new Dictionary<TKey, LinkedListNode<(TKey, TValue)>>(comparer);
    }

    public int Count => map.Count;

    public bool TryGet(TKey key, out TValue value)
    {
        if (map.TryGetValue(key, out var node))
        {
            lru.Remove(node);
            lru.AddLast(node);
            value = node.Value.Value;
            return true;
        }
        value = default!;
        return false;
    }

    public void Put(TKey key, TValue value)
    {
        if (map.TryGetValue(key, out var existing))
        {
            existing.Value = (key, value);
            lru.Remove(existing);
            lru.AddLast(existing);
            return;
        }

        if (map.Count >= capacity && lru.First is { } oldest)
        {
            lru.RemoveFirst();
            map.Remove(oldest.Value.Key);
        }

        var node = new LinkedListNode<(TKey, TValue)>((key, value));
        lru.AddLast(node);
        map[key] = node;
    }
}

/// <summary>
/// §4.1.2 &amp; §5.7 Incremental streaming Markdown splitter &amp; bounded LRU block/document cache:
/// - Deterministic top-level block split with exact <c>stablePrefix + openTail == source</c>.
/// - Freezes completed prefix blocks in a dedicated LRU cache (zero re-parse of frozen blocks, immune to >512 block FIFO thrashing).
/// - Suppresses partial trailing closing fences ONLY when confirmed by upcoming buffered full text (so ordinary code like `` ``x ``
///   never withholds and later bursts multiple chars in a single frame).
/// - Detects single-line, multiline, and container-nested (blockquote/list) reference &amp; footnote definitions outside code fences.
/// - Keeps separate bounded LRU caches for stable blocks and finalized documents so streaming never evicts finalized docs.
/// </summary>
internal sealed class IncrementalMarkdownEngine
{
    public const int MaxStableBlockCacheEntries = 2048;
    public const int MaxFinalizedDocCacheEntries = 512;

    private static readonly Regex HeadingRegex = new(
        @"^[ ]{0,3}(#{1,6})[ \t]+(.*)$",
        RegexOptions.Compiled);
    private static readonly Regex AtxEmptyHeadingRegex = new(
        @"^[ ]{0,3}#{1,6}[ \t]*$",
        RegexOptions.Compiled);
    private static readonly Regex SetextUnderlineRegex = new(
        @"^[ ]{0,3}(?:=+|-+)[ \t]*$",
        RegexOptions.Compiled);
    private static readonly Regex ThematicBreakRegex = new(
        @"^[ ]{0,3}([-*_])([ \t]*\1){2,}[ \t]*$",
        RegexOptions.Compiled);
    private static readonly Regex InlineTokenRegex = new(
        @"(`[^`]+`|\*\*[^*\n]+\*\*|\[[^\]]+\]\([^)\s]+\)|\[[^\]]+\]\[[^\]]+\])",
        RegexOptions.Compiled);

    private readonly BoundedLruCache<string, ParsedMarkdownBlock> stableBlockCache = new(MaxStableBlockCacheEntries, StringComparer.Ordinal);
    private readonly BoundedLruCache<string, IncrementalMarkdownResult> finalizedDocCache = new(MaxFinalizedDocCacheEntries, StringComparer.Ordinal);

    public int StableBlockCacheCount => stableBlockCache.Count;
    public int FinalizedDocCacheCount => finalizedDocCache.Count;
    public long TotalStableBlocksParsed { get; private set; }
    public long TotalStableBlocksReused { get; private set; }
    public long TotalFinalizedPromotions { get; private set; }

    public IncrementalMarkdownResult Parse(
        string source,
        bool isStreaming,
        string configKey = "default",
        string? fullAuthoritativeSource = null,
        IncrementalMarkdownResult? previousResult = null)
    {
        source ??= "";
        configKey ??= "default";

        if (!isStreaming)
        {
            string docKey = configKey + "\0" + source;
            if (finalizedDocCache.TryGet(docKey, out var cachedFinal))
            {
                TotalFinalizedPromotions++;
                return cachedFinal with { ReusedStableBlocks = cachedFinal.StableBlocks.Count, ParsedStableBlocks = 0 };
            }

            // §4.1.2 Direct streaming->finalized promotion with ZERO new parses when equivalent
            // (same source, same configKey, and no temporary streaming transform such as stripped partial closer).
            if (previousResult is not null
                && !previousResult.HasTemporaryStreamingTransform
                && string.Equals(previousResult.Source, source, StringComparison.Ordinal)
                && string.Equals(previousResult.ConfigKey, configKey, StringComparison.Ordinal))
            {
                var promotedBlocks = new List<ParsedMarkdownBlock>(previousResult.TotalBlockCount);
                promotedBlocks.AddRange(previousResult.StableBlocks);
                promotedBlocks.AddRange(previousResult.TailBlocks);
                if (!previousResult.UsedReferenceFallback)
                {
                    foreach (var tailBlock in previousResult.TailBlocks)
                    {
                        stableBlockCache.Put($"{configKey}\0{(int)tailBlock.Kind}\0{tailBlock.RawText}", tailBlock);
                    }
                }
                var promoted = new IncrementalMarkdownResult(
                    Source: source,
                    StablePrefix: source,
                    OpenTail: "",
                    StableBlocks: promotedBlocks,
                    TailBlocks: Array.Empty<ParsedMarkdownBlock>(),
                    UsedReferenceFallback: previousResult.UsedReferenceFallback,
                    ReusedStableBlocks: promotedBlocks.Count,
                    ParsedStableBlocks: 0,
                    ConfigKey: configKey,
                    HasTemporaryStreamingTransform: false,
                    HasNonHttpLink: previousResult.HasNonHttpLink);
                finalizedDocCache.Put(docKey, promoted);
                TotalStableBlocksReused += promotedBlocks.Count;
                TotalFinalizedPromotions++;
                return promoted;
            }
        }

        string effective = isStreaming
            ? StripConfirmedPartialClosingFence(source, fullAuthoritativeSource)
            : source;
        bool strippedPartialFence = !string.Equals(effective, source, StringComparison.Ordinal);
        string? streamingAuth = isStreaming ? fullAuthoritativeSource : null;
        bool hasRefDefs = ContainsReferenceDefinitionsOutsideFences(
            effective,
            isStreaming,
            streamingAuth,
            out var refLinks,
            out var refDefLineIndices,
            out bool refScanDeferredTransform);

        if (hasRefDefs)
        {
            var fullBlocks = SplitAndParseAllBlocks(
                effective,
                refLinks,
                refDefLineIndices,
                isStreaming,
                streamingAuth,
                out int parsed,
                out bool hadDeferredTransform);
            bool fallbackHasNonHttpLink = ContainsNonHttpLink(fullBlocks);
            var fallbackResult = new IncrementalMarkdownResult(
                Source: source,
                StablePrefix: isStreaming ? "" : source,
                OpenTail: isStreaming ? source : "",
                StableBlocks: isStreaming ? Array.Empty<ParsedMarkdownBlock>() : fullBlocks,
                TailBlocks: isStreaming ? fullBlocks : Array.Empty<ParsedMarkdownBlock>(),
                UsedReferenceFallback: true,
                ReusedStableBlocks: 0,
                ParsedStableBlocks: parsed,
                ConfigKey: configKey,
                HasTemporaryStreamingTransform: strippedPartialFence || refScanDeferredTransform || hadDeferredTransform || (isStreaming && fallbackHasNonHttpLink),
                HasNonHttpLink: fallbackHasNonHttpLink);
            if (!isStreaming) finalizedDocCache.Put(configKey + "\0" + source, fallbackResult);
            return fallbackResult;
        }

        var rawBlocks = SplitTopLevelRawBlocks(effective, isStreaming, streamingAuth, excludedRefDefLines: null, out bool deferredStreamingTransform);
        int stableCount = isStreaming ? ComputeFrozenBlockCount(rawBlocks) : rawBlocks.Count;

        var prevStable = previousResult is { UsedReferenceFallback: false } ? previousResult.StableBlocks : null;
        var stableBuilder = new StringBuilder();
        var stableParsed = new List<ParsedMarkdownBlock>(stableCount);
        int reusedCount = 0;
        int parsedCount = 0;

        for (int i = 0; i < stableCount; i++)
        {
            string raw = rawBlocks[i].RawText;
            var kind = rawBlocks[i].Kind;
            stableBuilder.Append(raw);

            // Per-document frozen prefix fast path: reuses already-frozen blocks directly in O(1)
            // even beyond the 2,048-entry global LRU cache capacity (zero eviction/re-parse!).
            if (prevStable is not null
                && i < prevStable.Count
                && prevStable[i].Kind == kind
                && string.Equals(prevStable[i].RawText, raw, StringComparison.Ordinal))
            {
                reusedCount++;
                TotalStableBlocksReused++;
                stableParsed.Add(prevStable[i]);
            }
            else
            {
                var parsedBlock = GetOrParseStableBlock(raw, kind, configKey, ref reusedCount, ref parsedCount);
                stableParsed.Add(parsedBlock);
            }
        }

        var tailBuilder = new StringBuilder();
        var tailParsed = new List<ParsedMarkdownBlock>(Math.Max(0, rawBlocks.Count - stableCount));
        for (int i = stableCount; i < rawBlocks.Count; i++)
        {
            string raw = rawBlocks[i].RawText;
            tailBuilder.Append(raw);
            tailParsed.Add(ParseSingleBlock(raw, rawBlocks[i].Kind, refLinks: null, isClosed: rawBlocks[i].IsClosed));
        }

        string stablePrefix = stableBuilder.ToString();
        string openTail = stablePrefix.Length <= source.Length
            ? source[stablePrefix.Length..]
            : tailBuilder.ToString();

        bool hasNonHttpLink = ContainsNonHttpLink(stableParsed) || ContainsNonHttpLink(tailParsed);
        var result = new IncrementalMarkdownResult(
            Source: source,
            StablePrefix: stablePrefix,
            OpenTail: openTail,
            StableBlocks: stableParsed,
            TailBlocks: tailParsed,
            UsedReferenceFallback: false,
            ReusedStableBlocks: reusedCount,
            ParsedStableBlocks: parsedCount,
            ConfigKey: configKey,
            HasTemporaryStreamingTransform: strippedPartialFence || refScanDeferredTransform || deferredStreamingTransform || (isStreaming && hasNonHttpLink),
            HasNonHttpLink: hasNonHttpLink);

        if (!isStreaming)
        {
            finalizedDocCache.Put(configKey + "\0" + source, result);
        }
        return result;
    }

    private static bool ContainsNonHttpLink(IReadOnlyList<ParsedMarkdownBlock> blocks)
    {
        for (int i = 0; i < blocks.Count; i++)
        {
            var inlines = blocks[i].Inlines;
            for (int j = 0; j < inlines.Count; j++)
            {
                if (inlines[j].Kind == MarkdownInlineKind.Link
                    && MarkdownLinkPolicy.Classify(inlines[j].Text, inlines[j].Target, isStreaming: false).SafeHttpUri is null)
                {
                    return true;
                }
            }
        }
        return false;
    }

    /// <summary>
    /// §5.7 Suppresses a trailing partial closing fence (`, ``, ~, ~~) ONLY when confirmed by a newline-terminated
    /// closing fence line in <paramref name="fullAuthoritativeSource"/>, respecting CommonMark container hierarchy
    /// (blockquote/list exit closes container-owned fences; markers inside a fence never falsely close it).
    /// </summary>
    public static string StripConfirmedPartialClosingFence(string visibleSource, string? fullAuthoritativeSource)
    {
        if (visibleSource.Length == 0 || string.IsNullOrEmpty(fullAuthoritativeSource)) return visibleSource;
        if (!fullAuthoritativeSource.StartsWith(visibleSource, StringComparison.Ordinal)) return visibleSource;

        var lines = SplitLinesPreservingNewlines(visibleSource);
        if (lines.Count == 0 || lines[^1].EndsWith('\n')) return visibleSource;

        var tracker = new MarkdownContainerTracker();
        int running = 0;
        int lastLineStart = 0;

        for (int i = 0; i < lines.Count - 1; i++)
        {
            string lineText = TrimLineEnding(lines[i]);
            _ = tracker.ProcessLine(
                lineText,
                isStreaming: true,
                hasNewline: true,
                lineStartOffset: running,
                fullAuthoritativeSource: fullAuthoritativeSource,
                out _);
            running += lines[i].Length;
        }
        lastLineStart = running;

        if (!tracker.InFence) return visibleSource;

        // Check whether the trailing partial line stays inside the fence's owning container stack.
        string rawLast = TrimLineEnding(lines[^1]);
        if (!tracker.TryStripActiveFenceOwnerPrefixes(rawLast, out string visibleFenceLocal, out int prefixCharsConsumed))
        {
            return visibleSource;
        }

        ReadOnlySpan<char> visibleLastSpan = visibleFenceLocal.AsSpan();
        int indent = 0;
        while (indent < visibleLastSpan.Length && indent < 3 && visibleLastSpan[indent] == ' ') indent++;
        ReadOnlySpan<char> visibleRest = visibleLastSpan[indent..];
        if (visibleRest.Length == 0 || visibleRest.Length >= tracker.ActiveFenceLen) return visibleSource;
        for (int i = 0; i < visibleRest.Length; i++)
        {
            if (visibleRest[i] != tracker.ActiveFenceChar) return visibleSource;
        }

        // Require the closing fence line in fullAuthoritativeSource to be newline-terminated so an incomplete
        // network chunk ending in `` or ``` cannot be misclassified if a later chunk appends x.
        int fullLineEnd = fullAuthoritativeSource.IndexOf('\n', lastLineStart);
        if (fullLineEnd < 0) return visibleSource;

        int fullLocalStart = lastLineStart + prefixCharsConsumed;
        if (fullLocalStart > fullLineEnd) return visibleSource;
        ReadOnlySpan<char> fullLine = fullAuthoritativeSource.AsSpan(fullLocalStart, fullLineEnd - fullLocalStart);
        if (fullLine.Length > 0 && fullLine[^1] == '\r') fullLine = fullLine[..^1];

        return IsFenceCloser(fullLine, tracker.ActiveFenceChar, tracker.ActiveFenceLen)
            ? visibleSource[..lastLineStart]
            : visibleSource;
    }

    private ParsedMarkdownBlock GetOrParseStableBlock(
        string raw,
        MarkdownBlockKind kind,
        string configKey,
        ref int reusedCount,
        ref int parsedCount)
    {
        string key = $"{configKey}\0{(int)kind}\0{raw}";
        if (stableBlockCache.TryGet(key, out var cached))
        {
            reusedCount++;
            TotalStableBlocksReused++;
            return cached;
        }

        var parsed = ParseSingleBlock(raw, kind, refLinks: null, isClosed: true);
        parsedCount++;
        TotalStableBlocksParsed++;
        stableBlockCache.Put(key, parsed);
        return parsed;
    }

    private IReadOnlyList<ParsedMarkdownBlock> SplitAndParseAllBlocks(
        string effective,
        Dictionary<string, string> refLinks,
        HashSet<int> refDefLineIndices,
        bool isStreaming,
        string? fullAuthoritativeSource,
        out int parsedCount,
        out bool hadDeferredTransform)
    {
        var rawBlocks = SplitTopLevelRawBlocks(effective, isStreaming, fullAuthoritativeSource, refDefLineIndices, out hadDeferredTransform);
        var list = new List<ParsedMarkdownBlock>(rawBlocks.Count);
        parsedCount = 0;
        foreach (var raw in rawBlocks)
        {
            list.Add(ParseSingleBlock(raw.RawText, raw.Kind, refLinks, isClosed: raw.IsClosed));
            parsedCount++;
        }
        return list;
    }

    private static string NormalizeReferenceKey(string key) =>
        Regex.Replace(key.Trim(), @"\s+", " ");

    private static int MeasureLeadingColumns(string line)
    {
        int cols = 0;
        for (int i = 0; i < line.Length; i++)
        {
            if (line[i] == ' ') cols++;
            else if (line[i] == '\t') cols += 4 - (cols % 4);
            else break;
        }
        return cols;
    }

    private enum ContainerFrameKind
    {
        BlockQuote,
        ListItem,
    }

    private readonly record struct ContainerFrame(ContainerFrameKind Kind, int ContentIndent);

    private readonly record struct ContainerLineOutcome(
        bool InsideFence,
        bool OpenedFence,
        bool ClosedFence,
        int ContainerDepth,
        bool ContainerTransitioned,
        string ContentAfterContainers,
        int PrefixCharsConsumed);

    /// <summary>
    /// Shared CommonMark container &amp; fence state tracker used by reference-definition scanning,
    /// streaming partial-closer suppression, and block splitting (§4.1.2 &amp; §5.7):
    /// - Tracks nested <c>BlockQuote</c> and <c>ListItem(contentIndent)</c> container frames.
    /// - Records the container depth owning an open fenced code block; exiting the owning container
    ///   (e.g. blank line exiting blockquote, or unindented line exiting list item) immediately closes
    ///   the fence before processing the current line.
    /// - While inside a fence, strips ONLY the fence owner's container prefixes so nested markers like
    ///   <c>&gt; ```</c> or <c>- ```</c> inside a top-level fence can NEVER falsely close the fence.
    /// </summary>
    private sealed class MarkdownContainerTracker
    {
        private readonly List<ContainerFrame> stack = new();
        private bool inFence;
        private int fenceOwnerDepth;
        private char fenceChar;
        private int fenceLen;

        public bool InFence => inFence;
        public int FenceOwnerDepth => fenceOwnerDepth;
        public char ActiveFenceChar => fenceChar;
        public int ActiveFenceLen => fenceLen;
        public int Depth => stack.Count;

        public bool TryStripActiveFenceOwnerPrefixes(string rawLine, out string remainder, out int charsConsumed)
        {
            remainder = rawLine;
            charsConsumed = 0;
            if (!inFence) return false;
            int matched = MatchExistingStack(rawLine, fenceOwnerDepth, out remainder, out charsConsumed);
            return matched == fenceOwnerDepth;
        }

        public bool TryMatchExactStack(string rawLine, out string remainder)
        {
            int matched = MatchExistingStack(rawLine, stack.Count, out remainder, out _);
            return matched == stack.Count;
        }

        public bool MatchesPrefix(string rawLine, int depth, out string remainder)
        {
            int matched = MatchExistingStack(rawLine, depth, out remainder, out _);
            return matched == depth;
        }

        public ContainerLineOutcome ProcessLine(
            string rawLine,
            bool isStreaming,
            bool hasNewline,
            int lineStartOffset,
            string? fullAuthoritativeSource,
            out bool deferredStreamingTransform,
            bool inActiveParagraph = false)
        {
            deferredStreamingTransform = false;
            bool containerTransitioned = false;

            if (inFence)
            {
                int matched = MatchExistingStack(rawLine, fenceOwnerDepth, out string fenceLocal, out int ownerConsumed);
                if (matched == fenceOwnerDepth)
                {
                    bool isLastUnterminated = !hasNewline;
                    if (IsConfirmedStreamingFenceCloser(
                            fenceLocal,
                            isStreaming,
                            isLastUnterminated,
                            lineStartOffset + ownerConsumed,
                            fenceChar,
                            fenceLen,
                            fullAuthoritativeSource,
                            out bool deferredCloser))
                    {
                        inFence = false;
                        fenceChar = '\0';
                        fenceLen = 0;
                        fenceOwnerDepth = 0;
                        return new ContainerLineOutcome(false, false, true, stack.Count, false, fenceLocal, ownerConsumed);
                    }
                    if (deferredCloser) deferredStreamingTransform = true;
                    return new ContainerLineOutcome(true, false, false, stack.Count, false, fenceLocal, ownerConsumed);
                }

                // Owning container exited: close the fence and unwind stack to matched depth,
                // then fall through to parse this line outside the fence!
                inFence = false;
                fenceChar = '\0';
                fenceLen = 0;
                fenceOwnerDepth = 0;
                if (matched < stack.Count)
                {
                    stack.RemoveRange(matched, stack.Count - matched);
                    containerTransitioned = true;
                }
            }

            int depthMatched = MatchExistingStack(rawLine, stack.Count, out string rem, out int consumed);
            if (depthMatched < stack.Count)
            {
                stack.RemoveRange(depthMatched, stack.Count - depthMatched);
                containerTransitioned = true;
            }

            // Exiting a container closes any prior paragraph (so sibling list items like "1. a\n2. [id]: ..."
            // can always open), whereas continuing mid-paragraph requires CommonMark §5.2 list interruption rules.
            bool effectiveInParagraph = inActiveParagraph && !containerTransitioned;

            // Open any newly entered container markers (blockquotes and list items, incl. sibling list switches) on this line.
            while (true)
            {
                if (TryStripBlockQuotePrefix(rem, out string afterBq, out int bqConsumed))
                {
                    stack.Add(new ContainerFrame(ContainerFrameKind.BlockQuote, 0));
                    rem = afterBq;
                    consumed += bqConsumed;
                    containerTransitioned = true;
                    effectiveInParagraph = false;
                    continue;
                }
                if (TryStripListItemOpener(rem, out string afterList, out int listConsumed, out int contentIndent, out bool canInterruptParagraph)
                    && (!effectiveInParagraph || canInterruptParagraph))
                {
                    stack.Add(new ContainerFrame(ContainerFrameKind.ListItem, contentIndent));
                    rem = afterList;
                    consumed += listConsumed;
                    containerTransitioned = true;
                    effectiveInParagraph = false;
                    continue;
                }
                break;
            }

            if (IsConfirmedStreamingFenceOpener(
                    rem,
                    isStreaming,
                    hasNewline,
                    lineStartOffset + consumed,
                    fullAuthoritativeSource,
                    out char ch,
                    out int len,
                    out bool deferredOpener))
            {
                inFence = true;
                fenceOwnerDepth = stack.Count;
                fenceChar = ch;
                fenceLen = len;
                return new ContainerLineOutcome(true, true, false, stack.Count, containerTransitioned, rem, consumed);
            }

            if (deferredOpener) deferredStreamingTransform = true;
            return new ContainerLineOutcome(false, false, false, stack.Count, containerTransitioned, rem, consumed);
        }

        private int MatchExistingStack(string rawLine, int maxDepth, out string remainder, out int charsConsumed)
        {
            int matched = 0;
            int pos = 0;
            int limit = Math.Min(maxDepth, stack.Count);

            for (int d = 0; d < limit; d++)
            {
                var frame = stack[d];
                string slice = rawLine[pos..];
                if (frame.Kind == ContainerFrameKind.BlockQuote)
                {
                    if (TryStripBlockQuotePrefix(slice, out _, out int bqConsumed))
                    {
                        pos += bqConsumed;
                        matched++;
                        continue;
                    }
                    break;
                }

                // ListItem: blank lines stay inside the list container; non-blank lines require >= ContentIndent columns.
                if (IsAsciiBlankLine(slice))
                {
                    matched++;
                    continue;
                }

                int cols = 0;
                int idx = 0;
                while (idx < slice.Length && cols < frame.ContentIndent)
                {
                    if (slice[idx] == ' ')
                    {
                        cols++;
                        idx++;
                    }
                    else if (slice[idx] == '\t')
                    {
                        cols += 4 - (cols % 4);
                        idx++;
                    }
                    else
                    {
                        break;
                    }
                }
                if (cols >= frame.ContentIndent)
                {
                    pos += idx;
                    matched++;
                    continue;
                }
                break;
            }

            charsConsumed = pos;
            remainder = rawLine[pos..];
            return matched;
        }
    }

    private static bool TryStripBlockQuotePrefix(string line, out string remainder, out int charsConsumed)
    {
        remainder = line;
        charsConsumed = 0;
        int i = 0;
        while (i < line.Length && i < 3 && line[i] == ' ') i++;
        if (i >= line.Length || line[i] != '>') return false;
        i++;
        if (i < line.Length && line[i] == ' ') i++;
        charsConsumed = i;
        remainder = line[i..];
        return true;
    }

    private static bool TryStripListItemOpener(string line, out string remainder, out int charsConsumed, out int contentIndent) =>
        TryStripListItemOpener(line, out remainder, out charsConsumed, out contentIndent, out _);

    private static bool TryStripListItemOpener(
        string line,
        out string remainder,
        out int charsConsumed,
        out int contentIndent,
        out bool canInterruptParagraph)
    {
        remainder = line;
        charsConsumed = 0;
        contentIndent = 0;
        canInterruptParagraph = false;
        int i = 0;
        while (i < line.Length && i < 3 && line[i] == ' ') i++;
        if (i >= line.Length) return false;

        int markerStart = i;
        bool isOrdered = false;
        int startNumber = 0;
        if (line[i] is '-' or '*' or '+')
        {
            i++;
        }
        else if (line[i] is >= '0' and <= '9')
        {
            isOrdered = true;
            int digits = 0;
            while (i < line.Length && line[i] is >= '0' and <= '9' && digits < 9)
            {
                startNumber = startNumber * 10 + (line[i] - '0');
                i++;
                digits++;
            }
            if (i >= line.Length || (line[i] != '.' && line[i] != ')')) return false;
            i++;
        }
        else
        {
            return false;
        }

        if (i >= line.Length || (line[i] != ' ' && line[i] != '\t')) return false;
        int afterMarker = i;
        int spaces = 0;
        while (i < line.Length && (line[i] == ' ' || line[i] == '\t'))
        {
            spaces += line[i] == '\t' ? 4 : 1;
            i++;
            if (spaces >= 1 && i < line.Length && line[i] != ' ' && line[i] != '\t') break;
        }
        // CommonMark: a bullet line that is actually a thematic break (e.g. "- - -") is NOT a list item.
        if (ThematicBreakRegex.IsMatch(line)) return false;

        charsConsumed = i;
        contentIndent = markerStart + (afterMarker - markerStart) + Math.Max(1, Math.Min(spaces, 4));
        remainder = line[i..];
        // CommonMark §5.2: ONLY a non-empty list item, and for ordered lists ONLY start number 1,
        // can interrupt a paragraph (never "2. ..." or empty markers like "-   " / "1.   ").
        canInterruptParagraph = !IsAsciiBlankLine(remainder) && (!isOrdered || startNumber == 1);
        return true;
    }

    private static ReadOnlySpan<char> TrimAsciiSpacesAndTabs(ReadOnlySpan<char> span) => span.Trim(" \t");
    private static string TrimAsciiSpacesAndTabs(string text) => text.Trim(' ', '\t');
    private static ReadOnlySpan<char> TrimStartAsciiSpacesAndTabs(ReadOnlySpan<char> span) => span.TrimStart(" \t");
    private static string TrimStartAsciiSpacesAndTabs(string text) => text.TrimStart(' ', '\t');

    /// <summary>CommonMark §2.2 / GFM §4.10 blank-line predicate (strictly ASCII space/tab/line-ending, never Unicode NBSP/ideographic space).</summary>
    private static bool IsAsciiBlankLine(string line)
    {
        for (int i = 0; i < line.Length; i++)
        {
            if (line[i] is not (' ' or '\t' or '\r' or '\n')) return false;
        }
        return true;
    }

    private static bool IsPipePrefixedLine(string line)
    {
        ReadOnlySpan<char> trimmed = TrimStartAsciiSpacesAndTabs(line.AsSpan());
        return trimmed.Length > 0 && trimmed[0] == '|';
    }

    private readonly record struct ParsedRefDef(string Key, string Destination, int EndLineIndex);

    /// <summary>
    /// Strict CommonMark §4.3/§5.2 + GFM §4.10 context-aware paragraph-interruption predicate for multi-line
    /// reference-definition label, destination, and title continuation lines:
    /// - Unconditional: blank lines, fenced code openers, ATX headings, thematic breaks, blockquotes, and
    ///   ONLY non-empty unordered or start-1 ordered list items (never "2. ..." or empty non-Setext markers like "+"/"*"/"1.").
    /// - Context-aware Setext (§4.3): <c>===</c>/<c>---</c>/bare <c>-</c> interrupts whenever preceded by a non-blank line.
    /// - Context-aware GFM table (§4.10): interrupts ONLY when <paramref name="lineContent"/> has pipes AND the
    ///   immediately following line on the same container stack is a valid matching-column GFM delimiter row
    ///   (preserving ordinary single-line pipe text like <c>a | b</c>).
    /// </summary>
    private static bool StartsCommonMarkBlockInterruptor(
        IReadOnlyList<string> lines,
        int lineIndex,
        string lineContent,
        MarkdownContainerTracker? trackerAtStart,
        bool hasPrecedingNonBlankLine)
    {
        if (IsAsciiBlankLine(lineContent)) return true;
        if (TryParseFenceOpener(lineContent.AsSpan(), out _, out _)) return true;
        if (HeadingRegex.IsMatch(lineContent) || AtxEmptyHeadingRegex.IsMatch(lineContent)) return true;
        if (ThematicBreakRegex.IsMatch(lineContent)) return true;
        if (hasPrecedingNonBlankLine && SetextUnderlineRegex.IsMatch(lineContent)) return true;
        if (TryStripBlockQuotePrefix(lineContent, out _, out _)) return true;
        if (TryStripListItemOpener(lineContent, out _, out _, out _, out bool canInterruptParagraph) && canInterruptParagraph) return true;
        if (StartsGfmTableAt(lines, lineIndex, lineContent, trackerAtStart)) return true;
        return false;
    }

    /// <summary>
    /// Shared GFM table body continuation predicate used by BOTH reference-definition scanning and
    /// block splitting: continues an open table ONLY if the line contains <c>|</c> and does NOT start
    /// a CommonMark block interruptor (blank line, fenced code <c>```</c>/<c>~~~</c> with <c>|</c> in
    /// info string, ATX heading <c># a | b</c>, blockquote <c>&gt; a | b</c>, thematic break, or interrupting list item).
    /// </summary>
    private static bool IsTableContinuationLine(string lineContent)
    {
        if (IsAsciiBlankLine(lineContent) || !lineContent.Contains('|')) return false;
        if (TryParseFenceOpener(lineContent.AsSpan(), out _, out _)) return false;
        if (HeadingRegex.IsMatch(lineContent) || AtxEmptyHeadingRegex.IsMatch(lineContent)) return false;
        if (ThematicBreakRegex.IsMatch(lineContent)) return false;
        if (TryStripBlockQuotePrefix(lineContent, out _, out _)) return false;
        if (TryStripListItemOpener(lineContent, out _, out _, out _, out bool canInterrupt) && canInterrupt) return false;
        return true;
    }

    /// <summary>
    /// Returns true if an unterminated streaming line (after 0..3 leading spaces) consists solely of
    /// a single thematic-break marker character (<c>-</c>, <c>*</c>, or <c>_</c>) plus spaces/tabs,
    /// so appending more of that marker could turn it into a thematic break (<c>- - -</c>, <c>* * *</c>).
    /// </summary>
    private static bool CouldBecomeThematicBreakOnAppend(string lineContent)
    {
        int i = 0;
        while (i < lineContent.Length && i < 3 && lineContent[i] == ' ') i++;
        if (i >= lineContent.Length) return false;
        char marker = lineContent[i];
        if (marker is not ('-' or '*' or '_')) return false;
        for (; i < lineContent.Length; i++)
        {
            char c = lineContent[i];
            if (c != marker && c != ' ' && c != '\t') return false;
        }
        return true;
    }

    /// <summary>
    /// Returns true if <paramref name="prevLine"/> could be a GFM table header (valid header line with an
    /// unescaped <c>|</c>) AND an unterminated streaming <paramref name="lineContent"/> (after optional 0..3
    /// leading spaces) consists solely of valid GFM table delimiter characters (<c>[ \t|:-]</c>, with at
    /// least one <c>-</c>, <c>:</c>, or <c>|</c>), so appending more delimiter characters could turn
    /// <paramref name="prevLine"/> + <paramref name="lineContent"/> into a confirmed GFM table.
    /// </summary>
    private static bool CouldBecomeGfmTableDelimiterOnAppend(string? prevLine, string lineContent)
    {
        if (string.IsNullOrEmpty(prevLine) || !IsValidGfmTableHeaderLine(prevLine)) return false;

        int i = 0;
        while (i < lineContent.Length && i < 3 && lineContent[i] == ' ') i++;
        if (i >= lineContent.Length) return false;

        bool hasDelimiterChar = false;
        for (; i < lineContent.Length; i++)
        {
            char c = lineContent[i];
            if (c is '-' or ':' or '|')
            {
                hasDelimiterChar = true;
            }
            else if (c is not (' ' or '\t'))
            {
                return false;
            }
        }
        return hasDelimiterChar;
    }

    private static bool IsConfirmedNonTableBlockStart(
        string lineContent,
        string? candidateTableHeader,
        bool isStreaming,
        bool hasNewline,
        int lineStartOffset,
        string? fullAuthoritativeSource,
        out bool deferredStreaming)
    {
        deferredStreaming = false;
        if (isStreaming && !hasNewline
            && (CouldBecomeThematicBreakOnAppend(lineContent)
                || CouldBecomeGfmTableDelimiterOnAppend(candidateTableHeader, lineContent)))
        {
            deferredStreaming = true;
            return false;
        }
        if (HeadingRegex.IsMatch(lineContent)) return true;
        if (AtxEmptyHeadingRegex.IsMatch(lineContent))
        {
            if (isStreaming && !hasNewline)
            {
                deferredStreaming = true;
                return false;
            }
            return true;
        }
        if (TryStripBlockQuotePrefix(lineContent, out _, out _)) return true;
        if (TryStripListItemOpener(lineContent, out _, out _, out _, out bool canInterrupt) && canInterrupt) return true;
        if (IsConfirmedStreamingThematicBreak(lineContent, isStreaming, hasNewline, out bool defBreak)) return true;
        if (defBreak) deferredStreaming = true;
        if (IsConfirmedStreamingFenceOpener(lineContent, isStreaming, hasNewline, lineStartOffset, fullAuthoritativeSource, out _, out _, out bool defFence)) return true;
        if (defFence) deferredStreaming = true;
        return false;
    }

    private static bool IsOnlySpacesUpToThree(string line)
    {
        if (line.Length > 3) return false;
        for (int k = 0; k < line.Length; k++)
        {
            if (line[k] != ' ') return false;
        }
        return true;
    }

    private static bool IsValidGfmTableHeaderLine(string lineContent)
    {
        if (!HasUnescapedPipe(lineContent)) return false;
        if (TryParseFenceOpener(lineContent.AsSpan(), out _, out _)) return false;
        if (HeadingRegex.IsMatch(lineContent)) return false;
        if (TryStripBlockQuotePrefix(lineContent, out _, out _)) return false;
        if (TryStripListItemOpener(lineContent, out _, out _, out _)) return false;
        return CountGfmTableCells(lineContent) > 0;
    }

    private static bool StartsGfmTableAt(
        IReadOnlyList<string> lines,
        int lineIndex,
        string lineContent,
        MarkdownContainerTracker? trackerAtStart)
    {
        if (lineIndex + 1 >= lines.Count || !IsValidGfmTableHeaderLine(lineContent)) return false;
        int headerCells = CountGfmTableCells(lineContent);
        if (headerCells <= 0) return false;

        string nextRaw = TrimLineEnding(lines[lineIndex + 1]);
        string nextContent;
        if (trackerAtStart is not null)
        {
            if (!trackerAtStart.TryMatchExactStack(nextRaw, out nextContent)) return false;
        }
        else
        {
            nextContent = nextRaw;
        }

        if (!TryCountGfmTableDelimiterCells(nextContent, out int delimCells)) return false;
        return delimCells == headerCells;
    }

    private static bool HasUnescapedPipe(string line)
    {
        for (int i = 0; i < line.Length; i++)
        {
            if (line[i] == '\\' && i + 1 < line.Length) { i++; continue; }
            if (line[i] == '|') return true;
        }
        return false;
    }

    private static int CountGfmTableCells(string line)
    {
        ReadOnlySpan<char> trimmed = TrimAsciiSpacesAndTabs(line.AsSpan());
        if (trimmed.Length == 0) return 0;
        int start = trimmed[0] == '|' ? 1 : 0;
        int end = trimmed.Length;
        if (end > start && trimmed[end - 1] == '|')
        {
            int backslashes = 0;
            for (int k = end - 2; k >= start && trimmed[k] == '\\'; k--) backslashes++;
            if (backslashes % 2 == 0) end--;
        }
        if (end <= start) return 0;
        int cells = 1;
        for (int i = start; i < end; i++)
        {
            if (trimmed[i] == '\\' && i + 1 < end) { i++; continue; }
            if (trimmed[i] == '|') cells++;
        }
        return cells;
    }

    private static bool TryCountGfmTableDelimiterCells(string line, out int cellCount)
    {
        cellCount = 0;
        ReadOnlySpan<char> trimmed = TrimAsciiSpacesAndTabs(line.AsSpan());
        if (trimmed.Length == 0 || !trimmed.Contains('-')) return false;
        int start = trimmed[0] == '|' ? 1 : 0;
        int end = trimmed.Length;
        if (end > start && trimmed[end - 1] == '|') end--;
        if (end <= start) return false;

        int pos = start;
        int count = 0;
        while (pos <= end)
        {
            int relPipe = trimmed[pos..end].IndexOf('|');
            int segEnd = relPipe >= 0 ? pos + relPipe : end;
            ReadOnlySpan<char> cell = TrimAsciiSpacesAndTabs(trimmed[pos..segEnd]);
            if (cell.Length == 0) return false;
            int cIdx = 0;
            if (cell[cIdx] == ':') cIdx++;
            int dashStart = cIdx;
            while (cIdx < cell.Length && cell[cIdx] == '-') cIdx++;
            if (cIdx == dashStart) return false;
            if (cIdx < cell.Length && cell[cIdx] == ':') cIdx++;
            if (cIdx != cell.Length) return false;
            count++;
            if (relPipe < 0) break;
            pos = segEnd + 1;
        }
        cellCount = count;
        return count > 0;
    }

    /// <summary>
    /// Strict CommonMark §4.7 link reference definition parser:
    /// - Parses <c>[label]:</c> (up to 5 lines within the same container stack, terminating on any block interruptor),
    /// - Parses destination on the same line OR immediately following line (<c>&lt;...&gt;</c> or balanced bare URI),
    /// - Parses optional delimited title (<c>"..."</c>, <c>'...'</c>, <c>(...)</c>) ONLY when properly delimited with
    ///   no trailing non-whitespace on its closing line and zero CommonMark block interruptors on continuation lines,
    /// - Rejects invalid trailing junk on the destination line (e.g. <c>[id]: https://example.org xy</c>),
    /// - Defers unterminated trailing lines during active streaming (<c>isStreaming &amp;&amp; !hasNewline</c>) so
    ///   incomplete ref-defs never activate early and cause visible-text jumps!
    /// </summary>
    private static bool TryParseCommonMarkRefDefAt(
        IReadOnlyList<string> lines,
        int startIndex,
        string firstLineContent,
        MarkdownContainerTracker trackerAtStart,
        bool isStreaming,
        out ParsedRefDef parsed,
        out bool deferredStreaming)
    {
        parsed = default;
        deferredStreaming = false;

        int p = 0;
        while (p < firstLineContent.Length && p < 3 && firstLineContent[p] == ' ') p++;
        if (p >= firstLineContent.Length || firstLineContent[p] != '[') return false;

        // 1. Parse [label]: (allowing cross-line labels within the same container stack, max 5 lines / 999 chars).
        var labelSb = new StringBuilder();
        int curLineIdx = startIndex;
        string curContent = firstLineContent;
        int pos = p + 1;
        bool closedBracket = false;

        while (true)
        {
            while (pos < curContent.Length)
            {
                char ch = curContent[pos];
                if (ch == '\\' && pos + 1 < curContent.Length)
                {
                    labelSb.Append(ch).Append(curContent[pos + 1]);
                    pos += 2;
                    continue;
                }
                if (ch == '[') return false;
                if (ch == ']')
                {
                    pos++;
                    closedBracket = true;
                    break;
                }
                labelSb.Append(ch);
                if (labelSb.Length > 999) return false;
                pos++;
            }
            if (closedBracket) break;

            int nextIdx = curLineIdx + 1;
            if (nextIdx >= lines.Count || nextIdx - startIndex >= 5) return false;
            string nextRaw = TrimLineEnding(lines[nextIdx]);
            if (!trackerAtStart.TryMatchExactStack(nextRaw, out string nextContent)) return false;
            if (StartsCommonMarkBlockInterruptor(lines, nextIdx, nextContent, trackerAtStart, hasPrecedingNonBlankLine: true)) return false;
            labelSb.Append(' ');
            curLineIdx = nextIdx;
            curContent = nextContent;
            pos = 0;
        }

        if (pos >= curContent.Length || curContent[pos] != ':') return false;
        string normalizedKey = NormalizeReferenceKey(labelSb.ToString());
        if (normalizedKey.Length == 0) return false;
        pos++; // consume ':'

        // 2. Parse destination on the same line OR on the immediately following line.
        while (pos < curContent.Length && (curContent[pos] == ' ' || curContent[pos] == '\t')) pos++;
        int destLineIdx = curLineIdx;
        string destLineContent = curContent;
        if (pos >= destLineContent.Length)
        {
            int nextIdx = curLineIdx + 1;
            if (nextIdx >= lines.Count) return false;
            string nextRaw = TrimLineEnding(lines[nextIdx]);
            if (!trackerAtStart.TryMatchExactStack(nextRaw, out string nextContent)) return false;
            if (StartsCommonMarkBlockInterruptor(lines, nextIdx, nextContent, trackerAtStart, hasPrecedingNonBlankLine: true)) return false;
            destLineIdx = nextIdx;
            destLineContent = nextContent;
            pos = 0;
            while (pos < destLineContent.Length && (destLineContent[pos] == ' ' || destLineContent[pos] == '\t')) pos++;
        }

        if (!TryParseCommonMarkDestination(destLineContent, ref pos, out string destination)) return false;

        int afterDestWsStart = pos;
        while (pos < destLineContent.Length && (destLineContent[pos] == ' ' || destLineContent[pos] == '\t')) pos++;
        int endLineIdx = destLineIdx;

        if (pos < destLineContent.Length)
        {
            // Non-whitespace remains on the destination line: MUST be separated by whitespace AND be a valid
            // delimited title with zero trailing non-whitespace on its closing line (else whole ref-def is INVALID!).
            if (pos == afterDestWsStart) return false;
            if (!TryParseCommonMarkTitle(lines, destLineIdx, destLineContent, pos, trackerAtStart, out int titleEndLine))
            {
                return false;
            }
            endLineIdx = titleEndLine;
        }
        else if (destLineIdx + 1 < lines.Count)
        {
            // Destination ended cleanly at EOL: consume next line ONLY if it is a valid full-line delimited title
            // AND the candidate first line does NOT itself start a CommonMark/GFM block (e.g. a 2-line GFM table
            // header `"a | b"\n--- | ---` which must never be swallowed as a ref-def title!).
            int candIdx = destLineIdx + 1;
            string candRaw = TrimLineEnding(lines[candIdx]);
            if (trackerAtStart.TryMatchExactStack(candRaw, out string candContent)
                && !StartsCommonMarkBlockInterruptor(lines, candIdx, candContent, trackerAtStart, hasPrecedingNonBlankLine: false))
            {
                int tp = 0;
                while (tp < candContent.Length && (candContent[tp] == ' ' || candContent[tp] == '\t')) tp++;
                if (tp < candContent.Length && (candContent[tp] is '"' or '\'' or '(')
                    && TryParseCommonMarkTitle(lines, candIdx, candContent, tp, trackerAtStart, out int titleEndLine))
                {
                    // Guard against deferring a completed destination line because an unterminated next line looks like a title.
                    if (!isStreaming || lines[titleEndLine].EndsWith('\n'))
                    {
                        endLineIdx = titleEndLine;
                    }
                    else
                    {
                        deferredStreaming = true;
                    }
                }
            }
        }

        // §5.7: During active streaming, do NOT activate an unterminated reference definition line
        // (prevents "[id]: https://example.org" -> " xy" or "[id]: read" -> "s!" re-parse jumps!).
        if (isStreaming && !lines[endLineIdx].EndsWith('\n'))
        {
            deferredStreaming = true;
            return false;
        }

        parsed = new ParsedRefDef(normalizedKey, destination, endLineIdx);
        return true;
    }

    private static bool TryParseCommonMarkDestination(string line, ref int pos, out string destination)
    {
        destination = "";
        if (pos >= line.Length) return false;

        if (line[pos] == '<')
        {
            int start = pos + 1;
            int i = start;
            while (i < line.Length)
            {
                char ch = line[i];
                if (ch == '\\' && i + 1 < line.Length)
                {
                    i += 2;
                    continue;
                }
                if (ch == '<') return false;
                if (ch == '>')
                {
                    destination = line[start..i];
                    pos = i + 1;
                    return true;
                }
                i++;
            }
            return false;
        }

        int bareStart = pos;
        int parenDepth = 0;
        int j = pos;
        while (j < line.Length)
        {
            char ch = line[j];
            if (ch <= ' ' || ch == 0x7F) break;
            if (ch == '\\' && j + 1 < line.Length)
            {
                j += 2;
                continue;
            }
            if (ch == '(')
            {
                parenDepth++;
                if (parenDepth > 32) return false;
            }
            else if (ch == ')')
            {
                if (parenDepth == 0) return false;
                parenDepth--;
            }
            j++;
        }
        if (j == bareStart || parenDepth != 0) return false;
        destination = line[bareStart..j];
        pos = j;
        return true;
    }

    private static bool TryParseCommonMarkTitle(
        IReadOnlyList<string> lines,
        int startLineIdx,
        string startLineContent,
        int startPos,
        MarkdownContainerTracker trackerAtStart,
        out int endLineIdx)
    {
        endLineIdx = startLineIdx;
        if (startPos >= startLineContent.Length) return false;
        char open = startLineContent[startPos];
        char close = open switch
        {
            '"' => '"',
            '\'' => '\'',
            '(' => ')',
            _ => '\0',
        };
        if (close == '\0') return false;

        int curLineIdx = startLineIdx;
        string curContent = startLineContent;
        int pos = startPos + 1;

        while (true)
        {
            while (pos < curContent.Length)
            {
                char ch = curContent[pos];
                if (ch == '\\' && pos + 1 < curContent.Length)
                {
                    pos += 2;
                    continue;
                }
                if (open == '(' && ch == '(') return false;
                if (ch == close)
                {
                    pos++;
                    // CommonMark §4.7: NO other non-whitespace characters may appear after the title on the same line!
                    while (pos < curContent.Length && (curContent[pos] == ' ' || curContent[pos] == '\t')) pos++;
                    if (pos != curContent.Length) return false;
                    endLineIdx = curLineIdx;
                    return true;
                }
                pos++;
            }

            int nextIdx = curLineIdx + 1;
            if (nextIdx >= lines.Count || nextIdx - startLineIdx >= 8) return false;
            string nextRaw = TrimLineEnding(lines[nextIdx]);
            if (!trackerAtStart.TryMatchExactStack(nextRaw, out string nextContent)) return false;
            if (StartsCommonMarkBlockInterruptor(lines, nextIdx, nextContent, trackerAtStart, hasPrecedingNonBlankLine: true)) return false;
            curLineIdx = nextIdx;
            curContent = nextContent;
            pos = 0;
        }
    }

    private static bool ContainsReferenceDefinitionsOutsideFences(
        string text,
        bool isStreaming,
        string? fullAuthoritativeSource,
        out Dictionary<string, string> refLinks,
        out HashSet<int> refDefLineIndices,
        out bool deferredStreamingTransform)
    {
        refLinks = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        refDefLineIndices = new HashSet<int>();
        deferredStreamingTransform = false;
        if (text.Length == 0) return false;

        var lines = SplitLinesPreservingNewlines(text);
        var lineOffsets = new int[lines.Count];
        int running = 0;
        for (int k = 0; k < lines.Count; k++)
        {
            lineOffsets[k] = running;
            running += lines[k].Length;
        }

        var tracker = new MarkdownContainerTracker();
        bool inParagraph = false;

        for (int i = 0; i < lines.Count; i++)
        {
            string rawLine = TrimLineEnding(lines[i]);
            bool hasNl = lines[i].EndsWith('\n');
            bool wasInFence = tracker.InFence;
            var outcome = tracker.ProcessLine(rawLine, isStreaming, hasNl, lineOffsets[i], fullAuthoritativeSource, out bool lineDeferred, inActiveParagraph: inParagraph);
            if (lineDeferred) deferredStreamingTransform = true;

            if (outcome.InsideFence || outcome.ClosedFence)
            {
                inParagraph = false;
                continue;
            }

            // Exiting a fence OR any container exit/open transition (incl. sibling list item switch
            // "- item\n- [id]: ...", "1. item\n2. [id]: ...", "> - item\n> - [id]: ...") closes any prior paragraph!
            if (wasInFence || outcome.ContainerTransitioned)
            {
                inParagraph = false;
            }

            string stripped = outcome.ContentAfterContainers;
            if (IsAsciiBlankLine(stripped))
            {
                inParagraph = false;
                continue;
            }

            // Setext heading underline (=== / --- / bare -) closes an active paragraph in exact parity with SplitTopLevelRawBlocks!
            if (inParagraph)
            {
                if (IsConfirmedStreamingSetextUnderline(stripped, isStreaming, hasNl, out bool defSetext))
                {
                    inParagraph = false;
                    continue;
                }
                if (defSetext) deferredStreamingTransform = true;
            }

            bool emptyAtxHere = AtxEmptyHeadingRegex.IsMatch(stripped);
            bool confirmedEmptyAtx = emptyAtxHere && (!isStreaming || hasNl);
            if (emptyAtxHere && !confirmedEmptyAtx) deferredStreamingTransform = true;

            if (HeadingRegex.IsMatch(stripped)
                || confirmedEmptyAtx
                || IsConfirmedStreamingThematicBreak(stripped, isStreaming, hasNl, out bool defHr))
            {
                inParagraph = false;
                continue;
            }
            if (defHr) deferredStreamingTransform = true;

            // GFM table block (pipe-prefixed when not in paragraph, or 2-line matching-column delimiter) closes
            // any prior paragraph and leaves inParagraph=false when the table ends, matching SplitTopLevelRawBlocks 100%!
            bool startsGfmTable = StartsGfmTableAt(lines, i, stripped, tracker);
            bool confirmedGfmTable = startsGfmTable && (!inParagraph || !isStreaming || (i + 1 < lines.Count && lines[i + 1].EndsWith('\n')));
            if (startsGfmTable && !confirmedGfmTable) deferredStreamingTransform = true;

            if (confirmedGfmTable || (!inParagraph && IsPipePrefixedLine(stripped)))
            {
                // Unconditionally consume validated GFM delimiter row (e.g. "- | -", "- | :-") before body rows!
                if (confirmedGfmTable && i + 1 < lines.Count)
                {
                    i++;
                }
                while (i + 1 < lines.Count)
                {
                    string nextRaw = TrimLineEnding(lines[i + 1]);
                    if (!tracker.TryMatchExactStack(nextRaw, out string nextStripped)) break;
                    if (!IsTableContinuationLine(nextStripped)) break;
                    i++;
                }
                inParagraph = false;
                continue;
            }

            // CommonMark §4.7: Link reference definitions cannot interrupt a paragraph.
            if (!inParagraph)
            {
                if (TryParseCommonMarkRefDefAt(lines, i, stripped, tracker, isStreaming, out var refDef, out bool refDeferred))
                {
                    refLinks.TryAdd(refDef.Key, refDef.Destination);
                    for (int ln = i; ln <= refDef.EndLineIndex; ln++)
                    {
                        refDefLineIndices.Add(ln);
                    }
                    // All continuation lines (i+1 .. refDef.EndLineIndex) were verified by TryMatchExactStack
                    // to remain on the exact same container stack without opening new containers or fences.
                    i = refDef.EndLineIndex;
                    inParagraph = false;
                    continue;
                }
                if (refDeferred)
                {
                    deferredStreamingTransform = true;
                }
            }

            inParagraph = true;
        }

        return refLinks.Count > 0;
    }

    private readonly record struct RawBlock(string RawText, MarkdownBlockKind Kind, bool IsClosed);

    private static bool IsConfirmedStreamingSetextUnderline(
        string lineText,
        bool isStreaming,
        bool hasNewline,
        out bool deferred)
    {
        deferred = false;
        if (!SetextUnderlineRegex.IsMatch(lineText)) return false;
        if (!isStreaming || hasNewline) return true;
        // §5.7: On an unterminated streaming line (e.g. "Title\n===" before "x" in "Title\n===x"),
        // keep as plain paragraph text until line-terminated so visible text never jumps!
        deferred = true;
        return false;
    }

    private static bool IsConfirmedStreamingThematicBreak(
        string lineText,
        bool isStreaming,
        bool hasNewline,
        out bool deferred)
    {
        deferred = false;
        if (!ThematicBreakRegex.IsMatch(lineText)) return false;
        if (!isStreaming || hasNewline) return true;
        // §5.7: On an unterminated streaming line (e.g. "------" before "x" arrives in "------xyz",
        // "***xyz", "___xyz", or "Title\n---x"), keep as plain paragraph text until line-terminated
        // so rendered visible text never jumps +N chars when a temporary thematic break fails!
        deferred = true;
        return false;
    }

    private static bool IsConfirmedStreamingFenceOpener(
        string lineText,
        bool isStreaming,
        bool hasNewline,
        int lineStartOffsetInSource,
        string? fullAuthoritativeSource,
        out char fenceChar,
        out int fenceLen,
        out bool deferred)
    {
        deferred = false;
        if (!TryParseFenceOpener(lineText.AsSpan(), out fenceChar, out fenceLen)) return false;
        if (!isStreaming || hasNewline) return true;

        // §5.7: On an unterminated streaming line, confirm the opener ONLY if fullAuthoritativeSource
        // already terminates this line with '\n' and the complete opener line is a valid fence opener
        // (prevents inline "```foo```" from turning into an empty CodeFence and then jumping +7 chars!).
        if (!string.IsNullOrEmpty(fullAuthoritativeSource)
            && lineStartOffsetInSource >= 0
            && lineStartOffsetInSource < fullAuthoritativeSource.Length)
        {
            int fullEnd = fullAuthoritativeSource.IndexOf('\n', lineStartOffsetInSource);
            if (fullEnd >= 0)
            {
                ReadOnlySpan<char> fullLine = fullAuthoritativeSource.AsSpan(lineStartOffsetInSource, fullEnd - lineStartOffsetInSource);
                if (fullLine.Length > 0 && fullLine[^1] == '\r') fullLine = fullLine[..^1];
                if (TryParseFenceOpener(fullLine, out char fullCh, out _) && fullCh == fenceChar)
                {
                    return true;
                }
            }
        }

        fenceChar = '\0';
        fenceLen = 0;
        deferred = true;
        return false;
    }

    private static bool IsConfirmedStreamingFenceCloser(
        string lineText,
        bool isStreaming,
        bool isLastLineWithoutNewline,
        int lineStartOffsetInSource,
        char fenceChar,
        int fenceLen,
        string? fullAuthoritativeSource,
        out bool deferred)
    {
        deferred = false;
        if (!IsFenceCloser(lineText.AsSpan(), fenceChar, fenceLen)) return false;
        if (!isStreaming || !isLastLineWithoutNewline) return true;

        // Require the closing fence line in fullAuthoritativeSource to be newline-terminated and still
        // a valid closer so "```" prefix of "```x" (or an unfinished chunk ending in "```") stays open!
        if (!string.IsNullOrEmpty(fullAuthoritativeSource)
            && lineStartOffsetInSource >= 0
            && lineStartOffsetInSource < fullAuthoritativeSource.Length)
        {
            int fullEnd = fullAuthoritativeSource.IndexOf('\n', lineStartOffsetInSource);
            if (fullEnd >= 0)
            {
                ReadOnlySpan<char> fullLine = fullAuthoritativeSource.AsSpan(lineStartOffsetInSource, fullEnd - lineStartOffsetInSource);
                if (fullLine.Length > 0 && fullLine[^1] == '\r') fullLine = fullLine[..^1];
                if (IsFenceCloser(fullLine, fenceChar, fenceLen))
                {
                    return true;
                }
            }
        }

        deferred = true;
        return false;
    }

    private static List<RawBlock> SplitTopLevelRawBlocks(
        string text,
        bool isStreaming,
        string? fullAuthoritativeSource,
        HashSet<int>? excludedRefDefLines,
        out bool deferredStreamingTransform)
    {
        deferredStreamingTransform = false;
        var blocks = new List<RawBlock>();
        if (text.Length == 0) return blocks;

        var lines = SplitLinesPreservingNewlines(text);
        var lineOffsets = new int[lines.Count];
        int running = 0;
        for (int k = 0; k < lines.Count; k++)
        {
            lineOffsets[k] = running;
            running += lines[k].Length;
        }

        int i = 0;
        while (i < lines.Count)
        {
            if (excludedRefDefLines is not null && excludedRefDefLines.Contains(i))
            {
                if (blocks.Count > 0)
                {
                    blocks[^1] = blocks[^1] with { IsClosed = true };
                }
                i++;
                continue;
            }

            string trimmed = TrimLineEnding(lines[i]);
            bool hasNl = lines[i].EndsWith('\n');

            if (IsConfirmedStreamingFenceOpener(trimmed, isStreaming, hasNl, lineOffsets[i], fullAuthoritativeSource, out char fenceChar, out int fenceLen, out bool defOpener))
            {
                var sb = new StringBuilder(lines[i]);
                bool closed = false;
                i++;
                while (i < lines.Count)
                {
                    sb.Append(lines[i]);
                    string inner = TrimLineEnding(lines[i]);
                    bool isLastUnterminated = i == lines.Count - 1 && !lines[i].EndsWith('\n');
                    int startOffset = lineOffsets[i];
                    i++;
                    if (IsConfirmedStreamingFenceCloser(inner, isStreaming, isLastUnterminated, startOffset, fenceChar, fenceLen, fullAuthoritativeSource, out bool defCloser))
                    {
                        closed = true;
                        break;
                    }
                    if (defCloser) deferredStreamingTransform = true;
                }
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.CodeFence, closed));
                continue;
            }
            if (defOpener) deferredStreamingTransform = true;

            if (IsAsciiBlankLine(trimmed))
            {
                if (blocks.Count > 0)
                {
                    var prev = blocks[^1];
                    blocks[^1] = prev with { RawText = prev.RawText + lines[i], IsClosed = true };
                }
                else
                {
                    blocks.Add(new RawBlock(lines[i], MarkdownBlockKind.Paragraph, true));
                }
                i++;
                continue;
            }

            bool topEmptyAtx = AtxEmptyHeadingRegex.IsMatch(trimmed);
            bool topConfirmedEmptyAtx = topEmptyAtx && (!isStreaming || hasNl);
            if (topEmptyAtx && !topConfirmedEmptyAtx) deferredStreamingTransform = true;

            if (HeadingRegex.IsMatch(trimmed) || topConfirmedEmptyAtx)
            {
                blocks.Add(new RawBlock(lines[i], MarkdownBlockKind.Heading, hasNl));
                i++;
                continue;
            }

            if (IsConfirmedStreamingThematicBreak(trimmed, isStreaming, hasNl, out bool defBreak))
            {
                blocks.Add(new RawBlock(lines[i], MarkdownBlockKind.ThematicBreak, hasNl));
                i++;
                continue;
            }
            if (defBreak) deferredStreamingTransform = true;

            bool startsGfmTable = StartsGfmTableAt(lines, i, trimmed, trackerAtStart: null);
            if (startsGfmTable || IsPipePrefixedLine(trimmed))
            {
                int tableStart = i;
                var sb = new StringBuilder(lines[i]);
                i++;
                // Unconditionally consume validated GFM delimiter row (e.g. "- | -", "- | :-") before body rows!
                if (startsGfmTable && i < lines.Count && (excludedRefDefLines is null || !excludedRefDefLines.Contains(i)))
                {
                    sb.Append(lines[i]);
                    i++;
                }
                while (i < lines.Count)
                {
                    if (excludedRefDefLines is not null && excludedRefDefLines.Contains(i)) break;
                    string nextTrim = TrimLineEnding(lines[i]);
                    if (!IsTableContinuationLine(nextTrim)) break;
                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = false;
                if (i < lines.Count)
                {
                    bool stopIsFinalUnterminated = isStreaming && i == lines.Count - 1 && !lines[i].EndsWith('\n');
                    if (!stopIsFinalUnterminated || (excludedRefDefLines?.Contains(i) == true))
                    {
                        closed = true;
                    }
                    else
                    {
                        string stopTrim = TrimLineEnding(lines[i]);
                        string? candidateHeader = i == tableStart + 1 ? trimmed : null;
                        closed = IsConfirmedNonTableBlockStart(
                            stopTrim,
                            candidateHeader,
                            isStreaming,
                            hasNewline: false,
                            lineOffsets[i],
                            fullAuthoritativeSource,
                            out bool tableStopDeferred);
                        if (tableStopDeferred) deferredStreamingTransform = true;
                    }
                }
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.TableRow, closed));
                continue;
            }

            if (TryStripBlockQuotePrefix(trimmed, out _, out _))
            {
                var bqTracker = new MarkdownContainerTracker();
                var sb = new StringBuilder(lines[i]);
                _ = bqTracker.ProcessLine(trimmed, isStreaming, hasNl, lineOffsets[i], fullAuthoritativeSource, out bool bqDef);
                if (bqDef) deferredStreamingTransform = true;
                i++;
                while (i < lines.Count)
                {
                    if (excludedRefDefLines is not null && excludedRefDefLines.Contains(i)) break;
                    string nextTrim = TrimLineEnding(lines[i]);
                    if (!TryStripBlockQuotePrefix(nextTrim, out _, out _)) break;
                    _ = bqTracker.ProcessLine(nextTrim, isStreaming, lines[i].EndsWith('\n'), lineOffsets[i], fullAuthoritativeSource, out bool nextBqDef);
                    if (nextBqDef) deferredStreamingTransform = true;
                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = false;
                if (i < lines.Count)
                {
                    string stopTrim = TrimLineEnding(lines[i]);
                    bool stopIsFinalUnterminated = isStreaming && i == lines.Count - 1 && !lines[i].EndsWith('\n');
                    closed = !stopIsFinalUnterminated || !IsOnlySpacesUpToThree(stopTrim);
                }
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.BlockQuote, closed));
                continue;
            }

            if (TryStripListItemOpener(trimmed, out _, out _, out int rootContentIndent))
            {
                var listTracker = new MarkdownContainerTracker();
                var sb = new StringBuilder(lines[i]);
                var firstOutcome = listTracker.ProcessLine(trimmed, isStreaming, hasNl, lineOffsets[i], fullAuthoritativeSource, out bool liDef);
                if (liDef) deferredStreamingTransform = true;
                bool prevLineClosedFence = firstOutcome.ClosedFence;
                i++;
                while (i < lines.Count)
                {
                    if (excludedRefDefLines is not null && excludedRefDefLines.Contains(i)) break;
                    string nextTrim = TrimLineEnding(lines[i]);
                    bool nextHasNl = lines[i].EndsWith('\n');

                    if (listTracker.InFence)
                    {
                        bool inFenceOwner = listTracker.TryStripActiveFenceOwnerPrefixes(nextTrim, out _, out _);
                        if (!inFenceOwner && (IsAsciiBlankLine(nextTrim) || MeasureLeadingColumns(nextTrim) < rootContentIndent))
                        {
                            // Unindented line exited the root list item and closed its owned fence!
                            break;
                        }
                        var fenceOutcome = listTracker.ProcessLine(nextTrim, isStreaming, nextHasNl, lineOffsets[i], fullAuthoritativeSource, out bool nextLiDef);
                        if (nextLiDef) deferredStreamingTransform = true;
                        prevLineClosedFence = fenceOutcome.ClosedFence;
                        sb.Append(lines[i]);
                        i++;
                        continue;
                    }

                    if (IsAsciiBlankLine(nextTrim))
                    {
                        // Keep blank line inside the list item ONLY if the next non-blank line is an indented continuation.
                        int lookAhead = i + 1;
                        while (lookAhead < lines.Count && IsAsciiBlankLine(TrimLineEnding(lines[lookAhead])))
                        {
                            lookAhead++;
                        }
                        if (lookAhead < lines.Count
                            && (excludedRefDefLines is null || !excludedRefDefLines.Contains(lookAhead))
                            && MeasureLeadingColumns(TrimLineEnding(lines[lookAhead])) >= rootContentIndent)
                        {
                            _ = listTracker.ProcessLine(nextTrim, isStreaming, nextHasNl, lineOffsets[i], fullAuthoritativeSource, out bool blankDef);
                            if (blankDef) deferredStreamingTransform = true;
                            prevLineClosedFence = false;
                            sb.Append(lines[i]);
                            i++;
                            continue;
                        }
                        break;
                    }

                    // Indented continuation (>= rootContentIndent) belongs to this list item and MUST flow through
                    // listTracker.ProcessLine FIRST (so indented fences/quotes/sublists like "  ~~~" never break out!).
                    if (MeasureLeadingColumns(nextTrim) >= rootContentIndent)
                    {
                        var contOutcome = listTracker.ProcessLine(nextTrim, isStreaming, nextHasNl, lineOffsets[i], fullAuthoritativeSource, out bool contLiDef);
                        if (contLiDef) deferredStreamingTransform = true;
                        prevLineClosedFence = contOutcome.ClosedFence;
                        sb.Append(lines[i]);
                        i++;
                        continue;
                    }

                    // Unindented non-blank line: cannot lazily continue a closed fence, and breaks on any top-level block starter.
                    bool liAmbiguousHr = isStreaming && !nextHasNl && CouldBecomeThematicBreakOnAppend(nextTrim);
                    bool liRawListStart = TryStripListItemOpener(nextTrim, out _, out _, out _);
                    if (liAmbiguousHr && liRawListStart) deferredStreamingTransform = true;
                    bool liEmptyAtx = AtxEmptyHeadingRegex.IsMatch(nextTrim);
                    bool liConfirmedEmptyAtx = liEmptyAtx && (!isStreaming || nextHasNl);
                    if (liEmptyAtx && !liConfirmedEmptyAtx) deferredStreamingTransform = true;
                    bool liBreak = IsConfirmedStreamingThematicBreak(nextTrim, isStreaming, nextHasNl, out bool liDefBreak);
                    if (liDefBreak) deferredStreamingTransform = true;
                    bool liFence = IsConfirmedStreamingFenceOpener(nextTrim, isStreaming, nextHasNl, lineOffsets[i], fullAuthoritativeSource, out _, out _, out bool liDefFence);
                    if (liDefFence) deferredStreamingTransform = true;

                    if (prevLineClosedFence
                        || (!liAmbiguousHr && liRawListStart)
                        || HeadingRegex.IsMatch(nextTrim)
                        || liConfirmedEmptyAtx
                        || TryStripBlockQuotePrefix(nextTrim, out _, out _)
                        || IsPipePrefixedLine(nextTrim)
                        || liBreak
                        || liFence)
                    {
                        break;
                    }

                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = false;
                if (i < lines.Count)
                {
                    if (!isStreaming)
                    {
                        closed = true;
                    }
                    else
                    {
                        // During streaming, a list item is closed ONLY once a non-blank line appears after it
                        // (otherwise trailing spaces after a blank line could still turn into an indented continuation).
                        int nonBlankIdx = i;
                        while (nonBlankIdx < lines.Count && IsAsciiBlankLine(TrimLineEnding(lines[nonBlankIdx])))
                        {
                            nonBlankIdx++;
                        }
                        closed = nonBlankIdx < lines.Count;
                    }
                }
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.ListItem, closed));
                continue;
            }

            var para = new StringBuilder(lines[i]);
            bool becameSetextHeading = false;
            i++;
            while (i < lines.Count)
            {
                if (excludedRefDefLines is not null && excludedRefDefLines.Contains(i)) break;
                string prevTrim = TrimLineEnding(lines[i - 1]);
                string nextTrim = TrimLineEnding(lines[i]);
                bool nextHasNl = lines[i].EndsWith('\n');
                if (IsConfirmedStreamingSetextUnderline(nextTrim, isStreaming, nextHasNl, out bool nextDefSetext))
                {
                    para.Append(lines[i]);
                    i++;
                    becameSetextHeading = true;
                    break;
                }
                if (nextDefSetext) deferredStreamingTransform = true;

                bool nextIsBreak = IsConfirmedStreamingThematicBreak(nextTrim, isStreaming, nextHasNl, out bool nextDefBreak);
                if (nextDefBreak) deferredStreamingTransform = true;
                bool nextIsFence = IsConfirmedStreamingFenceOpener(nextTrim, isStreaming, nextHasNl, lineOffsets[i], fullAuthoritativeSource, out _, out _, out bool nextDefFence);
                if (nextDefFence) deferredStreamingTransform = true;

                bool nextIsBlank = IsAsciiBlankLine(nextTrim);
                bool blankClosesPara = nextIsBlank && (!isStreaming || nextHasNl || i < lines.Count - 1);
                if (nextIsBlank && !blankClosesPara) deferredStreamingTransform = true;

                bool nextIsEmptyAtx = AtxEmptyHeadingRegex.IsMatch(nextTrim);
                bool emptyAtxClosesPara = nextIsEmptyAtx && (!isStreaming || nextHasNl);
                if (nextIsEmptyAtx && !emptyAtxClosesPara) deferredStreamingTransform = true;

                bool ambiguousHr = isStreaming && !nextHasNl && CouldBecomeThematicBreakOnAppend(nextTrim);
                bool ambiguousTableDelim = isStreaming && !nextHasNl && CouldBecomeGfmTableDelimiterOnAppend(prevTrim, nextTrim);
                bool rawListInterrupt = TryStripListItemOpener(nextTrim, out _, out _, out _, out bool listCanInterrupt) && listCanInterrupt;
                if ((ambiguousHr || ambiguousTableDelim) && rawListInterrupt) deferredStreamingTransform = true;

                bool tableStartsHere = StartsGfmTableAt(lines, i, nextTrim, trackerAtStart: null);
                bool confirmedTableInterrupt = tableStartsHere && (!isStreaming || (i + 1 < lines.Count && lines[i + 1].EndsWith('\n')));
                if (tableStartsHere && !confirmedTableInterrupt) deferredStreamingTransform = true;

                if (blankClosesPara
                    || HeadingRegex.IsMatch(nextTrim)
                    || emptyAtxClosesPara
                    || nextIsBreak
                    || (!ambiguousHr && !ambiguousTableDelim && rawListInterrupt)
                    || TryStripBlockQuotePrefix(nextTrim, out _, out _)
                    || confirmedTableInterrupt
                    || nextIsFence)
                {
                    break;
                }
                para.Append(lines[i]);
                i++;
            }
            bool paraClosed = becameSetextHeading || i < lines.Count;
            blocks.Add(new RawBlock(para.ToString(), becameSetextHeading ? MarkdownBlockKind.Heading : MarkdownBlockKind.Paragraph, paraClosed));
        }

        return blocks;
    }

    private static int ComputeFrozenBlockCount(List<RawBlock> blocks)
    {
        if (blocks.Count <= 1) return 0;
        int frozen = blocks.Count - 1;
        while (frozen > 0 && !blocks[frozen - 1].IsClosed)
        {
            frozen--;
        }
        return frozen;
    }

    private static ParsedMarkdownBlock ParseSingleBlock(
        string raw,
        MarkdownBlockKind kind,
        Dictionary<string, string>? refLinks,
        bool isClosed = true)
    {
        string normalized = raw.Replace("\r\n", "\n").TrimEnd('\n');
        // W-P4: Strip trailing whitespace-only blank lines appended after a closed fence/heading
        // so closing ``` or Setext/ATX heading parsing is never corrupted by " \n".
        if (kind is MarkdownBlockKind.CodeFence or MarkdownBlockKind.Heading && normalized.Contains('\n'))
        {
            var rawLines = normalized.Split('\n');
            int endLine = rawLines.Length;
            while (endLine > 1 && IsAsciiBlankLine(rawLines[endLine - 1]))
            {
                endLine--;
            }
            if (endLine < rawLines.Length)
            {
                normalized = string.Join('\n', rawLines[..endLine]);
            }
        }
        if (kind == MarkdownBlockKind.CodeFence)
        {
            var lines = normalized.Split('\n');
            string opener = lines.Length > 0 ? TrimAsciiSpacesAndTabs(lines[0]) : "";
            string lang = TrimAsciiSpacesAndTabs(opener.TrimStart('`', '~'));
            int bodyEnd = lines.Length;
            if (isClosed && lines.Length > 1 && TryParseFenceOpener(opener.AsSpan(), out char ch, out int len)
                && IsFenceCloser(lines[^1].AsSpan(), ch, len))
            {
                bodyEnd = lines.Length - 1;
            }
            string body = bodyEnd > 1 ? string.Join('\n', lines[1..bodyEnd]) : "";
            return new ParsedMarkdownBlock(raw, kind, 0, lang, body, Array.Empty<MarkdownInlineSpan>());
        }

        if (kind == MarkdownBlockKind.Heading)
        {
            var m = HeadingRegex.Match(normalized);
            if (m.Success)
            {
                return new ParsedMarkdownBlock(raw, kind, m.Groups[1].Value.Length, "", "", ParseInlines(m.Groups[2].Value, refLinks));
            }
            if (AtxEmptyHeadingRegex.IsMatch(normalized))
            {
                return new ParsedMarkdownBlock(raw, kind, TrimAsciiSpacesAndTabs(normalized).Length, "", "", Array.Empty<MarkdownInlineSpan>());
            }
            var hLines = normalized.Split('\n');
            if (hLines.Length >= 2 && SetextUnderlineRegex.IsMatch(hLines[^1]))
            {
                int setextLevel = TrimStartAsciiSpacesAndTabs(hLines[^1].AsSpan()).StartsWith('=') ? 1 : 2;
                string setextContent = string.Join('\n', hLines[..^1]);
                return new ParsedMarkdownBlock(raw, kind, setextLevel, "", "", ParseInlines(setextContent, refLinks));
            }
            return new ParsedMarkdownBlock(raw, kind, 1, "", "", ParseInlines(normalized, refLinks));
        }

        if (kind == MarkdownBlockKind.BlockQuote)
        {
            string stripped = string.Join('\n', normalized.Split('\n').Select(l => TrimStartAsciiSpacesAndTabs(TrimStartAsciiSpacesAndTabs(l).TrimStart('>'))));
            return new ParsedMarkdownBlock(raw, kind, 0, "", "", ParseInlines(stripped, refLinks));
        }

        return new ParsedMarkdownBlock(raw, kind, 0, "", "", ParseInlines(normalized, refLinks));
    }

    private static IReadOnlyList<MarkdownInlineSpan> ParseInlines(string text, Dictionary<string, string>? refLinks)
    {
        var spans = new List<MarkdownInlineSpan>();
        int last = 0;
        foreach (Match m in InlineTokenRegex.Matches(text))
        {
            if (m.Index > last)
            {
                spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, text[last..m.Index]));
            }

            string tok = m.Value;
            if (tok.StartsWith('`') && tok.EndsWith('`') && tok.Length > 2)
            {
                spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Code, tok[1..^1]));
            }
            else if (tok.StartsWith("**", StringComparison.Ordinal) && tok.EndsWith("**", StringComparison.Ordinal) && tok.Length > 4)
            {
                spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Bold, tok[2..^2]));
            }
            else if (tok.StartsWith('[') && tok.EndsWith(')'))
            {
                int mid = tok.IndexOf("](", StringComparison.Ordinal);
                if (mid > 0)
                {
                    spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Link, tok[1..mid], tok[(mid + 2)..^1]));
                }
                else
                {
                    spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, tok));
                }
            }
            else if (tok.StartsWith('[') && tok.EndsWith(']'))
            {
                int mid = tok.IndexOf("][", StringComparison.Ordinal);
                if (mid > 0)
                {
                    string label = tok[1..mid];
                    string key = NormalizeReferenceKey(tok[(mid + 2)..^1]);
                    if (refLinks is not null && refLinks.TryGetValue(key, out string? target))
                    {
                        spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Link, label, target));
                    }
                    else
                    {
                        spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, tok));
                    }
                }
                else
                {
                    spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, tok));
                }
            }
            else
            {
                spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, tok));
            }
            last = m.Index + m.Length;
        }
        if (last < text.Length)
        {
            spans.Add(new MarkdownInlineSpan(MarkdownInlineKind.Text, text[last..]));
        }
        return spans;
    }

    private static List<string> SplitLinesPreservingNewlines(string text)
    {
        var list = new List<string>();
        int pos = 0;
        while (pos < text.Length)
        {
            int nl = text.IndexOf('\n', pos);
            if (nl < 0)
            {
                list.Add(text[pos..]);
                break;
            }
            list.Add(text[pos..(nl + 1)]);
            pos = nl + 1;
        }
        return list;
    }

    private static string TrimLineEnding(string line) => line.TrimEnd('\r', '\n');

    private static bool TryParseFenceOpener(ReadOnlySpan<char> line, out char fenceChar, out int fenceLen)
    {
        fenceChar = '\0';
        fenceLen = 0;
        int i = 0;
        while (i < line.Length && i < 3 && line[i] == ' ') i++;
        if (i >= line.Length) return false;
        char ch = line[i];
        if (ch != '`' && ch != '~') return false;
        int start = i;
        while (i < line.Length && line[i] == ch) i++;
        int count = i - start;
        if (count < 3) return false;
        if (ch == '`' && line[i..].IndexOf('`') >= 0) return false;
        fenceChar = ch;
        fenceLen = count;
        return true;
    }

    private static bool IsFenceCloser(ReadOnlySpan<char> line, char fenceChar, int minLen)
    {
        int i = 0;
        while (i < line.Length && i < 3 && line[i] == ' ') i++;
        int start = i;
        while (i < line.Length && line[i] == fenceChar) i++;
        if (i - start < minLen) return false;
        while (i < line.Length)
        {
            if (line[i] != ' ' && line[i] != '\t') return false;
            i++;
        }
        return true;
    }
}

/// <summary>Result of validating a Markdown link target for safe desktop click/copy accessibility.</summary>
internal readonly record struct ResolvedMarkdownLink(
    string DisplayText,
    string? SafeHttpUri,
    string RawTarget);

/// <summary>
/// Allows only absolute <c>http</c>/<c>https</c> URIs for clickable shell launch; non-allowed schemes
/// (e.g. <c>javascript:</c>, <c>file:</c>) are never launched and render a readable text fallback.
/// </summary>
internal static class MarkdownLinkPolicy
{
    public static ResolvedMarkdownLink Classify(string? label, string? target, bool isStreaming = false)
    {
        string cleanLabel = label ?? "";
        string cleanTarget = (target ?? "").Trim();
        if (Uri.TryCreate(cleanTarget, UriKind.Absolute, out var uri)
            && (uri.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                || uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
        {
            return new ResolvedMarkdownLink(
                DisplayText: cleanLabel.Length > 0 ? cleanLabel : uri.AbsoluteUri,
                SafeHttpUri: uri.AbsoluteUri,
                RawTarget: cleanTarget);
        }

        // §5.7: During active streaming, keep link label length stable (never retroactively append " (target)"
        // to an earlier link when a reference definition arrives or mutates); expand readable fallback on finalize!
        if (isStreaming)
        {
            return new ResolvedMarkdownLink(
                DisplayText: cleanLabel.Length > 0 ? cleanLabel : cleanTarget,
                SafeHttpUri: null,
                RawTarget: cleanTarget);
        }

        string fallback = cleanTarget.Length > 0 && !string.Equals(cleanLabel, cleanTarget, StringComparison.Ordinal)
            ? (cleanLabel.Length > 0 ? $"{cleanLabel} ({cleanTarget})" : cleanTarget)
            : cleanLabel;
        return new ResolvedMarkdownLink(fallback, SafeHttpUri: null, RawTarget: cleanTarget);
    }
}
