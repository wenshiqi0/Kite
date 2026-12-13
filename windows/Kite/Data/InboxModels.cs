using System.Text.Json;

namespace Kite;

internal enum InboxFilter
{
    Pending,
    Unread,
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
    public static InboxFilter DefaultFilter(int pendingActionCount, int unreadCount)
    {
        if (pendingActionCount > 0) return InboxFilter.Pending;
        if (unreadCount > 0) return InboxFilter.Unread;
        return InboxFilter.All;
    }

    public static IReadOnlyList<InboxNotice> FilterNotices(IEnumerable<InboxNotice> notices, InboxFilter filter) => filter switch
    {
        InboxFilter.Pending => notices.Where(n => n.Kind is "Attention" or "Question" || (n.Kind == "Failed" && !n.Read)).ToArray(),
        InboxFilter.Unread => notices.Where(n => !n.Read).ToArray(),
        _ => notices.ToArray(),
    };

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
