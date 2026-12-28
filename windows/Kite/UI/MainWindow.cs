using System.Collections.ObjectModel;
using System.Net.NetworkInformation;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;

namespace Kite;

internal sealed class MainWindow : Window
{
    private NativeClient? client;
    private MediaReceiver? media;
    private RemoteInput? input;
    private readonly DispatcherTimer timer, clipboardTimer;
    private JsonElement state;
    private bool rendering, refreshing, clipboardBusy, closing;
    private string context = "", hostSignature = "", sessionSignature = "", interactionSignature = "", modelSignature = "", selectedSkillsSignature = "", skillMenuSignature = "";
    private readonly Dictionary<string, string> drafts = [];
    private readonly HashSet<string> sending = [];
    private readonly ConversationMirror conversation = new();
    private readonly ObservableCollection<ChatRow> messages = [];
    private readonly ListBox hosts = new(), sessions = new(), chat = new();
    private readonly TextBlock title = Ui.Label("欢迎使用 Kite", 22), status = Ui.Label("添加主机，开始远程工作。", 12, Ui.Muted), sessionMetaLine = Ui.Label("", 11, Ui.Accent), history = Ui.Label("", 12, Ui.Muted);
    private readonly TextBox sessionSearch = new() { ToolTip = "跨主机搜索会话", Margin = new Thickness(0, 4, 0, 4) };
    private readonly TextBox draft = new() { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 64, MaxHeight = 200, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(4) };
    private readonly WrapPanel selectedSkillsWrap = new() { Margin = new Thickness(2, 2, 2, 4) };
    private readonly ScrollViewer selectedSkillsScroll = new() { MaxHeight = 76, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Focusable = false, Visibility = Visibility.Collapsed };
    private readonly Border draftContainer = new() { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Padding = new Thickness(6, 4, 6, 4) };
    private readonly Popup skillPopup = new() { Placement = PlacementMode.Top, VerticalOffset = -4, AllowsTransparency = true, StaysOpen = true, Focusable = false };
    private readonly Border skillPopupBorder = new() { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(12), Focusable = false };
    private readonly TextBlock skillMenuTitle = new() { FontSize = 12, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock skillMenuStatus = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(12, 8, 12, 8), Visibility = Visibility.Collapsed };
    private readonly ListBox skillMenuList = new() { MaxHeight = 240, Focusable = false, BorderThickness = new Thickness(0), Background = Brushes.Transparent, Padding = new Thickness(4) };
    private bool manualSkillMenuOpen, imeComposing, skillBusy;
    private HashSet<int> dismissedSlashStarts = [];
    private string lastDraftText = "";
    private int lastDraftSelectionStart, lastDraftSelectionEnd;
    private string? highlightedSkillPath;
    private IReadOnlyList<SkillItem> visibleSkillMatches = Array.Empty<SkillItem>();
    private readonly List<Border> skillRowBorders = [];
    private readonly List<Border> skillRowIndicators = [];
    private readonly ComboBox models = new() { MinWidth = 150, MaxWidth = 250, DisplayMemberPath = "Label", SelectedValuePath = "Id" }, efforts = new() { MinWidth = 85, Margin = new Thickness(6, 0, 6, 0) };
    private readonly StackPanel interactions = new(), uploadPanel = new();
    private readonly CheckBox archived = new() { Content = "显示归档", Foreground = Ui.Muted, Margin = new Thickness(0, 10, 0, 4) };
    private readonly CheckBox groupByProject = new() { Content = Strings.GroupByProject, Foreground = Ui.Muted, Margin = new Thickness(0, 0, 0, 4) };
    private readonly ComboBox sort = new() { ItemsSource = new[] { "最新创建", "最早创建", "最近活动", "标题" }, SelectedIndex = 0, Margin = new Thickness(0, 4, 0, 8) };
    private readonly Image screen = new() { Stretch = Stretch.Uniform };
    private readonly TextBox inputSurface = new() { Background = Brushes.Transparent, Foreground = Brushes.Transparent, CaretBrush = Brushes.Transparent, BorderThickness = new Thickness(0), Cursor = Cursors.Hand, IsReadOnly = false, AcceptsReturn = true, Padding = new Thickness(0), IsUndoEnabled = false };
    private readonly Border desktopPanel = new() { Background = Brushes.Black, Visibility = Visibility.Collapsed };
    private readonly Grid desktopRoot = new();
    private static readonly Brush AmberBrush = Ui.Brush("#F59E0B"), InboxPendingBg = Ui.Brush("#92400E"), InboxUnreadBg = Ui.Brush("#155E75"), DefaultButtonBg = Ui.Brush("#293649"), DesktopContextBg = Ui.Brush("#141C29"), PendingCardBg = Ui.Brush("#3B2A14"), UnreadCardBg = Ui.Brush("#1B2A3D");
    private static readonly Brush SkillSurfaceBrush = Ui.Brush("#141F2F"), SkillFieldBrush = Ui.Brush("#1D2D43"), SkillSelectedBrush = Ui.Brush("#203B5B"), SkillTextBrush = Ui.Brush("#E9EFF8"), SkillMutedBrush = Ui.Brush("#A5B6CB"), SkillLinkBrush = Ui.Brush("#92C6FF"), SkillLineBrush = Ui.Brush("#2B3B50"), SkillOutlineBrush = Ui.Brush("#41526B"), SkillFocusBrush = Ui.Brush("#7FB6ED"), SkillErrorBrush = Ui.Brush("#FF908E");
    private readonly TextBlock desktopStatus = Ui.Label("只看", 12, Ui.Muted);
    private readonly TextBlock desktopAgentStatus = Ui.Label(Strings.DesktopStatusIdle, 12, Ui.Accent);
    private readonly TextBlock desktopAgentTitle = Ui.Label(Strings.ActiveSessionNone, 12, Ui.Foreground);
    private readonly CheckBox clipboard = new() { Content = "共享文本剪贴板", Foreground = Ui.Muted, Margin = new Thickness(8, 8, 0, 4) }, mute = new() { Content = "静音", Foreground = Ui.Muted, Margin = new Thickness(8, 8, 0, 4) };
    private Window? fullscreen;
    private Button send = null!, connect = null!, operate = null!, pair = null!, inboxButton = null!, handoffButton = null!, sessionHandoffButton = null!, skillsButton = null!, skillRefreshButton = null!;
    private long lastNotificationRevision = -1;
    private IReadOnlyList<InboxNotice> cachedNotices = Array.Empty<InboxNotice>();
    private readonly List<string> handoffTempFiles = [];
    private Action? refreshInboxUi;
    private bool handoffBusy;
    private string HostId => state.Text("selected_host");
    private string AgentId => state.Text("selected_agent");
    private string SessionId => state.Text("selected_session");
    private string? HostLabelById(string hostId) =>
        state.Array("hosts").FirstOrDefault(h => h.Text("id") == hostId).Text("host") is { Length: > 0 } label ? label : null;
    private Host? ResourceHost => (hosts.SelectedItem as ListBoxItem)?.Tag as Host;
    private NativeClient Core => client ?? throw new InvalidOperationException("客户端尚未就绪。");
    private readonly string dataDirectory;
    private readonly bool restoreConnections;
    internal bool IsCoreInitialized => state.Flag("initialized");
    private sealed record Selection(string Id, string Label);
    private sealed record SessionTarget(string Host, string Id);
    private sealed record WorktreeOption(string Path, string Label, WorktreeItem Item);

    public MainWindow(string? dataDirectory = null, bool restoreConnections = true)
    {
        this.dataDirectory = dataDirectory ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Kite", "Windows");
        this.restoreConnections = restoreConnections;
        Background = Ui.Background; Foreground = Ui.Foreground; FontFamily = new FontFamily("Segoe UI"); FontSize = 14;
        Title = "Kite · Windows"; Width = 1280; Height = 850; MinWidth = 900; MinHeight = 620;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Content = Build();
        timer = new DispatcherTimer(TimeSpan.FromMilliseconds(150), DispatcherPriority.Background, async (_, _) => await Refresh(), Dispatcher);
        clipboardTimer = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Background, async (_, _) => await SynchronizeClipboard(), Dispatcher);
        Loaded += async (_, _) => await Initialize();
        Deactivated += (_, _) => { LoseInput(); CloseSkillMenu(); };
        LocationChanged += (_, _) => { if (skillPopup.IsOpen) DismissSkillMenu(); };
        SizeChanged += (_, _) => { if (skillPopup.IsOpen) skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth); };
        PreviewMouseDown += (_, e) =>
        {
            if (!skillPopup.IsOpen) return;
            if (e.OriginalSource is DependencyObject source &&
                (IsDescendantOf(source, draftContainer) || IsDescendantOf(source, skillPopupBorder) || IsDescendantOf(source, skillsButton)))
            {
                return;
            }
            DismissSkillMenu();
        };
        Activated += async (_, _) =>
        {
            if (client is not null)
            {
                await Safe(new { op = "network_changed", available = NetworkInterface.GetIsNetworkAvailable() });
                await MarkFocusedSessionReadIfNeededAsync();
            }
        };
        PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == Key.D && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
            {
                e.Handled = true;
                await ToggleDesktopShortcutAsync();
            }
            else if (e.Key == Key.H && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
            {
                if (state.Text("connection") == "Connected" && HostId.Length > 0 && SessionId.Length > 0)
                {
                    e.Handled = true;
                    await OpenSessionHandoff(HostId, SessionId);
                }
            }
        };
        Closing += OnClosing;
        NetworkChange.NetworkAvailabilityChanged += NetworkChanged;
    }
    private Grid Build()
    {
        var root = new Grid(); root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(255) }); root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var sidebar = new DockPanel { Background = Ui.Panel, Margin = new Thickness(0, 0, 1, 0) };
        var brand = new StackPanel { Margin = new Thickness(18, 18, 12, 8) };
        brand.Children.Add(Ui.Label("会话", 22));
        inboxButton = Ui.Button(Strings.InboxButton, OpenInbox);
        inboxButton.ToolTip = Strings.InboxTooltip;
        brand.Children.Add(Ui.Row(Ui.Button("＋ 新建", CreateSession), Ui.Button("管理", SessionMenu)));
        brand.Children.Add(Ui.Row(inboxButton));
        brand.Children.Add(Ui.Label("搜索会话", 11, Ui.Muted)); brand.Children.Add(sessionSearch);
        brand.Children.Add(archived); brand.Children.Add(groupByProject); brand.Children.Add(sort);
        sessionSearch.TextChanged += (_, _) => RenderSessions(searchChanged: true);
        DockPanel.SetDock(brand, Dock.Top); sidebar.Children.Add(brand);
        var footer = new Grid();
        footer.Children.Add(BuildHostMenu());
        var controlRoom = Ui.Button(Strings.ControlRoomButton, OpenControlRoom);
        controlRoom.HorizontalAlignment = HorizontalAlignment.Left;
        controlRoom.VerticalAlignment = VerticalAlignment.Top;
        controlRoom.Margin = new Thickness(82, 5, 0, 0);
        controlRoom.ToolTip = Strings.ControlRoomTooltip;
        footer.Children.Add(controlRoom);
        DockPanel.SetDock(footer, Dock.Bottom); sidebar.Children.Add(footer);
        sessions.Margin = new Thickness(10, 0, 8, 0); sidebar.Children.Add(sessions); root.Children.Add(sidebar);
        sessions.SelectionChanged += async (_, _) => { if (!rendering && sessions.SelectedItem is ListBoxItem item && item.Tag is SessionTarget target) await Safe(new { op = "open_session", host_id = target.Host, session_id = target.Id }); };
        archived.Checked += (_, _) => RenderSessions(); archived.Unchecked += (_, _) => RenderSessions();
        groupByProject.Checked += (_, _) => RenderSessions(); groupByProject.Unchecked += (_, _) => RenderSessions();
        sort.SelectionChanged += async (_, _) => { if (!rendering && sort.SelectedIndex >= 0) await Safe(new { op = "set_workspace_sort", order = new[] { "Newest", "Oldest", "RecentActivity", "Title" }[sort.SelectedIndex] }); };

        var workspace = new DockPanel { Margin = new Thickness(22, 16, 22, 16) }; Grid.SetColumn(workspace, 1); root.Children.Add(workspace);
        var header = new StackPanel(); header.Children.Add(title); header.Children.Add(status);
        sessionMetaLine.Visibility = Visibility.Collapsed;
        header.Children.Add(sessionMetaLine);
        connect = Ui.Button("连接", async () => { string host = HostId; await Core.Call(new { op = state.Text("connection") is "Connected" or "Connecting" or "Reconnecting" or "AwaitingTrust" ? "disconnect_host" : "connect", host_id = host }); });
        sessionHandoffButton = Ui.Button(Strings.SessionHandoffButton, () => OpenSessionHandoff(HostId, SessionId));
        sessionHandoffButton.ToolTip = Strings.SessionHandoffTooltip;
        header.Children.Add(Ui.Row(connect, Ui.Button("主机详情", HostResources), sessionHandoffButton, Ui.Button(Strings.DesktopToggleButton, OpenDesktop), Ui.Button("断开全部", async () => { LoseInput(); await Core.Call(new { op = "disconnect_all" }); })));
        DockPanel.SetDock(header, Dock.Top); workspace.Children.Add(header);
        var composer = new StackPanel { Margin = new Thickness(0, 12, 0, 0) };
        composer.Children.Add(interactions); composer.Children.Add(uploadPanel);
        skillsButton = Ui.Button("Skills", Skills);
        composer.Children.Add(Ui.Row(models, efforts, Ui.Button("设置", ComposerSettings), Ui.Button("附件", Upload), skillsButton));
        BuildDraftInputBox();
        BuildSkillPopup();
        composer.Children.Add(draftContainer);
        send = Ui.Button("发送  Ctrl+Enter", Send);
        composer.Children.Add(Ui.Row(send, Ui.Button("中断", async () => await Core.Call(new { op = "interrupt_agent", host_id = HostId, agent_id = AgentId })), Ui.Button("暂停 / 继续 Agent", async () => await Core.Call(new { op = "set_agent_paused", host_id = HostId, agent_id = AgentId, paused = state.Text("agent_pause") != "Paused" })), Ui.Button("更早消息", LoadOlderHistory), Ui.Button("重试历史", async () => await Core.Call(new { op = "retry_history" }))));
        composer.Children.Add(history); DockPanel.SetDock(composer, Dock.Bottom); workspace.Children.Add(composer);
        TextCompositionManager.AddPreviewTextInputStartHandler(draft, (_, e) => imeComposing = !string.IsNullOrEmpty(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputUpdateHandler(draft, (_, e) => imeComposing = !string.IsNullOrEmpty(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputHandler(draft, (_, _) => imeComposing = false);
        draft.TextChanged += (_, _) =>
        {
            if (rendering) return;
            drafts[context] = draft.Text;
            if (!imeComposing) UpdateSkillMenuFromEditor();
        };
        draft.SelectionChanged += (_, _) =>
        {
            if (!rendering && !imeComposing) UpdateSkillMenuFromEditor();
        };
        draft.PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == Key.Enter && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
            {
                CloseSkillMenu();
                e.Handled = true;
                await SendGuarded();
                return;
            }
            if (imeComposing) return;
            if (skillPopup.IsOpen)
            {
                if (e.Key == Key.Escape)
                {
                    DismissSkillMenu();
                    e.Handled = true;
                    return;
                }
                if (Keyboard.Modifiers == ModifierKeys.None)
                {
                    if (e.Key == Key.Down)
                    {
                        MoveSkillHighlight(1);
                        e.Handled = true;
                        return;
                    }
                    if (e.Key == Key.Up)
                    {
                        MoveSkillHighlight(-1);
                        e.Handled = true;
                        return;
                    }
                    if ((e.Key == Key.Enter || e.Key == Key.Tab) && !e.IsRepeat)
                    {
                        int idx = HighlightedSkillIndex();
                        if (idx >= 0 && idx < visibleSkillMatches.Count)
                        {
                            e.Handled = true;
                            if (CanMutateSkills())
                            {
                                await PickSkillAsync(visibleSkillMatches[idx]);
                            }
                            return;
                        }
                    }
                }
                return;
            }
            if (e.Key == Key.Back && Keyboard.Modifiers == ModifierKeys.None && !e.IsRepeat &&
                draft.SelectionLength == 0 && draft.CaretIndex == 0 && CanMutateSkills())
            {
                var selected = SelectedSkills();
                if (selected.Count > 0)
                {
                    e.Handled = true;
                    await SelectSkillAsync(selected[^1].Path, selected: false);
                }
            }
        };
        models.SelectionChanged += async (_, _) => { if (rendering) return; UpdateEfforts(); await SetModel(); };
        efforts.SelectionChanged += async (_, _) => { if (!rendering) await SetModel(); };
        var body = new Grid(); body.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) }); body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        chat.ItemsSource = messages;
        chat.PreviewMouseWheel += async (_, e) =>
        {
            if (e.Delta > 0 && FindScroll(chat) is { VerticalOffset: <= 2 }) await LoadOlderHistory();
        };
        chat.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler(async (_, e) =>
        {
            if (e.OriginalSource == FindScroll(chat) && e.VerticalChange < 0 && e.VerticalOffset <= 2 &&
                e.ExtentHeightChange == 0 && e.ViewportHeightChange == 0) await LoadOlderHistory();
        }));
        VirtualizingPanel.SetIsVirtualizing(chat, true); VirtualizingPanel.SetVirtualizationMode(chat, VirtualizationMode.Recycling); ScrollViewer.SetCanContentScroll(chat, true);
        var factory = new FrameworkElementFactory(typeof(ChatItemControl));
        chat.ItemTemplate = new DataTemplate { VisualTree = factory };
        chat.ItemContainerStyle = new Style(typeof(ListBoxItem)) { Setters = { new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch), new Setter(Control.PaddingProperty, new Thickness(0)), new Setter(UIElement.FocusableProperty, false) } };
        body.Children.Add(chat);
        var splitter = new GridSplitter { Height = 6, HorizontalAlignment = HorizontalAlignment.Stretch, Background = Ui.Panel, ResizeDirection = GridResizeDirection.Rows }; Grid.SetRow(splitter, 1); body.Children.Add(splitter);
        BuildDesktop(); desktopPanel.Child = desktopRoot; desktopPanel.Height = 270; Grid.SetRow(desktopPanel, 2); body.Children.Add(desktopPanel);
        workspace.Children.Add(body); return root;
    }
    private Expander BuildHostMenu()
    {
        var panel = new StackPanel();
        hosts.MaxHeight = 160;
        panel.Children.Add(hosts);
        panel.Children.Add(Ui.Row(Ui.Button("连接 / 打开", async () =>
        {
            if (ResourceHost is not { } host) return;
            if (host.id != HostId) LoseInput();
            await Core.Call(new { op = "connect", host_id = host.id });
        }), Ui.Button("断开", async () =>
        {
            if (ResourceHost is not { } host) return;
            if (host.id == HostId) LoseInput();
            await Core.Call(new { op = "disconnect_host", host_id = host.id });
        })));
        panel.Children.Add(Ui.Row(Ui.Button("设置", EditHost), Ui.Button("移除", RemoveHost)));
        panel.Children.Add(Ui.Row(Ui.Button("＋ 主机", () =>
        {
            new HostEditor(this, Core, null).ShowDialog();
            return Task.CompletedTask;
        }), Ui.Button("设备公钥", ShowKey)));
        return new Expander { Header = "主机", Foreground = Ui.Muted, Margin = new Thickness(10, 8, 10, 12), Content = panel };
    }
    private void BuildDesktop()
    {
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        operate = Ui.Button("进入操作", async () => { string host = HostId; await Core.Call(new { op = "set_takeover", host_id = host, enabled = !state.Field("desktop").Flag("takeover") }); });
        pair = Ui.Button("确认配对", async () => await Core.Call(new { op = "approve_pairing", host_id = HostId, pin = state.Field("desktop").Text("pin") }));
        var toolbar = Ui.Row(desktopStatus, pair, operate, Ui.Button("全屏", () => { ToggleFullscreen(); return Task.CompletedTask; }), Ui.Button("关闭桌面", CloseDesktop), mute, clipboard);
        toolbar.Background = Ui.Panel; desktopRoot.Children.Add(toolbar);
        handoffButton = Ui.Button(Strings.DesktopHandoffButton, HandoffDesktopToAgentAsync);
        desktopAgentStatus.Margin = new Thickness(8, 6, 8, 6);
        desktopAgentTitle.Margin = new Thickness(0, 6, 12, 6);
        desktopAgentTitle.TextTrimming = TextTrimming.CharacterEllipsis;
        desktopAgentTitle.MaxWidth = 360;
        var contextBar = Ui.Row(desktopAgentStatus, desktopAgentTitle, handoffButton);
        contextBar.Background = DesktopContextBg;
        Grid.SetRow(contextBar, 1); desktopRoot.Children.Add(contextBar);
        var surface = new Grid { ClipToBounds = true }; surface.Children.Add(screen); surface.Children.Add(inputSurface); Grid.SetRow(surface, 2); desktopRoot.Children.Add(surface);
        mute.Checked += (_, _) => media?.Mute(true); mute.Unchecked += (_, _) => media?.Mute(false);
        inputSurface.LostKeyboardFocus += (_, _) => LoseInput();
    }
    private async Task Initialize()
    {
        try
        {
            client = new NativeClient(dataDirectory);
            await client.Call(new { op = "initialize", data_directory = client.DirectoryPath, device_name = Environment.MachineName });
            await Refresh(true);
            await client.Call(new { op = "network_changed", available = NetworkInterface.GetIsNetworkAvailable() });
            if (restoreConnections) await client.Call(new { op = "restore_connection" });
        }
        catch (Exception error) { status.Text = "初始化失败：" + error.Message; }
    }
    private async Task Safe(object command)
    {
        try { await Core.Call(command); } catch (Exception error) { if (!closing) status.Text = error.Message; }
    }
    private async Task Refresh(bool force = false)
    {
        if (client is null || refreshing || closing || (!force && !client.TakeDirty())) return;
        refreshing = true;
        try
        {
            var next = await client.Call(new { op = "snapshot", after_revision = force ? (long?)null : state.ValueKind == JsonValueKind.Object ? state.Number("revision") : null });
            if (next.ValueKind != JsonValueKind.Object) return;
            state = next;
            RenderState();
            if (state.Flag("initialized"))
            {
                long noticeRev = state.Number("notification_revision");
                if (noticeRev != lastNotificationRevision)
                {
                    lastNotificationRevision = noticeRev;
                    cachedNotices = await client.GetNotificationsAsync();
                    refreshInboxUi?.Invoke();
                    await MarkFocusedSessionReadIfNeededAsync();
                }
            }
            if (state.Text("conversation_context") != conversation.Context || state.Number("conversation_revision") != conversation.Revision)
            {
                var delta = await client.Call(new { op = "conversation", context = conversation.Context, revision = conversation.Revision });
                // Reject a response if a target selection changed while it was in flight.
                if (delta.Text("context") != state.Text("conversation_context")) { client.MarkDirty(); return; }
                conversation.Apply(delta); RenderMessages();
            }
        }
        catch (Exception error) { status.Text = error.Message; client.MarkDirty(); }
        finally { refreshing = false; }
    }
    private void RenderState()
    {
        rendering = true;
        try
        {
            string nextContext = state.Text("conversation_context");
            if (context != nextContext)
            {
                ResetSkillMenu();
                imeComposing = false;
                drafts[context] = draft.Text;
                context = nextContext;
                draft.Text = drafts.GetValueOrDefault(context, "");
                SyncLastDraftSnapshot();
                messages.Clear();
            }
            var host = state.Array("hosts").FirstOrDefault(h => h.Text("id") == HostId);
            title.Text = HostId.Length > 0 ? $"{host.Text("username")}@{host.Text("host")}" : "欢迎使用 Kite";
            string connection = state.Text("connection");
            string phase = connection switch { "Connected" => "已连接", "Connecting" => "连接中", "Reconnecting" => "自动重连中", "AwaitingTrust" => "等待确认主机指纹", "Failed" => "连接失败", _ => "未连接" };
            var failure = state.Field("failure");
            status.Text = phase + (failure.ValueKind == JsonValueKind.Object ? " · " + FormatFailure(failure) : " · " + state.Text("response_phase"));
            connect.Content = connection is "Connected" or "Connecting" or "Reconnecting" or "AwaitingTrust" ? "断开" : "连接"; connect.IsEnabled = HostId.Length > 0;
            send.IsEnabled = connection == "Connected" && AgentId.Length > 0;
            RenderHosts(); RenderSessions(); RenderComposer(); RenderInteractions();
            var inboxSummary = InboxSnapshotSummary.FromSnapshot(state);
            inboxButton.Content = Strings.InboxButtonLabel(inboxSummary.PendingActionCount, inboxSummary.UnreadCount);
            inboxButton.Background = inboxSummary.PendingActionCount > 0
                ? InboxPendingBg
                : inboxSummary.UnreadCount > 0 ? InboxUnreadBg : DefaultButtonBg;
            var activeSession = state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
            string activeTitle = activeSession.ValueKind == JsonValueKind.Object ? activeSession.Text("title") : "";
            string activeSessionStatus = activeSession.ValueKind == JsonValueKind.Object ? activeSession.Text("status") : "";
            bool hasApproval = state.Field("approval").ValueKind == JsonValueKind.Object;
            bool hasQuestion = state.Field("question").ValueKind == JsonValueKind.Object;
            desktopAgentStatus.Text = Strings.DesktopAgentStatusLabel(activeSessionStatus, hasApproval, hasQuestion, state.Text("response_phase"));
            desktopAgentStatus.Foreground = hasApproval || hasQuestion || activeSessionStatus is "blocked" or "question"
                ? AmberBrush
                : activeSessionStatus == "working" ? Ui.Accent : Ui.Muted;
            desktopAgentTitle.Text = SessionId.Length > 0 ? (activeTitle.Length > 0 ? activeTitle : Strings.UntitledSession) : Strings.ActiveSessionNone;
            handoffButton.IsEnabled = !handoffBusy && connection == "Connected" && HostId.Length > 0 && SessionId.Length > 0;
            bool hasConnectedTarget = state.Array("host_connections").Any(c => c.Text("connection") == "Connected");
            sessionHandoffButton.IsEnabled = connection == "Connected" && hasConnectedTarget && HostId.Length > 0 && SessionId.Length > 0;
            var metaParts = new List<string>();
            if (activeSession.ValueKind == JsonValueKind.Object)
            {
                if (Strings.DelegationPolicyLabel(activeSession.Text("delegation_policy"), activeSession.Flag("inherited_from_parent")) is { } activePolicy)
                    metaParts.Add($"[{activePolicy}]");
                if (SessionHandoffOrigin.From(activeSession.Field("handoff_origin")) is { } activeOrigin)
                    metaParts.Add(activeOrigin.FormatBadgeText(HostLabelById));
                if (WorkflowStageSummary.From(activeSession.Field("workflow_summary")) is { } activeWorkflow)
                {
                    string stages = activeWorkflow.FormatCompactSummary();
                    if (stages.Length > 0) metaParts.Add(stages);
                }
            }
            sessionMetaLine.Text = string.Join(" · ", metaParts);
            sessionMetaLine.Visibility = metaParts.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            var desktop = state.Field("desktop");
            string desktopState = desktop.Text("status");
            bool active = desktopState == "Streaming";
            if (!active) input?.Release();
            if (media is not null && desktopState is "Starting" or "Streaming" && desktopPanel.Visibility != Visibility.Visible)
                desktopPanel.Visibility = Visibility.Visible;
            if (input is not null) { input.Width = (int)desktop.Number("source_width"); input.Height = (int)desktop.Number("source_height"); input.SetEnabled(active && desktop.Flag("takeover")); }
            desktopStatus.Text = connection == "Reconnecting" && desktopPanel.Visibility == Visibility.Visible && !active
                ? Strings.DesktopReconnectingWatchOnly
                : desktopState switch { "Pairing" => "配对 PIN：" + desktop.Text("pin"), "Starting" => "连接桌面中…", "Streaming" => $"{desktop.Number("width")}×{desktop.Number("height")} · " + (desktop.Flag("takeover") ? "操作" : "只看"), "Failed" => "桌面连接失败", _ => "桌面未连接" };
            pair.Visibility = desktopState == "Pairing" ? Visibility.Visible : Visibility.Collapsed;
            operate.Content = desktop.Flag("takeover") ? "返回只看" : "进入操作"; operate.IsEnabled = active;
            var h = state.Field("history"); history.Text = h.Flag("loading") ? "正在同步聊天历史…" : h.Flag("waiting") ? "等待首条对话…" : h.Flag("failed") ? "历史同步失败：" + h.Text("details") : state.Field("composer").Text("details");
            refreshInboxUi?.Invoke();
        }
        finally { rendering = false; }
    }
    private static string FormatFailure(JsonElement failure) => (failure.Text("kind") is { Length: > 0 } kind ? kind : failure.Text("code")) switch
    {
        "Authentication" or "AuthRejected" => "无法登录"
            + (failure.Text("username") is { Length: > 0 } user ? $" {user}" : "")
            + "。使用 Tailscale SSH 时，请确认两台设备在同一网络且主机已启用 Tailscale SSH。使用设备密钥时，请检查目标 SSH 服务为登录账号配置的授权文件。",
        "HostKeyChanged" => $"主机 SSH 指纹已变化（之前 {failure.Text("trusted_fingerprint")}，现在 {failure.Text("presented_fingerprint")}）。确认主机安全后请重置信任记录并重试。",
        _ => failure.Text("details"),
    };
    private void RenderHosts()
    {
        string signature = state.Field("hosts").GetRawText() + string.Join(";", state.Array("host_connections").Select(h => h.Text("host_id") + h.Text("connection") + h.Text("terminal_backend")));
        if (signature == hostSignature) return;
        hostSignature = signature;
        string selected = ResourceHost?.id ?? HostId;
        hosts.Items.Clear();
        foreach (var h in state.Array("hosts"))
        {
            var host = Host.From(h);
            var connInfo = state.Array("host_connections").FirstOrDefault(c => c.Text("host_id") == host.id);
            string connection = connInfo.Text("connection");
            string backend = connection == "Connected" ? " · " + Strings.TerminalBackendLabel(connInfo.Text("terminal_backend")) : "";
            var item = new ListBoxItem { Content = new TextBlock { Text = (connection == "Connected" ? "● " : "○ ") + host.Title + backend, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(2, 8, 2, 8) }, Tag = host, ToolTip = host.Title + backend };
            hosts.Items.Add(item);
            if (host.id == selected) hosts.SelectedItem = item;
        }
        if (hosts.SelectedIndex < 0 && hosts.Items.Count > 0) hosts.SelectedIndex = 0;
    }
    private void RenderSessions(bool searchChanged = false)
    {
        var order = state.Field("workspace_session_order");
        if (order.ValueKind != JsonValueKind.Array) return;
        string query = sessionSearch.Text.Trim();
        string selectedId = state.Text("selected_session");
        string ordering = state.Text("workspace_session_sort");
        bool grouped = groupByProject.IsChecked == true;
        var workspaces = state.Array("host_connections").ToArray();
        string signature = order.GetRawText() + state.Field("hosts").GetRawText() + HostId + selectedId + ordering + archived.IsChecked + grouped + query
            + string.Concat(workspaces.Select(h => h.Text("connection") + h.Field("sessions").GetRawText()));
        if (signature == sessionSignature) return;
        var hostNames = state.Array("hosts").ToDictionary(host => host.Text("id"), host => host.Text("host"));
        var connections = workspaces.ToDictionary(workspace => workspace.Text("host_id"), workspace => workspace.Text("connection"));
        var rows = workspaces.SelectMany(workspace => workspace.Array("sessions")
            .Select(session => (Key: new SessionTarget(workspace.Text("host_id"), session.Text("id")), Session: session)))
            .ToDictionary(row => row.Key, row => row.Session);
        var previousGroups = sessions.Items.OfType<ListBoxItem>()
            .Where(item => item.Tag is SessionTarget && item.Content is StackPanel)
            .ToDictionary(item => (SessionTarget)item.Tag, item => ((StackPanel)item.Content).Children.OfType<Expander>().FirstOrDefault()?.IsExpanded);
        bool before = rendering;
        rendering = true;
        try
        {
            sessions.Items.Clear();
            var filtered = new List<(SessionTarget Target, JsonElement Session, string HostName, bool Connected, bool Selected, bool Expanded)>();
            foreach (var key in order.Array())
            {
                var target = new SessionTarget(key.Text("host_id"), key.Text("session_id"));
                if (!rows.TryGetValue(target, out var session) || !hostNames.TryGetValue(target.Host, out var hostName)) continue;
                bool selected = target.Host == HostId && target.Id == selectedId;
                if (session.Flag("archived") && archived.IsChecked != true) continue;
                if (session.Flag("delegated_child") && query.Length == 0 && !selected) continue;
                if (!MatchesSession(session, hostName, query)) continue;
                bool expanded = !searchChanged && previousGroups.GetValueOrDefault(target) is { } previous
                    ? previous : query.Length > 0;
                filtered.Add((target, session, hostName, connections[target.Host] == "Connected", selected, expanded));
            }
            if (grouped && filtered.Count > 0)
            {
                var projectGroups = ProjectGrouping.Group(
                    filtered,
                    Strings.ProjectGroupOther,
                    row => GitWorkspaceSummary.From(row.Session.Field("git_workspace")));
                foreach (var group in projectGroups)
                {
                    var headerText = new TextBlock
                    {
                        Text = $"{group.Title} ({group.Items.Count})",
                        FontSize = 11,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = group.IsGitRepo ? Ui.Accent : Ui.Muted,
                        Margin = new Thickness(4, 8, 4, 2),
                    };
                    sessions.Items.Add(new ListBoxItem { Content = headerText, IsEnabled = false, Focusable = false });
                    foreach (var row in group.Items)
                    {
                        var item = BuildSessionRow(row.Target, row.Session, row.HostName, row.Connected, row.Expanded);
                        sessions.Items.Add(item);
                        if (row.Selected) sessions.SelectedItem = item;
                    }
                }
            }
            else
            {
                foreach (var row in filtered)
                {
                    var item = BuildSessionRow(row.Target, row.Session, row.HostName, row.Connected, row.Expanded);
                    sessions.Items.Add(item);
                    if (row.Selected) sessions.SelectedItem = item;
                }
            }
            if (sessions.Items.IsEmpty)
                sessions.Items.Add(new ListBoxItem { Content = Ui.Label(query.Length == 0 ? "尚无会话" : "没有匹配的会话", 12, Ui.Muted), IsEnabled = false });
            sort.SelectedIndex = ordering switch { "Oldest" => 1, "RecentActivity" => 2, "Title" => 3, _ => 0 };
            sessionSignature = signature;
        }
        finally { rendering = before; }
    }
    private static bool MatchesSession(JsonElement session, string host, string query)
    {
        if (query.Length == 0) return true;
        bool Matches(string value) => value.Contains(query, StringComparison.CurrentCultureIgnoreCase);
        var gitWorkspace = GitWorkspaceSummary.From(session.Field("git_workspace"));
        var handoffOrigin = SessionHandoffOrigin.From(session.Field("handoff_origin"));
        return new[] { host, session.Text("title"), session.Text("preview"), session.Text("provider"), gitWorkspace?.RepoName ?? "", gitWorkspace?.Branch ?? "", handoffOrigin?.FromTitle ?? "", handoffOrigin?.FromMachine ?? "" }.Any(Matches)
            || session.Array("subagents").Any(task =>
                new[] { task.Text("name"), task.Text("task"), task.Text("machine"), task.Text("provider"), task.Text("role"), task.Text("label") }.Any(Matches));
    }
    private ListBoxItem BuildSessionRow(SessionTarget target, JsonElement session, string hostName, bool connected, bool expanded)
    {
        string provider = ProviderLabel(session.Text("provider")), host = target.Host, id = target.Id;
        bool isArchived = session.Flag("archived");
        var body = new StackPanel { Margin = new Thickness(2, 7, 2, 7) };
        string name = session.Text("title") is { Length: > 0 } title ? title : provider;
        string? sessionPolicy = Strings.DelegationPolicyLabel(session.Text("delegation_policy"), session.Flag("inherited_from_parent"));
        string policySuffix = string.IsNullOrEmpty(sessionPolicy) ? "" : $" [{sessionPolicy}]";
        body.Children.Add(new TextBlock { Text = (isArchived ? "归档 · " : "") + name + policySuffix, TextTrimming = TextTrimming.CharacterEllipsis });
        string status = connected ? AssociatedStatus(session.Text("status")) : "离线";
        body.Children.Add(new TextBlock { Text = $"{provider} · {hostName} · {status}", FontSize = 11, Foreground = Ui.Muted, TextTrimming = TextTrimming.CharacterEllipsis });
        if (GitWorkspaceSummary.From(session.Field("git_workspace")) is { } gitWorkspace)
        {
            body.Children.Add(new TextBlock
            {
                Text = gitWorkspace.BadgeText,
                FontSize = 11,
                Foreground = gitWorkspace.WriteLocked ? AmberBrush : gitWorkspace.Linked ? Ui.Accent : Ui.Muted,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }
        if (SessionHandoffOrigin.From(session.Field("handoff_origin")) is { } handoffOrigin)
        {
            body.Children.Add(new TextBlock
            {
                Text = handoffOrigin.FormatBadgeText(HostLabelById),
                FontSize = 11,
                Foreground = Ui.Accent,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }
        var related = session.Array("subagents").ToArray();
        if (related.Length > 0)
        {
            string stageText = WorkflowStageSummary.From(session.Field("workflow_summary"))?.FormatCompactSummary() ?? "";
            string expanderHeader = stageText.Length > 0 ? $"关联任务 · {related.Length} · {stageText}" : $"关联任务 · {related.Length}";
            var group = new Expander { Header = expanderHeader, Foreground = Ui.Muted, IsExpanded = expanded };
            var children = new StackPanel { Margin = new Thickness(10, 0, 0, 0) };
            foreach (var child in related)
            {
                string caption = SubagentDisplayInfo.FormatCaption(child, ProviderLabel, AssociatedStatus);
                children.Children.Add(Ui.Button(caption, () => InspectAssociatedTask(host, id, child)));
            }
            group.Content = children; body.Children.Add(group);
        }
        var item = new ListBoxItem { Content = body, Tag = target, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        item.ContextMenu = new ContextMenu();
        var handoffMenu = new MenuItem { Header = Strings.SessionHandoffAction, IsEnabled = connected }; handoffMenu.Click += async (_, _) => await OpenSessionHandoff(host, id); item.ContextMenu.Items.Add(handoffMenu);
        var archive = new MenuItem { Header = isArchived ? "取消归档" : "归档" }; archive.Click += async (_, _) => await Safe(new { op = "archive_session", host_id = host, session_id = id, archived = !isArchived }); item.ContextMenu.Items.Add(archive);
        var resume = new MenuItem { Header = "继续此会话" }; resume.Click += async (_, _) => await Safe(new { op = "resume_session", host_id = host, session_id = id }); item.ContextMenu.Items.Add(resume);
        var delete = new MenuItem { Header = "删除会话…" }; delete.Click += async (_, _) => { if (MessageBox.Show(this, "删除会话将终止此会话正在执行的任务。继续？", "删除会话", MessageBoxButton.YesNo) == MessageBoxResult.Yes) await Safe(new { op = "delete_session", host_id = host, session_id = id }); }; item.ContextMenu.Items.Add(delete);
        return item;
    }
    private static string AssociatedStatus(string status) => status switch
    {
        "working" => "运行中", "starting" => "启动中", "blocked" => "待审批", "question" => "待回答",
        "done" => "已完成", "failed" => "失败", "offline" => "离线",
        "released" => "已释放", "stopped" => "已停止", "idle" => "空闲", "saved" => "已保存", _ => "状态未知",
    };
    private async Task InspectAssociatedTask(string host, string parent, JsonElement task)
    {
        var detail = new Window { Owner = this, Title = task.Text("name"), Width = 640, Height = 480,
            Background = Ui.Background, Foreground = Ui.Foreground, WindowStartupLocation = WindowStartupLocation.CenterOwner };
        var body = new DockPanel { Margin = new Thickness(12) };
        var header = new StackPanel();
        var subtitleParts = new List<string>();
        if (task.Text("machine") is { Length: > 0 } machine) subtitleParts.Add(machine);
        if (task.Text("provider") is { Length: > 0 } childProvider) subtitleParts.Add(ProviderLabel(childProvider));
        string roleTag = SubagentDisplayInfo.FormatRoleAndLabel(task);
        if (roleTag.Length > 0) subtitleParts.Add(roleTag);
        subtitleParts.Add(AssociatedStatus(task.Text("status")));
        header.Children.Add(Ui.Label(string.Join(" · ", subtitleParts), 12, Ui.Muted));
        if (SubagentDisplayInfo.PermissionBadge(task) is { Length: > 0 } policyBadge)
        {
            bool isAuto = string.Equals(task.Text("delegation_policy"), "auto", StringComparison.OrdinalIgnoreCase);
            header.Children.Add(Ui.Label($"[{policyBadge}]", 12, isAuto ? AmberBrush : Ui.Accent));
        }
        string target = task.Text("host_id"), session = task.Text("session_id");
        if (target.Length > 0 && session.Length > 0)
        {
            bool childConnected = task.Field("connected").ValueKind == JsonValueKind.True
                || (task.Field("connected").ValueKind != JsonValueKind.False
                    && state.Array("host_connections").Any(c => c.Text("host_id") == target && c.Text("connection") == "Connected"));
            var open = Ui.Button(Strings.OpenChildSessionButton, async () =>
            {
                await Safe(new { op = "open_session", host_id = target, session_id = session });
                detail.Close();
            });
            open.IsEnabled = childConnected; header.Children.Add(open);
        }
        DockPanel.SetDock(header, Dock.Top); body.Children.Add(header);
        var preview = new ListBox { ItemTemplate = chat.ItemTemplate, ItemContainerStyle = chat.ItemContainerStyle };
        body.Children.Add(preview); detail.Content = body;
        detail.Loaded += async (_, _) =>
        {
            try
            {
                var page = await Core.Call(new { op = "inspect_subagent", host_id = host, parent_id = parent, child_id = task.Text("id") });
                preview.ItemsSource = page.Array("items").Select(item => new ChatRow(item, null, "")).ToArray();
                if (page.Flag("has_older")) header.Children.Add(Ui.Label("最近对话", 12, Ui.Muted));
            }
            catch { header.Children.Add(Ui.Label("暂时无法读取关联任务", 12, Ui.Muted)); }
        };
        detail.ShowDialog();
    }
    private void RenderComposer()
    {
        var composer = state.Field("composer"); string signature = composer.Field("models").GetRawText() + composer.Text("model") + composer.Text("effort");
        if (signature != modelSignature) { modelSignature = signature; models.ItemsSource = composer.Array("models").Select(m => new Selection(m.Text("model"), m.Text("name"))).ToList(); models.SelectedValue = composer.Text("model"); UpdateEfforts(); efforts.SelectedItem = composer.Text("effort"); }
        uploadPanel.Children.Clear();
        foreach (var upload in composer.Array("uploads"))
        {
            string id = upload.Field("file").Text("id"), host = HostId, agent = AgentId;
            uploadPanel.Children.Add(Ui.Button((upload.Flag("failed") ? "上传失败 · " : upload.Flag("ready") ? "✓ " : "上传中 · ") + upload.Field("file").Text("name") + "  ×", async () => await Core.Call(new { op = "remove_attachment", host_id = host, agent_id = agent, upload_id = id })));
        }
        bool canChoose = CanChooseSkills();
        skillsButton.IsEnabled = canChoose;
        RenderSelectedSkillChips();
        if (!canChoose && skillPopup.IsOpen)
        {
            CloseSkillMenu();
        }
        else if (skillPopup.IsOpen)
        {
            RenderSkillMenu();
        }
    }
    private void UpdateEfforts()
    {
        bool before = rendering; rendering = true;
        var model = state.Field("composer").Array("models").FirstOrDefault(m => m.Text("model") == models.SelectedValue as string);
        efforts.ItemsSource = model.Array("efforts").Select(e => e.Text()).ToList(); efforts.SelectedItem = model.Text("default_effort"); rendering = before;
    }
    private async Task SetModel() { if (models.SelectedValue is string model && AgentId.Length > 0) await Safe(new { op = "set_chat_model", host_id = HostId, agent_id = AgentId, model, effort = efforts.SelectedItem as string ?? "" }); }
    private bool requestingOlder;
    private async Task LoadOlderHistory()
    {
        var h = state.Field("history");
        if (requestingOlder || !h.Flag("has_older") || h.Flag("loading") ||
            state.Text("conversation_context") != conversation.Context) return;
        requestingOlder = true;
        try { await Core.Call(new { op = "load_older_history", context = conversation.Context }); }
        finally { requestingOlder = false; }
    }
    private void RenderMessages()
    {
        // Preserve unchanged rows and the reader's scroll position. The ListBox virtualizes controls.
        int prefix = 0;
        while (prefix < messages.Count && prefix < conversation.Items.Count && messages[prefix].Context == conversation.Context && messages[prefix].Item.GetRawText() == conversation.Items[prefix].GetRawText()) ++prefix;
        int oldCount = messages.Count;
        var viewport = FindScroll(chat);
        double oldOffset = viewport?.VerticalOffset ?? 0;
        int anchor = Math.Clamp((int)oldOffset, 0, Math.Max(0, oldCount - 1));
        string? anchorId = oldCount > 0 && prefix == 0 && messages[anchor].Context == conversation.Context
            ? messages[anchor].Item.Text("id") : null;
        bool follow = oldCount == 0 || viewport != null && oldOffset >= viewport.ScrollableHeight - 2;
        while (messages.Count > prefix) messages.RemoveAt(messages.Count - 1);
        foreach (var item in conversation.Items.Skip(prefix))
        {
            string origin = conversation.Context;
            messages.Add(new ChatRow(item, file => OpenAttachment(origin, file), origin,
                id => LoadToolText(origin, id)));
        }
        if (viewport != null && !string.IsNullOrEmpty(anchorId))
        {
            int index = messages.ToList().FindIndex(m => m.Item.Text("id") == anchorId);
            if (index > anchor)
            {
                viewport.ScrollToVerticalOffset(oldOffset + index - anchor);
                return;
            }
        }
        if (follow && messages.Count > 0) chat.ScrollIntoView(messages[^1]);
    }
    private static ScrollViewer? FindScroll(DependencyObject parent) { for (int n = 0; n < VisualTreeHelper.GetChildrenCount(parent); n++) { var child = VisualTreeHelper.GetChild(parent, n); if (child is ScrollViewer scroll) return scroll; if (FindScroll(child) is { } found) return found; } return null; }
    private void RenderInteractions()
    {
        var approval = state.Field("approval"); var question = state.Field("question"); var trust = state.Field("pending_host_key"); var failure = state.Field("failure");
        bool hostKeyChanged = failure.ValueKind == JsonValueKind.Object && failure.Text("kind") == "HostKeyChanged";
        string signature = context + HostId + approval.GetRawText() + question.GetRawText() + (trust.ValueKind == JsonValueKind.Undefined ? "" : trust.GetRawText()) + (hostKeyChanged ? failure.GetRawText() : "");
        if (signature == interactionSignature) return; interactionSignature = signature; interactions.Children.Clear();
        string host = HostId, agent = AgentId;
        if (trust.ValueKind == JsonValueKind.Object) { string id = trust.Text("host_id"), fingerprint = trust.Text("fingerprint"); interactions.Children.Add(Ui.Label("确认 SSH 主机指纹 · " + trust.Text("address"), 16)); interactions.Children.Add(new TextBox { Text = fingerprint, IsReadOnly = true }); interactions.Children.Add(Ui.Row(Ui.Button("信任并连接", async () => await Core.Call(new { op = "trust_host", host_id = id, fingerprint })), Ui.Button("取消连接", async () => await Core.Call(new { op = "disconnect_host", host_id = id })))); }
        if (hostKeyChanged && host.Length > 0)
        {
            interactions.Children.Add(Ui.Label("主机 SSH 指纹已变化", 16));
            interactions.Children.Add(Ui.Label(FormatFailure(failure), 13, Ui.Muted));
            interactions.Children.Add(Ui.Button("重置信任记录", async () => await Core.Call(new { op = "forget_host", host_id = host })));
        }
        if (approval.ValueKind == JsonValueKind.Object)
        {
            string request = approval.Text("id"); interactions.Children.Add(Ui.Label(approval.Text("prompt"), 16));
            var details = new TextBox { Text = approval.Text("explanation") + "\n" + approval.Text("command") + "\n" + approval.Text("working_directory") + "\n" + string.Join("\n", approval.Array("details").Select(d => d.Text("name") + ": " + d.Text("value"))), IsReadOnly = true, MaxHeight = 180, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, TextWrapping = TextWrapping.Wrap }; interactions.Children.Add(details);
            var choices = new WrapPanel(); int n = 0; foreach (var choice in approval.Array("choices")) { int selected = n++; choices.Children.Add(Ui.Button(choice.Text("label"), async () => await Core.Call(new { op = "respond_approval", host_id = host, agent_id = agent, request_id = request, choice = selected }))); }
            interactions.Children.Add(choices);
        }
        if (question.ValueKind == JsonValueKind.Object)
        {
            string request = question.Text("id"); var answers = new List<(string Id, Func<string> Value)>();
            foreach (var field in question.Array("fields"))
            {
                interactions.Children.Add(Ui.Label(field.Text("text")));
                if (field.Flag("secret")) { var secret = new PasswordBox(); interactions.Children.Add(secret); answers.Add((field.Text("id"), () => secret.Password)); }
                else if (field.Array("options").Any() && field.Flag("multi_select")) { var boxes = new List<(string Label, CheckBox Box)>(); foreach (var o in field.Array("options")) { var label = o.Text("label"); var desc = o.Text("description"); var box = new CheckBox { Content = string.IsNullOrWhiteSpace(desc) ? label : label + "  " + desc, Margin = new Thickness(0, 0, 0, 4) }; interactions.Children.Add(box); boxes.Add((label, box)); } TextBox? other = null; if (field.Flag("allow_other")) { other = new TextBox { Margin = new Thickness(0, 4, 0, 8) }; interactions.Children.Add(other); } answers.Add((field.Text("id"), () => string.Join("\n", boxes.Where(b => b.Box.IsChecked == true).Select(b => b.Label).Concat(other != null && !string.IsNullOrWhiteSpace(other.Text) ? new[] { other.Text.Trim() } : Array.Empty<string>())))); }
                else if (field.Array("options").Any()) { var choice = new ComboBox { ItemsSource = field.Array("options").Select(o => new Selection(o.Text("label"), o.Text("label") + "  " + o.Text("description"))).ToList(), DisplayMemberPath = "Label", SelectedValuePath = "Id", IsEditable = field.Flag("allow_other"), Margin = new Thickness(0, 0, 0, 8) }; interactions.Children.Add(choice); answers.Add((field.Text("id"), () => choice.SelectedValue as string ?? choice.Text)); }
                else { var text = new TextBox(); interactions.Children.Add(text); answers.Add((field.Text("id"), () => text.Text)); }
            }
            interactions.Children.Add(Ui.Button("提交回答", async () => { var values = answers.Select(a => new { question_id = a.Id, value = a.Value() }).ToArray(); if (values.Any(v => string.IsNullOrWhiteSpace(v.value))) throw new InvalidOperationException("请完成所有问题。"); await Core.Call(new { op = "answer_question", host_id = host, agent_id = agent, request_id = request, answers = values }); }));
        }
    }
    private async Task SendGuarded() { try { await Send(); } catch (Exception error) { status.Text = error.Message; } }
    private async Task Send()
    {
        CloseSkillMenu();
        string host = HostId, agent = AgentId, origin = context, text = draft.Text;
        if (agent.Length == 0 || (!state.Field("composer").Array("uploads").Any() && string.IsNullOrWhiteSpace(text) && !state.Field("composer").Field("skills").Array("selected").Any())) return;
        if (!sending.Add(origin)) return;
        RenderSelectedSkillChips();
        if (skillPopup.IsOpen) RenderSkillMenu();
        try
        {
            drafts[origin] = text; await Core.Call(new { op = "prompt_agent", host_id = host, agent_id = agent, text });
            if (drafts.GetValueOrDefault(origin) == text) drafts.Remove(origin);
            if (context == origin && draft.Text == text)
            {
                draft.Clear();
                SyncLastDraftSnapshot();
            }
        }
        finally
        {
            sending.Remove(origin);
            RenderSelectedSkillChips();
            if (skillPopup.IsOpen) RenderSkillMenu();
        }
    }
    private Task ShowKey()
    {
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(Ui.Label("设备 SSH 公钥", 22));
        panel.Children.Add(Ui.Label("Tailscale SSH 可免密钥直连。使用设备密钥时，请把此公钥加入目标 SSH 服务为登录账号配置的授权文件（OpenSSH 默认为 ~/.ssh/authorized_keys），首次连接时核对主机指纹。", 13, Ui.Muted));
        var deviceKey = state.Field("device_key");
        string fingerprint = deviceKey.Text("fingerprint");
        string key = deviceKey.Text("public_key_openssh");
        string deviceId = state.Text("device_id");
        if (fingerprint.Length > 0) panel.Children.Add(Ui.Label("SSH 指纹：" + fingerprint, 12, Ui.Muted));
        panel.Children.Add(new TextBox { Text = key, IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MinHeight = 110 });
        if (deviceId.Length > 0) panel.Children.Add(Ui.Label("设备 ID：" + deviceId, 12, Ui.Muted));
        panel.Children.Add(Ui.Button("复制公钥", () => { if (key.Length > 0) Clipboard.SetText(key); return Task.CompletedTask; }));
        new Window { Title = "Kite · 设备身份", Owner = this, Content = panel, Width = 620, SizeToContent = SizeToContent.Height, WindowStartupLocation = WindowStartupLocation.CenterOwner }.ShowDialog();
        return Task.CompletedTask;
    }
    private Task EditHost() { if (ResourceHost is { } host) new HostEditor(this, Core, host).ShowDialog(); return Task.CompletedTask; }
    private async Task RemoveHost() { if (ResourceHost is { } host && MessageBox.Show(this, $"移除 {host.Title} 及本机保存的信任、配对记录？", "移除主机", MessageBoxButton.YesNo) == MessageBoxResult.Yes) await Core.Call(new { op = "remove_host", host_id = host.id }); }
    private Task SessionMenu() { if (sessions.SelectedItem is ListBoxItem item && item.ContextMenu is { } menu) { menu.PlacementTarget = item; menu.IsOpen = true; } return Task.CompletedTask; }
    private static string ProviderLabel(string id) => id.ToLowerInvariant() switch
    {
        "antigravity" => "Antigravity",
        "pi" => "Pi",
        _ => id,
    };
    private async Task CreateSession()
    {
        string recommended = (await Core.Call(new { op = "recommend_session_host" })).Text();
        var connected = state.Array("host_connections").Where(h => h.Text("connection") == "Connected")
            .ToDictionary(h => h.Text("host_id"));
        var availableHosts = state.Array("hosts").Select(Host.From).Where(h => connected.ContainsKey(h.id))
            .Select(h => new Selection(h.id, h.Title)).ToArray();
        if (availableHosts.Length == 0) throw new InvalidOperationException("请先连接执行主机。");
        var panel = new StackPanel { Margin = new Thickness(24) };
        var machine = new ComboBox { ItemsSource = availableHosts, DisplayMemberPath = "Label", SelectedValuePath = "Id" };
        var providers = new ComboBox { DisplayMemberPath = "Label", SelectedValuePath = "Id" };
        panel.Children.Add(Ui.Label("执行主机", 12, Ui.Muted)); panel.Children.Add(machine);
        panel.Children.Add(Ui.Label("Harness", 12, Ui.Muted)); panel.Children.Add(providers);
        var name = Ui.Field(panel, "会话名称");
        var cwd = Ui.Field(panel, "远程工作目录（绝对路径）");

        var worktreePanel = new StackPanel();
        var worktrees = new Expander { Header = Strings.WorktreeSectionTitle, Content = worktreePanel, Foreground = Ui.Foreground };
        panel.Children.Add(worktrees);
        var worktreeStatus = Ui.Label(Strings.WorktreeEmpty, 11, Ui.Muted);
        var worktreeCombo = new ComboBox { DisplayMemberPath = "Label", SelectedValuePath = "Path", Margin = new Thickness(0, 0, 0, 6) };
        WorktreeInventory? currentInventory = null;
        long loadGeneration = 0;
        bool loadingWorktrees = false;
        Button createWorktreeBtn = null!, removeWorktreeBtn = null!;

        void UpdateWorktreeButtons()
        {
            createWorktreeBtn.IsEnabled = currentInventory is { Repos.Count: > 0 };
            removeWorktreeBtn.IsEnabled = worktreeCombo.SelectedItem is WorktreeOption opt && opt.Item.CanAttemptRemoval;
        }

        async Task ReloadWorktreesAsync(string host, string? selectPath = null)
        {
            long gen = ++loadGeneration;
            loadingWorktrees = true;
            currentInventory = null;
            worktreeCombo.ItemsSource = Array.Empty<WorktreeOption>();
            worktreeStatus.Text = Strings.WorktreeLoading;
            UpdateWorktreeButtons();
            try
            {
                var inventory = await Core.ListWorktreesAsync(host);
                if (gen != loadGeneration || machine.SelectedValue as string != host) return;
                currentInventory = inventory;
                var options = inventory.Repos
                    .SelectMany(repo => repo.Worktrees.Select(wt => new WorktreeOption(wt.Path, wt.DisplayLabel(repo.RepoName), wt)))
                    .ToArray();
                worktreeCombo.ItemsSource = options;
                worktreeStatus.Text = options.Length > 0 ? "" : Strings.WorktreeEmpty;
                if (selectPath is not null)
                {
                    worktreeCombo.SelectedValue = selectPath;
                    cwd.Text = selectPath;
                }
            }
            catch
            {
                if (gen != loadGeneration || machine.SelectedValue as string != host) return;
                worktreeStatus.Text = Strings.WorktreeLoadFailed;
            }
            finally
            {
                if (gen == loadGeneration && machine.SelectedValue as string == host)
                {
                    loadingWorktrees = false;
                    UpdateWorktreeButtons();
                }
            }
        }

        var window = new Window { Title = "新建会话", Owner = this, Width = 520, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner };
        createWorktreeBtn = Ui.Button(Strings.WorktreeNewButton, async () =>
        {
            if (machine.SelectedValue is not string host || currentInventory is not { Repos.Count: > 0 } inv) return;
            var wtPanel = new StackPanel { Margin = new Thickness(20) };
            var repoCombo = new ComboBox
            {
                ItemsSource = inv.Repos.Select(r => new Selection(r.RepoRoot, r.RepoName)).ToArray(),
                DisplayMemberPath = "Label",
                SelectedValuePath = "Id",
                SelectedIndex = 0,
                Margin = new Thickness(0, 0, 0, 8),
            };
            wtPanel.Children.Add(Ui.Label(Strings.WorktreeRepoLabel, 12, Ui.Muted));
            wtPanel.Children.Add(repoCombo);
            var branchBox = Ui.Field(wtPanel, Strings.WorktreeBranchLabel);
            var baseRefBox = Ui.Field(wtPanel, Strings.WorktreeBaseRefLabel);
            var createBranchBox = new CheckBox { Content = Strings.WorktreeCreateBranchToggle, IsChecked = true, Foreground = Ui.Foreground, Margin = new Thickness(0, 0, 0, 10) };
            wtPanel.Children.Add(createBranchBox);
            var wtWindow = new Window { Title = Strings.WorktreeDialogTitle, Owner = window, Width = 440, SizeToContent = SizeToContent.Height, Content = wtPanel, WindowStartupLocation = WindowStartupLocation.CenterOwner };
            string? createdPath = null;
            wtPanel.Children.Add(Ui.Button(Strings.WorktreeCreateSubmit, async () =>
            {
                if (repoCombo.SelectedValue is not string repoRoot || string.IsNullOrWhiteSpace(branchBox.Text))
                    throw new InvalidOperationException(Strings.WorktreeBranchRequired);
                string? baseRef = string.IsNullOrWhiteSpace(baseRefBox.Text) ? null : baseRefBox.Text.Trim();
                try
                {
                    var created = await Core.CreateWorktreeAsync(host, repoRoot, branchBox.Text.Trim(), baseRef, null, createBranchBox.IsChecked == true);
                    createdPath = created.Path;
                    wtWindow.Close();
                }
                catch
                {
                    throw new InvalidOperationException(Strings.WorktreeCreateFailed);
                }
            }));
            wtWindow.ShowDialog();
            if (createdPath is not null && machine.SelectedValue as string == host) await ReloadWorktreesAsync(host, createdPath);
        });
        removeWorktreeBtn = Ui.Button(Strings.WorktreeRemoveButton, async () =>
        {
            if (machine.SelectedValue is not string host || worktreeCombo.SelectedItem is not WorktreeOption opt) return;
            if (!opt.Item.CanAttemptRemoval) return;
            bool force = false;
            if (opt.Item.RemovalAction == WorktreeRemovalAction.ConfirmDirty)
            {
                if (MessageBox.Show(window, Strings.WorktreeRemoveDirtyConfirm, Strings.WorktreeRemoveDirtyTitle, MessageBoxButton.YesNo) != MessageBoxResult.Yes)
                    return;
                force = true;
            }
            try
            {
                await Core.RemoveWorktreeAsync(host, opt.Path, force);
                if (machine.SelectedValue as string != host) return;
                if (cwd.Text == opt.Path) cwd.Clear();
                await ReloadWorktreesAsync(host);
            }
            catch
            {
                if (machine.SelectedValue as string == host) worktreeStatus.Text = Strings.WorktreeRemoveFailed;
            }
        });
        UpdateWorktreeButtons();
        worktreeCombo.SelectionChanged += (_, _) =>
        {
            if (worktreeCombo.SelectedItem is WorktreeOption opt) cwd.Text = opt.Path;
            UpdateWorktreeButtons();
        };
        worktreePanel.Children.Add(worktreeCombo);
        worktreePanel.Children.Add(Ui.Row(createWorktreeBtn, removeWorktreeBtn));
        worktreePanel.Children.Add(worktreeStatus);
        worktrees.Expanded += async (_, _) =>
        {
            if (machine.SelectedValue is string host && currentInventory is null && !loadingWorktrees)
                await ReloadWorktreesAsync(host);
        };

        machine.SelectionChanged += (_, _) =>
        {
            cwd.Clear();
            worktrees.IsExpanded = false;
            ++loadGeneration;
            loadingWorktrees = false;
            currentInventory = null;
            worktreeCombo.ItemsSource = Array.Empty<WorktreeOption>();
            worktreeStatus.Text = Strings.WorktreeEmpty;
            UpdateWorktreeButtons();
            if (machine.SelectedValue is string host)
            {
                providers.ItemsSource = connected[host].Array("providers").Select(p => p.Text("id")).Select(id => new Selection(id, ProviderLabel(id))).ToArray();
                providers.SelectedIndex = providers.HasItems ? 0 : -1;
            }
            else
            {
                providers.ItemsSource = Array.Empty<Selection>();
                providers.SelectedIndex = -1;
            }
        };
        machine.SelectedValue = recommended;
        panel.Children.Add(Ui.Button("创建", async () =>
        {
            if (machine.SelectedValue is not string host || providers.SelectedValue is not string provider || !cwd.Text.StartsWith('/'))
                throw new InvalidOperationException("请选择执行主机和 Harness，并填写远程绝对路径。");
            await Core.Call(new { op = "create_session", host_id = host, provider, cwd = cwd.Text, title = name.Text });
            window.Close();
        }));
        window.ShowDialog();
    }
    private Task OpenSessionHandoff(string sourceHostId, string sourceSessionId)
    {
        if (client is null || closing || string.IsNullOrEmpty(sourceHostId) || string.IsNullOrEmpty(sourceSessionId))
            return Task.CompletedTask;
        var connected = state.Array("host_connections")
            .Where(h => h.Text("connection") == "Connected")
            .ToDictionary(h => h.Text("host_id"));
        string recommendedHostId = state.Field("control_room").Text("recommended_host_id");
        var availableHosts = state.Array("hosts").Select(Host.From)
            .Where(h => connected.ContainsKey(h.id))
            .Select(h => new Selection(
                h.id,
                h.id == recommendedHostId ? $"{h.Title} [{Strings.ControlRoomRecommendedBadge}]" : h.Title))
            .ToArray();
        if (availableHosts.Length == 0)
        {
            status.Text = Strings.SessionHandoffNoTargetHosts;
            return Task.CompletedTask;
        }

        var body = new DockPanel { Margin = new Thickness(18) };
        var panel = new StackPanel();
        var progress = Ui.Label(Strings.SessionHandoffLoading, 12, Ui.Muted);
        var sourceBox = new StackPanel { Margin = new Thickness(0, 0, 0, 10) };
        var targetHostCombo = new ComboBox { ItemsSource = availableHosts, DisplayMemberPath = "Label", SelectedValuePath = "Id", Margin = new Thickness(0, 0, 0, 8) };
        var targetProviderCombo = new ComboBox { DisplayMemberPath = "Label", SelectedValuePath = "Id", Margin = new Thickness(0, 0, 0, 8) };
        var titleBox = new TextBox { Margin = new Thickness(0, 0, 0, 8) };
        var cwdBox = new TextBox { Margin = new Thickness(0, 0, 0, 6) };
        var worktreeCombo = new ComboBox { DisplayMemberPath = "Label", SelectedValuePath = "Path", Margin = new Thickness(0, 0, 0, 6) };
        var worktreeHint = Ui.Label(Strings.WorktreeEmpty, 11, Ui.Muted);
        var promptBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 110,
            MaxHeight = 180,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Margin = new Thickness(0, 0, 0, 10),
        };
        SessionHandoffBrief? loadedBrief = null;
        long wtGeneration = 0;
        bool busyHandoff = false, dialogClosed = false;

        panel.Children.Add(sourceBox);
        panel.Children.Add(Ui.Label(Strings.SessionHandoffTargetHost, 12, Ui.Muted));
        panel.Children.Add(targetHostCombo);
        panel.Children.Add(Ui.Label(Strings.SessionHandoffTargetProvider, 12, Ui.Muted));
        panel.Children.Add(targetProviderCombo);
        panel.Children.Add(Ui.Label(Strings.SessionHandoffTargetTitle, 12, Ui.Muted));
        panel.Children.Add(titleBox);
        panel.Children.Add(Ui.Label(Strings.SessionHandoffTargetCwd, 12, Ui.Muted));
        panel.Children.Add(cwdBox);
        panel.Children.Add(Ui.Label(Strings.WorktreeSectionTitle, 11, Ui.Muted));
        panel.Children.Add(worktreeCombo);
        panel.Children.Add(worktreeHint);
        panel.Children.Add(Ui.Label(Strings.SessionHandoffPromptLabel, 12, Ui.Muted));
        panel.Children.Add(promptBox);

        var window = new Window
        {
            Title = Strings.SessionHandoffTitle,
            Owner = this,
            Width = 580,
            Height = 680,
            Content = body,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
        };
        window.Closed += (_, _) => dialogClosed = true;

        Button createDraftBtn = null!, sendNowBtn = null!;
        void UpdateActionButtons()
        {
            bool enabled = !busyHandoff && loadedBrief is not null
                && targetHostCombo.SelectedValue is string
                && targetProviderCombo.SelectedValue is string;
            createDraftBtn.IsEnabled = enabled;
            sendNowBtn.IsEnabled = enabled;
        }

        async Task ReloadHandoffWorktreesAsync(string host)
        {
            long gen = ++wtGeneration;
            worktreeCombo.ItemsSource = Array.Empty<WorktreeOption>();
            worktreeHint.Text = Strings.WorktreeLoading;
            try
            {
                var inventory = await Core.ListWorktreesAsync(host);
                if (dialogClosed || gen != wtGeneration || targetHostCombo.SelectedValue as string != host) return;
                var options = inventory.Repos
                    .SelectMany(repo => repo.Worktrees.Select(wt => new WorktreeOption(wt.Path, wt.DisplayLabel(repo.RepoName), wt)))
                    .ToArray();
                worktreeCombo.ItemsSource = options;
                worktreeHint.Text = options.Length > 0 ? "" : Strings.WorktreeEmpty;
            }
            catch
            {
                if (dialogClosed || gen != wtGeneration || targetHostCombo.SelectedValue as string != host) return;
                worktreeHint.Text = Strings.WorktreeLoadFailed;
            }
        }

        async Task ExecuteAsync(bool sendImmediately)
        {
            if (busyHandoff || loadedBrief is null) return;
            if (targetHostCombo.SelectedValue is not string targetHost
                || targetProviderCombo.SelectedValue is not string targetProvider
                || string.IsNullOrWhiteSpace(promptBox.Text))
                throw new InvalidOperationException(Strings.SessionHandoffRequiredFields);
            if (sendImmediately
                && MessageBox.Show(window, Strings.SessionHandoffSendConfirmMessage, Strings.SessionHandoffSendConfirmTitle, MessageBoxButton.YesNo) != MessageBoxResult.Yes)
                return;

            busyHandoff = true;
            UpdateActionButtons();
            try
            {
                string? targetCwd = string.IsNullOrWhiteSpace(cwdBox.Text) ? null : cwdBox.Text.Trim();
                string? targetTitle = string.IsNullOrWhiteSpace(titleBox.Text) ? null : titleBox.Text.Trim();
                var result = await Core.ExecuteSessionHandoffAsync(
                    sourceHostId,
                    sourceSessionId,
                    targetHost,
                    targetProvider,
                    targetCwd,
                    targetTitle,
                    promptBox.Text.Trim(),
                    sendImmediately);
                await Refresh(true);
                if (!result.Sent
                    && !string.IsNullOrEmpty(result.InitialDraft)
                    && HostId == result.HostId
                    && SessionId == result.SessionId)
                {
                    draft.Text = result.InitialDraft;
                    drafts[context] = draft.Text;
                    status.Text = Strings.SessionHandoffDraftReady;
                    draft.Focus();
                    draft.CaretIndex = draft.Text.Length;
                }
                else if (result.Sent)
                {
                    status.Text = Strings.SessionHandoffSentReady;
                }
                if (!dialogClosed) window.Close();
            }
            catch (Exception error)
            {
                if (!dialogClosed) progress.Text = Strings.SessionHandoffFailedPrefix + error.Message;
            }
            finally
            {
                busyHandoff = false;
                if (!dialogClosed) UpdateActionButtons();
            }
        }

        createDraftBtn = Ui.Button(Strings.SessionHandoffCreateDraft, () => ExecuteAsync(sendImmediately: false));
        sendNowBtn = Ui.Button(Strings.SessionHandoffSendNow, () => ExecuteAsync(sendImmediately: true));
        UpdateActionButtons();

        worktreeCombo.SelectionChanged += (_, _) =>
        {
            if (worktreeCombo.SelectedItem is WorktreeOption opt) cwdBox.Text = opt.Path;
        };
        targetHostCombo.SelectionChanged += async (_, _) =>
        {
            if (targetHostCombo.SelectedValue is string host)
            {
                var providerOptions = connected[host].Array("providers")
                    .Select(p => p.Text("id"))
                    .Select(id => new Selection(id, ProviderLabel(id)))
                    .ToArray();
                targetProviderCombo.ItemsSource = providerOptions;
                string preferred = loadedBrief?.SourceProvider ?? "";
                if (preferred.Length > 0 && providerOptions.Any(p => p.Id == preferred))
                    targetProviderCombo.SelectedValue = preferred;
                else
                    targetProviderCombo.SelectedIndex = providerOptions.Length > 0 ? 0 : -1;
                cwdBox.Text = host == sourceHostId ? (loadedBrief?.Cwd ?? "") : "";
                UpdateActionButtons();
                await ReloadHandoffWorktreesAsync(host);
            }
            else
            {
                ++wtGeneration;
                targetProviderCombo.ItemsSource = Array.Empty<Selection>();
                targetProviderCombo.SelectedIndex = -1;
                worktreeCombo.ItemsSource = Array.Empty<WorktreeOption>();
                worktreeHint.Text = Strings.WorktreeEmpty;
                UpdateActionButtons();
            }
        };
        targetProviderCombo.SelectionChanged += (_, _) => UpdateActionButtons();

        var actions = Ui.Row(createDraftBtn, sendNowBtn, Ui.Button(Strings.ControlRoomClose, () => { window.Close(); return Task.CompletedTask; }));
        DockPanel.SetDock(progress, Dock.Top); body.Children.Add(progress);
        DockPanel.SetDock(actions, Dock.Bottom); body.Children.Add(actions);
        body.Children.Add(new ScrollViewer { Content = panel });

        window.Loaded += async (_, _) =>
        {
            try
            {
                var brief = await Core.PrepareSessionHandoffAsync(sourceHostId, sourceSessionId);
                if (dialogClosed) return;
                loadedBrief = brief;
                progress.Text = "";
                sourceBox.Children.Clear();
                sourceBox.Children.Add(Ui.Label(Strings.SessionHandoffSourceHeader, 12, Ui.Muted));
                string sourceTitle = brief.Title.Length > 0 ? brief.Title : Strings.UntitledSession;
                string sourceHostName = brief.SourceHostLabel.Length > 0 ? brief.SourceHostLabel : brief.SourceHostId;
                sourceBox.Children.Add(Ui.Label($"{sourceTitle} · {sourceHostName} · {ProviderLabel(brief.SourceProvider)}", 14));
                if (brief.GitWorkspace is { } ws)
                    sourceBox.Children.Add(Ui.Label(ws.BadgeText, 11, ws.WriteLocked ? AmberBrush : Ui.Accent));
                var gitLines = new[] { brief.GitStatusSummary.Trim(), brief.GitDiffStat.Trim() }.Where(s => s.Length > 0).ToArray();
                if (gitLines.Length > 0)
                {
                    sourceBox.Children.Add(Ui.Label(Strings.SessionHandoffGitChangesHeader, 11, Ui.Muted));
                    sourceBox.Children.Add(new TextBox
                    {
                        Text = string.Join("\n", gitLines),
                        IsReadOnly = true,
                        TextWrapping = TextWrapping.NoWrap,
                        MaxHeight = 100,
                        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                        HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                        FontFamily = new FontFamily("Consolas"),
                        FontSize = 11,
                        Margin = new Thickness(0, 2, 0, 6),
                    });
                }
                titleBox.Text = brief.Title;
                promptBox.Text = brief.SuggestedPrompt;
                string defaultHost = recommendedHostId.Length > 0 && connected.ContainsKey(recommendedHostId)
                    ? recommendedHostId
                    : connected.ContainsKey(sourceHostId) ? sourceHostId : availableHosts[0].Id;
                targetHostCombo.SelectedValue = defaultHost;
                UpdateActionButtons();
            }
            catch
            {
                if (!dialogClosed) progress.Text = Strings.SessionHandoffLoadFailed;
            }
        };

        window.ShowDialog();
        return Task.CompletedTask;
    }
    private async Task Upload()
    {
        string host = HostId, agent = AgentId; var dialog = new OpenFileDialog { Multiselect = true, Title = "添加附件" }; if (dialog.ShowDialog(this) != true) return;
        foreach (string path in dialog.FileNames) { string mime = Path.GetExtension(path).ToLowerInvariant() switch { ".png" => "image/png", ".jpg" or ".jpeg" => "image/jpeg", ".webp" => "image/webp", ".wav" => "audio/wav", ".mp3" => "audio/mpeg", ".txt" or ".md" => "text/plain", _ => "application/octet-stream" }; await Core.Call(new { op = "upload_attachment", host_id = host, agent_id = agent, local_path = path, name = Path.GetFileName(path), mime, retry_id = (string?)null }); }
    }
    private async Task<string> LoadToolText(string origin, string id)
    {
        if (origin != conversation.Context) throw new InvalidOperationException("Conversation changed");
        var value = await Core.Call(new { op = "attachment", context = origin, id });
        return System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(value.Text()));
    }

    private async Task OpenAttachment(string origin, ChatAttachmentFile file)
    {
        if (origin != conversation.Context) return;
        async Task<byte[]> Load()
        {
            var value = await Core.Call(new { op = "attachment", context = origin, id = file.Id });
            return Convert.FromBase64String(value.Text());
        }

        if (file.Kind == AttachmentPreviewKind.Other)
        {
            await ChatAttachmentPreview.Save(this, file.Name, Load);
            return;
        }
        new ChatAttachmentPreview(file, Load) { Owner = this }.ShowDialog();
    }
    private Task OpenControlRoom()
    {
        var body = new DockPanel { Margin = new Thickness(18) };
        var entries = new StackPanel();
        var fleetBar = new StackPanel();
        var progress = Ui.Label("", 12, Ui.Muted);
        var window = new Window
        {
            Title = Strings.ControlRoomTitle,
            Owner = this,
            Width = 680,
            Height = 640,
            Content = body,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
        };
        bool loading = false;

        void RenderSummary(ControlRoomSummary summary)
        {
            fleetBar.Children.Clear();
            string fleetStats = $"{Strings.ControlRoomOnlineHosts} {summary.ConnectedHosts}/{summary.TotalHosts} · "
                + $"{Strings.ControlRoomWorkingSessions} {summary.WorkingSessions} · "
                + $"{Strings.ControlRoomPendingActions} {Math.Max(summary.PendingActionCount, summary.BlockedSessions)} · "
                + $"{Strings.ControlRoomUnreadNotices} {summary.UnreadCount}";
            fleetBar.Children.Add(Ui.Label(fleetStats, 13, Ui.Accent));
            if (summary.RecommendedHostId.Length > 0)
            {
                var rec = summary.Hosts.FirstOrDefault(h => h.HostId == summary.RecommendedHostId);
                string recName = rec is not null && rec.HostLabel.Length > 0 ? rec.HostLabel : summary.RecommendedHostId;
                fleetBar.Children.Add(Ui.Label(Strings.ControlRoomRecommendedPrefix + recName, 12, Ui.Muted));
            }

            entries.Children.Clear();
            if (summary.Hosts.Count == 0)
            {
                entries.Children.Add(Ui.Label(Strings.ControlRoomEmpty, 13, Ui.Muted));
                return;
            }
            foreach (var host in summary.Hosts)
            {
                string hostName = host.HostLabel.Length > 0 ? host.HostLabel : host.Address;
                bool isRecommended = host.HostId == summary.RecommendedHostId;
                string backend = Strings.TerminalBackendLabel(host.TerminalBackend);
                string score = host.PlacementScore is { } s ? $" · {Strings.ControlRoomPlacementScorePrefix}{s}" : "";
                string recBadge = isRecommended ? $" · [{Strings.ControlRoomRecommendedBadge}]" : "";
                entries.Children.Add(Ui.Label($"{hostName}{recBadge} · {backend}{score}", 17));
                entries.Children.Add(Ui.Label(
                    $"{Strings.ConnectionLabel(host.Connection)} · {Strings.ControlRoomSessionsSummary(host.ActiveSessions, host.WorkingSessions, Math.Max(host.BlockedSessions, host.PendingActionCount))}",
                    12,
                    host.Connection == "Connected" ? Ui.Muted : AmberBrush));
                if (host.Connection == "Connected" && host.TerminalBackend == "None")
                    entries.Children.Add(Ui.Label(Strings.TerminalBackendNoneHint, 11, Ui.Muted));
                if (host.Telemetry is { Available: true } telemetry)
                    entries.Children.Add(Ui.Label(telemetry.FormatSummaryLine(), 12, Ui.Muted));

                if (host.AccountUsageStatus == "Offline" && host.ProvidersUsage.Count == 0)
                    entries.Children.Add(Ui.Label(Strings.UsageHostOffline, 12, Ui.Muted));
                else if (host.AccountUsageStatus == "Unavailable")
                    entries.Children.Add(Ui.Label(Strings.UsageHostUnavailable, 12, Ui.Muted));
                else if (host.ProvidersUsage.Count == 0)
                    entries.Children.Add(Ui.Label(Strings.UsageHostNoProviders, 12, Ui.Muted));

                foreach (var profile in host.ProvidersUsage)
                {
                    var usage = profile.Usage;
                    string label = Strings.ProviderUsageName(profile.Provider);
                    string accountChip = profile.AccountLabel.Length > 0 ? $" [{profile.AccountLabel}]" : "";
                    string plan = usage.Text("plan");
                    entries.Children.Add(Ui.Label(plan.Length > 0 ? $"{label}{accountChip} · {plan}" : $"{label}{accountChip}"));
                    if (usage.Text("status") == "Failed" || usage.Flag("stale"))
                    {
                        entries.Children.Add(Ui.Label(usage.Number("updated_ms") > 0 ? Strings.UsageStaleHint : Strings.UsageFailedHint, 12, Ui.Muted));
                    }
                    else if (usage.Text("status") == "Unavailable")
                    {
                        string unavailableText = usage.Text("unavailable") switch
                        {
                            "NoAccount" => Strings.UsageNoAccount,
                            "UnsupportedAuth" => Strings.UsageAuthUnavailable,
                            "NoData" => profile.Provider == "claude" ? Strings.UsageClaudePlanOnly : Strings.UsageNotProvided,
                            _ => Strings.UsageNotProvided,
                        };
                        entries.Children.Add(Ui.Label(unavailableText, 12, Ui.Muted));
                    }
                    AddUsageBuckets(entries, usage);
                    var resets = usage.Field("reset_credits");
                    if (resets.ValueKind == JsonValueKind.Object)
                        entries.Children.Add(Ui.Label(Strings.ResetCreditsLabel(resets.Number("available_count")), 12, Ui.Muted));
                    long updated = usage.Number("updated_ms");
                    if (updated > 0 && updated <= 253402300799999)
                        entries.Children.Add(Ui.Label(Strings.ControlRoomUpdatedPrefix + DateTimeOffset.FromUnixTimeMilliseconds(updated).ToLocalTime().ToString("g"), 11, Ui.Muted));
                }
                entries.Children.Add(new Separator { Margin = new Thickness(0, 6, 0, 8) });
            }
        }

        async Task LoadAsync()
        {
            if (loading) return;
            loading = true;
            progress.Text = Strings.ControlRoomLoading;
            try
            {
                var summary = await Core.RefreshControlRoomAsync();
                progress.Text = "";
                RenderSummary(summary);
                await Refresh(true);
            }
            catch
            {
                progress.Text = Strings.ControlRoomFailed;
            }
            finally { loading = false; }
        }

        var actions = Ui.Row(Ui.Button(Strings.ControlRoomRefresh, LoadAsync), Ui.Button(Strings.ControlRoomClose, () => { window.Close(); return Task.CompletedTask; }));
        DockPanel.SetDock(actions, Dock.Top); body.Children.Add(actions);
        DockPanel.SetDock(fleetBar, Dock.Top); body.Children.Add(fleetBar);
        DockPanel.SetDock(progress, Dock.Top); body.Children.Add(progress);
        body.Children.Add(new ScrollViewer { Content = entries });
        RenderSummary(ControlRoomSummary.From(state.Field("control_room")));
        window.Loaded += async (_, _) => await LoadAsync();
        window.ShowDialog();
        return Task.CompletedTask;
    }
    private Task ComposerSettings()
    {
        string host = HostId, agent = AgentId; var panel = new StackPanel { Margin = new Thickness(24) }; var window = new Window { Title = "模型与会话设置", Owner = this, Width = 500, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner };
        foreach (var setting in state.Field("composer").Array("settings"))
        {
            string id = setting.Text("id"); panel.Children.Add(Ui.Label(id == "service_tier" ? "速度" : setting.Text("name")));
            var select = new ComboBox { ItemsSource = setting.Array("options").Select(o => new Selection(o.Text("value"), o.Text("name"))).ToList(), DisplayMemberPath = "Label", SelectedValuePath = "Id", SelectedValue = setting.Text("current_value"), Margin = new Thickness(0, 0, 0, 12) };
            select.SelectionChanged += async (_, _) => { if (select.SelectedValue is string value) await Safe(new { op = "set_chat_setting", host_id = host, agent_id = agent, setting = id, value }); }; panel.Children.Add(select);
        }
        var usage = state.Field("composer").Field("usage"); panel.Children.Add(Ui.Label("套餐额度 · " + usage.Text("status"), 16));
        AddUsageBuckets(panel, usage);
        panel.Children.Add(Ui.Button("刷新额度", async () => { await Core.Call(new { op = "refresh_account_usage" }); await Refresh(true); })); window.ShowDialog(); return Task.CompletedTask;
    }
    private static void AddUsageBuckets(Panel panel, JsonElement usage)
    {
        foreach (var bucket in usage.Array("buckets"))
        {
            string title = bucket.Text("name"); if (string.IsNullOrEmpty(title)) title = bucket.Text("id");
            panel.Children.Add(Ui.Label(title, 14));
            foreach (var key in new[] { "primary", "secondary" })
            {
                var windowInfo = bucket.Field(key);
                if (windowInfo.ValueKind != JsonValueKind.Object) continue;
                string duration = FormatWindowDuration(windowInfo.Field("duration_mins"));
                string percent = windowInfo.Field("remaining_percent").ValueKind == JsonValueKind.Number
                    ? $"剩余 {windowInfo.Field("remaining_percent").GetInt32()}% · 已用 {Math.Clamp(100 - windowInfo.Field("remaining_percent").GetInt32(), 0, 100)}%"
                    : "未知";
                long resetAt = windowInfo.Number("resets_at");
                string reset = resetAt > 0 && resetAt <= 253402300799
                    ? " · " + DateTimeOffset.FromUnixTimeSeconds(resetAt).ToLocalTime().ToString("g") + " 重置"
                    : "";
                panel.Children.Add(Ui.Label($"{duration} · {percent}{reset}", 12, Ui.Muted));
            }
        }
    }
    private static string FormatWindowDuration(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Number) return "额度窗口";
        long mins = value.GetInt64();
        if (mins > 0 && mins % 1440 == 0) return $"{mins / 1440}天";
        if (mins > 0 && mins % 60 == 0) return $"{mins / 60}小时";
        return $"{mins}分钟";
    }
    private void BuildDraftInputBox()
    {
        draftContainer.Background = SkillFieldBrush;
        draftContainer.BorderBrush = SkillOutlineBrush;
        selectedSkillsScroll.Content = selectedSkillsWrap;
        var inner = new StackPanel();
        inner.Children.Add(selectedSkillsScroll);
        inner.Children.Add(draft);
        draftContainer.Child = inner;
        draft.GotKeyboardFocus += (_, _) => draftContainer.BorderBrush = SkillFocusBrush;
        draft.LostKeyboardFocus += (_, _) =>
        {
            imeComposing = false;
            draftContainer.BorderBrush = SkillOutlineBrush;
        };
        draftContainer.MouseLeftButtonDown += (_, _) => draft.Focus();
        draftContainer.SizeChanged += (_, _) =>
        {
            if (skillPopup.IsOpen) skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth);
        };
    }
    private void BuildSkillPopup()
    {
        skillPopupBorder.Background = SkillSurfaceBrush;
        skillPopupBorder.BorderBrush = SkillOutlineBrush;
        skillMenuTitle.Foreground = SkillTextBrush;
        skillMenuStatus.Foreground = SkillMutedBrush;
        ScrollViewer.SetHorizontalScrollBarVisibility(skillMenuList, ScrollBarVisibility.Disabled);
        ScrollViewer.SetVerticalScrollBarVisibility(skillMenuList, ScrollBarVisibility.Auto);
        skillMenuList.ItemContainerStyle = new Style(typeof(ListBoxItem))
        {
            Setters =
            {
                new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
                new Setter(Control.PaddingProperty, new Thickness(0)),
                new Setter(FrameworkElement.MarginProperty, new Thickness(0, 1, 0, 1)),
                new Setter(UIElement.FocusableProperty, false),
            },
        };

        var header = new DockPanel { Margin = new Thickness(10, 6, 6, 6) };
        var closeBtn = new Button
        {
            Content = "×",
            ToolTip = Strings.SkillsClose,
            Focusable = false,
            Padding = new Thickness(6, 2, 6, 2),
            Margin = new Thickness(4, 0, 0, 0),
            Background = Brushes.Transparent,
            Foreground = SkillMutedBrush,
        };
        closeBtn.Click += (_, _) => DismissSkillMenu();
        DockPanel.SetDock(closeBtn, Dock.Right);
        header.Children.Add(closeBtn);

        skillRefreshButton = new Button
        {
            Content = Strings.SkillsRefresh,
            Focusable = false,
            Padding = new Thickness(8, 2, 8, 2),
            Margin = new Thickness(4, 0, 0, 0),
            Background = Brushes.Transparent,
            Foreground = SkillLinkBrush,
        };
        skillRefreshButton.Click += async (_, _) => await RefreshSkillsAsync();
        DockPanel.SetDock(skillRefreshButton, Dock.Right);
        header.Children.Add(skillRefreshButton);
        header.Children.Add(skillMenuTitle);

        var body = new StackPanel();
        body.Children.Add(header);
        body.Children.Add(new Border { Height = 1, Background = SkillLineBrush });
        body.Children.Add(skillMenuStatus);
        body.Children.Add(skillMenuList);
        skillPopupBorder.Child = body;
        skillPopup.PlacementTarget = draftContainer;
        skillPopup.Child = skillPopupBorder;
    }
    private static bool IsDescendantOf(DependencyObject? source, DependencyObject ancestor)
    {
        var current = source;
        while (current is not null)
        {
            if (ReferenceEquals(current, ancestor)) return true;
            current = current is Visual || current is System.Windows.Media.Media3D.Visual3D
                ? VisualTreeHelper.GetParent(current)
                : LogicalTreeHelper.GetParent(current);
        }
        return false;
    }
    private bool CanChooseSkills()
    {
        if (state.ValueKind != JsonValueKind.Object) return false;
        if (state.Text("connection") != "Connected" || AgentId.Length == 0) return false;
        if (!state.Field("composer").Flag("ready")) return false;
        var activeAgent = state.Array("agents").FirstOrDefault(a => a.Text("id") == AgentId);
        string providerId = activeAgent.ValueKind == JsonValueKind.Object ? activeAgent.Text("agent") : "";
        if (providerId.Length == 0) return false;
        var provider = state.Array("providers").FirstOrDefault(p => p.Text("id") == providerId);
        return provider.ValueKind == JsonValueKind.Object && provider.Flag("skills");
    }
    private bool CanMutateSkills() => CanChooseSkills() && !skillBusy && !sending.Contains(context);
    private void SyncLastDraftSnapshot()
    {
        lastDraftText = draft.Text;
        lastDraftSelectionStart = draft.SelectionStart;
        lastDraftSelectionEnd = draft.SelectionStart + draft.SelectionLength;
    }
    private List<SkillItem> AvailableSkills() =>
        state.ValueKind == JsonValueKind.Object
            ? state.Field("composer").Field("skills").Array("available").Select(SkillItem.FromJson).ToList()
            : [];
    private List<SkillItem> SelectedSkills() =>
        state.ValueKind == JsonValueKind.Object
            ? state.Field("composer").Field("skills").Array("selected").Select(SkillItem.FromJson).ToList()
            : [];
    private SlashSkillTrigger? ActiveSlashTrigger()
    {
        if (!CanChooseSkills()) return null;
        var raw = SkillSlashHelper.FindTrigger(draft.Text, draft.SelectionStart, draft.SelectionStart + draft.SelectionLength);
        if (raw is null || dismissedSlashStarts.Contains(raw.Start)) return null;
        return raw;
    }
    private void UpdateSkillMenuFromEditor()
    {
        string currentText = draft.Text;
        int selStart = draft.SelectionStart;
        int selEnd = selStart + draft.SelectionLength;
        bool textChanged = currentText != lastDraftText;
        dismissedSlashStarts = SkillSlashHelper.ReconcileDismissedSlashStarts(
            dismissedSlashStarts,
            lastDraftText,
            lastDraftSelectionStart,
            lastDraftSelectionEnd,
            currentText,
            selStart,
            selEnd);
        if (textChanged)
        {
            manualSkillMenuOpen = false;
        }
        lastDraftText = currentText;
        lastDraftSelectionStart = selStart;
        lastDraftSelectionEnd = selEnd;

        var raw = SkillSlashHelper.FindTrigger(currentText, selStart, selEnd);
        bool canChoose = CanChooseSkills();
        bool shouldOpen = canChoose && (manualSkillMenuOpen || (raw is not null && !dismissedSlashStarts.Contains(raw.Start)));
        if (!shouldOpen)
        {
            if (skillPopup.IsOpen) skillPopup.IsOpen = false;
            return;
        }
        bool opening = !skillPopup.IsOpen;
        skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth);
        skillPopup.IsOpen = true;
        RenderSkillMenu();
        if (opening)
        {
            var skills = state.Field("composer").Field("skills");
            if ((!skills.Flag("loaded") || skills.Text("details").Length > 0) && !skills.Flag("loading"))
            {
                _ = RefreshSkillsAsync();
            }
        }
    }
    private void DismissSkillMenu()
    {
        var raw = SkillSlashHelper.FindTrigger(draft.Text, draft.SelectionStart, draft.SelectionStart + draft.SelectionLength);
        if (raw is not null) dismissedSlashStarts.Add(raw.Start);
        SyncLastDraftSnapshot();
        manualSkillMenuOpen = false;
        skillPopup.IsOpen = false;
    }
    private void CloseSkillMenu()
    {
        manualSkillMenuOpen = false;
        highlightedSkillPath = null;
        skillMenuSignature = "";
        skillPopup.IsOpen = false;
    }
    private void ResetSkillMenu()
    {
        dismissedSlashStarts.Clear();
        CloseSkillMenu();
    }
    private int HighlightedSkillIndex()
    {
        if (visibleSkillMatches.Count == 0) return -1;
        if (!string.IsNullOrEmpty(highlightedSkillPath))
        {
            for (int i = 0; i < visibleSkillMatches.Count; i++)
            {
                if (visibleSkillMatches[i].Path == highlightedSkillPath) return i;
            }
        }
        return 0;
    }
    private void MoveSkillHighlight(int delta)
    {
        if (visibleSkillMatches.Count == 0) return;
        int next = SkillSlashHelper.StepIndex(HighlightedSkillIndex(), visibleSkillMatches.Count, delta);
        if (next < 0 || next >= visibleSkillMatches.Count) return;
        highlightedSkillPath = visibleSkillMatches[next].Path;
        ApplySkillRowHighlights(next);
        if (next < skillMenuList.Items.Count)
        {
            skillMenuList.ScrollIntoView(skillMenuList.Items[next]);
        }
    }
    private void ApplySkillRowHighlights(int activeIndex)
    {
        for (int i = 0; i < skillRowBorders.Count; i++)
        {
            bool highlighted = i == activeIndex;
            skillRowBorders[i].Background = highlighted ? SkillSelectedBrush : Brushes.Transparent;
            skillRowIndicators[i].Background = highlighted ? SkillFocusBrush : Brushes.Transparent;
        }
    }
    private void RenderSelectedSkillChips()
    {
        var selected = SelectedSkills();
        bool chipInteractive = CanMutateSkills();
        string sig = chipInteractive + "|" + string.Join("|", selected.Select(s => s.Path + ":" + s.PresentationName));
        if (sig == selectedSkillsSignature) return;
        selectedSkillsSignature = sig;
        selectedSkillsWrap.Children.Clear();
        if (selected.Count == 0)
        {
            selectedSkillsScroll.Visibility = Visibility.Collapsed;
            return;
        }
        selectedSkillsScroll.Visibility = Visibility.Visible;
        foreach (var skill in selected)
        {
            var chipContent = new StackPanel { Orientation = Orientation.Horizontal };
            chipContent.Children.Add(new TextBlock
            {
                Text = "✦ ",
                Foreground = SkillLinkBrush,
                FontSize = 11,
                VerticalAlignment = VerticalAlignment.Center,
            });
            chipContent.Children.Add(new TextBlock
            {
                Text = skill.PresentationName,
                Foreground = SkillTextBrush,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                MaxWidth = 180,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            });
            chipContent.Children.Add(new TextBlock
            {
                Text = "  ×",
                Foreground = SkillMutedBrush,
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
            });
            var chip = new Border
            {
                Child = chipContent,
                Background = SkillSelectedBrush,
                BorderBrush = SkillLinkBrush,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(8, 3, 8, 3),
                Margin = new Thickness(0, 0, 6, 4),
                Opacity = chipInteractive ? 1.0 : 0.5,
                Cursor = chipInteractive ? Cursors.Hand : Cursors.Arrow,
                Focusable = false,
                ToolTip = Strings.SkillsRemoveTooltip(skill.PresentationName),
            };
            string path = skill.Path;
            chip.PreviewMouseLeftButtonDown += async (_, e) =>
            {
                if (!CanMutateSkills()) return;
                e.Handled = true;
                await SelectSkillAsync(path, selected: false);
                draft.Focus();
            };
            selectedSkillsWrap.Children.Add(chip);
        }
    }
    private void RenderSkillMenu()
    {
        var skillsNode = state.Field("composer").Field("skills");
        bool loading = skillsNode.Flag("loading");
        bool loaded = skillsNode.Flag("loaded");
        string details = skillsNode.Text("details");
        var trigger = ActiveSlashTrigger();
        string query = trigger?.Query ?? "";
        var available = AvailableSkills();
        var selectedPaths = SelectedSkills().Select(s => s.Path).ToHashSet();
        var matches = SkillSlashHelper.FilterSkills(available, query);
        visibleSkillMatches = matches;

        skillMenuTitle.Text = string.IsNullOrEmpty(query) ? Strings.SkillsTitle : "/" + query;
        skillRefreshButton.IsEnabled = CanChooseSkills() && !loading;

        if (loading && available.Count == 0)
        {
            skillMenuStatus.Text = Strings.SkillsLoading;
            skillMenuStatus.Foreground = SkillMutedBrush;
            skillMenuStatus.Visibility = Visibility.Visible;
        }
        else if (details.Length > 0)
        {
            skillMenuStatus.Text = loaded ? Strings.SkillsPartialError : Strings.SkillsLoadError;
            skillMenuStatus.Foreground = SkillErrorBrush;
            skillMenuStatus.Visibility = Visibility.Visible;
        }
        else if (!loading && loaded && matches.Count == 0)
        {
            skillMenuStatus.Text = string.IsNullOrEmpty(query) ? Strings.SkillsEmpty : Strings.SkillsNoMatch;
            skillMenuStatus.Foreground = SkillMutedBrush;
            skillMenuStatus.Visibility = Visibility.Visible;
        }
        else
        {
            skillMenuStatus.Visibility = Visibility.Collapsed;
        }

        bool canMutate = CanMutateSkills();
        string sig = query + "|" + loading + "|" + loaded + "|" + details + "|" + canMutate + "|"
            + string.Join(";", matches.Select(m => m.Path + ":" + m.PresentationName + ":" + selectedPaths.Contains(m.Path)));
        int highlighted = HighlightedSkillIndex();
        if (sig == skillMenuSignature)
        {
            ApplySkillRowHighlights(highlighted);
            return;
        }
        skillMenuSignature = sig;
        skillMenuList.Items.Clear();
        skillRowBorders.Clear();
        skillRowIndicators.Clear();
        skillMenuList.Visibility = matches.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        for (int i = 0; i < matches.Count; i++)
        {
            int rowIndex = i;
            var skill = matches[i];
            bool isSelected = selectedPaths.Contains(skill.Path);
            bool isHighlighted = i == highlighted;

            var indicator = new Border
            {
                Width = 3,
                Height = 18,
                CornerRadius = new CornerRadius(1.5),
                Margin = new Thickness(0, 2, 8, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Background = isHighlighted ? SkillFocusBrush : Brushes.Transparent,
            };
            var textCol = new StackPanel();
            textCol.Children.Add(new TextBlock
            {
                Text = skill.PresentationName,
                Foreground = SkillTextBrush,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            string desc = skill.PresentationDescription;
            textCol.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(desc) ? Strings.SkillsNoDescription : desc,
                Foreground = SkillMutedBrush,
                FontSize = 12,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0),
            });

            var rowGrid = new Grid();
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(indicator, 0);
            rowGrid.Children.Add(indicator);
            Grid.SetColumn(textCol, 1);
            rowGrid.Children.Add(textCol);
            if (isSelected)
            {
                var check = new TextBlock
                {
                    Text = "✓",
                    Foreground = SkillLinkBrush,
                    FontSize = 13,
                    FontWeight = FontWeights.Bold,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(8, 0, 4, 0),
                };
                Grid.SetColumn(check, 2);
                rowGrid.Children.Add(check);
            }

            var rowBorder = new Border
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(8, 6, 8, 6),
                Background = isHighlighted ? SkillSelectedBrush : Brushes.Transparent,
                Opacity = canMutate ? 1.0 : 0.55,
                Cursor = canMutate ? Cursors.Hand : Cursors.Arrow,
                Child = rowGrid,
            };
            rowBorder.MouseEnter += (_, _) =>
            {
                highlightedSkillPath = skill.Path;
                ApplySkillRowHighlights(rowIndex);
            };
            rowBorder.PreviewMouseLeftButtonDown += async (_, e) =>
            {
                e.Handled = true;
                if (!CanMutateSkills()) return;
                await PickSkillAsync(skill);
            };

            skillRowBorders.Add(rowBorder);
            skillRowIndicators.Add(indicator);
            skillMenuList.Items.Add(new ListBoxItem { Content = rowBorder, Focusable = false });
        }
    }
    private async Task RefreshSkillsAsync()
    {
        if (!CanChooseSkills()) return;
        string agent = AgentId;
        await Safe(new { op = "refresh_skills", agent_id = agent });
        await Refresh(true);
    }
    private async Task SelectSkillAsync(string path, bool selected)
    {
        if (!CanMutateSkills()) return;
        string host = HostId, agent = AgentId;
        skillBusy = true;
        RenderSelectedSkillChips();
        if (skillPopup.IsOpen) RenderSkillMenu();
        try
        {
            await Safe(new { op = "select_skill", host_id = host, agent_id = agent, path, selected });
            await Refresh(true);
        }
        finally
        {
            skillBusy = false;
            RenderSelectedSkillChips();
            if (skillPopup.IsOpen) RenderSkillMenu();
        }
    }
    private async Task PickSkillAsync(SkillItem skill)
    {
        if (!CanMutateSkills()) return;
        var trigger = ActiveSlashTrigger();
        bool alreadySelected = SelectedSkills().Any(s => s.Path == skill.Path);
        if (trigger is not null)
        {
            string previousText = draft.Text;
            var cleaned = SkillSlashHelper.RemoveTrigger(previousText, trigger);
            int removedEnd = trigger.Start + (previousText.Length - cleaned.Text.Length);
            dismissedSlashStarts = SkillSlashHelper.ReconcileDismissedSlashStarts(
                dismissedSlashStarts,
                previousText,
                trigger.Start,
                removedEnd,
                cleaned.Text,
                cleaned.Cursor,
                cleaned.Cursor);
            rendering = true;
            try
            {
                draft.Text = cleaned.Text;
                draft.CaretIndex = cleaned.Cursor;
                drafts[context] = cleaned.Text;
                SyncLastDraftSnapshot();
            }
            finally { rendering = false; }
            CloseSkillMenu();
            draft.Focus();
            if (!alreadySelected)
            {
                await SelectSkillAsync(skill.Path, selected: true);
            }
        }
        else
        {
            CloseSkillMenu();
            draft.Focus();
            await SelectSkillAsync(skill.Path, selected: !alreadySelected);
        }
    }
    private async Task Skills()
    {
        if (!CanChooseSkills()) return;
        if (skillPopup.IsOpen && manualSkillMenuOpen)
        {
            DismissSkillMenu();
            return;
        }
        SyncLastDraftSnapshot();
        var raw = SkillSlashHelper.FindTrigger(lastDraftText, lastDraftSelectionStart, lastDraftSelectionEnd);
        if (raw is not null) dismissedSlashStarts.Remove(raw.Start);
        manualSkillMenuOpen = raw is null;
        skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth);
        skillPopup.IsOpen = true;
        RenderSkillMenu();
        draft.Focus();
        await RefreshSkillsAsync();
    }
    private async Task HostResources()
    {
        string host = HostId; await Core.Call(new { op = "refresh_host_resources", host_id = host }); await Refresh(true); var resources = state.Field("host_resources");
        var panel = new StackPanel { Margin = new Thickness(24) }; panel.Children.Add(Ui.Label("远程主机详情", 22));
        if (!resources.Flag("available")) panel.Children.Add(Ui.Label(resources.Text("problem").Length > 0 ? resources.Text("problem") : "此主机尚未提供资源信息。"));
        else
        {
            const double gb = 1073741824d;
            static string OptNum(JsonElement e, string unit) =>
                e.ValueKind == JsonValueKind.Number && e.TryGetDouble(out double v)
                    ? $"{v:F1}{unit}" : "—";
            var gpu = resources.Field("gpu");
            var profile = resources.Field("power_profile");
            var profileParts = new[] { profile.Text("platform_profile"), profile.Text("epp"), profile.Text("driver") }
                .Where(s => s.Length > 0).Distinct().ToArray();
            string profileText = profileParts.Length > 0 ? string.Join(" / ", profileParts) : "—";
            string thermalLine = $"温度 / 功耗：CPU {OptNum(resources.Field("cpu_temp_c"), "°C")} · GPU {OptNum(gpu.Field("temperature_c"), "°C")} · SSD {OptNum(resources.Field("storage_temp_c"), "°C")} · {OptNum(resources.Field("package_power_watts"), " W")}";
            string profileLine = $"工况：{profileText} · GPU {OptNum(gpu.Field("utilization_percent"), "%")} · 历史 {resources.Array("history").Count()} 点";
            long cpuCores = resources.Number("cpu_cores");
            long cpuThreads = resources.Number("cpu_threads");
            string cpuTopology = cpuThreads > cpuCores ? $"{cpuCores} 核 {cpuThreads} 线程" : $"{cpuCores} 核";
            panel.Children.Add(Ui.Label($"CPU：{OptNum(resources.Field("cpu_percent"), "%")} · {cpuTopology}\n{thermalLine}\n{profileLine}\n可用内存：{resources.Number("memory_available_bytes") / gb:F1} / {resources.Number("memory_total_bytes") / gb:F1} GiB\nAgent 用量：{resources.Number("agent_memory_used_bytes") / gb:F1} GiB\n运行进程：{resources.Number("agent_process_count")}"));
            bool budgetSupported = resources.Field("budget_supported").ValueKind != JsonValueKind.False;
            if (budgetSupported)
            {
                var limit = Ui.Field(panel, "Agent 共享内存预算（GiB）", (resources.Number("agent_memory_limit_bytes") / gb).ToString("F1", System.Globalization.CultureInfo.InvariantCulture));
                panel.Children.Add(Ui.Button("保存远程预算", async () => { if (!double.TryParse(limit.Text, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out double n) || !double.IsFinite(n) || n <= 0 || n > 1048576) throw new InvalidOperationException("请输入有效预算。"); await Core.Call(new { op = "set_agent_memory_limit", host_id = host, bytes = checked((ulong)(n * gb)) }); }));
            }
            else
            {
                panel.Children.Add(Ui.Label("当前主机平台不支持 cgroup 内存硬限额，仅监控主机与 Agent 资源占用。", 12, Ui.Muted));
            }
        }
        string backend = state.Text("terminal_backend");
        panel.Children.Add(Ui.Label(Strings.RuntimeBackendPrefix + Strings.TerminalBackendLabel(backend), 12, Ui.Muted));
        if (backend == "None") panel.Children.Add(Ui.Label(Strings.TerminalBackendNoneHint, 12, Ui.Muted));
        panel.Children.Add(Ui.Label("SSH 指纹：" + (state.Text("host_key_fingerprint") is { Length: > 0 } fp ? fp : "—"), 12, Ui.Muted));
        new Window { Title = "主机详情", Owner = this, Width = 560, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner }.ShowDialog();
    }
    private async Task OpenDesktop()
    {
        if (media is null) { media = new MediaReceiver(screen); input = new RemoteInput(inputSurface, media.Target); }
        desktopPanel.Visibility = Visibility.Visible;
        var desktop = state.Field("desktop").Text("status"); if (desktop is "Idle" or "Failed") await Core.Call(new { op = "start_desktop", host_id = HostId, media_target = media.Target });
        await Refresh(true);
        if (state.Field("desktop").Text("status") == "Pairing")
        {
            string host = HostId, pin = state.Field("desktop").Text("pin");
            if (MessageBox.Show(this, "配对 PIN：" + pin + "\n允许 Kite 与此主机配对？", "桌面配对", MessageBoxButton.YesNo) == MessageBoxResult.Yes) await Core.Call(new { op = "approve_pairing", host_id = host, pin });
        }
    }
    private async Task CloseDesktop() { LoseInput(); if (fullscreen is not null) fullscreen.Close(); string host = HostId; await Core.Call(new { op = "stop_desktop", host_id = host }); desktopPanel.Visibility = Visibility.Collapsed; }
    private void LoseInput()
    {
        bool wasEnabled = input?.Enabled == true; input?.Release();
        if (wasEnabled && client is not null) { string host = HostId; _ = Safe(new { op = "set_takeover", host_id = host, enabled = false }); }
    }
    private void ToggleFullscreen()
    {
        if (fullscreen is not null) { fullscreen.Close(); return; }
        LoseInput(); desktopPanel.Child = null;
        fullscreen = new Window { Title = "Kite · 远程桌面", Content = desktopRoot, WindowState = WindowState.Maximized, WindowStyle = WindowStyle.None, Background = Brushes.Black };
        fullscreen.Deactivated += (_, _) => LoseInput(); fullscreen.Closed += (_, _) => { LoseInput(); if (fullscreen is { } window) window.Content = null; fullscreen = null; desktopPanel.Child = desktopRoot; };
        fullscreen.PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == Key.Escape && Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) { e.Handled = true; fullscreen?.Close(); }
            else if (e.Key == Key.D && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift)) { e.Handled = true; await ToggleDesktopShortcutAsync(); }
        };
        fullscreen.Show();
    }
    private async Task MarkFocusedSessionReadIfNeededAsync()
    {
        if (client is null || closing || !IsActive || HostId.Length == 0 || SessionId.Length == 0) return;
        string host = HostId, session = SessionId;
        if (!cachedNotices.Any(n => !n.Read && n.HostId == host && n.SessionId == session)) return;
        try
        {
            await client.MarkSessionNotificationsReadAsync(host, session);
            cachedNotices = await client.GetNotificationsAsync();
            client.MarkDirty();
            refreshInboxUi?.Invoke();
        }
        catch { /* Non-fatal; unread count refreshes on next snapshot. */ }
    }
    private async Task NavigateToSessionAsync(InboxNavigationTarget target, bool markRead, Window? closeWindow = null)
    {
        if (string.IsNullOrEmpty(target.HostId) || string.IsNullOrEmpty(target.SessionId)) return;
        // Clicking an inbox item ONLY navigates to (host_id, session_id); never auto-approves, auto-answers, or auto-sends.
        await Core.Call(new { op = "open_session", host_id = target.HostId, session_id = target.SessionId });
        if (markRead)
        {
            await Core.MarkSessionNotificationsReadAsync(target.HostId, target.SessionId);
            cachedNotices = await Core.GetNotificationsAsync();
        }
        await Refresh(true);
        closeWindow?.Close();
        Activate();
    }
    private async Task OpenInbox()
    {
        if (state.Flag("initialized")) cachedNotices = await Core.GetNotificationsAsync();
        var initialSummary = InboxSnapshotSummary.FromSnapshot(state);
        var filter = InboxProjection.DefaultFilter(initialSummary.PendingActionCount, initialSummary.UnreadCount);
        var body = new DockPanel { Margin = new Thickness(18) };
        var content = new StackPanel();
        var topPanel = new StackPanel();
        var window = new Window
        {
            Title = Strings.InboxTitle,
            Owner = this,
            Width = 560,
            Height = 580,
            Content = body,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
        };
        string lastInboxSignature = "";
        void Rebuild()
        {
            var summary = InboxSnapshotSummary.FromSnapshot(state);
            var pendingEl = state.Field("pending_actions");
            string pendingRaw = pendingEl.ValueKind == JsonValueKind.Undefined ? "" : pendingEl.GetRawText();
            string signature = $"{filter}|{summary.PendingActionCount}|{summary.UnreadCount}|{summary.NotificationProblem}|{pendingRaw}|{lastNotificationRevision}|{cachedNotices.Count}|{cachedNotices.Count(n => !n.Read)}";
            if (signature == lastInboxSignature) return;
            lastInboxSignature = signature;
            topPanel.Children.Clear();
            var markAll = Ui.Button(Strings.InboxMarkAllRead, async () =>
            {
                await Core.MarkAllNotificationsReadAsync();
                cachedNotices = await Core.GetNotificationsAsync();
                await Refresh(true);
                lastInboxSignature = "";
                Rebuild();
            });
            markAll.IsEnabled = summary.UnreadCount > 0;
            topPanel.Children.Add(Ui.Row(Ui.Label(Strings.InboxTitle, 20), markAll, Ui.Button(Strings.InboxClose, () => { window.Close(); return Task.CompletedTask; })));
            if (!string.IsNullOrWhiteSpace(summary.NotificationProblem))
            {
                var problemBanner = Ui.Label(Strings.InboxProblemBanner, 12, AmberBrush);
                problemBanner.ToolTip = summary.NotificationProblem;
                topPanel.Children.Add(problemBanner);
            }
            var pendingTab = Ui.Button(Strings.InboxFilterPending, () => { filter = InboxFilter.Pending; Rebuild(); return Task.CompletedTask; });
            var unreadTab = Ui.Button(Strings.InboxFilterUnread, () => { filter = InboxFilter.Unread; Rebuild(); return Task.CompletedTask; });
            var allTab = Ui.Button(Strings.InboxFilterAll, () => { filter = InboxFilter.All; Rebuild(); return Task.CompletedTask; });
            pendingTab.Background = filter == InboxFilter.Pending ? InboxUnreadBg : DefaultButtonBg;
            unreadTab.Background = filter == InboxFilter.Unread ? InboxUnreadBg : DefaultButtonBg;
            allTab.Background = filter == InboxFilter.All ? InboxUnreadBg : DefaultButtonBg;
            topPanel.Children.Add(Ui.Row(pendingTab, unreadTab, allTab));

            content.Children.Clear();
            if (summary.PendingActions.Count > 0)
            {
                content.Children.Add(Ui.Label($"{Strings.InboxPendingActionsHeader} · {summary.PendingActions.Count}", 13, AmberBrush));
                foreach (var action in summary.PendingActions)
                {
                    string actionTitle = string.IsNullOrWhiteSpace(action.SessionTitle) ? Strings.UntitledSession : action.SessionTitle;
                    string hostLabel = string.IsNullOrWhiteSpace(action.HostLabel) ? action.HostId : action.HostLabel;
                    string caption = $"[{Strings.PendingActionKindLabel(action.Kind)}] {actionTitle}\n{ProviderLabel(action.Provider)} · {hostLabel}"
                        + (string.IsNullOrWhiteSpace(action.Summary) ? "" : "\n" + action.Summary);
                    var button = Ui.Button(caption, () => NavigateToSessionAsync(action.Target, markRead: false, closeWindow: window));
                    button.HorizontalAlignment = HorizontalAlignment.Stretch;
                    button.HorizontalContentAlignment = HorizontalAlignment.Left;
                    button.Background = PendingCardBg;
                    button.Margin = new Thickness(0, 0, 0, 6);
                    content.Children.Add(button);
                }
                content.Children.Add(new Separator { Margin = new Thickness(0, 6, 0, 8) });
            }

            content.Children.Add(Ui.Label(Strings.InboxNotificationsHeader, 13, Ui.Muted));
            var filtered = InboxProjection.FilterNotices(cachedNotices, filter);
            if (filtered.Count == 0)
            {
                if (filter != InboxFilter.Pending || summary.PendingActions.Count == 0)
                {
                    string emptyText = filter switch
                    {
                        InboxFilter.Pending => Strings.InboxEmptyPending,
                        InboxFilter.Unread => Strings.InboxEmptyUnread,
                        _ => Strings.InboxEmptyAll,
                    };
                    content.Children.Add(Ui.Label(emptyText, 13, Ui.Muted));
                }
            }
            else
            {
                foreach (var notice in filtered)
                {
                    string noticeTitle = string.IsNullOrWhiteSpace(notice.Title) ? Strings.NoticeFallbackTitle : notice.Title;
                    string hostLabel = string.IsNullOrWhiteSpace(notice.HostLabel) ? notice.HostId : notice.HostLabel;
                    string stamp = notice.CreatedMs > 0 && notice.CreatedMs <= 253402300799999
                        ? " · " + DateTimeOffset.FromUnixTimeMilliseconds(notice.CreatedMs).ToLocalTime().ToString("g")
                        : "";
                    string detail = string.Join(" · ", new[] { notice.Question, notice.Command, notice.Cwd }.Where(s => !string.IsNullOrWhiteSpace(s)));
                    string caption = (notice.Read ? "" : "● ") + $"{noticeTitle} · {Strings.NoticeKindLabel(notice.Kind)}\n{hostLabel}{stamp}"
                        + (detail.Length > 0 ? "\n" + detail : "");
                    var button = Ui.Button(caption, () => NavigateToSessionAsync(notice.Target, markRead: true, closeWindow: window));
                    button.HorizontalAlignment = HorizontalAlignment.Stretch;
                    button.HorizontalContentAlignment = HorizontalAlignment.Left;
                    button.Background = notice.Read ? Ui.Panel : UnreadCardBg;
                    button.Margin = new Thickness(0, 0, 0, 6);
                    content.Children.Add(button);
                }
            }
        }
        DockPanel.SetDock(topPanel, Dock.Top); body.Children.Add(topPanel);
        var hint = Ui.Label(Strings.InboxNavigateOnlyHint, 11, Ui.Muted);
        DockPanel.SetDock(hint, Dock.Bottom); body.Children.Add(hint);
        body.Children.Add(new ScrollViewer { Content = content });
        Action rebuildAction = Rebuild;
        rebuildAction();
        refreshInboxUi = rebuildAction;
        window.Closed += (_, _) => { if (ReferenceEquals(refreshInboxUi, rebuildAction)) refreshInboxUi = null; };
        window.ShowDialog();
    }
    private async Task ToggleDesktopShortcutAsync()
    {
        if (client is null || closing || HostId.Length == 0 || state.Text("connection") != "Connected") return;
        try
        {
            if (desktopPanel.Visibility != Visibility.Visible || state.Field("desktop").Text("status") != "Streaming")
            {
                await OpenDesktop();
            }
            else
            {
                bool nextTakeover = !state.Field("desktop").Flag("takeover");
                if (!nextTakeover) LoseInput();
                await Safe(new { op = "set_takeover", host_id = HostId, enabled = nextTakeover });
            }
        }
        catch (Exception error)
        {
            if (!closing) status.Text = error.Message;
        }
    }
    private async Task HandoffDesktopToAgentAsync()
    {
        if (handoffBusy || client is null || HostId.Length == 0 || SessionId.Length == 0 || state.Text("connection") != "Connected") return;
        string host = HostId, agent = AgentId, origin = context;
        bool wasTakeover = input?.Enabled == true || state.Field("desktop").Flag("takeover");
        input?.Release();
        handoffBusy = true;
        handoffButton.IsEnabled = false;
        status.Text = Strings.DesktopHandoffInProgress;
        try
        {
            if (wasTakeover)
            {
                await Safe(new { op = "set_takeover", host_id = host, enabled = false });
                if (context != origin) return;
            }
            var handoff = await Core.CaptureDesktopHandoffAsync(host);
            if (context != origin) return;
            bool screenshotAttached = false;
            var png = handoff.Available ? handoff.TryDecodeScreenshotPng() : null;
            if (png is { Length: > 0 } && agent.Length > 0 && state.Field("composer").Flag("ready"))
            {
                string activeProvider = state.Array("agents").FirstOrDefault(a => a.Text("id") == agent).Text("agent");
                bool supportsAttachments = activeProvider.Length > 0
                    && state.Array("providers").FirstOrDefault(p => p.Text("id") == activeProvider).Flag("attachments");
                if (supportsAttachments)
                {
                    string folder = Path.Combine(Path.GetTempPath(), "kite-handoff");
                    Directory.CreateDirectory(folder);
                    long stamp = handoff.CapturedMs > 0 ? handoff.CapturedMs : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    string path = Path.Combine(folder, $"desktop-handoff-{stamp}-{Guid.NewGuid():N}.png");
                    await File.WriteAllBytesAsync(path, png);
                    handoffTempFiles.Add(path);
                    while (handoffTempFiles.Count > 5)
                    {
                        string oldest = handoffTempFiles[0];
                        handoffTempFiles.RemoveAt(0);
                        try { if (File.Exists(oldest)) File.Delete(oldest); } catch (IOException) { }
                    }
                    await Core.Call(new { op = "upload_attachment", host_id = host, agent_id = agent, local_path = path, name = Path.GetFileName(path), mime = "image/png", retry_id = (string?)null });
                    screenshotAttached = true;
                }
            }
            if (context != origin) return;
            if (handoff.Available || !string.IsNullOrWhiteSpace(handoff.ActiveWindowTitle))
            {
                // Draft-only handoff: populate composer draft and attachment without ever auto-sending.
                draft.Text = InboxProjection.FormatDesktopHandoffDraft(draft.Text, handoff, screenshotAttached);
                drafts[origin] = draft.Text;
            }
            else
            {
                status.Text = Strings.DesktopHandoffUnavailable;
            }
            fullscreen?.Close();
            await Refresh(true);
            Activate();
            draft.Focus();
            draft.CaretIndex = draft.Text.Length;
        }
        catch (Exception error)
        {
            status.Text = Strings.DesktopHandoffFailedPrefix + error.Message;
        }
        finally
        {
            handoffBusy = false;
            handoffButton.IsEnabled = state.Text("connection") == "Connected" && HostId.Length > 0 && SessionId.Length > 0;
        }
    }
    private async Task SynchronizeClipboard()
    {
        if (clipboardBusy || clipboard.IsChecked != true || input?.Enabled != true || client is null || closing || (!IsActive && fullscreen?.IsActive != true)) return;
        clipboardBusy = true; string host = HostId; string? local = null;
        try
        {
            if (Clipboard.ContainsText()) { local = Clipboard.GetText(); if (local.Length > 262144) return; }
            var remote = await Core.Call(new { op = "synchronize_clipboard", host_id = host, local });
            if (host == HostId && input.Enabled && clipboard.IsChecked == true && remote.ValueKind == JsonValueKind.String && (!Clipboard.ContainsText() ? local is null : Clipboard.GetText() == local)) Clipboard.SetText(remote.Text());
        }
        catch (Exception error) { status.Text = "剪贴板：" + error.Message; }
        finally { clipboardBusy = false; }
    }
    private void NetworkChanged(object? sender, NetworkAvailabilityEventArgs e) { Dispatcher.BeginInvoke(async () => { if (client is not null && !closing) await Safe(new { op = "network_changed", available = e.IsAvailable }); }); }
    private void OnClosing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        closing = true; timer.Stop(); clipboardTimer.Stop(); NetworkChange.NetworkAvailabilityChanged -= NetworkChanged;
        foreach (string tempFile in handoffTempFiles)
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch (IOException) { }
        }
        handoffTempFiles.Clear();
        input?.Dispose(); fullscreen?.Close(); media?.Dispose(); client?.Dispose();
    }
}
