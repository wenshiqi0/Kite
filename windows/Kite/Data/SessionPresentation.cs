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
    string AccessibilityName)
{
    public bool IsRunning => Tone == SessionStatusTone.Running;
    public bool IsPendingOrAttention => Tone is SessionStatusTone.Warning or SessionStatusTone.Error;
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
            return new(false, SessionStatusTone.Muted, Strings.StatusOffline, true, Strings.StatusOffline);
        }
        if (hasQuestion || normalized == "question")
        {
            return new(true, SessionStatusTone.Warning, Strings.StatusWaitingQuestion, false, Strings.StatusWaitingQuestion);
        }
        if (hasApproval || normalized is "blocked" or "approval")
        {
            return new(true, SessionStatusTone.Warning, Strings.StatusWaitingApproval, false, Strings.StatusWaitingApproval);
        }
        if (isPaused || normalized == "paused")
        {
            return new(true, SessionStatusTone.Warning, Strings.StatusPaused, false, Strings.StatusPaused);
        }
        if (normalized is "failed" or "error")
        {
            return new(true, SessionStatusTone.Error, Strings.StatusFailed, false, Strings.StatusFailed);
        }
        if (normalized is "starting" or "working" || hasActiveResponse)
        {
            // §1.4: running is the only status shown as a dot without row text; dot carries a11y name.
            return new(true, SessionStatusTone.Running, null, false, Strings.StatusRunning);
        }
        // §1.4: done, completed, idle, saved, released, stopped, unknown show NO dot and NO text.
        return new(false, SessionStatusTone.None, null, false, "");
    }

    public static bool IsActiveResponsePhase(string responsePhase) =>
        responsePhase is "Sending" or "Thinking" or "Tool" or "Responding";
}

internal sealed record SessionContextMenuEntry(
    SessionContextActionKind Kind,
    string Label,
    bool IsEnabled,
    bool IsDestructive);

/// <summary>§2.1 &amp; §2.2 strict 2-line session row presentation model with zero banned metadata.</summary>
internal sealed record SessionRowPresentation(
    string HostId,
    string SessionId,
    string ProviderId,
    string Title,
    string RelativeTime,
    SessionStatusPresentation Status,
    string? Preview,
    bool HasUnread,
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
    public const double StatusDotDiameter = 8.0;
    public const double UnreadDotDiameter = 8.0;

    /// <summary>Visible text rendered on Line 2 left (excluding unread dot): optional status label + preview.</summary>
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
    public IReadOnlyList<string> VisibleTextSlots => [Title, RelativeTime, Line2Text];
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
        bool hasUnread,
        long nowMs,
        bool hasActiveResponse = false,
        bool hasApproval = false,
        bool hasQuestion = false,
        bool isPaused = false)
    {
        string id = session.Text("id");
        string providerId = session.Text("provider");
        bool archived = session.Flag("archived");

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

        // §2.2: Demoted host / provider / repo@branch live in desktop hover tooltip & a11y label.
        var gitWorkspace = GitWorkspaceSummary.From(session.Field("git_workspace"));
        string providerDisplay = Strings.ProviderUsageName(providerId);
        var tooltipParts = new List<string>(4) { title };
        if (!string.IsNullOrWhiteSpace(hostName)) tooltipParts.Add(hostName.Trim());
        if (!string.IsNullOrWhiteSpace(providerDisplay)) tooltipParts.Add(providerDisplay);
        if (gitWorkspace is not null)
        {
            string project = gitWorkspace.Branch.Length > 0
                ? $"{gitWorkspace.RepoName}@{gitWorkspace.Branch}"
                : gitWorkspace.RepoName;
            tooltipParts.Add(project);
        }
        string tooltip = string.Join(" · ", tooltipParts);

        var a11yParts = new List<string>(5) { title };
        if (status.AccessibilityName.Length > 0) a11yParts.Add(status.AccessibilityName);
        if (!string.IsNullOrWhiteSpace(hostName)) a11yParts.Add(hostName.Trim());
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
            HasUnread: hasUnread,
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
            SessionListFilter.Pending => status.IsPendingOrAttention,
            _ => true,
        };
    }

    /// <summary>§2.3 fixed row context menu order: Handoff | [Resume if released] | Separator | Archive/Restore | Delete (last, destructive).</summary>
    public static IReadOnlyList<SessionContextMenuEntry> BuildContextMenu(
        bool connected,
        bool isArchived,
        string coreStatus)
    {
        var items = new List<SessionContextMenuEntry>(5)
        {
            new(SessionContextActionKind.Handoff, Strings.SessionHandoffMenuAction, connected && !isArchived, false),
        };
        if (string.Equals(coreStatus, "released", StringComparison.OrdinalIgnoreCase))
        {
            items.Add(new(SessionContextActionKind.Resume, Strings.SessionResumeAction, connected, false));
        }
        items.Add(new(SessionContextActionKind.Separator, "", false, false));
        items.Add(new(
            SessionContextActionKind.ArchiveOrRestore,
            isArchived ? Strings.SessionRestoreAction : Strings.SessionArchiveAction,
            true,
            false));
        items.Add(new(SessionContextActionKind.Delete, Strings.SessionDeleteAction, true, true));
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
