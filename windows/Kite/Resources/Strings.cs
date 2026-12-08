namespace Kite;

internal static class Strings
{
    public const string InboxTitle = "收件箱";
    public const string InboxButton = "收件箱";
    public const string InboxTooltip = "跨主机统一收件箱（待审批、待回答与通知事件）";
    public const string InboxPendingActionsHeader = "待处理操作";
    public const string InboxNotificationsHeader = "通知事件";
    public const string InboxFilterPending = "待处理";
    public const string InboxFilterUnread = "未读";
    public const string InboxFilterAll = "全部";
    public const string InboxMarkAllRead = "全部已读";
    public const string InboxClose = "关闭";
    public const string InboxPendingApproval = "待审批";
    public const string InboxPendingQuestion = "待回答";
    public const string InboxEmptyPending = "当前没有待处理的审批或提问。";
    public const string InboxEmptyUnread = "没有未读通知。";
    public const string InboxEmptyAll = "暂无通知记录。";
    public const string InboxNavigateOnlyHint = "点击任意条目仅跳转到对应会话，不会自动批准或发送。";
    public const string InboxProblemBanner = "通知同步暂不可用，请检查主机连接或主机节点版本。";

    public const string NoticeCompleted = "任务已完成";
    public const string NoticeAttention = "需要你的批准或处理";
    public const string NoticeQuestion = "Agent 正在等待你的回答";
    public const string NoticeFailed = "任务运行失败";
    public const string NoticeFallbackTitle = "Kite 任务通知";

    public const string UntitledSession = "未命名会话";
    public const string ActiveSessionNone = "未选择会话";

    public const string DesktopToggleButton = "远程桌面  Ctrl+Shift+D";
    public const string DesktopHandoffButton = "交回 Agent";
    public const string DesktopHandoffInProgress = "正在采集桌面上下文…";
    public const string DesktopHandoffUnavailable = "当前主机暂不可采集桌面截图，已切回聊天输入框。";
    public const string DesktopHandoffFailedPrefix = "采集桌面上下文失败：";
    public const string DesktopReconnectingWatchOnly = "重连中（恢复后自动以只看模式续接）";
    public const string DesktopStatusWorking = "工作中";
    public const string DesktopStatusApproval = "等待审批";
    public const string DesktopStatusQuestion = "等待回答";
    public const string DesktopStatusCompleted = "已完成";
    public const string DesktopStatusIdle = "空闲";

    public const string DesktopHandoffDraftHeader = "[桌面上下文]";
    public const string DesktopHandoffDraftWindowPrefix = "当前窗口：";
    public const string DesktopHandoffDraftDisplayPrefix = "显示：";
    public const string DesktopHandoffDraftResolutionPrefix = "分辨率：";
    public const string DesktopHandoffDraftScreenshotAttached = "已附带当前桌面截图，请结合画面继续处理。";
    public const string DesktopHandoffDraftNoScreenshot = "未附带截图，请结合上述桌面上下文继续处理。";

    public static string InboxButtonLabel(int pendingCount, int unreadCount)
    {
        int badge = pendingCount > 0 ? pendingCount : unreadCount;
        if (badge <= 0) return InboxButton;
        string display = badge > 99 ? "99+" : badge.ToString();
        return pendingCount > 0 ? $"{InboxButton} ({display} 待处理)" : $"{InboxButton} ({display})";
    }

    public static string NoticeKindLabel(string kind) => kind switch
    {
        "Completed" => NoticeCompleted,
        "Attention" => NoticeAttention,
        "Question" => NoticeQuestion,
        "Failed" => NoticeFailed,
        _ => NoticeFallbackTitle,
    };

    public static string PendingActionKindLabel(string kind) => kind switch
    {
        "Approval" => InboxPendingApproval,
        "Question" => InboxPendingQuestion,
        _ => InboxFilterPending,
    };

    public static string DesktopAgentStatusLabel(string sessionStatus, bool hasApproval, bool hasQuestion, string responsePhase)
    {
        if (hasApproval || sessionStatus == "blocked") return DesktopStatusApproval;
        if (hasQuestion || sessionStatus == "question") return DesktopStatusQuestion;
        if (sessionStatus == "working" || responsePhase is "Sending" or "Thinking" or "Tool" or "Responding") return DesktopStatusWorking;
        if (sessionStatus is "done" or "completed") return DesktopStatusCompleted;
        return DesktopStatusIdle;
    }
}
