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
    /// strips ONLY structurally broken trailing fragments (dangling UTF-16 high surrogate, trailing ZWJ,
    /// lone odd regional indicator) without dropping a valid ordinary final grapheme like "!".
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
    /// Monotonic safe cluster count during active streaming:
    /// - Holds back a dangling UTF-16 high surrogate PLUS the preceding cluster (since the pending
    ///   surrogate pair may complete into a skin-tone/VS/Extend modifier, e.g. "W👋\uD83C" -&gt; "W").
    /// - Holds back ONLY the final extensible/incomplete cluster otherwise (e.g. "AB👨" -&gt; "AB",
    ///   "AB👨\u200D" -&gt; "AB", "AB👨\u200D\uD83D" -&gt; "AB"), never retracting already-confirmed "B"!
    /// </summary>
    public int GetSafeClusterCount(bool isStreaming)
    {
        int total = clusterEnds.Count;
        if (!isStreaming || total == 0) return total;

        int safe = total;
        if (IsDanglingHighSurrogateCluster(safe - 1))
        {
            // Pending high surrogate could complete into an Extend/Modifier code point for cluster safe-2.
            safe--;
            if (safe > 0 && IsPotentiallyExtensibleCluster(safe - 1))
            {
                safe--;
            }
        }
        else if (IsPotentiallyExtensibleCluster(safe - 1))
        {
            // Hold back the final 1 cluster until a following cluster boundary confirms it or stream finalizes.
            safe--;
        }

        // Guard against any rare remaining structural fragment (never fires on confirmed base clusters like "B").
        while (safe > 0 && IsIncompleteTrailingCluster(safe - 1))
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
    /// existing snapshot "AB👨") is extended by a trailing ZWJ (\u200D) or dangling high surrogate, trims the
    /// trailing incomplete code unit so neither a dangling ZWJ nor a half surrogate is ever exposed, while
    /// preserving the already-committed prefix ("AB👨") without retracting it.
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
                if (char.IsHighSurrogate(last) || last == '\u200D' || (end - clusterStart == 1 && last == '\r'))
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

    private bool IsDanglingHighSurrogateCluster(int index)
    {
        ReadOnlySpan<char> cluster = GetClusterSpan(index);
        return cluster.Length > 0 && char.IsHighSurrogate(cluster[^1]);
    }

    private bool IsPotentiallyExtensibleCluster(int index)
    {
        ReadOnlySpan<char> cluster = GetClusterSpan(index);
        if (cluster.Length == 0) return false;
        // LF is a hard UAX #29 terminator (GB4: LF ÷ Any) and cannot be extended by combining marks/ZWJ/RI.
        if (cluster.Length == 1 && cluster[0] == '\n') return false;
        if (cluster.Length == 2 && cluster[0] == '\r' && cluster[1] == '\n') return false;
        return true;
    }

    private bool IsIncompleteTrailingCluster(int index)
    {
        ReadOnlySpan<char> cluster = GetClusterSpan(index);
        if (cluster.Length == 0) return false;
        if (char.IsHighSurrogate(cluster[^1])) return true;
        if (cluster[^1] == '\u200D') return true;
        if (cluster.Length == 1 && cluster[0] == '\r') return true;
        if (IsSingleRegionalIndicatorCluster(cluster)) return true;
        return false;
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

    private readonly List<StreamingGraphemeCache> blockCaches = new();
    private string currentItemId = "";
    private bool isStreaming;
    private bool selectionActive;
    private bool reducedMotion;
    private bool wasIdle = true;
    private double credit;

    public string CurrentItemId => currentItemId;
    public bool IsStreaming => isStreaming;
    public bool SelectionActive => selectionActive;
    public int BlockCount => blockCaches.Count;
    public int TotalGraphemes => SumTotalClusters();
    public int SafeGraphemes => ComputeSafeTotalClusters(isStreaming);
    public int RevealedGraphemes { get; private set; }
    public int PendingSafeGraphemes => Math.Max(0, SafeGraphemes - RevealedGraphemes);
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
            isStreaming = streaming;
            UpdateBlockCaches(blockTexts);

            if (!streaming || reducedMotion)
            {
                RevealedGraphemes = SumTotalClusters();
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

        if (!streaming || selectionActive || reducedMotion)
        {
            RevealedGraphemes = SumTotalClusters();
            credit = 0.0;
            wasIdle = true;
        }
        else if (!isPureAppend)
        {
            // §5.7: Non-append rewrite or shrink replaces atomically without truncating ordinary final graphemes.
            RevealedGraphemes = ComputeCompleteTotalClusters(isStreaming: true);
            credit = 0.0;
            wasIdle = true;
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
        return RevealedGraphemes != prevRevealed || textChanged;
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
        int total = SumTotalClusters();
        if (RevealedGraphemes == total) return false;
        RevealedGraphemes = total;
        return true;
    }

    /// <summary>Clears selection pause so subsequent streaming appends resume single-grapheme pacing.</summary>
    public void OnSelectionEnded()
    {
        selectionActive = false;
        credit = 0.0;
        wasIdle = true;
    }

    public bool SetReducedMotion(bool preferReducedMotion)
    {
        reducedMotion = preferReducedMotion;
        if (!reducedMotion) return false;
        credit = 0.0;
        wasIdle = true;
        int total = SumTotalClusters();
        if (RevealedGraphemes == total) return false;
        RevealedGraphemes = total;
        return true;
    }

    public void Reset()
    {
        currentItemId = "";
        isStreaming = false;
        selectionActive = false;
        credit = 0.0;
        wasIdle = true;
        RevealedGraphemes = 0;
        blockCaches.Clear();
    }

    public StreamingRevealStep AdvanceFrame(double elapsedMs, double framePeriodMs, bool preferReducedMotion, bool isVisible = true)
    {
        reducedMotion = preferReducedMotion;
        int before = RevealedGraphemes;

        if (!isStreaming || selectionActive || reducedMotion)
        {
            RevealedGraphemes = SumTotalClusters();
            credit = 0.0;
            wasIdle = true;
            int delta = RevealedGraphemes - before;
            return new StreamingRevealStep(delta != 0, RevealedGraphemes, delta, KeepScheduling: false);
        }

        if (!isVisible)
        {
            credit = 0.0;
            wasIdle = true;
            return new StreamingRevealStep(false, RevealedGraphemes, 0, KeepScheduling: false);
        }

        int safe = ComputeSafeTotalClusters(isStreaming: true);
        int pending = Math.Max(0, safe - RevealedGraphemes);
        if (pending == 0)
        {
            credit = 0.0;
            wasIdle = true;
            return new StreamingRevealStep(false, RevealedGraphemes, 0, KeepScheduling: false);
        }

        double p = framePeriodMs > 0.0 ? framePeriodMs : (1000.0 / 60.0);
        // §5.7: Restarting from idle initializes elapsed time with 1 display period.
        double dt = wasIdle ? p : Math.Max(0.0, elapsedMs);
        wasIdle = false;

        double targetInterval = ComputeTargetIntervalMs(pending, p);
        credit += Math.Min(1.0, dt / targetInterval);

        int revealedDelta = 0;
        if (credit >= 1.0)
        {
            RevealedGraphemes += 1;
            credit -= 1.0;
            revealedDelta = 1;
        }

        bool morePending = RevealedGraphemes < safe;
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

    private int ComputeSafeTotalClusters(bool isStreaming)
    {
        if (blockCaches.Count == 0) return 0;
        if (!isStreaming) return SumTotalClusters();

        int lastNonEmpty = blockCaches.Count - 1;
        while (lastNonEmpty > 0 && blockCaches[lastNonEmpty].TotalClusters == 0) lastNonEmpty--;

        int safe = 0;
        for (int i = 0; i < lastNonEmpty; i++) safe += blockCaches[i].TotalClusters;
        safe += blockCaches[lastNonEmpty].GetSafeClusterCount(isStreaming: true);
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
    bool HasTemporaryStreamingTransform = false)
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

    private static readonly Regex RefDefSingleLineRegex = new(
        @"^[ ]{0,3}\[([^\]]+)\]:[ \t]*(.+?)\s*$",
        RegexOptions.Compiled);
    private static readonly Regex RefDefLabelOnlyRegex = new(
        @"^[ ]{0,3}\[([^\]]+)\]:[ \t]*$",
        RegexOptions.Compiled);
    private static readonly Regex HeadingRegex = new(
        @"^[ ]{0,3}(#{1,6})[ \t]+(.*)$",
        RegexOptions.Compiled);
    private static readonly Regex ThematicBreakRegex = new(
        @"^[ ]{0,3}([-*_])([ \t]*\1){2,}[ \t]*$",
        RegexOptions.Compiled);
    private static readonly Regex ListItemRegex = new(
        @"^[ ]{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+(.*)$",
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
                    HasTemporaryStreamingTransform: false);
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
        bool hasRefDefs = ContainsReferenceDefinitionsOutsideFences(effective, out var refLinks);

        if (hasRefDefs)
        {
            var fullBlocks = SplitAndParseAllBlocks(effective, refLinks, streamingAuth, out int parsed, out bool hadDeferredCloser);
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
                HasTemporaryStreamingTransform: strippedPartialFence || hadDeferredCloser);
            if (!isStreaming) finalizedDocCache.Put(configKey + "\0" + source, fallbackResult);
            return fallbackResult;
        }

        var rawBlocks = SplitTopLevelRawBlocks(effective, streamingAuth, out bool deferredStreamingCloser);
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
            HasTemporaryStreamingTransform: strippedPartialFence || deferredStreamingCloser);

        if (!isStreaming)
        {
            finalizedDocCache.Put(configKey + "\0" + source, result);
        }
        return result;
    }

    /// <summary>
    /// §5.7 Suppresses a trailing partial closing fence (`, ``, ~, ~~) ONLY when confirmed by
    /// <paramref name="fullAuthoritativeSource"/> to actually complete into a closing fence on that line.
    /// Ordinary code lines starting with backticks (e.g. `` ``x ``) are NOT withheld, preventing multi-char bursts!
    /// </summary>
    public static string StripConfirmedPartialClosingFence(string visibleSource, string? fullAuthoritativeSource)
    {
        if (visibleSource.Length == 0 || string.IsNullOrEmpty(fullAuthoritativeSource)) return visibleSource;
        if (!fullAuthoritativeSource.StartsWith(visibleSource, StringComparison.Ordinal)) return visibleSource;

        bool inFence = false;
        char fenceChar = '\0';
        int fenceLen = 0;
        int pos = 0;
        int lastLineStart = 0;

        while (pos < visibleSource.Length)
        {
            lastLineStart = pos;
            int nl = visibleSource.IndexOf('\n', pos);
            int lineEnd = nl >= 0 ? nl : visibleSource.Length;
            ReadOnlySpan<char> line = visibleSource.AsSpan(pos, lineEnd - pos);
            if (line.Length > 0 && line[^1] == '\r') line = line[..^1];

            if (!inFence)
            {
                if (TryParseFenceOpener(line, out char ch, out int len))
                {
                    inFence = true;
                    fenceChar = ch;
                    fenceLen = len;
                }
            }
            else if (nl >= 0 && IsFenceCloser(line, fenceChar, fenceLen))
            {
                inFence = false;
                fenceChar = '\0';
                fenceLen = 0;
            }

            if (nl < 0) break;
            pos = nl + 1;
        }

        if (!inFence) return visibleSource;

        // Check whether the visible partial tail is strictly a prefix of a real closing fence in fullAuthoritativeSource.
        ReadOnlySpan<char> visibleLastLine = visibleSource.AsSpan(lastLineStart);
        int indent = 0;
        while (indent < visibleLastLine.Length && indent < 3 && visibleLastLine[indent] == ' ') indent++;
        ReadOnlySpan<char> visibleRest = visibleLastLine[indent..];
        if (visibleRest.Length == 0 || visibleRest.Length >= fenceLen) return visibleSource;
        for (int i = 0; i < visibleRest.Length; i++)
        {
            if (visibleRest[i] != fenceChar) return visibleSource;
        }

        int fullLineEnd = fullAuthoritativeSource.IndexOf('\n', lastLineStart);
        ReadOnlySpan<char> fullLine = fullLineEnd >= 0
            ? fullAuthoritativeSource.AsSpan(lastLineStart, fullLineEnd - lastLineStart)
            : fullAuthoritativeSource.AsSpan(lastLineStart);
        if (fullLine.Length > 0 && fullLine[^1] == '\r') fullLine = fullLine[..^1];

        return IsFenceCloser(fullLine, fenceChar, fenceLen)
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
        string? fullAuthoritativeSource,
        out int parsedCount,
        out bool hadDeferredCloser)
    {
        var rawBlocks = SplitTopLevelRawBlocks(effective, fullAuthoritativeSource, out hadDeferredCloser);
        var list = new List<ParsedMarkdownBlock>(rawBlocks.Count);
        parsedCount = 0;
        foreach (var raw in rawBlocks)
        {
            string trimmed = StripContainerPrefixes(raw.RawText.Trim());
            if (RefDefSingleLineRegex.IsMatch(trimmed)) continue;
            list.Add(ParseSingleBlock(raw.RawText, raw.Kind, refLinks, isClosed: raw.IsClosed));
            parsedCount++;
        }
        return list;
    }

    private static string StripContainerPrefixes(string line)
    {
        string cur = line;
        while (true)
        {
            string trimmed = cur.TrimStart();
            if (trimmed.StartsWith('>'))
            {
                cur = trimmed[1..];
                if (cur.StartsWith(' ')) cur = cur[1..];
                continue;
            }
            var lm = ListItemRegex.Match(cur);
            if (lm.Success)
            {
                cur = lm.Groups[1].Value;
                continue;
            }
            break;
        }
        return cur;
    }

    private static string NormalizeReferenceKey(string key) =>
        Regex.Replace(key.Trim(), @"\s+", " ");

    private static bool ContainsReferenceDefinitionsOutsideFences(string text, out Dictionary<string, string> refLinks)
    {
        refLinks = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        bool inFence = false;
        char fenceChar = '\0';
        int fenceLen = 0;
        var lines = SplitLinesPreservingNewlines(text);

        for (int i = 0; i < lines.Count; i++)
        {
            string rawLine = TrimLineEnding(lines[i]);
            string stripped = StripContainerPrefixes(rawLine);

            if (!inFence)
            {
                if (TryParseFenceOpener(stripped.AsSpan(), out char ch, out int len))
                {
                    inFence = true;
                    fenceChar = ch;
                    fenceLen = len;
                    continue;
                }

                var single = RefDefSingleLineRegex.Match(stripped);
                if (single.Success)
                {
                    refLinks[NormalizeReferenceKey(single.Groups[1].Value)] = single.Groups[2].Value.Trim();
                    continue;
                }

                var labelOnly = RefDefLabelOnlyRegex.Match(stripped);
                if (labelOnly.Success && i + 1 < lines.Count)
                {
                    string nextStripped = StripContainerPrefixes(TrimLineEnding(lines[i + 1])).Trim();
                    if (nextStripped.Length > 0 && !TryParseFenceOpener(nextStripped.AsSpan(), out _, out _))
                    {
                        refLinks[NormalizeReferenceKey(labelOnly.Groups[1].Value)] = nextStripped;
                        i++;
                        continue;
                    }
                }

                // Cross-line reference label definition: [multi\nline]: URL (or [multi\nline]:\n  URL) per CommonMark.
                string trimStart = stripped.TrimStart();
                if (trimStart.StartsWith('[') && !trimStart.Contains(']'))
                {
                    var labelBuilder = new StringBuilder(trimStart);
                    int j = i + 1;
                    bool matchedCrossLine = false;
                    while (j < lines.Count && j - i <= 4)
                    {
                        string cont = StripContainerPrefixes(TrimLineEnding(lines[j]));
                        if (string.IsNullOrWhiteSpace(cont) || TryParseFenceOpener(cont.AsSpan(), out _, out _)) break;
                        labelBuilder.Append(' ').Append(cont.Trim());
                        string combined = labelBuilder.ToString();
                        var cmSingle = RefDefSingleLineRegex.Match(combined);
                        if (cmSingle.Success)
                        {
                            refLinks[NormalizeReferenceKey(cmSingle.Groups[1].Value)] = cmSingle.Groups[2].Value.Trim();
                            i = j;
                            matchedCrossLine = true;
                            break;
                        }
                        var cmLabelOnly = RefDefLabelOnlyRegex.Match(combined);
                        if (cmLabelOnly.Success && j + 1 < lines.Count)
                        {
                            string dest = StripContainerPrefixes(TrimLineEnding(lines[j + 1])).Trim();
                            if (dest.Length > 0 && !TryParseFenceOpener(dest.AsSpan(), out _, out _))
                            {
                                refLinks[NormalizeReferenceKey(cmLabelOnly.Groups[1].Value)] = dest;
                                i = j + 1;
                                matchedCrossLine = true;
                                break;
                            }
                        }
                        if (cont.Contains(']')) break;
                        j++;
                    }
                    if (matchedCrossLine) continue;
                }
            }
            else if (IsFenceCloser(stripped.AsSpan(), fenceChar, fenceLen))
            {
                inFence = false;
                fenceChar = '\0';
                fenceLen = 0;
            }
        }

        return refLinks.Count > 0;
    }

    private readonly record struct RawBlock(string RawText, MarkdownBlockKind Kind, bool IsClosed);

    private static bool IsConfirmedStreamingFenceCloser(
        string lineText,
        bool isLastLineWithoutNewline,
        int lineStartOffsetInSource,
        char fenceChar,
        int fenceLen,
        string? fullAuthoritativeSource)
    {
        if (!IsFenceCloser(lineText.AsSpan(), fenceChar, fenceLen)) return false;
        if (!isLastLineWithoutNewline || string.IsNullOrEmpty(fullAuthoritativeSource)) return true;
        if (lineStartOffsetInSource < 0 || lineStartOffsetInSource >= fullAuthoritativeSource.Length) return true;

        int fullEnd = fullAuthoritativeSource.IndexOf('\n', lineStartOffsetInSource);
        ReadOnlySpan<char> fullLine = fullEnd >= 0
            ? fullAuthoritativeSource.AsSpan(lineStartOffsetInSource, fullEnd - lineStartOffsetInSource)
            : fullAuthoritativeSource.AsSpan(lineStartOffsetInSource);
        if (fullLine.Length > 0 && fullLine[^1] == '\r') fullLine = fullLine[..^1];
        // e.g. if fullLine is "```x", do NOT prematurely close the fence when only "```" has been revealed!
        return IsFenceCloser(fullLine, fenceChar, fenceLen);
    }

    private static List<RawBlock> SplitTopLevelRawBlocks(
        string text,
        string? fullAuthoritativeSource,
        out bool deferredStreamingCloser)
    {
        deferredStreamingCloser = false;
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
            string trimmed = TrimLineEnding(lines[i]);

            if (TryParseFenceOpener(trimmed.AsSpan(), out char fenceChar, out int fenceLen))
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
                    if (IsConfirmedStreamingFenceCloser(inner, isLastUnterminated, startOffset, fenceChar, fenceLen, fullAuthoritativeSource))
                    {
                        closed = true;
                        break;
                    }
                    else if (isLastUnterminated && IsFenceCloser(inner.AsSpan(), fenceChar, fenceLen))
                    {
                        deferredStreamingCloser = true;
                    }
                }
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.CodeFence, closed));
                continue;
            }

            if (string.IsNullOrWhiteSpace(trimmed))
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

            if (HeadingRegex.IsMatch(trimmed))
            {
                bool hasNl = lines[i].EndsWith('\n');
                blocks.Add(new RawBlock(lines[i], MarkdownBlockKind.Heading, hasNl));
                i++;
                continue;
            }

            if (ThematicBreakRegex.IsMatch(trimmed))
            {
                bool hasNl = lines[i].EndsWith('\n');
                blocks.Add(new RawBlock(lines[i], MarkdownBlockKind.ThematicBreak, hasNl));
                i++;
                continue;
            }

            if (trimmed.Contains('|') && trimmed.TrimStart().StartsWith('|'))
            {
                var sb = new StringBuilder(lines[i]);
                i++;
                while (i < lines.Count)
                {
                    string nextTrim = TrimLineEnding(lines[i]);
                    if (string.IsNullOrWhiteSpace(nextTrim) || !nextTrim.Contains('|')) break;
                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = i < lines.Count && string.IsNullOrWhiteSpace(TrimLineEnding(lines[i]));
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.TableRow, closed));
                continue;
            }

            if (trimmed.TrimStart().StartsWith('>'))
            {
                var sb = new StringBuilder(lines[i]);
                i++;
                while (i < lines.Count)
                {
                    string nextTrim = TrimLineEnding(lines[i]);
                    if (!nextTrim.TrimStart().StartsWith('>')) break;
                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = i < lines.Count && string.IsNullOrWhiteSpace(TrimLineEnding(lines[i]));
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.BlockQuote, closed));
                continue;
            }

            if (ListItemRegex.IsMatch(trimmed))
            {
                var sb = new StringBuilder(lines[i]);
                i++;
                while (i < lines.Count)
                {
                    string nextTrim = TrimLineEnding(lines[i]);
                    if (string.IsNullOrWhiteSpace(nextTrim)
                        || ListItemRegex.IsMatch(nextTrim)
                        || HeadingRegex.IsMatch(nextTrim)
                        || TryParseFenceOpener(nextTrim.AsSpan(), out _, out _))
                    {
                        break;
                    }
                    sb.Append(lines[i]);
                    i++;
                }
                bool closed = i < lines.Count;
                blocks.Add(new RawBlock(sb.ToString(), MarkdownBlockKind.ListItem, closed));
                continue;
            }

            var para = new StringBuilder(lines[i]);
            i++;
            while (i < lines.Count)
            {
                string nextTrim = TrimLineEnding(lines[i]);
                if (string.IsNullOrWhiteSpace(nextTrim)
                    || HeadingRegex.IsMatch(nextTrim)
                    || ThematicBreakRegex.IsMatch(nextTrim)
                    || ListItemRegex.IsMatch(nextTrim)
                    || nextTrim.TrimStart().StartsWith('>')
                    || TryParseFenceOpener(nextTrim.AsSpan(), out _, out _))
                {
                    break;
                }
                para.Append(lines[i]);
                i++;
            }
            bool paraClosed = i < lines.Count;
            blocks.Add(new RawBlock(para.ToString(), MarkdownBlockKind.Paragraph, paraClosed));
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
        if (kind == MarkdownBlockKind.CodeFence)
        {
            var lines = normalized.Split('\n');
            string opener = lines.Length > 0 ? lines[0].Trim() : "";
            string lang = opener.TrimStart('`', '~').Trim();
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
            int level = m.Success ? m.Groups[1].Value.Length : 1;
            string content = m.Success ? m.Groups[2].Value : normalized;
            return new ParsedMarkdownBlock(raw, kind, level, "", "", ParseInlines(content, refLinks));
        }

        if (kind == MarkdownBlockKind.BlockQuote)
        {
            string stripped = string.Join('\n', normalized.Split('\n').Select(l => l.TrimStart().TrimStart('>').TrimStart()));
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
