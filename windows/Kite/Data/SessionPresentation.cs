using System.Text.Json;

namespace Kite;

internal enum SessionStatusTone
{
    None,
    Running,
    Warning,
    Error,
    Muted,
}

internal enum SessionListFilter
{
    All,
    Running,
    Pending,
}

internal enum SessionContextActionKind
{
    MarkRead,
    Rename,
    Handoff,
    Resume,
    Separator,
    ArchiveOrRestore,
    Delete,
}

/// <summary>§1.4 unified session status representation shared by rows, chat header, and Session Info.</summary>
internal sealed record SessionStatusPresentation(
    bool ShowDot,
    SessionStatusTone Tone,
    string? Label,
    bool DimIcon,
    string AccessibilityName,
    bool IsPendingAction = false)
{
    public bool IsRunning => Tone == SessionStatusTone.Running;
    /// <summary>U6: 待处理 = Approval + Question ONLY (never Paused or Failed).</summary>
    public bool IsPending => IsPendingAction;
    public bool IsOffline => DimIcon && Tone == SessionStatusTone.Muted;
}

internal static class SessionStatusPresenter
{
    public static SessionStatusPresentation Resolve(
        string coreStatus,
        bool connected,
        bool hasActiveResponse = false,
        bool hasApproval = false,
        bool hasQuestion = false,
        bool isPaused = false)
    {
        string normalized = coreStatus.Trim().ToLowerInvariant();
        if (!connected || normalized == "offline")
        {
            return new(false, SessionStatusTone.Muted, Strings.StatusOffline, true, Strings.StatusOffline, IsPendingAction: false);
        }
        if (hasQuestion || normalized == "question")
        {
            return new(true, SessionStatusTone.Warning, Strings.StatusWaitingQuestion, false, Strings.StatusWaitingQuestion, IsPendingAction: true);
        }
        if (hasApproval || normalized is "blocked" or "approval")
        {
            return new(true, SessionStatusTone.Warning, Strings.StatusWaitingApproval, false, Strings.StatusWaitingApproval, IsPendingAction: true);
        }
        if (isPaused || normalized == "paused")
        {
            // U6: Paused is a status dot + label, NOT a pending action.
            return new(true, SessionStatusTone.Warning, Strings.StatusPaused, false, Strings.StatusPaused, IsPendingAction: false);
        }
        if (normalized is "failed" or "error")
        {
            // U6: Failed is a status dot + label, NOT a pending action.
            return new(true, SessionStatusTone.Error, Strings.StatusFailed, false, Strings.StatusFailed, IsPendingAction: false);
        }
        if (normalized is "starting" or "working" || hasActiveResponse)
        {
            // §1.4: running is the only status shown as a dot without row text; dot carries a11y name.
            return new(true, SessionStatusTone.Running, null, false, Strings.StatusRunning, IsPendingAction: false);
        }
        // §1.4: done, completed, idle, saved, released, stopped, unknown show NO dot and NO text.
        return new(false, SessionStatusTone.None, null, false, "", IsPendingAction: false);
    }

    public static bool IsActiveResponsePhase(string responsePhase) =>
        responsePhase is "Sending" or "Thinking" or "Tool" or "Responding";

    /// <summary>§5.7 / W-C9: Streaming character reveal is gated strictly on response_phase == "Responding".</summary>
    public static bool IsRespondingPhase(string responsePhase) =>
        responsePhase == "Responding";
}

internal readonly record struct SessionRenameValidation(bool IsValid, string TrimmedTitle, string? ErrorMessage);

/// <summary>Issue 4: Validates manual session rename input (rejects empty/whitespace with inline error).</summary>
internal static class SessionRenameValidator
{
    public static SessionRenameValidation Validate(string? rawTitle)
    {
        string trimmed = (rawTitle ?? "").Trim();
        if (trimmed.Length == 0)
        {
            return new(false, "", Strings.SessionRenameEmptyError);
        }
        return new(true, trimmed, null);
    }
}

internal sealed record SessionContextMenuEntry(
    SessionContextActionKind Kind,
    string Label,
    bool IsEnabled,
    bool IsDestructive);

/// <summary>§2.1 &amp; §2.2 multi-host gate, host cue formatting (alias-first, domain strip, no IP/port/SSH), and middle truncation.</summary>
internal static class SessionHostFormatter
{
    public const int MultiHostThreshold = 2;

    /// <summary>
    /// Workspace-level count of distinct hosts owning at least one non-archived session.
    /// Invariant across filters (全部/运行中/待处理), search, archived view, and project grouping.
    /// </summary>
    public static int CountHostsWithNonArchivedSessions(JsonElement snapshot)
    {
        var hosts = new HashSet<string>(StringComparer.Ordinal);
        foreach (var conn in snapshot.Array("host_connections"))
        {
            string hostId = conn.Text("host_id");
            if (hostId.Length == 0) continue;
            if (conn.Array("sessions").Any(s => !s.Flag("archived")))
            {
                hosts.Add(hostId);
            }
        }
        return hosts.Count;
    }

    public static bool ShouldShowHostCue(JsonElement snapshot) =>
        CountHostsWithNonArchivedSessions(snapshot) >= MultiHostThreshold;

    /// <summary>
    /// Extracts an optional user alias from a host JSON object when present, else null.
    /// </summary>
    public static string? ExtractAlias(JsonElement host)
    {
        foreach (string key in new[] { "alias", "display_name", "label" })
        {
            string value = host.Text(key).Trim();
            if (value.Length > 0) return value;
        }
        return null;
    }

    /// <summary>
    /// Extracts Core-resolved host display labels from <c>control_room.hosts[].host_label</c> keyed by <c>host_id</c>.
    /// </summary>
    public static Dictionary<string, string> ResolveControlRoomHostLabels(JsonElement snapshot)
    {
        var labels = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var crHost in snapshot.Field("control_room").Array("hosts"))
        {
            string id = crHost.Text("host_id");
            string label = crHost.Text("host_label").Trim();
            if (id.Length > 0 && label.Length > 0)
            {
                labels[id] = label;
            }
        }
        return labels;
    }

    /// <summary>
    /// §2.2 Resolves the executing-machine cue using priority:
    /// 1) explicit user alias, 2) Core-resolved <c>control_room.hosts[].host_label</c> (preserving spaces if
    ///    alias-like or stripping domain suffixes if FQDN, omitting raw IPs/ports/SSH), 3) configured host hostname.
    /// </summary>
    public static string? ResolveHostCue(string? explicitAlias, string? controlRoomHostLabel, string? configuredHost)
    {
        if (!string.IsNullOrWhiteSpace(explicitAlias))
        {
            string cleanAlias = explicitAlias.Trim();
            if (!IsForbiddenHostTarget(cleanAlias, allowSpaces: true))
            {
                return cleanAlias;
            }
        }

        if (!string.IsNullOrWhiteSpace(controlRoomHostLabel))
        {
            string cleanLabel = controlRoomHostLabel.Trim();
            if (cleanLabel.Any(char.IsWhiteSpace))
            {
                if (!IsForbiddenHostTarget(cleanLabel, allowSpaces: true))
                {
                    return cleanLabel;
                }
            }
            else if (FormatCue(null, cleanLabel) is { Length: > 0 } formattedLabel)
            {
                return formattedLabel;
            }
        }

        return FormatCue(null, configuredHost);
    }

    /// <summary>
    /// §2.2 Formats executing-machine cue: user alias first; else hostname with domain suffix stripped;
    /// never returns an IP address, port, username, or SSH target (returns null so that row omits the cue).
    /// </summary>
    public static string? FormatCue(string? alias, string? rawHost)
    {
        if (!string.IsNullOrWhiteSpace(alias))
        {
            string cleanAlias = alias.Trim();
            if (!IsForbiddenHostTarget(cleanAlias, allowSpaces: true))
            {
                return cleanAlias;
            }
        }

        if (string.IsNullOrWhiteSpace(rawHost)) return null;
        string host = rawHost.Trim();
        if (IsForbiddenHostTarget(host, allowSpaces: false)) return null;

        int dot = host.IndexOf('.');
        if (dot >= 0)
        {
            host = host[..dot];
        }
        return host.Length > 0 ? host : null;
    }

    private static bool IsForbiddenHostTarget(string value, bool allowSpaces)
    {
        if (value.Length == 0) return true;
        if (value.StartsWith("ssh ", StringComparison.OrdinalIgnoreCase)) return true;

        // Normalize full-width ASCII digits/letters/dots/address symbols while preserving full-width colon
        // discrimination (so "主机：北京" stays allowed while "主机：192.168.1.2", "node：22", "fe80：：1" reject).
        var normalized = new char[value.Length];
        for (int i = 0; i < value.Length; i++)
        {
            char ch = value[i];
            if (!allowSpaces && char.IsWhiteSpace(ch)) return true;

            char mapped = ch switch
            {
                >= '\uFF10' and <= '\uFF19' => (char)('0' + (ch - '\uFF10')),
                >= '\uFF21' and <= '\uFF3A' => (char)('A' + (ch - '\uFF21')),
                >= '\uFF41' and <= '\uFF5A' => (char)('a' + (ch - '\uFF41')),
                '\uFF0E' => '.',
                '\uFF20' => '@',
                '\uFF0F' => '/',
                '\uFF3C' => '\\',
                '\uFF3B' => '[',
                '\uFF3D' => ']',
                _ => ch,
            };

            if (mapped is '@' or ':' or '/' or '\\' or '[' or ']') return true;
            normalized[i] = mapped;
        }

        // Catch full-width colon used for IPv6 (：：) or host：port (ASCII host char + ： + digits).
        for (int i = 0; i < normalized.Length; i++)
        {
            if (normalized[i] != '\uFF1A') continue;
            if (i + 1 < normalized.Length && normalized[i + 1] == '\uFF1A') return true;
            if (i > 0 && i + 1 < normalized.Length
                && IsAsciiAddressChar(normalized[i - 1])
                && normalized[i + 1] is >= '0' and <= '9')
            {
                return true;
            }
        }

        // Scan embedded IPv4 literals by [0-9a-zA-Z.] runs so Unicode/CJK punctuation AND '-'/'_'
        // (e.g. "A （10.0.0.1）", "主机：192.168.1.2", "节点【100.68.139.34】", "prod-10.0.0.1") never mask raw IPs,
        // while valid multi-word aliases ("Studio Box", "Mac Studio 2", "主机（北京）") remain allowed.
        int idx = 0;
        while (idx < normalized.Length)
        {
            while (idx < normalized.Length && !IsAsciiIpv4RunChar(normalized[idx])) idx++;
            int start = idx;
            while (idx < normalized.Length && IsAsciiIpv4RunChar(normalized[idx])) idx++;
            if (idx > start)
            {
                string run = new string(normalized, start, idx - start).Trim('.');
                if (IsNumericIpv4(run)) return true;
            }
        }
        return false;
    }

    private static bool IsAsciiIpv4RunChar(char ch) =>
        ch is (>= '0' and <= '9') or (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or '.';

    private static bool IsAsciiAddressChar(char ch) =>
        ch is (>= '0' and <= '9') or (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or '.' or '-' or '_';

    private static bool IsNumericIpv4(string value)
    {
        // Reject dotted-numeric IPv4 literals (e.g. 100.68.139.34, 127.0.0.1) without false-matching hostnames.
        string[] parts = value.Split('.');
        if (parts.Length != 4) return false;
        foreach (string part in parts)
        {
            if (part.Length == 0 || part.Length > 3) return false;
            int octet = 0;
            foreach (char ch in part)
            {
                if (ch is < '0' or > '9') return false;
                octet = octet * 10 + (ch - '0');
            }
            if (octet > 255) return false;
        }
        return true;
    }

    /// <summary>
    /// §2.1 &amp; §2.2 middle truncation preserving distinguishing host suffixes (e.g. <c>wen-…h255</c>).
    /// Uses binary search over grapheme/text-element counts against <paramref name="measureWidth"/>.
    /// </summary>
    public static string MiddleTruncate(string text, double maxWidth, Func<string, double> measureWidth)
    {
        if (string.IsNullOrEmpty(text)) return "";
        if (maxWidth <= 0) return "";
        if (measureWidth(text) <= maxWidth) return text;

        const string ellipsis = "…";
        if (measureWidth(ellipsis) > maxWidth) return "";

        var elements = SplitTextElements(text);
        if (elements.Count <= 2) return ellipsis;

        int low = 1;
        int high = elements.Count - 1;
        string best = ellipsis;

        while (low <= high)
        {
            int keep = low + (high - low) / 2;
            // When odd, allocate the extra character to the trailing suffix to preserve host-distinguishing endings.
            int leftCount = keep / 2;
            int rightCount = keep - leftCount;
            string candidate = string.Concat(elements.Take(leftCount))
                + ellipsis
                + string.Concat(elements.Skip(elements.Count - rightCount));

            if (measureWidth(candidate) <= maxWidth)
            {
                best = candidate;
                low = keep + 1;
            }
            else
            {
                high = keep - 1;
            }
        }

        return best;
    }

    private static List<string> SplitTextElements(string text)
    {
        var result = new List<string>(text.Length);
        var enumerator = System.Globalization.StringInfo.GetTextElementEnumerator(text);
        while (enumerator.MoveNext())
        {
            result.Add(enumerator.GetTextElement());
        }
        return result;
    }
}

/// <summary>§2.1 geometry of the top-right avatar unread count badge (inner Link pill anchored at avatar.Top-4 / avatar.Right+4 + 2pt outer ring).</summary>
internal readonly record struct AvatarUnreadBadgeGeometry(
    double PillLeft,
    double PillTop,
    double PillRight,
    double PillBottom,
    double RingLeft,
    double RingTop,
    double RingRight,
    double RingBottom,
    double TitleLeft,
    double GapToTitle)
{
    public bool ClipsRowPadding => RingLeft < 0 || RingTop < 0;
    public bool MeetsTitleGap => GapToTitle >= SessionRowPresentation.UnreadBadgeMinTitleGap - 1e-6;
}

/// <summary>§2.1 &amp; §2.2 strict 2-line session row presentation model with avatar unread badge and conditional multi-host cue.</summary>
internal sealed record SessionRowPresentation(
    string HostId,
    string SessionId,
    string ProviderId,
    string Title,
    string RelativeTime,
    SessionStatusPresentation Status,
    string? Preview,
    string? HostCue,
    int UnreadCount,
    bool IsSelected,
    bool IsArchived,
    string Tooltip,
    string AccessibilityLabel)
{
    public const double DesktopRowHeight = 52.0;
    public const double DesktopHorizontalPadding = 12.0;
    public const double DesktopVerticalPadding = 8.0;
    public const double DesktopLineSpacing = 2.0;
    public const double DesktopCornerRadius = 9.0;
    public const double DesktopHarnessIconSize = 28.0;
    public const double DesktopIconGap = 10.0;
    public const double StatusDotDiameter = 8.0;
    public const double UnreadBadgeHeight = 16.0;
    public const double UnreadBadgeMinWidth = 16.0;
    public const double UnreadBadgeHorizontalPadding = 5.0;
    public const double UnreadBadgeRingThickness = 2.0;
    public const double UnreadBadgeTopOverflow = 4.0;
    public const double UnreadBadgeRightOverflow = 4.0;
    public const double UnreadBadgeMinTitleGap = 6.0;
    public const double HostCueLeadingGap = 8.0;
    public const double MaxHostCueWidth = 96.0;
    public const double MaxHostCueColumnRatio = 0.30;
    public const double DefaultDesktopTextColumnWidth = 192.0;

    public bool HasUnread => UnreadCount > 0;
    public string? UnreadBadgeText => UnreadCount > 0 ? Strings.FormatCountBadge(UnreadCount) : null;

    public static double ComputeHostCueMaxWidth(double textColumnWidth)
    {
        if (textColumnWidth <= 0) return 0.0;
        return Math.Min(MaxHostCueWidth, textColumnWidth * MaxHostCueColumnRatio);
    }

    /// <summary>
    /// Computes deterministic top-right avatar badge bounds in row-plate coordinates for a given
    /// inner blue pill width (excluding the 2pt outer ring). The inner pill is anchored at
    /// <c>top = avatar.Top - 4</c>, <c>right = avatar.Right + 4</c> so wider counts (1 -&gt; 12 -&gt; 99+)
    /// grow strictly leftward while maintaining &gt;= 6 DIP gap to the title and non-negative ring bounds.
    /// </summary>
    public static AvatarUnreadBadgeGeometry ComputeAvatarUnreadBadgeGeometry(
        double innerPillWidth,
        double innerPillHeight = UnreadBadgeHeight,
        double ringThickness = UnreadBadgeRingThickness,
        double rowHeight = DesktopRowHeight,
        double horizontalPadding = DesktopHorizontalPadding,
        double iconSize = DesktopHarnessIconSize,
        double iconGap = DesktopIconGap)
    {
        double avatarLeft = horizontalPadding;
        double avatarRight = avatarLeft + iconSize;
        double avatarTop = (rowHeight - iconSize) / 2.0;
        double pillRight = avatarRight + UnreadBadgeRightOverflow;
        double pillLeft = pillRight - innerPillWidth;
        double pillTop = avatarTop - UnreadBadgeTopOverflow;
        double pillBottom = pillTop + innerPillHeight;
        double titleLeft = avatarRight + iconGap;
        return new AvatarUnreadBadgeGeometry(
            PillLeft: pillLeft,
            PillTop: pillTop,
            PillRight: pillRight,
            PillBottom: pillBottom,
            RingLeft: pillLeft - ringThickness,
            RingTop: pillTop - ringThickness,
            RingRight: pillRight + ringThickness,
            RingBottom: pillBottom + ringThickness,
            TitleLeft: titleLeft,
            GapToTitle: titleLeft - pillRight);
    }

    /// <summary>Visible text rendered on Line 2 left: optional status label + preview.</summary>
    public string Line2Text
    {
        get
        {
            bool hasStatus = !string.IsNullOrEmpty(Status.Label);
            bool hasPreview = !string.IsNullOrEmpty(Preview);
            if (hasStatus && hasPreview) return $"{Status.Label} · {Preview}";
            if (hasStatus) return Status.Label!;
            if (hasPreview) return Preview!;
            return "";
        }
    }

    /// <summary>Exact visible text strings rendered inside the row (strictly at most 2 lines).</summary>
    public IReadOnlyList<string> VisibleTextSlots =>
        HostCue is { Length: > 0 } ? [Title, RelativeTime, Line2Text, HostCue] : [Title, RelativeTime, Line2Text];
}

internal static class SessionRowPresenter
{
    public const int MaxPreviewLength = 120;

    public static SessionRowPresentation Build(
        JsonElement session,
        string hostId,
        string hostName,
        bool connected,
        bool selected,
        int unreadCount,
        long nowMs,
        bool hasActiveResponse = false,
        bool hasApproval = false,
        bool hasQuestion = false,
        bool isPaused = false,
        bool showHostCue = false,
        string? hostAlias = null,
        string? controlRoomHostLabel = null,
        bool isViewingConversation = false,
        bool? archivedOverride = null)
    {
        string id = session.Text("id");
        string providerId = session.Text("provider");
        bool archived = archivedOverride ?? session.Flag("archived");

        // §2.1 & §2.2: Title only — never append "[policy]" or prepend "归档 · ".
        string rawTitle = session.Text("title").Trim();
        string title = rawTitle.Length > 0 ? rawTitle : Strings.UntitledSession;

        string relativeTime = FormatRelativeTime(session.Number("updated_ms"), nowMs);
        var status = SessionStatusPresenter.Resolve(
            session.Text("status"),
            connected,
            hasActiveResponse: hasActiveResponse,
            hasApproval: hasApproval,
            hasQuestion: hasQuestion,
            isPaused: isPaused);

        string collapsedPreview = ChatTurnIndex.CollapsedPreview(session.Text("preview"), MaxPreviewLength);
        string? preview = collapsedPreview.Length > 0 ? collapsedPreview : null;
        string? hostCue = showHostCue ? SessionHostFormatter.ResolveHostCue(hostAlias, controlRoomHostLabel, hostName) : null;

        // U4 (§2.1): Suppress a row's unread badge ONLY while that conversation is actually visible,
        // NOT merely because it is selected while covered/inactive.
        int effectiveUnread = isViewingConversation ? 0 : Math.Max(0, unreadCount);

        // §2.2: Demoted host / provider / repo@branch live in desktop hover tooltip & a11y label.
        var gitWorkspace = GitWorkspaceSummary.From(session.Field("git_workspace"));
        string providerDisplay = Strings.ProviderUsageName(providerId);
        string tooltipHost = !string.IsNullOrWhiteSpace(hostAlias)
            ? hostAlias.Trim()
            : !string.IsNullOrWhiteSpace(controlRoomHostLabel) ? controlRoomHostLabel.Trim() : hostName.Trim();
        var tooltipParts = new List<string>(4) { title };
        if (tooltipHost.Length > 0) tooltipParts.Add(tooltipHost);
        if (!string.IsNullOrWhiteSpace(providerDisplay)) tooltipParts.Add(providerDisplay);
        if (gitWorkspace is not null)
        {
            string project = gitWorkspace.Branch.Length > 0
                ? $"{gitWorkspace.RepoName}@{gitWorkspace.Branch}"
                : gitWorkspace.RepoName;
            tooltipParts.Add(project);
        }
        string tooltip = string.Join(" · ", tooltipParts);

        var a11yParts = new List<string>(6) { title };
        if (effectiveUnread > 0) a11yParts.Add(Strings.UnreadCountA11y(effectiveUnread));
        if (status.AccessibilityName.Length > 0) a11yParts.Add(status.AccessibilityName);
        if (tooltipHost.Length > 0) a11yParts.Add(tooltipHost);
        if (relativeTime.Length > 0) a11yParts.Add(relativeTime);
        string a11y = string.Join(" · ", a11yParts);

        return new SessionRowPresentation(
            HostId: hostId,
            SessionId: id,
            ProviderId: providerId,
            Title: title,
            RelativeTime: relativeTime,
            Status: status,
            Preview: preview,
            HostCue: hostCue,
            UnreadCount: effectiveUnread,
            IsSelected: selected,
            IsArchived: archived,
            Tooltip: tooltip,
            AccessibilityLabel: a11y);
    }

    public static string FormatRelativeTime(long updatedMs, long nowMs)
    {
        if (updatedMs <= 0) return "";
        long deltaMs = nowMs - updatedMs;
        if (deltaMs < 45_000) return Strings.RelativeTimeJustNow;
        long totalSeconds = deltaMs / 1_000;
        long minutes = totalSeconds / 60;
        if (minutes < 60) return Strings.RelativeTimeMinutes((int)Math.Max(1, minutes));
        long hours = minutes / 60;
        if (hours < 24) return Strings.RelativeTimeHours((int)hours);
        long days = hours / 24;
        if (days < 30) return Strings.RelativeTimeDays((int)days);
        long months = days / 30;
        if (months < 12) return Strings.RelativeTimeMonths((int)months);
        long years = days / 365;
        return Strings.RelativeTimeYears((int)Math.Max(1, years));
    }

    public static bool MatchesFilter(SessionStatusPresentation status, SessionListFilter filter, bool isArchived)
    {
        if (isArchived) return filter == SessionListFilter.All;
        return filter switch
        {
            SessionListFilter.Running => status.IsRunning,
            SessionListFilter.Pending => status.IsPendingAction,
            _ => true,
        };
    }

    /// <summary>
    /// §2.3 fixed row context menu order:
    /// [MarkRead when unread &gt; 0] | Rename | Handoff | [Resume if released] | Separator | Archive/Restore | Delete (last, destructive).
    /// </summary>
    public static IReadOnlyList<SessionContextMenuEntry> BuildContextMenu(
        bool connected,
        bool isArchived,
        string coreStatus,
        int unreadCount = 0,
        bool isArchiving = false)
    {
        var items = new List<SessionContextMenuEntry>(7);
        if (unreadCount > 0)
        {
            items.Add(new(SessionContextActionKind.MarkRead, Strings.SessionMarkReadAction, true, false));
        }
        items.Add(new(SessionContextActionKind.Rename, Strings.SessionRenameAction, connected && !isArchiving, false));
        items.Add(new(SessionContextActionKind.Handoff, Strings.SessionHandoffMenuAction, connected && !isArchived && !isArchiving, false));
        if (string.Equals(coreStatus, "released", StringComparison.OrdinalIgnoreCase))
        {
            items.Add(new(SessionContextActionKind.Resume, Strings.SessionResumeAction, connected && !isArchiving, false));
        }
        items.Add(new(SessionContextActionKind.Separator, "", false, false));
        items.Add(new(
            SessionContextActionKind.ArchiveOrRestore,
            isArchived ? Strings.SessionRestoreAction : Strings.SessionArchiveAction,
            !isArchiving,
            false));
        items.Add(new(SessionContextActionKind.Delete, Strings.SessionDeleteAction, !isArchiving, true));
        return items;
    }
}

internal sealed record SessionInfoField(
    string Label,
    string Value,
    string? HandoffHostId = null,
    string? HandoffSessionId = null)
{
    public bool IsClickableHandoff =>
        !string.IsNullOrEmpty(HandoffHostId) && !string.IsNullOrEmpty(HandoffSessionId);
}

/// <summary>§3.5 Session Info popover model holding all metadata demoted from rows and chat header.</summary>
internal sealed record SessionInfoPresentation(
    string FullTitle,
    string ProviderId,
    IReadOnlyList<SessionInfoField> Fields,
    string DiagnosticsText,
    string HostId)
{
    public const double PopoverWidth = 320.0;
    public const double LabelColumnWidth = 72.0;
}

internal static class SessionInfoPresenter
{
    public static SessionInfoPresentation Build(
        JsonElement session,
        string hostId,
        string hostName,
        string connection,
        string terminalBackend,
        string activeAgentId,
        SessionStatusPresentation status,
        Func<string, string?>? hostLabelResolver = null)
    {
        string rawTitle = session.Text("title").Trim();
        string fullTitle = rawTitle.Length > 0 ? rawTitle : Strings.UntitledSession;
        string providerId = session.Text("provider");
        string providerName = Strings.ProviderUsageName(providerId);

        var fields = new List<SessionInfoField>(6);

        // 1. Provider
        if (!string.IsNullOrWhiteSpace(providerName))
        {
            fields.Add(new(Strings.SessionInfoFieldProvider, providerName));
        }

        // 2. Host (with connection status)
        if (!string.IsNullOrWhiteSpace(hostName))
        {
            string connLabel = Strings.ConnectionLabel(connection);
            fields.Add(new(Strings.SessionInfoFieldHost, $"{hostName.Trim()} · {connLabel}"));
        }

        // 3. Status (per §1.4; omit when empty/normal)
        string? statusText = status.Label ?? (status.IsRunning ? Strings.StatusRunning : null);
        if (!string.IsNullOrWhiteSpace(statusText))
        {
            fields.Add(new(Strings.SessionInfoFieldStatus, statusText!));
        }

        // 4. Project (repo@branch with linked & write lock on same line, or cwd fallback)
        var gitWorkspace = GitWorkspaceSummary.From(session.Field("git_workspace"));
        string cwd = session.Text("cwd").Trim();
        if (gitWorkspace is not null)
        {
            string head = gitWorkspace.Branch.Length > 0
                ? $"{gitWorkspace.RepoName}@{gitWorkspace.Branch}"
                : gitWorkspace.RepoName;
            var projectParts = new List<string>(3) { head };
            if (gitWorkspace.Linked) projectParts.Add(Strings.WorktreeLinkedBadge);
            if (gitWorkspace.WriteLocked) projectParts.Add(Strings.WorktreeWriteLockedBadge);
            fields.Add(new(Strings.SessionInfoFieldProject, string.Join(" · ", projectParts)));
        }
        else if (cwd.Length > 0)
        {
            fields.Add(new(Strings.SessionInfoFieldProject, cwd));
        }

        // 5. Delegation policy
        if (Strings.DelegationPolicyLabel(session.Text("delegation_policy"), session.Flag("inherited_from_parent")) is { Length: > 0 } policy)
        {
            fields.Add(new(Strings.SessionInfoFieldPolicy, policy));
        }

        // 6. Handoff origin (clickable when source target exists)
        if (SessionHandoffOrigin.From(session.Field("handoff_origin")) is { } origin)
        {
            fields.Add(new(
                Strings.SessionInfoFieldHandoff,
                origin.FormatBadgeText(hostLabelResolver),
                HandoffHostId: origin.FromHostId.Length > 0 ? origin.FromHostId : null,
                HandoffSessionId: origin.FromSessionId.Length > 0 ? origin.FromSessionId : null));
        }

        // Diagnostics string for "复制诊断信息"
        string sessionId = session.Text("id");
        string effectiveAgentId = session.Text("agent_id") is { Length: > 0 } sid ? sid : activeAgentId;
        var diagLines = new List<string>(5);
        if (sessionId.Length > 0) diagLines.Add($"{Strings.SessionInfoDiagnosticsSessionId}: {sessionId}");
        if (effectiveAgentId.Length > 0) diagLines.Add($"{Strings.SessionInfoDiagnosticsAgentId}: {effectiveAgentId}");
        if (hostId.Length > 0) diagLines.Add($"{Strings.SessionInfoDiagnosticsHostId}: {hostId}");
        if (terminalBackend.Length > 0) diagLines.Add($"{Strings.SessionInfoDiagnosticsBackend}: {Strings.TerminalBackendLabel(terminalBackend)}");
        if (cwd.Length > 0) diagLines.Add($"{Strings.SessionInfoDiagnosticsCwd}: {cwd}");

        return new SessionInfoPresentation(
            FullTitle: fullTitle,
            ProviderId: providerId,
            Fields: fields,
            DiagnosticsText: string.Join("\n", diagLines),
            HostId: hostId);
    }
}
