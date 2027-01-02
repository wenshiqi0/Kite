using System.Globalization;

namespace Kite;

internal static class Strings
{
    public const string AppTitle = "Kite";
    public const string AppWindowTitle = "Kite · Windows";
    public const string AlreadyRunningMessage = "Kite 已在运行。请从任务栏打开现有窗口。";
    public const string ClientNotReady = "客户端尚未就绪。";
    public const string ClientCoreCreateFailed = "无法创建 Kite 客户端核心。";
    public const string InvalidCoreResponse = "无效的核心响应。";
    public const string DesktopDecoderCreateFailed = "无法创建 Windows 桌面解码器。";
    public const string DesktopMediaRegisterFailed = "无法注册桌面媒体。";
    public const string WelcomeTitle = "欢迎使用 Kite";
    public const string WelcomeSubtitle = "添加主机，开始远程工作。";
    public static string InitializeFailedPrefix => "初始化失败：";

    public const string AttachmentLoading = "正在加载附件…";
    public const string AttachmentLoadFailed = "附件加载失败，请确认连接后重试。";
    public const string AttachmentPreviewUnavailable = "此文件暂时无法预览，可以保存后打开。";
    public const string AttachmentSave = "保存附件";
    public const string AttachmentClose = "关闭";
    public const string AttachmentPlay = "播放";
    public const string AttachmentPause = "暂停";
    public const string AddAttachmentTitle = "添加附件";
    public const string AddAttachmentMenu = "添加附件…";
    public const string UploadStatusFailed = "上传失败 · ";
    public const string UploadStatusReady = "✓ ";
    public const string UploadStatusUploading = "上传中 · ";

    public const string ToolDetailsLoading = "正在读取工具详情…";
    public const string ToolDetailsLoadFailed = "工具详情读取失败。收起后可重试。";
    public const string ToolDetailsUnavailable = "无法读取工具详情";
    public const string ToolStatusFailed = "失败";
    public const string ToolStatusRunning = "运行中";
    public const string ToolStatusCompleted = "已完成";
    public const string ToolStatusInterrupted = "已中断";
    public static string ToolStatusFailedCount(int count) => $"失败 {count}";
    public static string ToolGroupCountLabel(int count) => $"{count} 次调用";
    public static string ToolSummaryMore(int count) => $" 等 {count} 项";

    public const string ResponsePhaseSending = "正在发送…";
    public const string ResponsePhaseThinking = "正在思考…";
    public const string ResponsePhaseResponding = "正在回复…";
    public const string ResponsePhaseToolFallback = "正在处理…";

    /// <summary>§5.2 canonical zh-Hans templates for all 28 Rust ActivityKind variants (with-target and no-target).</summary>
    public static string ToolTemplate(string kind, string? target)
    {
        string? t = string.IsNullOrWhiteSpace(target) ? null : target.Trim();
        return (kind, t) switch
        {
            ("Read", not null) => $"读取 {t}",
            ("Read", null) => "读取文件",
            ("Edit", not null) => $"修改 {t}",
            ("Edit", null) => "修改文件",
            ("Create", not null) => $"创建 {t}",
            ("Create", null) => "创建文件",
            ("DeleteClean", not null) => $"清理 {t}",
            ("DeleteClean", null) => "清理文件",
            ("Search", not null) => $"搜索 “{t}”",
            ("Search", null) => "搜索代码",
            ("List", not null) => $"查看 {t} 目录",
            ("List", null) => "查看目录",
            ("Test", not null) => $"运行测试 {t}",
            ("Test", null) => "运行测试",
            ("Build", not null) => $"构建 {t}",
            ("Build", null) => "构建项目",
            ("Run", not null) => $"运行 {t}",
            ("Run", null) => "运行命令",
            ("SendInput", not null) => $"向「{t}」输入",
            ("SendInput", null) => "向命令输入",
            ("Logs", not null) => $"查看 {t} 日志",
            ("Logs", null) => "查看日志",
            ("GitInspect", not null) => $"查看 Git {t}",
            ("GitInspect", null) => "查看改动",
            ("GitWrite", not null) => $"执行 Git {t}",
            ("GitWrite", null) => "更新仓库",
            ("Install", not null) => $"安装 {t}",
            ("Install", null) => "安装依赖",
            ("Process", not null) => $"检查进程 {t}",
            ("Process", null) => "检查进程",
            ("Request", not null) => $"请求 {t}",
            ("Request", null) => "发起网络请求",
            ("WebSearch", not null) => $"搜索网页 “{t}”",
            ("WebSearch", null) => "搜索网页",
            ("WebRead", not null) => $"读取网页 {t}",
            ("WebRead", null) => "读取网页",
            ("Browser", not null) => $"浏览 {t}",
            ("Browser", null) => "操作浏览器",
            ("Desktop", not null) => $"操作桌面 {t}",
            ("Desktop", null) => "操作桌面",
            ("Screenshot", _) => "截取屏幕",
            ("Image", not null) => $"查看图片 {t}",
            ("Image", null) => "查看图片",
            ("Plan", not null) => $"更新计划：{t}",
            ("Plan", null) => "更新计划",
            ("SubagentSpawn", not null) => $"委派子任务「{t}」",
            ("SubagentSpawn", null) => "委派子任务",
            ("SubagentWait", not null) => $"等待子任务「{t}」",
            ("SubagentWait", null) => "等待子任务",
            ("WaitCommand", not null) => $"等待「{t}」完成",
            ("WaitCommand", null) => "等待命令输出",
            ("Mcp", not null) => t,
            ("Mcp", null) => "调用扩展工具",
            ("Script", _) => "运行代码片段",
            ("Other", not null) => t,
            ("Other", null) => "执行操作",
            ("SwitchMode", not null) => $"切换到 {t}",
            ("SwitchMode", null) => "切换模式",
            (_, not null) => t,
            _ => "执行操作",
        };
    }

    /// <summary>§5.2 canonical live title: intent as-is, else "正在" + template (with Mcp/Other target exceptions).</summary>
    public static string ToolLiveTitle(string kind, string? intent, string? target)
    {
        if (!string.IsNullOrWhiteSpace(intent)) return intent.Trim();
        string? t = string.IsNullOrWhiteSpace(target) ? null : target.Trim();
        if (kind == "Mcp" && t is not null) return $"正在调用 {t}";
        if (kind == "Other" && t is not null) return $"正在执行 {t}";
        return "正在" + ToolTemplate(kind, t);
    }

    /// <summary>§5.2 canonical zh-Hans counted summary segment when a kind appears multiple times.</summary>
    public static string ToolKindCounted(string kind, int count) => kind switch
    {
        "Read" => $"读取 {count} 个文件",
        "Edit" => $"修改 {count} 个文件",
        "Create" => $"创建 {count} 个文件",
        "DeleteClean" => $"清理 {count} 项",
        "Search" => $"搜索 {count} 次",
        "List" => $"查看 {count} 个目录",
        "Test" => $"运行测试 {count} 次",
        "Build" => $"构建 {count} 次",
        "Run" => $"运行 {count} 个命令",
        "SendInput" => $"输入命令 {count} 次",
        "Logs" => $"查看 {count} 份日志",
        "GitInspect" => $"查看 Git {count} 次",
        "GitWrite" => $"执行 Git 操作 {count} 次",
        "Install" => $"安装 {count} 次",
        "Process" => $"检查进程 {count} 次",
        "Request" => $"发起 {count} 个请求",
        "WebSearch" => $"搜索网页 {count} 次",
        "WebRead" => $"读取 {count} 个网页",
        "Browser" => $"浏览 {count} 次",
        "Desktop" => $"操作桌面 {count} 次",
        "Screenshot" => $"截取屏幕 {count} 次",
        "Image" => $"查看 {count} 张图片",
        "Plan" => $"更新计划 {count} 次",
        "SubagentSpawn" => $"委派 {count} 个子任务",
        "SubagentWait" => $"等待子任务 {count} 次",
        "WaitCommand" => $"等待命令输出 {count} 次",
        "Mcp" => $"调用扩展工具 {count} 次",
        "Script" => $"运行 {count} 段代码",
        "SwitchMode" => $"切换模式 {count} 次",
        _ => $"执行 {count} 项操作",
    };

    /// <summary>§5.2 / B-13 localized multi-target, structured detail, and multi-step helpers.</summary>
    public static string ToolMultiFileTarget(string first, int total) => $"{first} 等 {total} 个文件";
    public static string ToolPairTarget(string first, string second) => $"{first}、{second}";
    public static string ToolMultiItemTarget(string first, string? second, int total) =>
        !string.IsNullOrWhiteSpace(second) ? $"{first}、{second} 等 {total} 项" : $"{first} 等 {total} 项";
    public static string? ToolDetailDiffStat(int added, int removed) => (added > 0, removed > 0) switch
    {
        (false, false) => null,
        (true, false) => $"+{added}",
        (false, true) => $"−{removed}",
        (true, true) => $"+{added} −{removed}",
    };
    public static string ToolDetailDirectory(string path) => $"位于 {path}";
    public static string ToolDetailFilter(string pattern) => $"筛选 {pattern}";
    public static string ToolStepTotal(int count) => $"共 {count} 步";

    public const string UnknownBlockPlaceholder = "不支持的内容块";

    public const string RoleUser = "你";
    public const string RoleAssistant = "Kite";
    public const string RoleError = "错误";
    public const string RoleTool = "工具";
    public const string GlobalInstructionsLoaded = "已加载全局指令";
    public const string SkillContextTitle = "Skill 指令";
    public const string NestedContentTooDeep = "嵌套内容过深，请在原会话查看。";
    public const string LiveReferencePrefix = "引用会话：";

    public const string SkillsTitle = "选择 Skills";
    public const string SkillsMenuAction = "选择 Skills";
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
    public const string InboxPendingActionsHeader = "待处理";
    public const string InboxHistoryHeader = "通知记录";
    public const string InboxNotificationsHeader = "通知记录";
    public const string InboxFilterPending = "待处理";
    public const string InboxFilterAll = "全部";
    public const string InboxMarkAllRead = "全部标为已读";
    public const string InboxClose = "关闭";
    public const string InboxPendingApproval = "待审批";
    public const string InboxPendingQuestion = "待回答";
    public const string InboxEmptyPending = "当前没有待处理的审批或提问。";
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

    // §1.4 Session status labels
    public const string StatusRunning = "运行中";
    public const string StatusStarting = "启动中";
    public const string StatusWaitingQuestion = "待回答";
    public const string StatusWaitingApproval = "待审批";
    public const string StatusPaused = "已暂停";
    public const string StatusFailed = "失败";
    public const string StatusOffline = "离线";
    public const string StatusCompleted = "已完成";
    public const string StatusReleased = "已释放";
    public const string StatusStopped = "已停止";
    public const string StatusIdle = "空闲";
    public const string StatusSaved = "已保存";
    public const string StatusUnknown = "状态未知";

    // §2 Session list chrome, filters, grouping & row actions
    public const string SessionsTitle = "会话";
    public const string NewSessionButton = "新建";
    public const string NewSessionTooltip = "新建会话 (Ctrl+N)";
    public const string NewSessionDialogTitle = "新建会话";
    public const string NewSessionCreateButton = "创建";
    public const string NewSessionHostLabel = "执行主机";
    public const string NewSessionHarnessLabel = "Harness";
    public const string NewSessionCwdLabel = "远程工作目录（绝对路径）";
    public const string NewSessionConnectHostFirst = "请先连接执行主机。";
    public const string NewSessionValidationError = "请选择执行主机和 Harness，并填写远程绝对路径。";

    public const string SessionSearchPlaceholder = "跨主机搜索会话";
    public const string SessionFilterAll = "全部";
    public const string SessionFilterRunning = "运行中";
    public const string SessionFilterPending = "待处理";
    public const string SessionListOptionsTooltip = "列表选项";
    public const string SessionListProviderFilter = "Provider 筛选";
    public const string SessionListProviderAll = "全部 Provider";
    public const string SessionListSortMenu = "排序";
    public const string SortNewest = "最新";
    public const string SortOldest = "最早";
    public const string SortRecentActivity = "最近活动";
    public const string SortTitle = "标题";
    public const string ShowArchivedSessions = "显示已归档";
    public const string ArchivedViewBanner = "已归档会话";
    public const string ArchivedViewReturn = "返回";
    public const string SessionsEmpty = "尚无会话";
    public const string SessionsNoMatch = "没有匹配的会话";

    public const string RelativeTimeJustNow = "刚刚";
    public static string RelativeTimeMinutes(int minutes) => $"{minutes} 分钟";
    public static string RelativeTimeHours(int hours) => $"{hours} 小时";
    public static string RelativeTimeDays(int days) => $"{days} 天";
    public static string RelativeTimeMonths(int months) => $"{months} 个月";
    public static string RelativeTimeYears(int years) => $"{years} 年";

    public const string SessionMarkReadAction = "标为已读";
    public const string SessionRenameAction = "重命名…";
    public const string SessionRenameButton = "重命名";
    public const string SessionRenameTitle = "重命名会话";
    public const string SessionRenamePlaceholder = "输入新的会话标题";
    public const string SessionRenameEmptyError = "标题不能为空";
    public const string SessionGoneMarkedRead = "会话已不存在，已标为已读";
    public const string SessionOpenTimeout = "切换会话超时，请检查主机连接后重试。";
    public const string SessionArchiveTimeout = "归档会话超时，已恢复列表状态，请重试。";
    public const string SessionRestoreTimeout = "恢复会话超时，已恢复列表状态，请重试。";
    public const string SessionArchiveFailedFallback = "请检查主机连接后重试";
    public static string SessionArchiveFailed(string details) => $"归档会话失败：{details}";
    public static string SessionRestoreFailed(string details) => $"恢复会话失败：{details}";
    public const string SessionHandoffMenuAction = "交接到…";
    public const string SessionResumeAction = "继续此会话";
    public const string SessionArchiveAction = "归档";
    public const string SessionRestoreAction = "恢复";
    public const string SessionDeleteAction = "删除…";
    public const string SessionDeleteConfirmTitle = "删除会话";
    public const string SessionDeleteConfirmMessage = "删除会话将终止此会话正在执行的任务。确定要删除吗？";
    public const string ConfirmDeleteButton = "删除";
    public const string CancelButton = "取消";
    public const string SaveButton = "保存";
    public const string CopyButton = "复制";
    public const string CopiedStatus = "已复制";

    // §3 Chat header, More menu & Session Info popover
    public const string ChatTitleInfoTooltip = "查看会话信息";
    public const string MoreMenuTooltip = "更多操作";
    public const string AssociatedTasksTooltip = "关联任务";
    public const string AssociatedTasksTitle = "关联任务";
    public const string AssociatedTasksRecentHint = "最近对话";
    public const string AssociatedTasksLoadFailed = "暂时无法读取关联任务";
    public const string SwarmTooltip = "Swarm 协作";

    public const string MoreFindInSession = "在会话中查找";
    public const string MoreTurnsAndBookmarks = "轮次与书签…";
    public const string MorePauseAgent = "暂停 Agent";
    public const string MoreResumeAgent = "继续 Agent";
    public const string MoreTerminalOutput = "终端输出";
    public const string TerminalOutputTitle = "终端输出";
    public const string TerminalOutputEmpty = "暂无终端输出。";

    public const string SessionInfoTitle = "会话信息";
    public const string SessionInfoFieldProvider = "Provider";
    public const string SessionInfoFieldHost = "主机";
    public const string SessionInfoFieldStatus = "状态";
    public const string SessionInfoFieldProject = "项目";
    public const string SessionInfoFieldPolicy = "权限策略";
    public const string SessionInfoFieldHandoff = "交接来源";
    public const string SessionInfoCopyDiagnostics = "复制诊断信息";
    public const string SessionInfoHostSettings = "主机设置…";
    public const string SessionInfoDiagnosticsSessionId = "会话 ID";
    public const string SessionInfoDiagnosticsAgentId = "Agent ID";
    public const string SessionInfoDiagnosticsHostId = "主机 ID";
    public const string SessionInfoDiagnosticsBackend = "终端后端";
    public const string SessionInfoDiagnosticsCwd = "工作目录";

    // §4 Turn locator rail, preview card & Turns/Bookmarks dialog
    public const string TurnRailAutomationName = "轮次导航";
    public static string TurnOrdinalLabel(int ordinal) => $"第 {ordinal} 轮";
    public static string TurnTotalLabel(int total) => $"共 {total} 轮";
    public static string TurnBookmarkedPrefix(int ordinal) => $"已加书签 第 {ordinal} 轮";
    public const string TurnNoReply = "尚无回复";
    public const string TurnJumpAction = "跳转";
    public const string TurnAddBookmark = "添加书签";
    public const string TurnRemoveBookmark = "移除书签";
    public const string TurnToggleBookmarkTooltip = "添加或移除书签";
    public const string TurnsSheetTitle = "轮次与书签";
    public const string TurnsFilterAll = "全部";
    public const string TurnsFilterBookmarked = "书签";
    public const string TurnsCurrentA11yTag = "当前";
    public const string TurnsEmptyAll = "当前会话还没有对话轮次。";
    public const string TurnsEmptyBookmarked = "还没有添加书签。";

    // §5 Timeline, Find bar & Composer
    public const string ScrollToLatestButton = "回到最新";
    public const string FindPlaceholder = "在当前会话中查找…";
    public const string FindIncludeTools = "包含工具";
    public const string FindPreviousTooltip = "上一个 (Shift+Enter)";
    public const string FindNextTooltip = "下一个 (Enter)";
    public const string FindCloseTooltip = "关闭查找 (Esc)";
    public const string FindLoadedOnlyAction = "仅已加载 · 加载更早并继续";
    public const string FindLoadingOlder = "正在加载更早消息…";
    public static string FindMatchCount(int current, int total) => total == 0 ? "0 / 0" : $"{current} / {total}";

    public const string ComposerAddTooltip = "添加附件或选择 Skills";
    public const string ComposerSettingsTooltip = "模型与会话设置";
    public const string ComposerSettingsTitle = "模型与会话设置";
    public const string ComposerSettingsSpeed = "速度";
    public const string ComposerUsageHeaderPrefix = "套餐额度 · ";
    public const string ComposerRefreshUsage = "刷新额度";
    public const string ComposerPlaceholder = "输入消息，输入 / 选择 Skill…";
    public const string SendAction = "发送";
    public const string SendTooltip = "发送 (Ctrl+Enter)";
    public const string InterruptAction = "中断";
    public const string InterruptTooltip = "中断当前任务";
    public const string HistoryLoading = "正在同步聊天历史…";
    public const string HistoryWaiting = "等待首条对话…";
    public const string HistoryFailedPrefix = "历史同步失败：";
    public const string HistoryRetryButton = "重试历史";
    public const string HistoryInteriorGapRetry = "部分消息未加载 · 重试";
    public const string ConversationChangedError = "会话已切换";

    // Connection banner, host management & trust dialogs
    public const string HostsButton = "主机";
    public const string HostsDialogTitle = "远程主机";
    public const string HostAddTitle = "添加远程主机";
    public const string HostEditTitle = "主机设置";
    public const string HostEditorHelp = "Tailscale SSH 主机可免密钥直连；局域网/IP 或标准 sshd 主机请将设备 SSH 公钥加入远程主机的 ~/.ssh/authorized_keys，首次连接时核对主机指纹。";
    public const string HostFieldAddress = "主机地址 / Tailscale 地址";
    public const string HostFieldUsername = "SSH 用户名";
    public const string HostFieldPort = "SSH 端口";
    public const string HostFieldTerminalPath = "Herdr Core 路径（可留空）";
    public const string HostFieldStreamHost = "桌面串流地址（可留空）";
    public const string HostFieldSunshinePort = "Sunshine HTTPS 端口";
    public const string HostValidationError = "请填写主机地址、用户名和有效端口（1–65535）。";
    public const string HostConnectAction = "连接";
    public const string HostConnectOpenAction = "连接 / 打开";
    public const string HostDisconnectAction = "断开";
    public const string HostDisconnectAllAction = "断开全部";
    public const string HostDetailsButton = "详情";
    public const string HostDetailsTitle = "主机详情";
    public const string HostDetailsHeading = "远程主机详情";
    public const string HostDetailsNoResources = "此主机尚未提供资源信息。";
    public const string HostRemoveAction = "移除…";
    public const string HostRemoveConfirmTitle = "移除主机";
    public static string HostRemoveConfirmMessage(string hostTitle) => $"移除 {hostTitle} 及本机保存的信任、配对记录？";
    public const string HostRemoveConfirmButton = "移除";
    public const string HostAddButton = "＋ 主机";
    public const string HostEditButton = "设置";
    public const string HostDeviceKeyButton = "设备公钥";
    public const string DeviceKeyWindowTitle = "Kite · 设备身份";
    public const string DeviceKeyHeading = "设备 SSH 公钥";
    public const string DeviceKeyHelp = "Tailscale SSH 可免密钥直连。使用设备密钥时，请把此公钥加入目标 SSH 服务为登录账号配置的授权文件（OpenSSH 默认为 ~/.ssh/authorized_keys），首次连接时核对主机指纹。";
    public const string DeviceKeyFingerprintPrefix = "SSH 指纹：";
    public const string DeviceKeyIdPrefix = "设备 ID：";
    public const string DeviceKeyCopyButton = "复制公钥";

    public const string TrustHostPromptPrefix = "确认 SSH 主机指纹 · ";
    public const string TrustAndConnectButton = "信任并连接";
    public const string CancelConnectButton = "取消连接";
    public const string HostKeyChangedHeading = "主机 SSH 指纹已变化";
    public const string ResetHostTrustButton = "重置信任记录";
    public const string SubmitAnswerButton = "提交回答";
    public const string AnswerAllQuestionsError = "请完成所有问题。";
    public const string ClipboardErrorPrefix = "剪贴板：";

    public const string HostMemoryBudgetLabel = "Agent 共享内存预算（GiB）";
    public const string HostMemoryBudgetSave = "保存远程预算";
    public const string HostMemoryBudgetInvalid = "请输入有效预算。";
    public const string HostMemoryBudgetUnsupported = "当前主机平台不支持 cgroup 内存硬限额，仅监控主机与 Agent 资源占用。";

    // Remote desktop strings
    public const string DesktopToggleButton = "远程桌面  Ctrl+Shift+D";
    public const string DesktopIconTooltip = "远程桌面 (Ctrl+Shift+D)";
    public const string DesktopFullscreenTitle = "Kite · 远程桌面";
    public const string DesktopWatchOnly = "只看";
    public const string DesktopOperate = "操作";
    public const string DesktopEnterOperate = "进入操作";
    public const string DesktopReturnWatchOnly = "返回只看";
    public const string DesktopApprovePairing = "确认配对";
    public const string DesktopFullscreen = "全屏";
    public const string DesktopClose = "关闭桌面";
    public const string DesktopShareClipboard = "共享文本剪贴板";
    public const string DesktopMute = "静音";
    public const string DesktopPairingPinPrefix = "配对 PIN：";
    public const string DesktopPairingTitle = "桌面配对";
    public static string DesktopPairingPrompt(string pin) => $"配对 PIN：{pin}\n允许 Kite 与此主机配对？";
    public const string DesktopConnecting = "连接桌面中…";
    public const string DesktopFailed = "桌面连接失败";
    public const string DesktopDisconnected = "桌面未连接";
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

    // Control Room & Usage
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
    public const string UsageUnknown = "未知";
    public const string UsageWindowFallback = "额度窗口";
    public const string UsageResetSuffix = " 重置";
    public static string UsageRemainingAndUsed(int remaining, int used) => $"剩余 {remaining}% · 已用 {used}%";
    public static string DurationDays(long days) => $"{days}天";
    public static string DurationHours(long hours) => $"{hours}小时";
    public static string DurationMinutes(long mins) => $"{mins}分钟";

    public const string TerminalBackendHerdrCore = "herdr-core";
    public const string TerminalBackendNone = "独立 Harness";
    public const string TerminalBackendNoneHint = "无 Herdr 运行模式：独立 Harness、远程桌面、Worktree 与通知正常可用。";
    public const string RuntimeBackendPrefix = "运行后端：";
    public const string HerdrOptionalHint = "未安装 Herdr Core 时，仍可使用 Antigravity / Pi / Ply / DSH 等独立 Harness 连接。";
    public const string ControlRoomUpdatedPrefix = "查询时间 · ";

    public const string GroupByProject = "按项目分组";
    public const string ProjectGroupOther = "其他";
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
    public const string WorktreeForceRemoveButton = "强制移除";
    public const string WorktreeLinkedBadge = "Worktree";
    public const string WorktreeMainBadge = "主工作区";
    public const string WorktreeDirtyBadge = "有改动";
    public const string WorktreeWriteLockedBadge = "写入锁";

    public const string DelegationPolicyInheritedTurbo = "继承 Turbo";
    public const string DelegationPolicyAuto = "全自动";
    public const string DelegationPolicyIsolatedAuto = "隔离自动";
    public const string DelegationPolicyHitl = "父任务审批";
    public const string DelegationPolicyStrict = "严格白名单";
    public const string OpenLinkAction = "打开链接";
    public const string CopyLinkUrlAction = "复制链接地址";
    public const string OpenChildSessionButton = "打开子会话";

    public const string SessionHandoffAction = "交接到…";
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
    public const string SessionHandoffSendConfirmButton = "立即发送";
    public const string SessionHandoffFailedPrefix = "任务交接失败：";
    public const string SessionHandoffNoTargetHosts = "当前没有已连接的目标主机，请先连接至少一台主机。";
    public const string SessionHandoffRequiredFields = "请选择目标主机、目标 Harness 并填写交接提示词。";
    public const string SessionHandoffDraftReady = "已交接并填入草稿，确认后可发送。";
    public const string SessionHandoffSentReady = "已交接并立即发送。";

    public const string StandaloneSettingsButton = "模型新开的独立会话";
    public const string StandaloneScope = "本机只保存一组设置，从你下次发消息起生效。不影响当前会话、手动新建的会话、子会话（子任务）或智能体的全局设置。";
    public const string StandaloneLocal = "仅存本机 · 不同步";
    public const string StandaloneLoading = "正在读取设置…";
    public const string StandaloneLoadFailed = "无法读取设置，请重试。";
    public const string StandaloneRetry = "重试";
    public const string StandaloneProvider = "使用的智能体";
    public static string StandaloneDefault(string provider) => $"跟随 Kite（{provider}）";
    public const string StandaloneModel = "模型";
    public const string StandaloneManualId = "手动输入模型 ID…";
    public const string StandaloneUseId = "使用此模型";
    public const string StandaloneModelId = "模型 ID";
    public const string StandaloneModelHint = "切换智能体会重置模型和推理强度，保留权限。可用模型以执行主机为准。";
    public const string StandaloneEmpty = "暂无模型列表。打开一次该智能体的聊天后再回到这里，或手动输入模型 ID。";
    public const string StandaloneEffort = "推理强度";
    public static string StandaloneCustom(string id) => $"{id}（自定义）";
    public static string StandaloneUnlisted(string id) => $"{id}（列表外）";
    public const string StandaloneHostDefault = "执行主机默认";
    public const string StandaloneEffortId = "推理强度 ID（可选）";
    public const string StandaloneCustomHint = "自定义模型请确认主机支持。强度留空时使用主机默认值。";
    public const string StandaloneUnlistedHint = "当前列表没有这个推理强度，启动可能失败。可改选默认值或列表中的档位。";
    public const string StandaloneHostEffort = "主机默认强度";
    public const string StandaloneAutoParentHint = "发起会话需已开启自动执行，否则不会创建会话。";
    public static string StandaloneDefaultValue(string value) => value.Length == 0 ? "智能体默认" : $"默认（{value}）";
    public const string StandalonePreview = "下次独立会话 · 单次指定优先";
    public const string StandalonePolicy = "新会话权限";
    public const string StandaloneFollow = "跟随发起会话";
    public const string StandaloneManual = "人工审批";
    public const string StandaloneStrict = "严格限制";
    public const string StandaloneAuto = "要求自动执行";
    public const string StandaloneFollowHint = "独立会话沿用发起会话当时的权限。";
    public const string StandaloneManualHint = "需要审批时交给你处理。发起会话的严格限制仍然有效。";
    public const string StandaloneAutoHint = "发起会话需已开启自动执行，或满足隔离工作树的自动执行条件。否则不会创建会话。";
    public const string StandaloneStrictHint = "仅允许符合白名单的审批请求，其他请求自动拒绝。";
    public const string StandaloneReset = "恢复默认";
    public const string StandaloneSaveFailed = "保存失败，请重试。";

    public static string EffortLabel(string? effort) => (effort ?? "").Trim().ToLowerInvariant() switch
    {
        "" => "默认",
        "none" or "off" => "关闭",
        "minimal" => "最小",
        "low" => "低",
        "medium" => "中",
        "high" => "高",
        "xhigh" => "超高",
        "max" => "最高",
        "ultra" => "极高",
        _ => (effort ?? "").Trim(),
    };

    public static string FormatCountBadge(int count) => count > 99 ? "99+" : count.ToString(CultureInfo.InvariantCulture);

    public static string UnreadCountA11y(int count) => $"{FormatCountBadge(count)} 条未读";

    public static string InboxButtonLabel(int pendingCount, int unreadCount = 0)
    {
        _ = unreadCount;
        if (pendingCount <= 0) return InboxButton;
        return $"{InboxButton} ({FormatCountBadge(pendingCount)} {InboxFilterPending})";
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

    public static string AssociatedStatusLabel(string status) => status switch
    {
        "working" => StatusRunning,
        "starting" => StatusStarting,
        "blocked" or "approval" => StatusWaitingApproval,
        "question" => StatusWaitingQuestion,
        "paused" => StatusPaused,
        "done" or "completed" => StatusCompleted,
        "failed" or "error" => StatusFailed,
        "offline" => StatusOffline,
        "released" => StatusReleased,
        "stopped" => StatusStopped,
        "idle" => StatusIdle,
        "saved" => StatusSaved,
        _ => StatusUnknown,
    };

    public static string AuthFailureMessage(string username) =>
        "无法登录"
        + (username.Length > 0 ? $" {username}" : "")
        + "。使用 Tailscale SSH 时，请确认两台设备在同一网络且主机已启用 Tailscale SSH。使用设备密钥时，请检查目标 SSH 服务为登录账号配置的授权文件。";

    public static string HostKeyChangedMessage(string trustedFingerprint, string presentedFingerprint) =>
        $"主机 SSH 指纹已变化（之前 {trustedFingerprint}，现在 {presentedFingerprint}）。确认主机安全后请重置信任记录并重试。";

    public static string HostResourcesSummary(
        string cpuPercent,
        long cpuCores,
        long cpuThreads,
        string cpuTemp,
        string gpuTemp,
        string storageTemp,
        string powerWatts,
        string profileText,
        string gpuPercent,
        int historyCount,
        double memAvailGiB,
        double memTotalGiB,
        double agentMemGiB,
        long processCount)
    {
        string cpuTopology = cpuThreads > cpuCores ? $"{cpuCores} 核 {cpuThreads} 线程" : $"{cpuCores} 核";
        string thermalLine = $"温度 / 功耗：CPU {cpuTemp} · GPU {gpuTemp} · SSD {storageTemp} · {powerWatts}";
        string profileLine = $"工况：{profileText} · GPU {gpuPercent} · 历史 {historyCount} 点";
        return $"CPU：{cpuPercent} · {cpuTopology}\n{thermalLine}\n{profileLine}\n"
            + $"可用内存：{memAvailGiB.ToString("F1", CultureInfo.InvariantCulture)} / {memTotalGiB.ToString("F1", CultureInfo.InvariantCulture)} GiB\n"
            + $"Agent 用量：{agentMemGiB.ToString("F1", CultureInfo.InvariantCulture)} GiB\n"
            + $"运行进程：{processCount}";
    }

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
        "ply" => "Ply",
        "dsh" => "DSH",
        _ => id,
    };

    public static string ControlRoomSessionsSummary(int active, int working, int pending) =>
        $"活跃 {active} · 工作中 {working} · 待处理 {pending}";

    public static string MemoryRatioLabel(double usedGiB, double totalGiB) =>
        $"内存 {usedGiB.ToString("F1", CultureInfo.InvariantCulture)}/{totalGiB.ToString("F1", CultureInfo.InvariantCulture)} GiB";

    public static string AgentMemoryRatioLabel(double usedGiB, double totalGiB) =>
        $"Agent {usedGiB.ToString("F1", CultureInfo.InvariantCulture)}/{totalGiB.ToString("F1", CultureInfo.InvariantCulture)} GiB";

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
