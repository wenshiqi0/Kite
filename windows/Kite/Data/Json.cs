using System.Text.Json;

namespace Kite;

internal static class Json
{
    public static JsonElement Field(this JsonElement e, string key) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(key, out var value) ? value : default;
    public static string Text(this JsonElement e, string key = "")
    {
        var v = key.Length == 0 ? e : e.Field(key);
        return v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
    }
    public static bool Flag(this JsonElement e, string key) => e.Field(key).ValueKind == JsonValueKind.True;
    public static string Raw(this JsonElement e) => e.ValueKind == JsonValueKind.Undefined ? "" : e.GetRawText();
    public static long Number(this JsonElement e, string key) => e.Field(key).TryNumber();
    public static long TryNumber(this JsonElement e) => e.ValueKind == JsonValueKind.Number && e.TryGetInt64(out var n) ? n : 0;
    public static IEnumerable<JsonElement> Array(this JsonElement e, string key = "")
    {
        var v = key.Length == 0 ? e : e.Field(key);
        return v.ValueKind == JsonValueKind.Array ? v.EnumerateArray() : Enumerable.Empty<JsonElement>();
    }
}

internal sealed record Host(string id, string host, ushort port, string username,
    string? terminal_path, string? stream_host, ushort sunshine_port)
{
    public string Title => $"{username}@{host}:{port}";
    public static Host From(JsonElement e) => new(e.Text("id"), e.Text("host"),
        (ushort)e.Number("port"), e.Text("username"),
        string.IsNullOrEmpty(e.Text("terminal_path")) ? null : e.Text("terminal_path"),
        string.IsNullOrEmpty(e.Text("stream_host")) ? null : e.Text("stream_host"), (ushort)e.Number("sunshine_port"));
}

internal sealed class ConversationMirror
{
    public string Context { get; private set; } = "";
    public long Revision { get; private set; }
    public List<JsonElement> Items { get; } = [];
    public IReadOnlyList<JsonElement> ImmutableSnapshot { get; private set; } = Array.Empty<JsonElement>();
    private HashSet<string> lastPrependedItemIds = new(StringComparer.Ordinal);
    public IReadOnlySet<string> LastPrependedItemIds => lastPrependedItemIds;

    public void Apply(JsonElement delta, long? expectedResetRevision = null)
    {
        var context = delta.Text("context");
        var revision = delta.Number("revision");
        var reset = delta.Flag("reset");
        bool acceptExpectedReset = reset && expectedResetRevision.HasValue && revision == expectedResetRevision.Value;
        if (context == Context && revision < Revision && !acceptExpectedReset) return;
        if (context != Context && !reset) throw new InvalidDataException("conversation context changed without reset");
        // Validate the whole edit transaction before replacing the mirror.
        var next = reset ? new List<JsonElement>() : new List<JsonElement>(Items);
        var prepended = new HashSet<string>(StringComparer.Ordinal);
        foreach (var edit in delta.Array("edits"))
        {
            var at = checked((int)edit.Number("at"));
            var remove = checked((int)edit.Number("remove"));
            if (at < 0 || remove < 0 || at > next.Count || remove > next.Count - at)
                throw new InvalidDataException("invalid conversation edit");
            bool isHeadPrepend = !reset && at == 0 && remove == 0 && next.Count > 0;
            var inserted = edit.Array("items").Select(x => x.Clone()).ToList();
            if (isHeadPrepend)
            {
                foreach (var item in inserted)
                {
                    string itemId = item.Text("id");
                    if (itemId.Length > 0) prepended.Add(itemId);
                }
            }
            next.RemoveRange(at, remove);
            next.InsertRange(at, inserted);
        }
        Context = context; Revision = revision;
        Items.Clear(); Items.AddRange(next);
        ImmutableSnapshot = next.ToArray();
        lastPrependedItemIds = prepended;
    }

    public void Reset()
    {
        Context = "";
        Revision = 0;
        Items.Clear();
        ImmutableSnapshot = Array.Empty<JsonElement>();
        lastPrependedItemIds.Clear();
    }
}

/// <summary>
/// M1 applied-state conversation sync tracker with bounded exponential retry backoff (100 ms -> 2 s).
/// Compares the latest snapshot's (conversation_context, conversation_revision) against the actually
/// applied and rendered transcript state so transient errors, null snapshots, and rapid A->B->A switches
/// never leave a session blank or stale.
/// </summary>
internal sealed class ConversationSyncState
{
    public const int InitialRetryBackoffMs = 100;
    public const int MaxRetryBackoffMs = 2000;

    public string RenderedContext { get; private set; } = "";
    public long RenderedRevision { get; private set; } = -1;
    public bool HasRendered { get; private set; }
    public int RetryBackoffMs { get; private set; }

    public bool NeedsConversationSync(ConversationMirror mirror, string snapshotContext, long snapshotRevision)
    {
        if (string.IsNullOrEmpty(snapshotContext))
        {
            return mirror.Context.Length > 0 || mirror.Items.Count > 0 || (HasRendered && RenderedContext.Length > 0);
        }
        return snapshotContext != mirror.Context
            || snapshotRevision != mirror.Revision
            || !HasRendered
            || RenderedContext != snapshotContext
            || RenderedRevision != snapshotRevision;
    }

    public void OnContextSwitched(ConversationMirror mirror)
    {
        mirror.Reset();
        RenderedContext = "";
        RenderedRevision = -1;
        HasRendered = false;
    }

    public void InvalidateMirror(ConversationMirror mirror)
    {
        mirror.Reset();
        RenderedContext = "";
        RenderedRevision = -1;
        HasRendered = false;
    }

    public void MarkRendered(string context, long revision)
    {
        RenderedContext = context;
        RenderedRevision = revision;
        HasRendered = true;
        RetryBackoffMs = 0;
    }

    public void ResetBackoff() => RetryBackoffMs = 0;

    public int RecordFailureBackoffMs()
    {
        RetryBackoffMs = RetryBackoffMs <= 0
            ? InitialRetryBackoffMs
            : Math.Min(MaxRetryBackoffMs, RetryBackoffMs * 2);
        return RetryBackoffMs;
    }

    /// <summary>
    /// Executes one full M1 sync pass (snapshot -> optional state update -> guaranteed conversation sync
    /// whenever rendered state != snapshot even if snapshot returned null -> error reset + bounded backoff).
    /// </summary>
    public async Task<(bool Succeeded, int NextRetryDelayMs)> RunSyncPassAsync(
        ConversationMirror mirror,
        bool forceSnapshot,
        Func<long?, Task<JsonElement>> fetchSnapshotAsync,
        Func<string, long, Task<JsonElement>> fetchConversationAsync,
        Func<JsonElement> getCurrentSnapshot,
        Action<JsonElement> onSnapshotAccepted,
        Action<bool> renderMessages)
    {
        try
        {
            var current = getCurrentSnapshot();
            long? afterRev = forceSnapshot || RetryBackoffMs > 0
                ? null
                : current.ValueKind == JsonValueKind.Object ? current.Number("revision") : null;
            var next = await fetchSnapshotAsync(afterRev);
            if (next.ValueKind == JsonValueKind.Object)
            {
                string prevCtx = current.ValueKind == JsonValueKind.Object ? current.Text("conversation_context") : "";
                string nextCtx = next.Text("conversation_context");
                if (prevCtx != nextCtx)
                {
                    OnContextSwitched(mirror);
                }
                onSnapshotAccepted(next);
                current = next;
            }

            if (current.ValueKind != JsonValueKind.Object)
            {
                ResetBackoff();
                return (true, 0);
            }

            string targetContext = current.Text("conversation_context");
            long targetRevision = current.Number("conversation_revision");
            if (NeedsConversationSync(mirror, targetContext, targetRevision))
            {
                if (string.IsNullOrEmpty(targetContext))
                {
                    mirror.Reset();
                    renderMessages(true);
                    MarkRendered("", 0);
                    return (true, 0);
                }

                var delta = await fetchConversationAsync(mirror.Context, mirror.Revision);
                if (delta.Text("context") != targetContext)
                {
                    InvalidateMirror(mirror);
                    return (false, RecordFailureBackoffMs());
                }

                bool wasReset = delta.Flag("reset");
                mirror.Apply(delta, expectedResetRevision: targetRevision);
                renderMessages(wasReset);
                MarkRendered(mirror.Context, mirror.Revision);
            }
            else
            {
                ResetBackoff();
            }

            return (true, 0);
        }
        catch (InvalidDataException)
        {
            InvalidateMirror(mirror);
            return (false, RecordFailureBackoffMs());
        }
        catch
        {
            return (false, RecordFailureBackoffMs());
        }
    }
}

internal readonly record struct Viewport(double Left, double Top, double Width, double Height)
{
    public static Viewport Fit(double availableWidth, double availableHeight, int sourceWidth, int sourceHeight)
    {
        if (availableWidth <= 0 || availableHeight <= 0 || sourceWidth <= 0 || sourceHeight <= 0) return default;
        double scale = Math.Min(availableWidth / sourceWidth, availableHeight / sourceHeight);
        double w = sourceWidth * scale, h = sourceHeight * scale;
        return new((availableWidth - w) / 2, (availableHeight - h) / 2, w, h);
    }
    public (short X, short Y)? Point(double x, double y, int sourceWidth, int sourceHeight)
    {
        if (Width <= 0 || Height <= 0 || x < Left || y < Top || x >= Left + Width || y >= Top + Height) return null;
        return ((short)Math.Clamp((x - Left) / Width * sourceWidth, 0, sourceWidth - 1),
            (short)Math.Clamp((y - Top) / Height * sourceHeight, 0, sourceHeight - 1));
    }
}
