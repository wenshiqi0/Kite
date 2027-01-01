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
    int UnreadTotal,
    string NotificationProblem,
    IReadOnlyList<InboxPendingAction> PendingActions)
{
    public static InboxSnapshotSummary Empty { get; } = new(0, 0, "", Array.Empty<InboxPendingAction>());

    public static InboxSnapshotSummary FromSnapshot(JsonElement snapshot)
    {
        if (snapshot.ValueKind != JsonValueKind.Object) return Empty;
        var pending = snapshot.Array("pending_actions").Select(InboxPendingAction.From).ToArray();
        int pendingCount = (int)Math.Clamp(snapshot.Number("pending_action_count"), 0, int.MaxValue);
        int unreadTotal = (int)Math.Clamp(snapshot.Number("unread_total"), 0, int.MaxValue);
        return new(pendingCount, unreadTotal, snapshot.Text("notification_problem"), pending);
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
        // U6: 待处理 = Approval + Question only (never Failed or Paused).
        InboxFilter.Pending => notices.Where(n => n.Kind is "Attention" or "Question")
            .OrderByDescending(n => n.CreatedMs)
            .ToArray(),
        _ => notices.OrderByDescending(n => n.CreatedMs).ToArray(),
    };

    /// <summary>§2.1 &amp; §4.1: Notice history ordered newest-first for the Inbox "通知记录" section.</summary>
    public static IReadOnlyList<InboxNotice> OrderHistory(IEnumerable<InboxNotice> notices) =>
        notices.OrderByDescending(n => n.CreatedMs).ToArray();

    /// <summary>§2.1 &amp; Issue 4: Empty session title always renders "未命名会话" (never a hex session ID).</summary>
    public static string FormatSessionTitle(string? rawTitle) =>
        string.IsNullOrWhiteSpace(rawTitle) ? Strings.UntitledSession : rawTitle.Trim();

    /// <summary>§2.2: Compact host label for Inbox cards — alias first, else Core control-room label / hostname with domain stripped, never IP/port/user/SSH target.</summary>
    public static string? FormatHostLabel(string? hostAlias, string? controlRoomHostLabel, string? configuredHost, string? fallbackHostLabel)
    {
        if (SessionHostFormatter.ResolveHostCue(hostAlias, controlRoomHostLabel, configuredHost) is { Length: > 0 } primary)
        {
            return primary;
        }
        return SessionHostFormatter.ResolveHostCue(null, fallbackHostLabel, null);
    }

    /// <summary>
    /// U2 &amp; U4: Authoritative per-session unread count read directly from Rust Core's <c>session.unread_count</c>.
    /// Suppressed ONLY while that conversation is actually visible (<paramref name="isViewingThisConversation"/> == true).
    /// </summary>
    public static int SessionUnreadCount(JsonElement session, bool isViewingThisConversation)
    {
        if (isViewingThisConversation || session.ValueKind != JsonValueKind.Object) return 0;
        return (int)Math.Clamp(session.Number("unread_count"), 0, int.MaxValue);
    }

    /// <summary>
    /// U3: Top-left / header aggregate unread count derived strictly from Rust <c>snapshot.unread_total</c>:
    /// <c>unread_total - (isViewingConversation ? visibleSessionUnreadCount : 0)</c>.
    /// Equals the exact sum of visible row badges in the default unfiltered list (全部, unarchived, non-child).
    /// </summary>
    public static int HeaderUnreadBadgeCount(
        int snapshotUnreadTotal,
        int visibleSessionUnreadCount,
        bool isViewingConversation) =>
        Math.Max(0, snapshotUnreadTotal - (isViewingConversation ? Math.Max(0, visibleSessionUnreadCount) : 0));

    /// <summary>
    /// U3 helper: computes the exact sum of row badges in the default unfiltered list
    /// (saved hosts, archived == false, delegated_child == false) directly from <c>session.unread_count</c>.
    /// </summary>
    public static int SumDefaultListRowBadges(
        JsonElement snapshot,
        string? viewingHostId,
        string? viewingSessionId,
        bool isViewingConversation)
    {
        if (snapshot.ValueKind != JsonValueKind.Object) return 0;
        var savedHosts = snapshot.Array("hosts").Select(h => h.Text("id")).Where(id => id.Length > 0).ToHashSet(StringComparer.Ordinal);
        int sum = 0;
        foreach (var conn in snapshot.Array("host_connections"))
        {
            string hostId = conn.Text("host_id");
            if (!savedHosts.Contains(hostId)) continue;
            foreach (var session in conn.Array("sessions"))
            {
                if (session.Flag("archived") || session.Flag("delegated_child")) continue;
                bool viewingThis = isViewingConversation
                    && hostId == viewingHostId
                    && session.Text("id") == viewingSessionId;
                sum += SessionUnreadCount(session, viewingThis);
            }
        }
        return sum;
    }

    /// <summary>§3.2: Sidebar Inbox icon shows Warning pending count when pending &gt; 0, else Link unread_total when unread_total &gt; 0.</summary>
    public static (int Count, CountBadgeTone Tone)? SidebarInboxBadge(InboxSnapshotSummary summary)
    {
        if (summary.PendingActionCount > 0) return (summary.PendingActionCount, CountBadgeTone.Warning);
        if (summary.UnreadTotal > 0) return (summary.UnreadTotal, CountBadgeTone.Unread);
        return null;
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
        return $"{summary.PendingActionCount}|{summary.UnreadTotal}|{summary.NotificationProblem}|{pendingRaw}|{resolvedHostSig}|{notificationRevision}|{notices.Count}|{unreadNoticeCount}";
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

internal enum SessionOpenStatus
{
    Opened,
    Superseded,
    TimedOut,
    Failed,
}

internal readonly record struct SessionOpenOutcome(
    SessionOpenStatus Status,
    long Generation,
    string? ErrorMessage = null)
{
    public bool Opened => Status == SessionOpenStatus.Opened;
}

/// <summary>
/// §2.1 &amp; §2.3 clear-flow coordinator with monotonic latest-wins generation tracking and bounded timeouts.
/// Opening a session from ANY entry ALWAYS calls <c>mark_session_notifications_read</c> (and optional notice ack)
/// BEFORE and independently of <c>open_session</c> succeeding so deleted/orphaned sessions never remain stuck unread,
/// while ensuring slow/failed calls can never hang forever or overwrite a newer user navigation.
/// </summary>
internal sealed class SessionReadCoordinator
{
    public const int DefaultOpenTimeoutMs = 15_000;
    public const int DefaultMarkReadTimeoutMs = 5_000;

    private long openGeneration;

    public long CurrentGeneration => Volatile.Read(ref openGeneration);

    public long BeginNavigation() => Interlocked.Increment(ref openGeneration);

    public bool IsCurrent(long generation) => Volatile.Read(ref openGeneration) == generation;

    public async Task<bool> OpenAndAcknowledgeAsync(
        string hostId,
        string sessionId,
        Func<string, string, Task<bool>> openSessionAsync,
        Func<string, string, Task> markReadAsync,
        Func<Task>? acknowledgeNoticeAsync = null)
    {
        var outcome = await OpenLatestAndAcknowledgeAsync(
            hostId,
            sessionId,
            openSessionAsync,
            markReadAsync,
            acknowledgeNoticeAsync);
        return outcome.Opened;
    }

    public async Task<SessionOpenOutcome> OpenLatestAndAcknowledgeAsync(
        string hostId,
        string sessionId,
        Func<string, string, Task<bool>> openSessionAsync,
        Func<string, string, Task> markReadAsync,
        Func<Task>? acknowledgeNoticeAsync = null,
        int timeoutMs = DefaultOpenTimeoutMs,
        long? existingGeneration = null)
    {
        long gen = existingGeneration ?? BeginNavigation();
        int ackTimeoutMs = timeoutMs > 0 ? Math.Min(timeoutMs, DefaultMarkReadTimeoutMs) : 0;

        // Always acknowledge the specific notice id first (handles orphaned records whose session/host was removed).
        if (acknowledgeNoticeAsync is not null)
        {
            await RunBestEffortBoundedAsync(acknowledgeNoticeAsync, ackTimeoutMs);
        }

        // Preserve caller SynchronizationContext (WPF DispatcherSynchronizationContext).
        if (!string.IsNullOrEmpty(hostId) && !string.IsNullOrEmpty(sessionId))
        {
            await RunBestEffortBoundedAsync(() => markReadAsync(hostId, sessionId), ackTimeoutMs);
        }

        if (!IsCurrent(gen))
        {
            return new SessionOpenOutcome(SessionOpenStatus.Superseded, gen);
        }

        if (string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId))
        {
            return new SessionOpenOutcome(SessionOpenStatus.Failed, gen);
        }

        Task<bool> openTask;
        try
        {
            openTask = openSessionAsync(hostId, sessionId);
        }
        catch (Exception ex)
        {
            return IsCurrent(gen)
                ? new SessionOpenOutcome(SessionOpenStatus.Failed, gen, ex.Message)
                : new SessionOpenOutcome(SessionOpenStatus.Superseded, gen);
        }

        if (timeoutMs > 0)
        {
            using var delayCts = new CancellationTokenSource();
            var delayTask = Task.Delay(timeoutMs, delayCts.Token);
            var winner = await Task.WhenAny(openTask, delayTask);
            if (!ReferenceEquals(winner, openTask))
            {
                ObserveFaultedTask(openTask);
                return IsCurrent(gen)
                    ? new SessionOpenOutcome(SessionOpenStatus.TimedOut, gen, Strings.SessionOpenTimeout)
                    : new SessionOpenOutcome(SessionOpenStatus.Superseded, gen);
            }
            delayCts.Cancel();
        }

        bool opened;
        try
        {
            opened = await openTask;
        }
        catch (Exception ex)
        {
            return IsCurrent(gen)
                ? new SessionOpenOutcome(SessionOpenStatus.Failed, gen, ex.Message)
                : new SessionOpenOutcome(SessionOpenStatus.Superseded, gen);
        }

        if (!IsCurrent(gen))
        {
            return new SessionOpenOutcome(SessionOpenStatus.Superseded, gen);
        }

        return opened
            ? new SessionOpenOutcome(SessionOpenStatus.Opened, gen)
            : new SessionOpenOutcome(SessionOpenStatus.Failed, gen);
    }

    private static async Task RunBestEffortBoundedAsync(Func<Task> action, int timeoutMs)
    {
        Task task;
        try
        {
            task = action();
        }
        catch
        {
            return;
        }

        if (timeoutMs > 0)
        {
            using var delayCts = new CancellationTokenSource();
            var delayTask = Task.Delay(timeoutMs, delayCts.Token);
            var winner = await Task.WhenAny(task, delayTask);
            if (!ReferenceEquals(winner, task))
            {
                ObserveFaultedTask(task);
                return;
            }
            delayCts.Cancel();
        }

        try
        {
            await task;
        }
        catch
        {
            // Best effort; continue to session open.
        }
    }

    internal static void ObserveFaultedTask(Task task)
    {
        _ = task.ContinueWith(
            static t => { _ = t.Exception; },
            CancellationToken.None,
            TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);
    }
}

/// <summary>
/// U4 visibility tracker: emits <c>set_viewing(host_id, session_id, visible)</c> transitions
/// strictly when the actually visible conversation changes (session open/switch, Inbox open/close,
/// window activate/deactivate/minimize/close).
/// </summary>
internal sealed class ViewingSessionTracker
{
    private string activeHostId = "";
    private string activeSessionId = "";
    private bool activeVisible;

    public string ActiveHostId => activeHostId;
    public string ActiveSessionId => activeSessionId;
    public bool ActiveVisible => activeVisible;

    public bool IsViewing(string hostId, string sessionId) =>
        activeVisible
        && !string.IsNullOrEmpty(hostId)
        && !string.IsNullOrEmpty(sessionId)
        && activeHostId == hostId
        && activeSessionId == sessionId;

    public async Task UpdateAsync(
        string hostId,
        string sessionId,
        bool isConversationVisible,
        Func<string, string, bool, Task> sendSetViewingAsync)
    {
        bool nextVisible = isConversationVisible && !string.IsNullOrEmpty(hostId) && !string.IsNullOrEmpty(sessionId);
        string nextHost = nextVisible ? hostId : "";
        string nextSession = nextVisible ? sessionId : "";

        if (activeVisible == nextVisible && activeHostId == nextHost && activeSessionId == nextSession)
        {
            return;
        }

        string prevHost = activeHostId;
        string prevSession = activeSessionId;
        bool wasVisible = activeVisible;

        activeHostId = nextHost;
        activeSessionId = nextSession;
        activeVisible = nextVisible;

        if (wasVisible && (!nextVisible || prevHost != nextHost || prevSession != nextSession))
        {
            try { await sendSetViewingAsync(prevHost, prevSession, false); }
            catch { /* Best effort; next transition will reconcile. */ }
        }

        if (nextVisible)
        {
            try { await sendSetViewingAsync(nextHost, nextSession, true); }
            catch { /* Best effort; Core retains latest viewing state. */ }
        }
    }

    public void Reset()
    {
        activeHostId = "";
        activeSessionId = "";
        activeVisible = false;
    }
}
