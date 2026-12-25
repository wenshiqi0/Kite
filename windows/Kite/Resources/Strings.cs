namespace Kite;

internal static class Strings
{
    public const string AttachmentLoading = "正在加载附件…";
    public const string AttachmentLoadFailed = "附件加载失败，请确认连接后重试。";
    public const string AttachmentPreviewUnavailable = "此文件暂时无法预览，可以保存后打开。";
    public const string AttachmentSave = "保存附件";
    public const string AttachmentClose = "关闭";
    public const string AttachmentPlay = "播放";
    public const string AttachmentPause = "暂停";

    public const string ToolDetailsLoading = "正在读取工具详情…";
    public const string ToolDetailsLoadFailed = "工具详情读取失败。收起后可重试。";

    public const string SkillsTitle = "选择 Skills";
    public const string SkillsLoading = "正在加载 Skills…";
    public const string SkillsLoadError = "Skills 加载失败，请重试";
    public const string SkillsPartialError = "部分 Skills 未能加载，可刷新重试";
    public const string SkillsEmpty = "当前会话没有可用的 Skill";
    public const string SkillsNoMatch = "没有找到匹配的 Skill";
    public const string SkillsNoDescription = "暂无简介";
    public const string SkillsRefresh = "刷新";
    public const string SkillsClose = "关闭";
    public static string SkillsRemoveTooltip(string name) => $"取消选择 {name}";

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

    public const string ControlRoomTitle = "总控台";
    public const string ControlRoomButton = "总控台";
    public const string ControlRoomTooltip = "跨主机总控台（主机状态、运行后端、资源与 Provider 额度）";
    public const string ControlRoomRefresh = "刷新";
    public const string ControlRoomClose = "关闭";
    public const string ControlRoomOnlineHosts = "在线主机";
    public const string ControlRoomWorkingSessions = "工作中";
    public const string ControlRoomPendingActions = "待处理";
    public const string ControlRoomUnreadNotices = "未读";
    public const string ControlRoomRecommendedPrefix = "推荐执行主机：";
    public const string ControlRoomRecommendedBadge = "推荐";
    public const string ControlRoomPlacementScorePrefix = "评分 ";
    public const string ControlRoomEmpty = "暂无主机，请先添加一台远程主机。";
    public const string ControlRoomLoading = "正在刷新总控台…";
    public const string ControlRoomFailed = "总控台刷新失败，请重试。";
    public const string UsageClaudePlanOnly = "Claude 暂不提供精确剩余百分比，仅展示当前订阅方案。";
    public const string UsageHostOffline = "主机未连接";
    public const string UsageHostUnavailable = "主机额度暂不可用";
    public const string UsageHostNoProviders = "暂无支持的额度来源";
    public const string UsageNoAccount = "主机账户未登录";
    public const string UsageAuthUnavailable = "当前登录方式不提供额度";
    public const string UsageNotProvided = "供应商未提供额度数据";
    public const string UsageStaleHint = "下方为上次查询的额度。";
    public const string UsageFailedHint = "额度读取失败";

    public const string TerminalBackendHerdrCore = "herdr-core";
    public const string TerminalBackendNone = "独立 Harness";
    public const string TerminalBackendNoneHint = "无 Herdr 运行模式：独立 Harness、远程桌面、Worktree 与通知正常可用。";
    public const string RuntimeBackendPrefix = "运行后端：";
    public const string HerdrOptionalHint = "未安装 Herdr Core 时，仍可使用 Antigravity / Pi / Ply / DSH 等独立 Harness 连接。";
    public const string ControlRoomUpdatedPrefix = "查询时间 · ";

    public const string GroupByProject = "按项目分组";
    public const string ProjectGroupOther = "其他会话";
    public const string WorktreeSectionTitle = "Git Worktree 工作区";
    public const string WorktreeLoading = "正在读取 Git Worktree…";
    public const string WorktreeEmpty = "此主机尚未配置可用的 Git 工作区，可手动填写远程绝对路径。";
    public const string WorktreeLoadFailed = "无法读取此主机的 Worktree 列表。";
    public const string WorktreeNewButton = "＋ 新建 Worktree";
    public const string WorktreeDialogTitle = "新建 Git Worktree";
    public const string WorktreeRepoLabel = "代码仓库";
    public const string WorktreeBranchLabel = "分支名称（例如 feat/my-task）";
    public const string WorktreeBaseRefLabel = "基准分支或提交（可选）";
    public const string WorktreeCreateBranchToggle = "新建分支";
    public const string WorktreeCreateSubmit = "创建并选用";
    public const string WorktreeBranchRequired = "请选择代码仓库并填写分支名称。";
    public const string WorktreeCreateFailed = "创建 Worktree 失败。";
    public const string WorktreeRemoveButton = "移除 Worktree";
    public const string WorktreeRemoveFailed = "移除 Worktree 失败。";
    public const string WorktreeRemoveDirtyTitle = "强制移除 Worktree";
    public const string WorktreeRemoveDirtyConfirm = "该 Worktree 存在未提交修改，强制移除将丢弃未保存的工作区改动。继续？";
    public const string WorktreeLinkedBadge = "Worktree";
    public const string WorktreeMainBadge = "主工作区";
    public const string WorktreeDirtyBadge = "有改动";
    public const string WorktreeWriteLockedBadge = "写入锁";

    public const string DelegationPolicyInheritedTurbo = "继承 Turbo";
    public const string DelegationPolicyAuto = "全自动";
    public const string DelegationPolicyIsolatedAuto = "隔离自动";
    public const string DelegationPolicyHitl = "父任务审批";
    public const string DelegationPolicyStrict = "严格白名单";
    public const string OpenChildSessionButton = "打开子会话";

    public const string SessionHandoffAction = "交接任务…";
    public const string SessionHandoffButton = "交接任务";
    public const string SessionHandoffTooltip = "将当前会话整理摘要并交接到其他主机或 Harness (Ctrl+Shift+H)";
    public const string SessionHandoffTitle = "交接任务";
    public const string SessionHandoffLoading = "正在整理任务交接摘要…";
    public const string SessionHandoffLoadFailed = "无法读取此会话的交接摘要，请检查主机连接或节点版本。";
    public const string SessionHandoffSourceHeader = "来源会话";
    public const string SessionHandoffGitChangesHeader = "工作区改动摘要";
    public const string SessionHandoffTargetHost = "目标主机";
    public const string SessionHandoffTargetProvider = "目标 Harness";
    public const string SessionHandoffTargetTitle = "新会话标题";
    public const string SessionHandoffTargetCwd = "目标工作目录（绝对路径，可选）";
    public const string SessionHandoffPromptLabel = "交接提示词（可编辑）";
    public const string SessionHandoffCreateDraft = "创建并填入草稿";
    public const string SessionHandoffSendNow = "交接并立即发送";
    public const string SessionHandoffSendConfirmTitle = "确认交接并立即发送？";
    public const string SessionHandoffSendConfirmMessage = "将在目标主机创建新会话并立即向 Agent 发送上方交接提示词。";
    public const string SessionHandoffFailedPrefix = "任务交接失败：";
    public const string SessionHandoffNoTargetHosts = "当前没有已连接的目标主机，请先连接至少一台主机。";
    public const string SessionHandoffRequiredFields = "请选择目标主机、目标 Harness 并填写交接提示词。";
    public const string SessionHandoffDraftReady = "已交接并填入草稿，确认后可发送。";
    public const string SessionHandoffSentReady = "已交接并立即发送。";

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

    public static string TerminalBackendLabel(string backend) => backend switch
    {
        "HerdrCore" => TerminalBackendHerdrCore,
        "None" => TerminalBackendNone,
        _ => TerminalBackendNone,
    };

    public static string ConnectionLabel(string connection) => connection switch
    {
        "Connected" => "已连接",
        "Connecting" => "连接中",
        "Reconnecting" => "自动重连中",
        "AwaitingTrust" => "等待确认主机指纹",
        "Failed" => "连接失败",
        _ => "未连接",
    };

    public static string MemoryPressureLabel(string pressure) => pressure switch
    {
        "Normal" => "内存正常",
        "Warning" => "内存偏高",
        "Critical" => "内存紧张",
        _ => "压力未知",
    };

    public static string ProviderUsageName(string id) => id.ToLowerInvariant() switch
    {
        "codex" => "Codex",
        "claude" => "Claude",
        "antigravity" => "Antigravity",
        "pi" => "Pi",
        _ => id,
    };

    public static string ControlRoomSessionsSummary(int active, int working, int pending) =>
        $"活跃 {active} · 工作中 {working} · 待处理 {pending}";

    public static string MemoryRatioLabel(double usedGiB, double totalGiB) =>
        $"内存 {usedGiB.ToString("F1", System.Globalization.CultureInfo.InvariantCulture)}/{totalGiB.ToString("F1", System.Globalization.CultureInfo.InvariantCulture)} GiB";

    public static string AgentMemoryRatioLabel(double usedGiB, double totalGiB) =>
        $"Agent {usedGiB.ToString("F1", System.Globalization.CultureInfo.InvariantCulture)}/{totalGiB.ToString("F1", System.Globalization.CultureInfo.InvariantCulture)} GiB";

    public static string ResetCreditsLabel(long count) => $"可用重置卡 {count} 张";

    public static string WorktreeActiveSessionsLabel(int count) => $"{count} 个活跃会话";

    public static string? DelegationPolicyLabel(string? policy, bool inheritedFromParent)
    {
        if (string.IsNullOrWhiteSpace(policy)) return null;
        return policy.Trim().ToLowerInvariant() switch
        {
            "auto" => inheritedFromParent ? DelegationPolicyInheritedTurbo : DelegationPolicyAuto,
            "isolated_auto" => DelegationPolicyIsolatedAuto,
            "human_in_the_loop" => DelegationPolicyHitl,
            "strict" => DelegationPolicyStrict,
            _ => null,
        };
    }

    public static string WorkflowStageRunning(int count) => $"运行中 {count}";
    public static string WorkflowStageWaitingApproval(int count) => $"待审批 {count}";
    public static string WorkflowStageWaitingQuestion(int count) => $"待回答 {count}";
    public static string WorkflowStageCompleted(int count) => $"已完成 {count}";
    public static string WorkflowStageFailed(int count) => $"失败 {count}";

    public static string FormatHandoffOriginBadge(string? machine, string? provider)
    {
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(machine)) parts.Add(machine.Trim());
        if (!string.IsNullOrWhiteSpace(provider)) parts.Add(ProviderUsageName(provider.Trim()));
        string source = parts.Count > 0 ? string.Join(" · ", parts) : UntitledSession;
        return $"交接自 {source}";
    }
}
