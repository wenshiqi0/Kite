namespace Kite;

internal enum ChatHeaderActionKind
{
    Inbox,
    Tasks,
    Swarm,
    Desktop,
    More,
}

internal enum CountBadgeTone
{
    Unread,
    Warning,
    Running,
}

internal sealed record ChatHeaderAction(
    ChatHeaderActionKind Kind,
    int BadgeCount = 0,
    CountBadgeTone BadgeTone = CountBadgeTone.Unread,
    bool IsPanelOpen = false)
{
    public bool BadgeIsWarning => BadgeTone == CountBadgeTone.Warning;
}

internal sealed record ChatHeaderPlan(
    IReadOnlyList<ChatHeaderAction> VisibleActions,
    int OverflowInboxCount,
    bool OverflowInboxIsWarning,
    bool TwoRowHeader)
{
    public const int MaxPhoneActions = 3;
    public const int MaxTabletOrDesktopActions = 5;
    public const double NarrowTwoRowThreshold = 520.0;
    public const double MaxHeaderHeight = 76.0;
}

/// <summary>§3.2 chat header action budget &amp; deterministic right-to-left ordering.</summary>
internal static class ChatHeaderPlanner
{
    public static ChatHeaderPlan Plan(
        double viewportWidth,
        int pendingCount,
        int unreadCount,
        int taskCount,
        int swarmCount,
        bool hasDesktop,
        bool isMobile = false,
        bool tasksPanelOpen = false,
        bool swarmPanelOpen = false)
    {
        int budget = isMobile && viewportWidth < 600.0
            ? ChatHeaderPlan.MaxPhoneActions
            : ChatHeaderPlan.MaxTabletOrDesktopActions;

        // §3.2: On desktop and tablet (>=600dp), Desktop stays permanently in the slot immediately left of More.
        // §3.2: Inbox badge & header visibility count PENDING actions only (Warning/OnWarning);
        // unread counts live per-session on the session list avatars.
        _ = unreadCount;
        bool includeDesktop = !isMobile || (viewportWidth >= 600.0 && hasDesktop);
        int inboxCount = Math.Max(0, pendingCount);
        bool inboxIsWarning = inboxCount > 0;
        var inboxTone = CountBadgeTone.Warning;

        // Build from right to left so permanent trailing actions never shift when conditional actions toggle.
        var rightToLeft = new List<ChatHeaderAction>(budget)
        {
            new(ChatHeaderActionKind.More),
        };
        if (includeDesktop && rightToLeft.Count < budget)
        {
            rightToLeft.Add(new(ChatHeaderActionKind.Desktop));
        }
        if (swarmCount > 0 && rightToLeft.Count < budget)
        {
            // §1.5: Active/running Swarm counts use Running fill + Background text; §3.2 plate only while open.
            rightToLeft.Add(new(ChatHeaderActionKind.Swarm, swarmCount, CountBadgeTone.Running, IsPanelOpen: swarmPanelOpen));
        }
        if (taskCount > 0 && rightToLeft.Count < budget)
        {
            // §1.5: Active/running Tasks counts use Running fill + Background text; §3.2 plate only while open.
            rightToLeft.Add(new(ChatHeaderActionKind.Tasks, taskCount, CountBadgeTone.Running, IsPanelOpen: tasksPanelOpen));
        }

        int overflowInboxCount = 0;
        bool overflowInboxIsWarning = false;
        if (inboxCount > 0)
        {
            if (rightToLeft.Count < budget)
            {
                rightToLeft.Add(new(ChatHeaderActionKind.Inbox, inboxCount, inboxTone));
            }
            else
            {
                overflowInboxCount = inboxCount;
                overflowInboxIsWarning = inboxIsWarning;
            }
        }

        rightToLeft.Reverse();
        bool twoRow = !isMobile && viewportWidth > 0 && viewportWidth < ChatHeaderPlan.NarrowTwoRowThreshold;
        return new ChatHeaderPlan(rightToLeft, overflowInboxCount, overflowInboxIsWarning, twoRow);
    }
}

internal enum MoreMenuItemId
{
    InboxOverflow,
    FindInSession,
    TurnsAndBookmarks,
    Handoff,
    PauseResumeAgent,
    TerminalOutput,
    ArchiveRestore,
    Delete,
}

internal sealed record MoreMenuEntry(
    MoreMenuItemId Id,
    int Group,
    string Label,
    string? Shortcut,
    bool IsEnabled,
    bool IsDestructive,
    bool HasIcon);

/// <summary>§3.3 &amp; §3.4 strict main chat "More" menu builder for Windows desktop.</summary>
internal static class MoreMenuPlanner
{
    public const int MaxExecutableItems = 8;
    public const int MaxGroups = 3;

    public static IReadOnlyList<MoreMenuEntry> BuildDesktopMenu(
        bool hasSession,
        bool hostConnected,
        bool isArchived,
        bool railVisible,
        bool canPause,
        bool isPaused,
        bool supportsTerminal,
        int overflowInboxCount = 0,
        bool isArchiving = false)
    {
        var items = new List<MoreMenuEntry>(MaxExecutableItems + 1);

        // Optional overflow group 0 (excluded from the 8-item cap per §3.3).
        if (overflowInboxCount > 0)
        {
            items.Add(new(
                MoreMenuItemId.InboxOverflow,
                Group: 0,
                Label: $"{Strings.InboxButton} ({Strings.FormatCountBadge(overflowInboxCount)})",
                Shortcut: null,
                IsEnabled: true,
                IsDestructive: false,
                HasIcon: false));
        }

        // Group 1: Browse current session
        items.Add(new(
            MoreMenuItemId.FindInSession,
            Group: 1,
            Label: Strings.MoreFindInSession,
            Shortcut: "Ctrl+Shift+F",
            IsEnabled: hasSession,
            IsDestructive: false,
            HasIcon: false));

        if (!railVisible)
        {
            items.Add(new(
                MoreMenuItemId.TurnsAndBookmarks,
                Group: 1,
                Label: Strings.MoreTurnsAndBookmarks,
                Shortcut: null,
                IsEnabled: hasSession,
                IsDestructive: false,
                HasIcon: false));
        }

        // Group 2: Current session actions (Desktop remote desktop lives in the header button, not More menu)
        if (hasSession)
        {
            items.Add(new(
                MoreMenuItemId.Handoff,
                Group: 2,
                Label: Strings.SessionHandoffMenuAction,
                Shortcut: "Ctrl+Shift+H",
                IsEnabled: hostConnected && !isArchived && !isArchiving,
                IsDestructive: false,
                HasIcon: false));

            if (canPause)
            {
                items.Add(new(
                    MoreMenuItemId.PauseResumeAgent,
                    Group: 2,
                    Label: isPaused ? Strings.MoreResumeAgent : Strings.MorePauseAgent,
                    Shortcut: null,
                    IsEnabled: hostConnected,
                    IsDestructive: false,
                    HasIcon: false));
            }

            if (supportsTerminal)
            {
                items.Add(new(
                    MoreMenuItemId.TerminalOutput,
                    Group: 2,
                    Label: Strings.MoreTerminalOutput,
                    Shortcut: null,
                    IsEnabled: true,
                    IsDestructive: false,
                    HasIcon: false));
            }

            // Group 3: Management (Delete ALWAYS last, destructive)
            items.Add(new(
                MoreMenuItemId.ArchiveRestore,
                Group: 3,
                Label: isArchived ? Strings.SessionRestoreAction : Strings.SessionArchiveAction,
                Shortcut: null,
                IsEnabled: !isArchiving,
                IsDestructive: false,
                HasIcon: false));

            items.Add(new(
                MoreMenuItemId.Delete,
                Group: 3,
                Label: Strings.SessionDeleteAction,
                Shortcut: null,
                IsEnabled: !isArchiving,
                IsDestructive: true,
                HasIcon: false));
        }

        return items;
    }

    public static int CountCoreExecutableItems(IReadOnlyList<MoreMenuEntry> entries) =>
        entries.Count(e => e.Group > 0);

    public static int CountCoreGroups(IReadOnlyList<MoreMenuEntry> entries) =>
        entries.Where(e => e.Group > 0).Select(e => e.Group).Distinct().Count();
}

internal enum ComposerActionMode
{
    SendEnabled,
    InterruptRunning,
    SendDisabled,
}

/// <summary>§5.5 &amp; client-design.md composer primary action button state machine.</summary>
internal static class ComposerActionState
{
    public static ComposerActionMode Resolve(
        bool connected,
        bool hasAgent,
        bool hasPayload,
        bool isSending,
        bool isAgentRunning)
    {
        if (connected && hasAgent && hasPayload && !isSending)
        {
            return ComposerActionMode.SendEnabled;
        }
        if (connected && hasAgent && !hasPayload && isAgentRunning)
        {
            return ComposerActionMode.InterruptRunning;
        }
        return ComposerActionMode.SendDisabled;
    }
}
