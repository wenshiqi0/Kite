using System.Text.Json;

namespace Kite;

internal enum InboxFilter
{
    Pending,
    All,
}

/// <summary>Navigation-only target; clicking an inbox item never auto-approves, auto-answers, or auto-sends.</summary>
internal sealed record InboxNavigationTarget(string HostId, string SessionId);

internal sealed record InboxPendingAction(
    string HostId,
    string HostLabel,
    string SessionId,
    string SessionTitle,
    string Provider,
    string Kind,
    string Summary,
    long UpdatedMs)
{
    public InboxNavigationTarget Target => new(HostId, SessionId);

    public static InboxPendingAction From(JsonElement e) => new(
        e.Text("host_id"),
        e.Text("host_label"),
        e.Text("session_id"),
        e.Text("session_title"),
        e.Text("provider"),
        e.Text("kind"),
        e.Text("summary"),
        e.Number("updated_ms"));
}

internal sealed record InboxNotice(
    string Id,
    string HostId,
    string HostLabel,
    string SessionId,
    string Title,
    string Kind,
    long CreatedMs,
    bool Read,
    bool Alerted,
    string Command,
    string Cwd,
    string Question)
{
    public InboxNavigationTarget Target => new(HostId, SessionId);

    public static InboxNotice From(JsonElement e) => new(
        e.Text("id"),
        e.Text("host_id"),
        e.Text("host_label"),
        e.Text("session_id"),
        e.Text("title"),
        e.Text("kind"),
        e.Number("created_ms"),
        e.Flag("read"),
        e.Flag("alerted"),
        e.Text("command"),
        e.Text("cwd"),
        e.Text("question"));
}

internal sealed record InboxSnapshotSummary(
    int PendingActionCount,
    int UnreadCount,
    string NotificationProblem,
    IReadOnlyList<InboxPendingAction> PendingActions)
{
    public static InboxSnapshotSummary Empty { get; } = new(0, 0, "", Array.Empty<InboxPendingAction>());

    public static InboxSnapshotSummary FromSnapshot(JsonElement snapshot)
    {
        if (snapshot.ValueKind != JsonValueKind.Object) return Empty;
        var pending = snapshot.Array("pending_actions").Select(InboxPendingAction.From).ToArray();
        int pendingCount = (int)Math.Clamp(snapshot.Number("pending_action_count"), 0, int.MaxValue);
        int unreadCount = (int)Math.Clamp(snapshot.Number("unread_count"), 0, int.MaxValue);
        return new(pendingCount, unreadCount, snapshot.Text("notification_problem"), pending);
    }
}

internal sealed record DesktopHandoffResult(
    string HostId,
    bool Available,
    string Reason,
    string Backend,
    string Display,
    string ActiveWindowTitle,
    int Width,
    int Height,
    string ScreenshotPngBase64,
    string ScreenshotSha256,
    long CapturedMs)
{
    public const int MaxScreenshotBytes = 2 * 1024 * 1024;
    private static readonly byte[] PngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    public static DesktopHandoffResult From(JsonElement e) => new(
        e.Text("host_id"),
        e.Flag("available"),
        e.Text("reason"),
        e.Text("backend"),
        e.Text("display"),
        e.Text("active_window_title"),
        (int)Math.Clamp(e.Number("width"), 0, int.MaxValue),
        (int)Math.Clamp(e.Number("height"), 0, int.MaxValue),
        e.Text("screenshot_png_base64"),
        e.Text("screenshot_sha256"),
        e.Number("captured_ms"));

    public byte[]? TryDecodeScreenshotPng()
    {
        if (string.IsNullOrWhiteSpace(ScreenshotPngBase64)) return null;
        try
        {
            byte[] bytes = Convert.FromBase64String(ScreenshotPngBase64);
            if (bytes.Length < PngSignature.Length || bytes.Length > MaxScreenshotBytes) return null;
            for (int i = 0; i < PngSignature.Length; i++)
            {
                if (bytes[i] != PngSignature[i]) return null;
            }
            return bytes;
        }
        catch (FormatException)
        {
            return null;
        }
    }
}

internal static class InboxProjection
{
    public static InboxFilter DefaultFilter(int pendingActionCount, int unreadCount = 0)
    {
        _ = unreadCount;
        return pendingActionCount > 0 ? InboxFilter.Pending : InboxFilter.All;
    }

    public static IReadOnlyList<InboxNotice> FilterNotices(IEnumerable<InboxNotice> notices, InboxFilter filter) => filter switch
    {
        InboxFilter.Pending => notices.Where(n => n.Kind is "Attention" or "Question" || (n.Kind == "Failed" && !n.Read))
            .OrderByDescending(n => n.CreatedMs)
            .ToArray(),
        _ => notices.OrderByDescending(n => n.CreatedMs).ToArray(),
    };

    /// <summary>§2.1 &amp; §4.1: Notice history ordered newest-first for the Inbox "通知记录" section.</summary>
    public static IReadOnlyList<InboxNotice> OrderHistory(IEnumerable<InboxNotice> notices) =>
        notices.OrderByDescending(n => n.CreatedMs).ToArray();

    /// <summary>§2.2: Compact host label for Inbox cards — alias first, else Core control-room label / hostname with domain stripped, never IP/port/user/SSH target.</summary>
    public static string? FormatHostLabel(string? hostAlias, string? controlRoomHostLabel, string? configuredHost, string? fallbackHostLabel)
    {
        if (SessionHostFormatter.ResolveHostCue(hostAlias, controlRoomHostLabel, configuredHost) is { Length: > 0 } primary)
        {
            return primary;
        }
        return SessionHostFormatter.ResolveHostCue(null, fallbackHostLabel, null);
    }

    /// <summary>§2.1: Per-session unread notice count derived from Core notices (read == false), 1 per turn outcome.</summary>
    public static Dictionary<(string HostId, string SessionId), int> CountUnreadBySession(IEnumerable<InboxNotice> notices)
    {
        var counts = new Dictionary<(string HostId, string SessionId), int>();
        foreach (var notice in notices)
        {
            if (notice.Read || string.IsNullOrEmpty(notice.HostId) || string.IsNullOrEmpty(notice.SessionId)) continue;
            var key = (notice.HostId, notice.SessionId);
            counts[key] = counts.GetValueOrDefault(key) + 1;
        }
        return counts;
    }

    /// <summary>§2.1: Selected/open session never shows an unread badge; other sessions show their exact unread notice count.</summary>
    public static int CountUnreadForSession(
        IReadOnlyDictionary<(string HostId, string SessionId), int> unreadBySession,
        string hostId,
        string sessionId,
        bool isSelected)
    {
        if (isSelected || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId)) return 0;
        return unreadBySession.TryGetValue((hostId, sessionId), out int count) ? Math.Max(0, count) : 0;
    }

    /// <summary>§3.2: Aggregate unread count across all sessions excluding the currently open session.</summary>
    public static int CountAggregateOtherUnread(
        IReadOnlyDictionary<(string HostId, string SessionId), int> unreadBySession,
        string? selectedHostId,
        string? selectedSessionId)
    {
        int total = 0;
        foreach (var kv in unreadBySession)
        {
            if (kv.Key.HostId == selectedHostId && kv.Key.SessionId == selectedSessionId) continue;
            total += Math.Max(0, kv.Value);
        }
        return total;
    }

    /// <summary>
    /// Computes the Inbox window rebuild signature, including resolved host labels (host aliases,
    /// configured hostnames, and <c>control_room.hosts[].host_label</c>) so a resolved machine name
    /// or alias arriving while the Inbox window is open immediately refreshes Pending &amp; History cards.
    /// </summary>
    public static string BuildWindowSignature(
        JsonElement state,
        InboxSnapshotSummary summary,
        long notificationRevision,
        IReadOnlyList<InboxNotice> notices)
    {
        string pendingRaw = state.Field("pending_actions").Raw();
        var controlRoomHostLabels = SessionHostFormatter.ResolveControlRoomHostLabels(state);
        var hostIds = new SortedSet<string>(StringComparer.Ordinal);
        var hostById = new Dictionary<string, (string? Alias, string Host)>(StringComparer.Ordinal);
        foreach (var h in state.Array("hosts"))
        {
            string id = h.Text("id");
            if (id.Length == 0) continue;
            hostIds.Add(id);
            hostById[id] = (SessionHostFormatter.ExtractAlias(h), h.Text("host"));
        }
        foreach (string id in controlRoomHostLabels.Keys)
        {
            if (id.Length > 0) hostIds.Add(id);
        }
        string resolvedHostSig = string.Join(",", hostIds.Select(id =>
        {
            var entry = hostById.GetValueOrDefault(id);
            string? resolved = SessionHostFormatter.ResolveHostCue(
                entry.Alias,
                controlRoomHostLabels.GetValueOrDefault(id),
                entry.Host);
            return $"{id}={resolved ?? ""}";
        }));
        int unreadNoticeCount = notices.Count(n => !n.Read);
        return $"{summary.PendingActionCount}|{summary.UnreadCount}|{summary.NotificationProblem}|{pendingRaw}|{resolvedHostSig}|{notificationRevision}|{notices.Count}|{unreadNoticeCount}";
    }

    public static string FormatDesktopHandoffDraft(string existingDraft, DesktopHandoffResult handoff, bool screenshotAttached)
    {
        var lines = new List<string> { Strings.DesktopHandoffDraftHeader };
        if (!string.IsNullOrWhiteSpace(handoff.ActiveWindowTitle))
            lines.Add(Strings.DesktopHandoffDraftWindowPrefix + handoff.ActiveWindowTitle.Trim());
        if (!string.IsNullOrWhiteSpace(handoff.Display))
            lines.Add(Strings.DesktopHandoffDraftDisplayPrefix + handoff.Display.Trim());
        if (handoff.Width > 0 && handoff.Height > 0)
            lines.Add($"{Strings.DesktopHandoffDraftResolutionPrefix}{handoff.Width}×{handoff.Height}");
        lines.Add(screenshotAttached ? Strings.DesktopHandoffDraftScreenshotAttached : Strings.DesktopHandoffDraftNoScreenshot);
        string block = string.Join("\n", lines);
        if (string.IsNullOrWhiteSpace(existingDraft)) return block;
        return existingDraft + "\n\n" + block;
    }
}

/// <summary>
/// §2.1 coordinates marking session notifications read across explicit opens (only when open_session
/// succeeds) and automatic Core selection changes (e.g., neighbor auto-selected after archive/delete)
/// or incoming notices while the window is active.
/// </summary>
internal sealed class SessionReadCoordinator
{
    private string lastAcknowledgedHostId = "";
    private string lastAcknowledgedSessionId = "";

    public async Task<bool> OpenAndAcknowledgeAsync(
        string hostId,
        string sessionId,
        Func<string, string, Task<bool>> openSessionAsync,
        Func<string, string, Task> markReadAsync)
    {
        if (string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId)) return false;
        // Preserve caller SynchronizationContext (WPF DispatcherSynchronizationContext) so
        // markReadAsync and field updates always resume on the UI thread.
        bool opened = await openSessionAsync(hostId, sessionId);
        if (!opened) return false;
        await markReadAsync(hostId, sessionId);
        lastAcknowledgedHostId = hostId;
        lastAcknowledgedSessionId = sessionId;
        return true;
    }

    public async Task<bool> ReconcileFocusedSessionAsync(
        bool windowActive,
        string hostId,
        string sessionId,
        IEnumerable<InboxNotice> notices,
        Func<string, string, Task> markReadAsync)
    {
        if (!windowActive || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId))
        {
            return false;
        }

        bool selectionChanged = hostId != lastAcknowledgedHostId || sessionId != lastAcknowledgedSessionId;
        bool hasUnreadForFocused = notices.Any(n => !n.Read && n.HostId == hostId && n.SessionId == sessionId);
        if (!selectionChanged && !hasUnreadForFocused)
        {
            return false;
        }

        if (!hasUnreadForFocused)
        {
            lastAcknowledgedHostId = hostId;
            lastAcknowledgedSessionId = sessionId;
            return false;
        }

        await markReadAsync(hostId, sessionId);
        lastAcknowledgedHostId = hostId;
        lastAcknowledgedSessionId = sessionId;
        return true;
    }

    public void Reset()
    {
        lastAcknowledgedHostId = "";
        lastAcknowledgedSessionId = "";
    }
}
