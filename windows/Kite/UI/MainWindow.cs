using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Globalization;
using System.Net.NetworkInformation;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Threading;
using Microsoft.Win32;
using WpfEllipse = System.Windows.Shapes.Ellipse;

namespace Kite;

internal sealed class MainWindow : Window
{
    private NativeClient? client;
    private MediaReceiver? media;
    private RemoteInput? input;
    private readonly DispatcherTimer timer, clipboardTimer, relativeTimeTimer, retryRefreshTimer, toastTimer;
    private JsonElement state;
    private bool rendering, refreshing, clipboardBusy, closing;
    private string context = "", sessionSignature = "", interactionSignature = "", modelSignature = "", selectedSkillsSignature = "", skillMenuSignature = "";
    private readonly Dictionary<string, string> drafts = [];
    private readonly HashSet<string> sending = [];
    private readonly ConversationMirror conversation = new();
    private readonly ConversationSyncState conversationSync = new();
    private readonly ViewingSessionTracker viewingTracker = new();
    private readonly ObservableCollection<ChatRow> messages = [];
    private readonly ChatTimelineMetrics timelineMetrics = new();
    private readonly ChatBookmarkStore bookmarkStore;
    private string lastInteriorGapSignature = "";
    private string lastTurnIntentSignature = "";
    private string lastRenderedTitleSessionKey = "";
    private string lastRenderedHeaderTitle = "";
    private bool inboxWindowOpen;

    // Sidebar controls (§2)
    private readonly ListBox sessions = new();
    private readonly TextBox sessionSearch = new() { ToolTip = Strings.SessionSearchPlaceholder, Margin = new Thickness(0, 8, 0, 8) };
    private readonly TextBlock sessionSearchPlaceholder = new() { Text = Strings.SessionSearchPlaceholder, FontSize = 13, Foreground = Ui.Muted, IsHitTestVisible = false, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 0, 0) };
    private readonly DockPanel filterBarHost = new() { Margin = new Thickness(0, 0, 0, 8) };
    private readonly Button sidebarInboxButton;
    private readonly Border sidebarInboxBadgeHost = new();
    private SessionListFilter activeSessionFilter = SessionListFilter.All;
    private string? activeProviderFilter;
    private bool showArchivedSessions;
    private bool groupByProjectEnabled;
    private string currentSortOrder = "Newest";
    private long relativeTimeBucket;

    // Main chat header (§3)
    private readonly Grid chatHeaderGrid = new();
    private readonly Button titleInfoButton = new();
    private readonly Border headerHarnessHost = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0), Visibility = Visibility.Collapsed };
    private readonly TextBlock headerTitleText = new() { Text = Strings.WelcomeTitle, FontSize = 16, FontWeight = FontWeights.Medium, Foreground = Ui.Text, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock headerSubtitleText = new() { Text = Strings.WelcomeSubtitle, FontSize = 12, Foreground = Ui.Muted, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(0, 2, 0, 0) };
    private readonly StackPanel headerActionsPanel = new() { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Right };
    private readonly Border headerBottomDivider = new() { Height = 0.5, Background = Ui.Line, VerticalAlignment = VerticalAlignment.Bottom };
    private readonly Popup sessionInfoPopup = new() { Placement = PlacementMode.Bottom, VerticalOffset = 6, AllowsTransparency = true, StaysOpen = false };
    private readonly Border sessionInfoBorder = new() { Width = SessionInfoPresentation.PopoverWidth, Background = Ui.Surface, BorderBrush = Ui.Line, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Padding = new Thickness(14) };

    // Connection status strip (§3.4 & §6: fixed-height single banner when not connected)
    private readonly Border connectionBanner = new() { Background = Ui.Surface, BorderBrush = Ui.Line, BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(16, 6, 16, 6), Visibility = Visibility.Collapsed };
    private readonly TextBlock connectionBannerText = new() { FontSize = 12, Foreground = Ui.Muted, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button connectionBannerAction;

    // Find bar (§5.4 desktop single row + optional loaded-only banner)
    private readonly Border findBarBorder = new() { Background = Ui.Surface, BorderBrush = Ui.Line, BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(16, 6, 16, 6), Visibility = Visibility.Collapsed };
    private readonly TextBox findInput = new() { MinWidth = 180, Padding = new Thickness(8, 4, 8, 4), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock findCountText = new() { FontSize = 12, Foreground = Ui.Muted, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 8, 0) };
    private readonly CheckBox findIncludeTools = new() { Content = Strings.FindIncludeTools, Foreground = Ui.Muted, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
    private readonly Button findLoadOlderButton;
    private IReadOnlyList<ChatFindMatch> findMatches = Array.Empty<ChatFindMatch>();
    private string? selectedFindItemId;
    private string appliedFindQuery = "";
    private bool appliedFindIncludeTools;
    private long lastAppliedFindGeneration;
    private readonly FindLoadOlderTracker findLoadOlderTracker = new();
    private readonly ChatFindController findController = new();
    private Task? activeRefreshTask;

    // Timeline & Turn locator rail (§4, §5.7 & §5.8)
    private readonly Grid transcriptHost = new() { ClipToBounds = true };
    private readonly ListBox chat = new();
    private readonly TurnRailControl turnRail = new();
    private readonly Button scrollToLatestButton;
    private IReadOnlyList<ChatTurnStop> currentTurns = Array.Empty<ChatTurnStop>();
    private string? activeTurnId;
    private TurnRailGeometry railGeometry;
    private readonly ChatViewportFollowController viewportFollow = new();
    private readonly DispatcherTimer discreteGestureTimer;
    private bool programmaticScroll;
    private double? pendingProgrammaticStartOffset;
    private double? pendingProgrammaticTargetOffset;
    private bool scrollbarDragActive;
    private bool touchGestureActive;
    private long lastDirectUserInputTicks;
    private bool followRenderingSubscribed;
    private TimeSpan lastFollowRenderingTime = TimeSpan.MinValue;
    private long lastFollowStopwatchTicks;
    private ViewportMetrics lastKnownViewportMetrics;
    private List<TranscriptScrollAnchor> detachedAnchorCandidates = [];

    // Composer (§5.5)
    private readonly TextBox draft = new() { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 40, MaxHeight = 180, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(6, 6, 6, 4) };
    private readonly TextBlock draftPlaceholder = new() { Text = Strings.ComposerPlaceholder, FontSize = 14, Foreground = Ui.Muted, IsHitTestVisible = false, Margin = new Thickness(10, 7, 10, 0), VerticalAlignment = VerticalAlignment.Top };
    private readonly WrapPanel selectedSkillsWrap = new() { Margin = new Thickness(4, 2, 4, 4) };
    private readonly ScrollViewer selectedSkillsScroll = new() { MaxHeight = 76, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Focusable = false, Visibility = Visibility.Collapsed };
    private readonly Border draftContainer = new() { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(20), Padding = new Thickness(8, 6, 8, 6) };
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
    private readonly ComboBox models = new() { MinWidth = 120, MaxWidth = 220, DisplayMemberPath = "Label", SelectedValuePath = "Id", VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox efforts = new() { MinWidth = 76, Margin = new Thickness(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly StackPanel interactions = new(), uploadPanel = new();
    private readonly Border historyErrorStrip = new() { Background = Ui.Surface, BorderBrush = Ui.Line, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 6, 10, 6), Margin = new Thickness(0, 0, 0, 6), Visibility = Visibility.Collapsed };
    private readonly TextBlock historyErrorText = new() { FontSize = 12, Foreground = Ui.Error, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border responseStatusBar = new() { Padding = new Thickness(4, 0, 4, 6), Visibility = Visibility.Collapsed };
    private readonly TextBlock responseStatusText = new() { FontSize = 12, Foreground = Ui.Muted, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border toastBanner = new()
    {
        Background = Ui.Surface,
        BorderBrush = Ui.Line,
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(14, 7, 14, 7),
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Top,
        Margin = new Thickness(0, 12, 0, 0),
        Visibility = Visibility.Collapsed,
        IsHitTestVisible = false,
        Effect = new DropShadowEffect { Color = Colors.Black, Opacity = 0.30, BlurRadius = 12, ShadowDepth = 4, Direction = 270 },
    };
    private readonly TextBlock toastBannerText = new() { FontSize = 12, Foreground = Ui.Text, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly Button composerAddButton;
    private readonly Button composerSettingsButton;
    private readonly Button primaryActionButton;
    private readonly Border primaryActionCircle = new() { Width = 36, Height = 36, CornerRadius = new CornerRadius(18) };
    private ComposerActionMode currentComposerActionMode = ComposerActionMode.SendDisabled;
    private Button skillRefreshButton = null!;

    // Remote desktop panel
    private readonly Image screen = new() { Stretch = Stretch.Uniform };
    private readonly TextBox inputSurface = new() { Background = Brushes.Transparent, Foreground = Brushes.Transparent, CaretBrush = Brushes.Transparent, BorderThickness = new Thickness(0), Cursor = Cursors.Hand, IsReadOnly = false, AcceptsReturn = true, Padding = new Thickness(0), IsUndoEnabled = false };
    private readonly Border desktopPanel = new() { Background = Brushes.Black, Visibility = Visibility.Collapsed };
    private readonly Grid desktopRoot = new();
    private readonly TextBlock desktopStatus = Ui.Label(Strings.DesktopWatchOnly, 12, Ui.Muted);
    private readonly TextBlock desktopAgentStatus = Ui.Label(Strings.DesktopStatusIdle, 12, Ui.Running);
    private readonly TextBlock desktopAgentTitle = Ui.Label(Strings.ActiveSessionNone, 12, Ui.Text);
    private readonly CheckBox clipboard = new() { Content = Strings.DesktopShareClipboard, Foreground = Ui.Muted, Margin = new Thickness(8, 8, 0, 4) };
    private readonly CheckBox mute = new() { Content = Strings.DesktopMute, Foreground = Ui.Muted, Margin = new Thickness(8, 8, 0, 4) };
    private Window? fullscreen;
    private Button operate = null!, pair = null!, handoffButton = null!;

    // Notifications & state tracking
    private long lastNotificationRevision = -1;
    private IReadOnlyList<InboxNotice> cachedNotices = Array.Empty<InboxNotice>();
    private readonly SessionReadCoordinator sessionReadCoordinator = new();
    private readonly SessionArchiveCoordinator archiveCoordinator = new();
    private readonly ClearedSelectionLock clearedSelectionLock = new();
    private readonly Dictionary<WorkspaceSessionKey, (string RowSignature, ListBoxItem Item)> renderedSessionRows = [];
    private readonly Dictionary<string, (string Title, int Count, ListBoxItem Item)> renderedGroupHeaders = new(StringComparer.Ordinal);
    private IReadOnlyList<WorkspaceSessionKey> lastVisibleSessionKeys = Array.Empty<WorkspaceSessionKey>();
    private readonly List<string> handoffTempFiles = [];
    private Action? refreshInboxUi;
    private Action? refreshHostsUi;
    private bool handoffBusy;
    private bool requestingOlder;
    private bool tasksDialogOpen;
    private string lastHeaderActionsSignature = "";
    private Button? moreHeaderButton;
    private int lastOverflowInboxCount;

    private string HostId => state.Text("selected_host");
    private string AgentId => state.Text("selected_agent");
    private string SessionId => state.Text("selected_session");
    private string? HostLabelById(string hostId) =>
        state.Array("hosts").FirstOrDefault(h => h.Text("id") == hostId).Text("host") is { Length: > 0 } label ? label : null;
    private NativeClient Core => client ?? throw new InvalidOperationException(Strings.ClientNotReady);
    private readonly string dataDirectory;
    private readonly bool restoreConnections;
    private readonly bool syntheticAcceptanceMode;
    internal bool IsCoreInitialized => state.Flag("initialized");
    internal TurnRailControl TurnRail => turnRail;

    private sealed record Selection(string Id, string Label);
    private sealed record SessionTarget(string Host, string Id);
    private sealed record WorktreeOption(string Path, string Label, WorktreeItem Item);
    private sealed record SessionRowVisualHandles(
        Border RowPlate,
        Grid AvatarBadge,
        Grid LinesGrid,
        TextBlock TitleBlock,
        TextBlock? TimeBlock,
        TextBlock? HostBlock,
        string SessionId,
        int UnreadCount);

    internal sealed record SessionRowLayoutMetrics(
        string SessionId,
        int UnreadCount,
        double TextColumnWidth,
        double AvatarTop,
        double AvatarRight,
        double TitleLeft,
        double TimeRight,
        double? HostRight,
        double HostWidth,
        double HostMaxWidth,
        string? HostText,
        double? RingLeft,
        double? RingTop,
        double? PillLeft,
        double? PillTop,
        double? PillRight,
        bool PillColorsValid,
        bool HasStatusDot,
        double IconPlateOpacity,
        double BadgeOpacity);

    public MainWindow(string? dataDirectory = null, bool restoreConnections = true, bool syntheticAcceptanceMode = false)
    {
        this.dataDirectory = dataDirectory ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Kite", "Windows");
        this.restoreConnections = restoreConnections;
        this.syntheticAcceptanceMode = syntheticAcceptanceMode;
        bookmarkStore = new ChatBookmarkStore(Path.Combine(this.dataDirectory, "bookmarks.json"));

        Background = Ui.Background;
        Foreground = Ui.Text;
        FontFamily = new FontFamily("Segoe UI");
        FontSize = 14;
        Title = Strings.AppWindowTitle;
        Width = 1280;
        Height = 850;
        MinWidth = 680;
        MinHeight = 520;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;

        sidebarInboxButton = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconInbox, 14), Strings.InboxTooltip, OpenInbox);
        connectionBannerAction = Ui.Button(Strings.HostConnectAction, ToggleSelectedHostConnectionAsync);
        findLoadOlderButton = new Button
        {
            Content = Strings.FindLoadedOnlyAction,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Foreground = Ui.Link,
            FontSize = 12,
            Padding = new Thickness(4, 2, 4, 2),
            Margin = new Thickness(0, 4, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Left,
            Visibility = Visibility.Collapsed,
            Cursor = Cursors.Hand,
        };
        findLoadOlderButton.Click += async (_, _) => await LoadOlderForFindAsync();

        scrollToLatestButton = new Button
        {
            Content = Strings.ScrollToLatestButton,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14, 6, 14, 6),
            FontSize = 12,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(0, 0, 0, 12),
            Visibility = Visibility.Collapsed,
            Cursor = Cursors.Hand,
            Effect = new DropShadowEffect { Color = Colors.Black, Opacity = 0.30, BlurRadius = 12, ShadowDepth = 4, Direction = 270 },
        };
        scrollToLatestButton.Click += (_, _) => ScrollToLatestAndFollow();

        composerAddButton = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconPlus, 14), Strings.ComposerAddTooltip, OpenComposerAddMenuAsync);
        composerSettingsButton = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconSettings, 13), Strings.ComposerSettingsTooltip, ComposerSettings);
        primaryActionButton = BuildPrimaryComposerButton();

        Content = Build();

        timer = new DispatcherTimer(TimeSpan.FromMilliseconds(150), DispatcherPriority.Background, async (_, _) => await Refresh(), Dispatcher);
        clipboardTimer = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Background, async (_, _) => await SynchronizeClipboard(), Dispatcher);
        relativeTimeTimer = new DispatcherTimer(TimeSpan.FromSeconds(30), DispatcherPriority.Background, (_, _) => RefreshRelativeTimes(), Dispatcher);
        retryRefreshTimer = new DispatcherTimer(TimeSpan.FromMilliseconds(ConversationSyncState.InitialRetryBackoffMs), DispatcherPriority.Background, async (sender, _) =>
        {
            (sender as DispatcherTimer)?.Stop();
            if (client is not null && !closing)
            {
                client.MarkDirty();
                await Refresh(false);
            }
        }, Dispatcher);
        retryRefreshTimer.Stop();
        toastTimer = new DispatcherTimer(TimeSpan.FromMilliseconds(3500), DispatcherPriority.Background, (sender, _) =>
        {
            (sender as DispatcherTimer)?.Stop();
            toastBanner.Visibility = Visibility.Collapsed;
        }, Dispatcher);
        toastTimer.Stop();
        discreteGestureTimer = new DispatcherTimer(TimeSpan.FromMilliseconds(ChatViewportFollowController.DiscreteGestureIdleTimeoutMs), DispatcherPriority.Input, (_, _) => OnDiscreteGestureIdleTimeout(), Dispatcher);
        discreteGestureTimer.Stop();
        if (syntheticAcceptanceMode)
        {
            timer.Stop();
            clipboardTimer.Stop();
            relativeTimeTimer.Stop();
        }
        else
        {
            relativeTimeTimer.Start();
        }
        SystemParameters.StaticPropertyChanged += OnSystemParametersChanged;

        Loaded += async (_, _) => await Initialize();
        StateChanged += async (_, _) =>
        {
            if (WindowState != WindowState.Minimized)
            {
                NotifyStreamingRowsViewportVisibilityChanged();
            }
            await SyncViewingStateAsync();
            if (state.ValueKind == JsonValueKind.Object)
            {
                sessionSignature = "";
                RenderSessions();
            }
        };
        Deactivated += async (_, _) =>
        {
            LoseInput();
            CloseSkillMenu();
            turnRail.DismissPreviewImmediate();
            sessionInfoPopup.IsOpen = false;
            ClearStalePointerOrTouchGestures();
            await SyncViewingStateAsync();
            if (state.ValueKind == JsonValueKind.Object)
            {
                sessionSignature = "";
                RenderSessions();
            }
        };
        LocationChanged += (_, _) => { if (skillPopup.IsOpen) DismissSkillMenu(); sessionInfoPopup.IsOpen = false; };
        SizeChanged += (_, _) =>
        {
            if (skillPopup.IsOpen) skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth);
            UpdateTranscriptLayoutAndRail();
            RenderChatHeaderActions();
        };
        PreviewMouseDown += (_, e) =>
        {
            if (!skillPopup.IsOpen) return;
            if (e.OriginalSource is DependencyObject source &&
                (IsDescendantOf(source, draftContainer) || IsDescendantOf(source, skillPopupBorder) || IsDescendantOf(source, composerAddButton)))
            {
                return;
            }
            DismissSkillMenu();
        };
        Activated += async (_, _) =>
        {
            NotifyStreamingRowsViewportVisibilityChanged();
            if (client is not null)
            {
                await Safe(new { op = "network_changed", available = NetworkInterface.GetIsNetworkAvailable() });
                await SyncViewingStateAsync();
            }
            if (state.ValueKind == JsonValueKind.Object)
            {
                sessionSignature = "";
                RenderSessions();
            }
        };
        PreviewKeyDown += OnWindowPreviewKeyDown;
        Closing += OnClosing;
        NetworkChange.NetworkAvailabilityChanged += NetworkChanged;
    }

    private async void OnWindowPreviewKeyDown(object? sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            // §6 layered dismissal: close only the topmost active layer, preserving draft/scroll/find query.
            if (skillPopup.IsOpen)
            {
                DismissSkillMenu();
                e.Handled = true;
                return;
            }
            if (turnRail.IsPreviewOpen)
            {
                turnRail.DismissPreviewImmediate();
                e.Handled = true;
                return;
            }
            if (sessionInfoPopup.IsOpen)
            {
                sessionInfoPopup.IsOpen = false;
                e.Handled = true;
                return;
            }
            if (findBarBorder.Visibility == Visibility.Visible)
            {
                CloseFindBar();
                e.Handled = true;
                return;
            }
        }

        if (e.Key == Key.D && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
        {
            e.Handled = true;
            await ToggleDesktopShortcutAsync();
        }
        else if (e.Key == Key.H && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
        {
            if (!IsCurrentSelectionCleared() && state.Text("connection") == "Connected" && HostId.Length > 0 && SessionId.Length > 0)
            {
                e.Handled = true;
                await OpenSessionHandoff(HostId, SessionId);
            }
        }
        else if (e.Key == Key.F && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
        {
            if (!IsCurrentSelectionCleared() && SessionId.Length > 0)
            {
                e.Handled = true;
                OpenFindBar();
            }
        }
        else if (e.Key == Key.N && Keyboard.Modifiers == ModifierKeys.Control)
        {
            e.Handled = true;
            try { await CreateSession(); }
            catch (Exception error) { MessageBox.Show(error.Message, Strings.AppTitle, MessageBoxButton.OK, MessageBoxImage.Error); }
        }
        else if (Keyboard.Modifiers == (ModifierKeys.Alt | ModifierKeys.Control) && (e.Key == Key.Up || e.Key == Key.Down))
        {
            if (currentTurns.Count > 0)
            {
                e.Handled = true;
                StepActiveTurn(e.Key == Key.Up ? -1 : 1);
            }
        }
    }

    private Button BuildPrimaryComposerButton()
    {
        var template = new ControlTemplate(typeof(Button))
        {
            VisualTree = new FrameworkElementFactory(typeof(ContentPresenter)),
        };
        var button = new Button
        {
            Width = 36,
            Height = 36,
            MinWidth = 36,
            MinHeight = 36,
            Padding = new Thickness(0),
            Margin = new Thickness(6, 0, 0, 0),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Template = template,
            Content = primaryActionCircle,
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center,
            ToolTip = Strings.SendTooltip,
        };
        AutomationProperties.SetName(button, Strings.SendAction);
        button.Click += async (_, _) =>
        {
            if (IsCurrentSelectionCleared()) return;
            if (currentComposerActionMode == ComposerActionMode.InterruptRunning)
            {
                await Safe(new { op = "interrupt_agent", host_id = HostId, agent_id = AgentId });
            }
            else if (currentComposerActionMode == ComposerActionMode.SendEnabled)
            {
                await SendGuarded();
            }
        };
        return button;
    }

    private Grid Build()
    {
        var root = new Grid();
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(272) });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var sidebarBorder = new Border
        {
            Background = Ui.Surface,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(0, 0, 1, 0),
        };
        var sidebar = new DockPanel();
        sidebarBorder.Child = sidebar;

        // Sidebar Header (§2.4)
        var sidebarHeader = new StackPanel { Margin = new Thickness(12, 14, 12, 4) };
        var topRow = new DockPanel();
        var newSessionBtn = new Button
        {
            Content = Strings.NewSessionButton,
            Background = Ui.Action,
            Foreground = Ui.OnAction,
            FontWeight = FontWeights.SemiBold,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(12, 5, 12, 5),
            Margin = new Thickness(6, 0, 0, 0),
            ToolTip = Strings.NewSessionTooltip,
        };
        newSessionBtn.Click += async (_, _) =>
        {
            try { await CreateSession(); }
            catch (Exception error) { MessageBox.Show(error.Message, Strings.AppTitle, MessageBoxButton.OK, MessageBoxImage.Error); }
        };
        DockPanel.SetDock(newSessionBtn, Dock.Right);
        topRow.Children.Add(newSessionBtn);

        var inboxWrap = new Grid { Width = 28, Height = 28, Margin = new Thickness(4, 0, 0, 0) };
        inboxWrap.Children.Add(sidebarInboxButton);
        inboxWrap.Children.Add(sidebarInboxBadgeHost);
        DockPanel.SetDock(inboxWrap, Dock.Right);
        topRow.Children.Add(inboxWrap);

        topRow.Children.Add(new TextBlock
        {
            Text = Strings.SessionsTitle,
            FontSize = 18,
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Text,
            VerticalAlignment = VerticalAlignment.Center,
        });
        sidebarHeader.Children.Add(topRow);

        var searchWrap = new Grid();
        searchWrap.Children.Add(sessionSearch);
        searchWrap.Children.Add(sessionSearchPlaceholder);
        sessionSearch.TextChanged += (_, _) =>
        {
            sessionSearchPlaceholder.Visibility = sessionSearch.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            RenderSessions();
        };
        sidebarHeader.Children.Add(searchWrap);
        sidebarHeader.Children.Add(filterBarHost);
        DockPanel.SetDock(sidebarHeader, Dock.Top);
        sidebar.Children.Add(sidebarHeader);

        // Sidebar Footer (§2.4: at most 3 entries — Hosts & Control Room)
        var footerBorder = new Border
        {
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(12, 8, 12, 10),
        };
        var footerGrid = new Grid();
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var hostsBtn = Ui.Button(Strings.HostsButton, OpenHostsDialog);
        hostsBtn.Margin = new Thickness(0);
        hostsBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        var controlRoomBtn = Ui.Button(Strings.ControlRoomButton, OpenControlRoom);
        controlRoomBtn.Margin = new Thickness(0);
        controlRoomBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        controlRoomBtn.ToolTip = Strings.ControlRoomTooltip;
        Grid.SetColumn(hostsBtn, 0);
        Grid.SetColumn(controlRoomBtn, 2);
        footerGrid.Children.Add(hostsBtn);
        footerGrid.Children.Add(controlRoomBtn);
        footerBorder.Child = footerGrid;
        DockPanel.SetDock(footerBorder, Dock.Bottom);
        sidebar.Children.Add(footerBorder);

        // Session list (no default ListBoxItem chrome/border per §2.1)
        sessions.Margin = new Thickness(6, 0, 6, 4);
        sessions.ItemContainerStyle = CreateFlatListBoxItemStyle();
        sessions.SelectionChanged += async (_, _) =>
        {
            if (!rendering && sessions.SelectedItem is ListBoxItem item && item.Tag is SessionTarget target)
            {
                await OpenSessionAndMarkReadAsync(target.Host, target.Id);
            }
        };
        sidebar.Children.Add(sessions);
        root.Children.Add(sidebarBorder);

        // Main workspace column
        var workspace = new DockPanel { Background = Ui.Background };
        Grid.SetColumn(workspace, 1);
        root.Children.Add(workspace);

        // Main Chat Header (§3.1 & §3.2)
        var headerShell = new Grid { Background = Ui.Surface };
        chatHeaderGrid.Margin = new Thickness(16, 10, 16, 10);
        BuildChatHeaderChrome();
        headerShell.Children.Add(chatHeaderGrid);
        headerShell.Children.Add(headerBottomDivider);
        DockPanel.SetDock(headerShell, Dock.Top);
        workspace.Children.Add(headerShell);

        // Connection status strip (visible only when disconnected/connecting/failed)
        var connDock = new DockPanel();
        var connDetailsBtn = Ui.Button(Strings.HostDetailsButton, HostResources);
        connDetailsBtn.Padding = new Thickness(8, 3, 8, 3);
        connDetailsBtn.FontSize = 12;
        connDetailsBtn.Margin = new Thickness(6, 0, 0, 0);
        connectionBannerAction.Padding = new Thickness(8, 3, 8, 3);
        connectionBannerAction.FontSize = 12;
        connectionBannerAction.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(connDetailsBtn, Dock.Right);
        DockPanel.SetDock(connectionBannerAction, Dock.Right);
        connDock.Children.Add(connDetailsBtn);
        connDock.Children.Add(connectionBannerAction);
        connDock.Children.Add(connectionBannerText);
        connectionBanner.Child = connDock;
        DockPanel.SetDock(connectionBanner, Dock.Top);
        workspace.Children.Add(connectionBanner);

        // Single-row Desktop Find Bar (§5.4)
        BuildFindBar();
        DockPanel.SetDock(findBarBorder, Dock.Top);
        workspace.Children.Add(findBarBorder);

        // Composer (§5.5)
        var composerDock = new Border
        {
            Background = Ui.Surface,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(16, 10, 16, 12),
        };
        var composer = new StackPanel();
        composer.Children.Add(interactions);
        composer.Children.Add(uploadPanel);

        // History failure banner (only shown on history failure)
        var histErrDock = new DockPanel();
        var retryHistoryBtn = Ui.Button(Strings.HistoryRetryButton, async () =>
        {
            ClearPendingFindLoadOlder();
            await Core.Call(new { op = "retry_history" });
        });
        retryHistoryBtn.Padding = new Thickness(8, 3, 8, 3);
        retryHistoryBtn.FontSize = 12;
        retryHistoryBtn.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(retryHistoryBtn, Dock.Right);
        histErrDock.Children.Add(retryHistoryBtn);
        histErrDock.Children.Add(historyErrorText);
        historyErrorStrip.Child = histErrDock;
        composer.Children.Add(historyErrorStrip);

        var liveStatusRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        liveStatusRow.Children.Add(new WpfEllipse
        {
            Width = 6,
            Height = 6,
            Fill = Ui.Running,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 8, 0),
        });
        liveStatusRow.Children.Add(responseStatusText);
        responseStatusBar.Child = liveStatusRow;
        composer.Children.Add(responseStatusBar);

        BuildDraftInputBox();
        BuildSkillPopup();
        composer.Children.Add(draftContainer);
        composerDock.Child = composer;
        DockPanel.SetDock(composerDock, Dock.Bottom);
        workspace.Children.Add(composerDock);

        WireComposerInputHandlers();

        // Body: Transcript + optional docked Remote Desktop
        var body = new Grid();
        body.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        body.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        chat.ItemsSource = messages;
        chat.Background = Brushes.Transparent;
        chat.BorderThickness = new Thickness(0);
        chat.Padding = new Thickness(0);
        chat.Template = (ControlTemplate)System.Windows.Markup.XamlReader.Parse("""
            <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                             xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                             TargetType="{x:Type ListBox}">
              <ScrollViewer Focusable="False" Padding="0" Background="Transparent" BorderThickness="0">
                <ItemsPresenter/>
              </ScrollViewer>
            </ControlTemplate>
            """);
        chat.Resources[typeof(ScrollBar)] = Ui.CreateSlimScrollBarStyle();
        VirtualizingPanel.SetIsVirtualizing(chat, true);
        VirtualizingPanel.SetVirtualizationMode(chat, VirtualizationMode.Recycling);
        VirtualizingPanel.SetScrollUnit(chat, ScrollUnit.Pixel);
        VirtualizingPanel.SetCacheLengthUnit(chat, VirtualizationCacheLengthUnit.Pixel);
        VirtualizingPanel.SetCacheLength(chat, new VirtualizationCacheLength(300, 300));
        ScrollViewer.SetCanContentScroll(chat, true);
        var factory = new FrameworkElementFactory(typeof(ChatItemControl));
        chat.ItemTemplate = new DataTemplate { VisualTree = factory };
        chat.ItemContainerStyle = CreateFlatListBoxItemStyle(focusable: false);

        chat.PreviewMouseWheel += async (_, e) =>
        {
            turnRail.DismissPreviewImmediate();
            touchGestureActive = false;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            var scroll = FindScroll(chat);
            CancelQueuedProgrammaticScroll(scroll);
            if (e.Delta > 0)
            {
                // §5.8 Zero-threshold immediate upward detach BEFORE ScrollViewer processes wheel input.
                double offset = scroll?.VerticalOffset ?? 0.0;
                HandleImmediateUpwardDetach(offset, isDiscreteInput: true, metrics: GetViewportMetrics(scroll));
                if (scroll is { VerticalOffset: <= 2.0 })
                {
                    await LoadOlderHistory();
                }
            }
            else if (e.Delta < 0 && scroll is not null)
            {
                StopFollowRendering();
                viewportFollow.OnUserDownwardInput(GetViewportMetrics(scroll), isDiscreteInput: true, nowMs: GetMonotonicMs());
                RestartDiscreteGestureTimer();
                SyncScrollToLatestButton();
            }
        };
        chat.PreviewKeyDown += (_, e) =>
        {
            var scroll = FindScroll(chat);
            if (scroll is null) return;
            if (e.Key is Key.PageUp or Key.Up or Key.Home)
            {
                turnRail.DismissPreviewImmediate();
                touchGestureActive = false;
                lastDirectUserInputTicks = Stopwatch.GetTimestamp();
                CancelQueuedProgrammaticScroll(scroll);
                HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: true, metrics: GetViewportMetrics(scroll));
            }
            else if (e.Key is Key.PageDown or Key.Down or Key.End)
            {
                turnRail.DismissPreviewImmediate();
                touchGestureActive = false;
                lastDirectUserInputTicks = Stopwatch.GetTimestamp();
                CancelQueuedProgrammaticScroll(scroll);
                StopFollowRendering();
                viewportFollow.OnUserDownwardInput(GetViewportMetrics(scroll), isDiscreteInput: true, nowMs: GetMonotonicMs());
                RestartDiscreteGestureTimer();
                SyncScrollToLatestButton();
            }
        };
        // §5.8 Intercept ScrollBar track clicks (PageUp/LineUp) and Thumb press BEFORE WPF moves the ScrollViewer.
        chat.AddHandler(UIElement.PreviewMouseLeftButtonDownEvent, new MouseButtonEventHandler((_, e) =>
        {
            if (e.OriginalSource is not DependencyObject src) return;
            var scroll = FindScroll(chat);
            if (scroll is null) return;
            if (FindVisualAncestor<ScrollBar>(src) is null) return;

            turnRail.DismissPreviewImmediate();
            touchGestureActive = false;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            CancelQueuedProgrammaticScroll(scroll);
            if (FindVisualAncestor<RepeatButton>(src) is { } repeatBtn)
            {
                if (repeatBtn.Command == ScrollBar.PageUpCommand || repeatBtn.Command == ScrollBar.LineUpCommand)
                {
                    HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: true, metrics: GetViewportMetrics(scroll));
                }
                else if (repeatBtn.Command == ScrollBar.PageDownCommand || repeatBtn.Command == ScrollBar.LineDownCommand)
                {
                    StopFollowRendering();
                    viewportFollow.OnUserDownwardInput(GetViewportMetrics(scroll), isDiscreteInput: true, nowMs: GetMonotonicMs());
                    RestartDiscreteGestureTimer();
                    SyncScrollToLatestButton();
                }
            }
            else if (FindVisualAncestor<Thumb>(src) is not null)
            {
                scrollbarDragActive = true;
                discreteGestureTimer.Stop();
                StopFollowRendering();
            }
        }), handledEventsToo: true);
        chat.AddHandler(Thumb.DragStartedEvent, new DragStartedEventHandler((_, _) =>
        {
            scrollbarDragActive = true;
            touchGestureActive = false;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            CancelQueuedProgrammaticScroll(FindScroll(chat));
            discreteGestureTimer.Stop();
            StopFollowRendering();
        }), handledEventsToo: true);
        chat.AddHandler(Thumb.DragDeltaEvent, new DragDeltaEventHandler((_, e) =>
        {
            var scroll = FindScroll(chat);
            if (scroll is null) return;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            CancelQueuedProgrammaticScroll(scroll);
            var metrics = GetViewportMetrics(scroll);
            if (e.VerticalChange < 0)
            {
                // Immediate upward thumb drag detach (or intra-gesture hysteresis preservation if already Detached & eligible).
                HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: false, metrics: metrics);
            }
            else if (e.VerticalChange > 0)
            {
                StopFollowRendering();
                viewportFollow.OnUserDownwardInput(metrics, isDiscreteInput: false, nowMs: GetMonotonicMs());
                if (viewportFollow.Mode == ChatFollowMode.Detached)
                {
                    CaptureDetachedAnchors(scroll);
                }
                SyncScrollToLatestButton();
            }
        }), handledEventsToo: true);
        chat.AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler((_, _) =>
        {
            scrollbarDragActive = false;
            var metrics = GetViewportMetrics();
            viewportFollow.OnUserGestureEnded(metrics);
            ResumeFollowIfAttachedWithLag(metrics);
            if (viewportFollow.Mode == ChatFollowMode.Detached)
            {
                CaptureDetachedAnchors();
            }
            SyncScrollToLatestButton();
        }), handledEventsToo: true);
        // §5.8 Touch panning / inertia interception BEFORE ScrollViewer consumes native manipulation events,
        // plus cancellation/capture-loss cleanup so touchGestureActive never sticks.
        chat.AddHandler(UIElement.ManipulationStartingEvent, new EventHandler<ManipulationStartingEventArgs>((_, _) =>
        {
            touchGestureActive = true;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            CancelQueuedProgrammaticScroll(FindScroll(chat));
            discreteGestureTimer.Stop();
            StopFollowRendering();
        }), handledEventsToo: true);
        chat.AddHandler(UIElement.ManipulationDeltaEvent, new EventHandler<ManipulationDeltaEventArgs>((_, e) =>
        {
            var scroll = FindScroll(chat);
            if (scroll is null) return;
            touchGestureActive = true;
            lastDirectUserInputTicks = Stopwatch.GetTimestamp();
            CancelQueuedProgrammaticScroll(scroll);
            var metrics = GetViewportMetrics(scroll);
            double dy = e.DeltaManipulation.Translation.Y;
            if (dy > 0.0)
            {
                // Finger moving down scrolls content UP toward older messages -> zero-threshold immediate upward detach.
                HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: false, metrics: metrics);
            }
            else if (dy < 0.0)
            {
                StopFollowRendering();
                viewportFollow.OnUserDownwardInput(metrics, isDiscreteInput: false, nowMs: GetMonotonicMs());
                if (viewportFollow.Mode == ChatFollowMode.Detached)
                {
                    CaptureDetachedAnchors(scroll);
                }
                SyncScrollToLatestButton();
            }
        }), handledEventsToo: true);
        chat.AddHandler(UIElement.ManipulationCompletedEvent, new EventHandler<ManipulationCompletedEventArgs>((_, _) =>
        {
            // Touch inertia runs AFTER LostTouchCapture; always finish the touch/manipulation gesture here.
            ClearStalePointerOrTouchGestures(forceEndUserGesture: true);
        }), handledEventsToo: true);
        chat.LostMouseCapture += (_, _) => ClearStaleScrollbarDrag();
        chat.IsVisibleChanged += (_, _) =>
        {
            if (!chat.IsVisible)
            {
                ClearStalePointerOrTouchGestures(forceEndUserGesture: true);
            }
            NotifyStreamingRowsViewportVisibilityChanged();
        };
        chat.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler(OnTranscriptScrollChanged));

        turnRail.SelectTurnRequested += JumpToTurn;
        turnRail.ToggleBookmarkRequested += ToggleBookmark;

        toastBanner.Child = toastBannerText;
        transcriptHost.Children.Add(chat);
        transcriptHost.Children.Add(turnRail);
        transcriptHost.Children.Add(scrollToLatestButton);
        transcriptHost.Children.Add(toastBanner);
        transcriptHost.SizeChanged += (_, _) => UpdateTranscriptLayoutAndRail();
        body.Children.Add(transcriptHost);

        var splitter = new GridSplitter
        {
            Height = 4,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Background = Ui.Line,
            ResizeDirection = GridResizeDirection.Rows,
            Visibility = Visibility.Collapsed,
        };
        desktopPanel.IsVisibleChanged += (_, _) => splitter.Visibility = desktopPanel.Visibility;
        Grid.SetRow(splitter, 1);
        body.Children.Add(splitter);

        BuildDesktop();
        desktopPanel.Child = desktopRoot;
        desktopPanel.Height = 270;
        Grid.SetRow(desktopPanel, 2);
        body.Children.Add(desktopPanel);

        workspace.Children.Add(body);
        RenderFilterBar(0, 0);
        return root;
    }

    private static Style CreateFlatListBoxItemStyle(bool focusable = true)
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        border.AppendChild(presenter);
        var template = new ControlTemplate(typeof(ListBoxItem)) { VisualTree = border };

        return new Style(typeof(ListBoxItem))
        {
            Setters =
            {
                new Setter(Control.TemplateProperty, template),
                new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
                new Setter(Control.PaddingProperty, new Thickness(0)),
                new Setter(FrameworkElement.MarginProperty, new Thickness(0)),
                new Setter(UIElement.FocusableProperty, focusable),
            },
        };
    }

    private void BuildChatHeaderChrome()
    {
        var titleTemplateBorder = new FrameworkElementFactory(typeof(Border));
        titleTemplateBorder.Name = "TitlePlate";
        titleTemplateBorder.SetValue(Border.BackgroundProperty, Brushes.Transparent);
        titleTemplateBorder.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        titleTemplateBorder.SetValue(Border.PaddingProperty, new Thickness(4, 2, 6, 2));
        titleTemplateBorder.AppendChild(new FrameworkElementFactory(typeof(ContentPresenter)));
        var titleTemplate = new ControlTemplate(typeof(Button)) { VisualTree = titleTemplateBorder };
        var titleHover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        titleHover.Setters.Add(new Setter(Border.BackgroundProperty, Ui.HoverLayer, "TitlePlate"));
        titleTemplate.Triggers.Add(titleHover);

        var titleStack = new StackPanel { Orientation = Orientation.Vertical };
        var titleTop = new DockPanel();
        DockPanel.SetDock(headerHarnessHost, Dock.Left);
        titleTop.Children.Add(headerHarnessHost);
        titleTop.Children.Add(headerTitleText);
        titleStack.Children.Add(titleTop);
        titleStack.Children.Add(headerSubtitleText);

        titleInfoButton.Template = titleTemplate;
        titleInfoButton.Content = titleStack;
        titleInfoButton.HorizontalAlignment = HorizontalAlignment.Left;
        titleInfoButton.VerticalAlignment = VerticalAlignment.Center;
        titleInfoButton.Cursor = Cursors.Hand;
        titleInfoButton.Margin = new Thickness(0);
        titleInfoButton.ToolTip = Strings.ChatTitleInfoTooltip;
        AutomationProperties.SetName(titleInfoButton, Strings.ChatTitleInfoTooltip);
        titleInfoButton.Click += (_, _) => OpenSessionInfoPopover();

        sessionInfoBorder.Effect = new DropShadowEffect
        {
            Color = Colors.Black,
            Opacity = 0.30,
            BlurRadius = 16,
            ShadowDepth = 6,
            Direction = 270,
        };
        sessionInfoPopup.PlacementTarget = titleInfoButton;
        sessionInfoPopup.Child = sessionInfoBorder;

        ApplyHeaderRowLayout(twoRow: false);
    }

    private void ApplyHeaderRowLayout(bool twoRow)
    {
        chatHeaderGrid.Children.Clear();
        chatHeaderGrid.RowDefinitions.Clear();
        chatHeaderGrid.ColumnDefinitions.Clear();

        if (twoRow)
        {
            chatHeaderGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            chatHeaderGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            Grid.SetRow(titleInfoButton, 0);
            Grid.SetColumn(titleInfoButton, 0);
            Grid.SetRow(headerActionsPanel, 1);
            Grid.SetColumn(headerActionsPanel, 0);
            headerActionsPanel.Margin = new Thickness(0, 6, 0, 0);
        }
        else
        {
            chatHeaderGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            chatHeaderGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetRow(titleInfoButton, 0);
            Grid.SetColumn(titleInfoButton, 0);
            Grid.SetRow(headerActionsPanel, 0);
            Grid.SetColumn(headerActionsPanel, 1);
            headerActionsPanel.Margin = new Thickness(12, 0, 0, 0);
        }

        chatHeaderGrid.Children.Add(titleInfoButton);
        chatHeaderGrid.Children.Add(headerActionsPanel);
    }

    private void BuildFindBar()
    {
        Typography.SetNumeralAlignment(findCountText, FontNumeralAlignment.Tabular);

        var row = new DockPanel();
        var closeBtn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconClose, 12), Strings.FindCloseTooltip, () => { CloseFindBar(); return Task.CompletedTask; });
        var nextBtn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconChevronDown, 12), Strings.FindNextTooltip, () => { StepFindMatch(1); return Task.CompletedTask; });
        var prevBtn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconChevronUp, 12), Strings.FindPreviousTooltip, () => { StepFindMatch(-1); return Task.CompletedTask; });
        nextBtn.Margin = new Thickness(2, 0, 2, 0);
        prevBtn.Margin = new Thickness(2, 0, 2, 0);

        DockPanel.SetDock(closeBtn, Dock.Right);
        DockPanel.SetDock(nextBtn, Dock.Right);
        DockPanel.SetDock(prevBtn, Dock.Right);
        DockPanel.SetDock(findIncludeTools, Dock.Right);
        DockPanel.SetDock(findCountText, Dock.Right);

        row.Children.Add(closeBtn);
        row.Children.Add(nextBtn);
        row.Children.Add(prevBtn);
        row.Children.Add(findIncludeTools);
        row.Children.Add(findCountText);

        var placeholder = new TextBlock
        {
            Text = Strings.FindPlaceholder,
            FontSize = 13,
            Foreground = Ui.Muted,
            IsHitTestVisible = false,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(10, 0, 0, 0),
        };
        var inputWrap = new Grid();
        inputWrap.Children.Add(findInput);
        inputWrap.Children.Add(placeholder);
        row.Children.Add(inputWrap);

        findInput.TextChanged += (_, _) =>
        {
            placeholder.Visibility = findInput.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            ClearPendingFindLoadOlder();
            ScheduleFindSearch(navigateToFirst: true, immediate: false, passiveCoalesced: false);
        };
        findInput.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                StepFindMatch(Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? -1 : 1);
            }
            else if (e.Key == Key.Escape)
            {
                e.Handled = true;
                CloseFindBar();
            }
        };
        findIncludeTools.Checked += (_, _) => { ClearPendingFindLoadOlder(); ScheduleFindSearch(navigateToFirst: true, immediate: true, passiveCoalesced: false); };
        findIncludeTools.Unchecked += (_, _) => { ClearPendingFindLoadOlder(); ScheduleFindSearch(navigateToFirst: true, immediate: true, passiveCoalesced: false); };

        var stack = new StackPanel();
        stack.Children.Add(row);
        stack.Children.Add(findLoadOlderButton);
        findBarBorder.Child = stack;
    }

    private void WireComposerInputHandlers()
    {
        TextCompositionManager.AddPreviewTextInputStartHandler(draft, (_, e) => imeComposing = !string.IsNullOrEmpty(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputUpdateHandler(draft, (_, e) => imeComposing = !string.IsNullOrEmpty(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputHandler(draft, (_, _) => imeComposing = false);

        draft.TextChanged += (_, _) =>
        {
            draftPlaceholder.Visibility = draft.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            if (rendering) return;
            drafts[context] = draft.Text;
            UpdateComposerPrimaryAction();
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
                    if (e.Key == Key.Down) { MoveSkillHighlight(1); e.Handled = true; return; }
                    if (e.Key == Key.Up) { MoveSkillHighlight(-1); e.Handled = true; return; }
                    if ((e.Key == Key.Enter || e.Key == Key.Tab) && !e.IsRepeat)
                    {
                        int idx = HighlightedSkillIndex();
                        if (idx >= 0 && idx < visibleSkillMatches.Count)
                        {
                            e.Handled = true;
                            if (CanMutateSkills()) await PickSkillAsync(visibleSkillMatches[idx]);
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
    }

    private void BuildDraftInputBox()
    {
        draftContainer.Background = Ui.Field;
        draftContainer.BorderBrush = Ui.Outline;
        selectedSkillsScroll.Content = selectedSkillsWrap;

        var editorWrap = new Grid();
        editorWrap.Children.Add(draft);
        editorWrap.Children.Add(draftPlaceholder);

        // §5.5 single control row inside composer: left = +, model/effort, settings; right = circular send/interrupt.
        var controlRow = new DockPanel { Margin = new Thickness(2, 4, 2, 0) };
        DockPanel.SetDock(primaryActionButton, Dock.Right);
        controlRow.Children.Add(primaryActionButton);

        var leftControls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        composerAddButton.Margin = new Thickness(0, 0, 6, 0);
        composerSettingsButton.Margin = new Thickness(6, 0, 0, 0);
        leftControls.Children.Add(composerAddButton);
        leftControls.Children.Add(models);
        leftControls.Children.Add(efforts);
        leftControls.Children.Add(composerSettingsButton);
        controlRow.Children.Add(leftControls);

        var inner = new StackPanel();
        inner.Children.Add(selectedSkillsScroll);
        inner.Children.Add(editorWrap);
        inner.Children.Add(controlRow);
        draftContainer.Child = inner;

        draft.GotKeyboardFocus += (_, _) => draftContainer.BorderBrush = Ui.Focus;
        draft.LostKeyboardFocus += (_, _) =>
        {
            imeComposing = false;
            draftContainer.BorderBrush = Ui.Outline;
        };
        draftContainer.MouseLeftButtonDown += (_, e) =>
        {
            if (e.OriginalSource is DependencyObject src &&
                (IsDescendantOf(src, composerAddButton) || IsDescendantOf(src, models) || IsDescendantOf(src, efforts) || IsDescendantOf(src, composerSettingsButton) || IsDescendantOf(src, primaryActionButton)))
            {
                return;
            }
            draft.Focus();
        };
        draftContainer.SizeChanged += (_, _) =>
        {
            if (skillPopup.IsOpen) skillPopupBorder.Width = Math.Max(320, draftContainer.ActualWidth);
        };
    }

    private void BuildDesktop()
    {
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        desktopRoot.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        operate = Ui.Button(Strings.DesktopEnterOperate, async () => { string host = HostId; await Core.Call(new { op = "set_takeover", host_id = host, enabled = !state.Field("desktop").Flag("takeover") }); });
        pair = Ui.Button(Strings.DesktopApprovePairing, async () => await Core.Call(new { op = "approve_pairing", host_id = HostId, pin = state.Field("desktop").Text("pin") }));
        var toolbar = Ui.Row(desktopStatus, pair, operate, Ui.Button(Strings.DesktopFullscreen, () => { ToggleFullscreen(); return Task.CompletedTask; }), Ui.Button(Strings.DesktopClose, CloseDesktop), mute, clipboard);
        toolbar.Background = Ui.Surface;
        desktopRoot.Children.Add(toolbar);
        handoffButton = Ui.Button(Strings.DesktopHandoffButton, HandoffDesktopToAgentAsync);
        desktopAgentStatus.Margin = new Thickness(8, 6, 8, 6);
        desktopAgentTitle.Margin = new Thickness(0, 6, 12, 6);
        desktopAgentTitle.TextTrimming = TextTrimming.CharacterEllipsis;
        desktopAgentTitle.MaxWidth = 360;
        var contextBar = Ui.Row(desktopAgentStatus, desktopAgentTitle, handoffButton);
        contextBar.Background = Ui.Background;
        Grid.SetRow(contextBar, 1);
        desktopRoot.Children.Add(contextBar);
        var surface = new Grid { ClipToBounds = true };
        surface.Children.Add(screen);
        surface.Children.Add(inputSurface);
        Grid.SetRow(surface, 2);
        desktopRoot.Children.Add(surface);
        mute.Checked += (_, _) => media?.Mute(true);
        mute.Unchecked += (_, _) => media?.Mute(false);
        inputSurface.LostKeyboardFocus += (_, _) => LoseInput();
    }

    private async Task Initialize()
    {
        if (syntheticAcceptanceMode) return;
        try
        {
            client = new NativeClient(dataDirectory);
            await client.Call(new { op = "initialize", data_directory = client.DirectoryPath, device_name = Environment.MachineName });
            await Refresh(true);
            await client.Call(new { op = "network_changed", available = NetworkInterface.GetIsNetworkAvailable() });
            if (restoreConnections) await client.Call(new { op = "restore_connection" });
        }
        catch (Exception error) { ShowConnectionError(Strings.InitializeFailedPrefix + error.Message); }
    }

    internal void ApplySyntheticAcceptanceFixture(
        JsonElement snapshotJson,
        JsonElement conversationDeltaJson,
        IReadOnlyList<InboxNotice> notices,
        IReadOnlyList<string> bookmarkedTurnIds,
        string? draftText = null)
    {
        cachedNotices = notices;
        state = snapshotJson.Clone();
        clearedSelectionLock.ReleaseOnNavigation();
        renderedSessionRows.Clear();
        renderedGroupHeaders.Clear();
        sessionSignature = "";
        lastHeaderActionsSignature = "";
        RenderState();
        conversation.Reset();
        conversation.Apply(conversationDeltaJson, expectedResetRevision: snapshotJson.Number("conversation_revision"));
        foreach (string turnId in bookmarkedTurnIds)
        {
            if (!bookmarkStore.IsBookmarked(context, turnId))
            {
                bookmarkStore.Toggle(context, turnId);
            }
        }
        RenderMessages(wasReset: true);
        conversationSync.MarkRendered(conversation.Context, conversation.Revision);
        if (draftText is not null)
        {
            rendering = true;
            try
            {
                draft.Text = draftText;
                draftPlaceholder.Visibility = draft.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            }
            finally { rendering = false; }
            UpdateComposerPrimaryAction();
        }
        UpdateTranscriptLayoutAndRail();
        RenderChatHeaderActions();
        UpdateLayout();
    }

    internal ContextMenu OpenMainChatMoreMenuForAcceptance(out Button anchorButton)
    {
        Activate();
        anchorButton = moreHeaderButton ?? throw new InvalidOperationException("Header More button is not mounted.");
        var menu = BuildMainChatMoreMenu(anchorButton, lastOverflowInboxCount);
        menu.StaysOpen = true;
        menu.IsOpen = true;
        return menu;
    }

    internal void OpenSessionInfoPopoverForAcceptance(out Button anchorButton, out Border popoverBorder)
    {
        Activate();
        sessionInfoPopup.IsOpen = false;
        sessionInfoPopup.StaysOpen = true;
        OpenSessionInfoPopover();
        anchorButton = titleInfoButton;
        popoverBorder = sessionInfoBorder;
    }

    internal void CloseSessionInfoPopoverForAcceptance()
    {
        sessionInfoPopup.IsOpen = false;
        sessionInfoPopup.StaysOpen = false;
    }

    internal IReadOnlyList<SessionRowLayoutMetrics> MeasureSessionRowGeometryForAcceptance()
    {
        var result = new List<SessionRowLayoutMetrics>();
        foreach (object rawItem in sessions.Items)
        {
            if (rawItem is not ListBoxItem { Content: Border { Tag: SessionRowVisualHandles handles } }) continue;
            double colWidth = handles.LinesGrid.ActualWidth;
            if (colWidth <= 0) continue;

            var avatarPos = handles.AvatarBadge.TranslatePoint(new Point(0, 0), handles.RowPlate);
            double avatarTop = avatarPos.Y;
            double avatarRight = avatarPos.X + handles.AvatarBadge.ActualWidth;
            double titleLeft = handles.TitleBlock.TranslatePoint(new Point(0, 0), handles.RowPlate).X;

            double timeRight = 0;
            if (handles.TimeBlock is { ActualWidth: > 0 } tb)
            {
                var p = tb.TranslatePoint(new Point(0, 0), handles.LinesGrid);
                timeRight = p.X + tb.ActualWidth;
            }

            double? hostRight = null;
            double hostWidth = 0, hostMaxWidth = 0;
            string? hostText = null;
            if (handles.HostBlock is { ActualWidth: > 0 } hb)
            {
                var p = hb.TranslatePoint(new Point(0, 0), handles.LinesGrid);
                hostRight = p.X + hb.ActualWidth;
                hostWidth = hb.ActualWidth;
                hostMaxWidth = hb.MaxWidth;
                hostText = hb.Text;
            }

            double? ringLeft = null, ringTop = null;
            double badgeOpacity = 1.0;
            if (ThemeIcons.GetAvatarUnreadBadgeRing(handles.AvatarBadge) is { ActualWidth: > 0 } badgeRing)
            {
                var rp = badgeRing.TranslatePoint(new Point(0, 0), handles.RowPlate);
                ringLeft = rp.X;
                ringTop = rp.Y;
                badgeOpacity = badgeRing.Opacity;
            }

            double iconPlateOpacity = handles.AvatarBadge.Children.Count > 0 && handles.AvatarBadge.Children[0] is UIElement plate
                ? plate.Opacity
                : 1.0;

            double? pillLeft = null, pillTop = null, pillRight = null;
            bool pillColorsValid = false;
            if (ThemeIcons.GetAvatarUnreadBadgePill(handles.AvatarBadge) is { ActualWidth: > 0 } badgePill)
            {
                var pp = badgePill.TranslatePoint(new Point(0, 0), handles.RowPlate);
                pillLeft = pp.X;
                pillTop = pp.Y;
                pillRight = pp.X + badgePill.ActualWidth;
                var label = ThemeIcons.GetAvatarUnreadBadgeText(handles.AvatarBadge);
                pillColorsValid = ReferenceEquals(badgePill.Background, Ui.Link)
                    && label is not null
                    && ReferenceEquals(label.Foreground, Ui.Background);
            }

            bool hasStatusDot = ThemeIcons.GetAvatarStatusDot(handles.AvatarBadge) is not null;
            result.Add(new SessionRowLayoutMetrics(
                handles.SessionId,
                handles.UnreadCount,
                colWidth,
                avatarTop,
                avatarRight,
                titleLeft,
                timeRight,
                hostRight,
                hostWidth,
                hostMaxWidth,
                hostText,
                ringLeft,
                ringTop,
                pillLeft,
                pillTop,
                pillRight,
                pillColorsValid,
                hasStatusDot,
                iconPlateOpacity,
                badgeOpacity));
        }
        return result;
    }

    internal Window CreateInboxWindowForAcceptance() => BuildInboxWindow(out _);

    /// <summary>
    /// §5.7 &amp; §5.8 live WPF verification exercised during <c>--ui-acceptance</c> on Windows CI:
    /// <summary>
    /// §5.7 &amp; §5.8 live WPF verification exercised during <c>--ui-acceptance</c> on Windows CI:
    /// verifies ScrollUnit.Pixel recycling virtualization (>25 recycled rows), active <c>Responding</c>
    /// strict single-grapheme painted frames ({0,1} per frame), smooth follow without self-interruption,
    /// detached 0-physical-pixel anchor stability across streaming + same-ID updates + head-prepend,
    /// row presenter retention, and 19-DIP rounded bubble clipping with full rendered-character containment.
    /// </summary>
    internal async Task VerifyLiveStreamingAndViewportInvariantsForAcceptanceAsync()
    {
        // Windows Server 2025 CI runners default SystemParameters.ClientAreaAnimation = false (Reduced Motion),
        // which would immediately flush streaming & snap smooth follow without exercising live pacing frames.
        // Force normal motion during the active pacing/smooth-follow phases, then verify Reduced Motion explicitly.
        bool? previousReducedMotionOverride = Ui.PreferReducedMotionOverrideForTests;
        try
        {
            Ui.PreferReducedMotionOverrideForTests = false;
            Console.WriteLine(
                $"[ui-acceptance] Live §5.7/§5.8 check start (ClientAreaAnimation={SystemParameters.ClientAreaAnimation}, DpiScaleY={GetDpiScaleY():F2})");
            await VerifyLiveStreamingAndViewportInvariantsCoreAsync();
        }
        finally
        {
            Ui.PreferReducedMotionOverrideForTests = previousReducedMotionOverride;
        }
    }

    private async Task VerifyLiveStreamingAndViewportInvariantsCoreAsync()
    {
        if (VirtualizingPanel.GetScrollUnit(chat) != ScrollUnit.Pixel)
            throw new InvalidOperationException("Chat ListBox must use ScrollUnit.Pixel measured DIP scrolling.");
        if (VirtualizingPanel.GetVirtualizationMode(chat) != VirtualizationMode.Recycling)
            throw new InvalidOperationException("Chat ListBox must retain Recycling virtualization.");

        var scroll = FindScroll(chat) ?? throw new InvalidOperationException("Chat ScrollViewer not found.");
        string ctx = conversation.Context;
        long nextRev = conversation.Revision + 1;

        // 1. Populate >35 rows to force real WPF VirtualizingStackPanel container recycling.
        var extraItems = new List<object>();
        for (int i = 0; i < 16; i++)
        {
            extraItems.Add(new
            {
                id = $"rec-u-{i}",
                role = "User",
                intermediate = false,
                blocks = new[] { new { Text = new { text = $"Recycled viewport question {i}: verifying pixel virtualization and zero drift." } } },
            });
            extraItems.Add(new
            {
                id = $"rec-a-{i}",
                role = "Assistant",
                intermediate = false,
                blocks = new[] { new { Text = new { text = $"Recycled viewport answer {i}: multiple words so each bubble has non-trivial measured DIP height." } } },
            });
        }
        using (var bulkDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[] { new { at = conversation.Items.Count, remove = 0, items = extraItems } },
        }))
        {
            conversation.Apply(bulkDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        AlignToRealBottomAtomic();
        chat.UpdateLayout();
        if (messages.Count < 35 || scroll.ScrollableHeight <= 400)
            throw new InvalidOperationException($"Expected recycled scrollable transcript (count={messages.Count}, scrollable={scroll.ScrollableHeight:F1}).");
        // Verify genuine container recycling: row 0 must be virtualized out while scrolled to the bottom.
        if (chat.ItemContainerGenerator.ContainerFromIndex(0) is not null)
            throw new InvalidOperationException("Expected VirtualizingStackPanel recycling to virtualize offscreen row 0.");

        // 2. Switch snapshot into ACTIVE response_phase = "Responding" so live single-grapheme reveal runs!
        string activeSnapJson = state.Raw().Replace("\"response_phase\":\"Idle\"", "\"response_phase\":\"Responding\"", StringComparison.Ordinal)
            .Replace("\"response_phase\": \"Idle\"", "\"response_phase\": \"Responding\"", StringComparison.Ordinal);
        using (var activeStateDoc = JsonDocument.Parse(activeSnapJson))
        {
            state = activeStateDoc.RootElement.Clone();
            RenderState();
        }

        // 3. Append a brand-new active streaming assistant row while ATTACHED and verify real painted frames:
        //    - Measure ACTUAL displayed FlowDocument text AFTER editor update: grapheme delta strictly in {0, 1}.
        //    - Verify intermediate streaming bubble containment across all paragraphs & editors.
        //    - Verify smooth attached follow advances monotonically, actually catches up, and stops rendering on arrival!
        string streamText0 = "Live e\u0301 \ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67\u200d\ud83d\udc66 \ud83c\udde8\ud83c\uddf3\nLine two grows\nLine three";
        string longUrl = "https://example.invalid/super/long/unbroken/streaming/segment/abcdefghijklmnopqrstuvwxyz0123456789/verify";
        string streamText1 = streamText0 + "\n" + longUrl;
        string streamText2 = streamText1 + "\n\n```csharp\nvar bounded = \"never_overflows_19_dip_rounded_bubble_on_windows_wpf\";\n```";
        string streamText3 = streamText2 + "\n\nDetached streaming append while reading history.";

        static int CountVisibleGraphemes(string s)
        {
            if (string.IsNullOrEmpty(s)) return 0;
            string visibleOnly = s.Replace("\r", "", StringComparison.Ordinal).Replace("\n", "", StringComparison.Ordinal);
            if (visibleOnly.Length == 0) return 0;
            int n = 0, i = 0;
            var span = visibleOnly.AsSpan();
            while (i < span.Length)
            {
                int step = StringInfo.GetNextTextElementLength(span[i..]);
                i += step > 0 ? step : 1;
                n++;
            }
            return n;
        }

        void AssertRowBubbleContainment(int rowIdx, string phase)
        {
            chat.UpdateLayout();
            if (chat.ItemContainerGenerator.ContainerFromIndex(rowIdx) is not ListBoxItem container)
                throw new InvalidOperationException($"{phase}: container not realized at idx={rowIdx}.");
            ChatItemControl? itemControl = FindVisualChild<ChatItemControl>(container);
            Border? bubble = itemControl?.ActiveBubbleForAcceptance;
            if (bubble is null)
                throw new InvalidOperationException($"{phase}: assistant bubble missing.");
            if (!bubble.ClipToBounds || bubble.Clip is not RectangleGeometry rg || Math.Abs(rg.RadiusX - 19.0) > 0.05 || Math.Abs(rg.RadiusY - 19.0) > 0.05)
                throw new InvalidOperationException($"{phase}: assistant bubble must apply true 19-DIP RectangleGeometry clip.");
            if (bubble.ActualWidth > timelineMetrics.AssistantBubbleMaxWidth + 0.5)
                throw new InvalidOperationException($"{phase}: assistant bubble width {bubble.ActualWidth:F1} exceeded max {timelineMetrics.AssistantBubbleMaxWidth:F1}.");
            var editors = itemControl!.StreamingEditorsForAcceptance;
            if (editors.Count == 0)
                throw new InvalidOperationException($"{phase}: no RichTextBox editors mounted inside assistant bubble.");
            foreach (var rtb in editors)
            {
                var rtbTopLeft = rtb.TranslatePoint(new Point(0, 0), bubble);
                if (rtbTopLeft.X < -0.5 || rtbTopLeft.Y < -0.5
                    || rtbTopLeft.X + rtb.ActualWidth > bubble.ActualWidth + 0.5
                    || rtbTopLeft.Y + rtb.ActualHeight > bubble.ActualHeight + 0.5)
                {
                    throw new InvalidOperationException(
                        $"{phase}: RichTextBox overflowed bubble bounds: rtb=({rtbTopLeft.X:F1},{rtbTopLeft.Y:F1},{rtb.ActualWidth:F1}x{rtb.ActualHeight:F1}) vs bubble=({bubble.ActualWidth:F1}x{bubble.ActualHeight:F1}).");
                }
                foreach (var block in rtb.Document.Blocks)
                {
                    var bStart = block.ContentStart.GetCharacterRect(LogicalDirection.Forward);
                    var bEnd = block.ContentEnd.GetCharacterRect(LogicalDirection.Backward);
                    if (!bStart.IsEmpty && (rtbTopLeft.X + bStart.Left < -0.5 || rtbTopLeft.Y + bStart.Top < -0.5 || rtbTopLeft.X + bStart.Right > bubble.ActualWidth + 0.5))
                        throw new InvalidOperationException($"{phase}: rendered block start escaped bubble: {bStart}");
                    if (!bEnd.IsEmpty && (rtbTopLeft.X + bEnd.Right > bubble.ActualWidth + 0.5 || rtbTopLeft.Y + bEnd.Bottom > bubble.ActualHeight + 0.5))
                        throw new InvalidOperationException($"{phase}: rendered block end overflowed bubble: {bEnd} vs {bubble.ActualWidth:F1}x{bubble.ActualHeight:F1}");
                }
            }
        }

        double offsetBeforeAppend = scroll.VerticalOffset;
        nextRev++;
        using (var appendDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count,
                    remove = 0,
                    items = new[]
                    {
                        new { id = "s-stream-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = streamText0 } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(appendDoc.RootElement);
            RenderMessages(wasReset: false);
        }

        var retainedRow = messages[^1];
        if (retainedRow.Id != "s-stream-live" || !retainedRow.IsActivelyStreaming)
            throw new InvalidOperationException("Appended trailing assistant row must be actively streaming in Responding phase.");

        var pacerDeltas = new List<int>();
        var displayedDeltas = new List<int>();
        var codeBodyDisplayedDeltas = new List<int>();
        var scrollSamples = new List<(double Offset, double Scrollable, double Distance)>();
        int prevPacerGraphemes = retainedRow.Pacer.RevealedGraphemes;
        int prevDisplayedGraphemes = 0;
        bool inCodeFencePhase = false;
        bool codeBodyStarted = false;
        double prevStreamingBubbleHeight = 0.0;
        int checkedStreamingFrames = 0;
        string? streamingContainmentFailure = null;
        retainedRow.OnDisplayedTextUpdatedForAcceptance = displayedText =>
        {
            int curPacer = retainedRow.Pacer.RevealedGraphemes;
            pacerDeltas.Add(curPacer - prevPacerGraphemes);
            prevPacerGraphemes = curPacer;

            int cur = CountVisibleGraphemes(displayedText);
            int delta = cur - prevDisplayedGraphemes;
            prevDisplayedGraphemes = cur;
            if (!inCodeFencePhase)
            {
                displayedDeltas.Add(delta);
            }
            else
            {
                // Gate strictly on completion of the fence-opener header line ("```csharp\n") so EVERY
                // code-body grapheme starting from the very first character ('v') is checked for {0, 1}.
                if (!codeBodyStarted && retainedRow.Pacer.VisibleText.Contains("```csharp\n", StringComparison.Ordinal))
                {
                    codeBodyStarted = true;
                }
                if (codeBodyStarted)
                {
                    codeBodyDisplayedDeltas.Add(delta);
                }
            }
            scrollSamples.Add((scroll.VerticalOffset, scroll.ScrollableHeight, Math.Max(0.0, scroll.ScrollableHeight - scroll.VerticalOffset)));
            if (streamingContainmentFailure is null)
            {
                try
                {
                    if (!inCodeFencePhase
                        && chat.ItemContainerGenerator.ContainerFromIndex(messages.Count - 1) is ListBoxItem liveContainer
                        && FindVisualChild<ChatItemControl>(liveContainer)?.ActiveBubbleForAcceptance is { } liveBubble
                        && liveBubble.ActualHeight > 0.0)
                    {
                        if (prevStreamingBubbleHeight > 0.0 && liveBubble.ActualHeight < prevStreamingBubbleHeight - 0.5)
                        {
                            throw new InvalidOperationException(
                                $"Streaming bubble shrank on frame {checkedStreamingFrames}: {prevStreamingBubbleHeight:F2} -> {liveBubble.ActualHeight:F2}.");
                        }
                        prevStreamingBubbleHeight = Math.Max(prevStreamingBubbleHeight, liveBubble.ActualHeight);
                    }
                    if (cur > 0)
                    {
                        AssertRowBubbleContainment(messages.Count - 1, $"streaming-frame-{checkedStreamingFrames}");
                        checkedStreamingFrames++;
                    }
                }
                catch (Exception ex)
                {
                    streamingContainmentFailure = ex.Message;
                }
            }
        };
        // Wait for live WPF CompositionTarget.Rendering frames (handles variable software-renderer cadence on CI).
        for (int waitStep = 0; waitStep < 60 && (displayedDeltas.Count < 8 || checkedStreamingFrames < 4) && retainedRow.Pacer.PendingSafeGraphemes > 0; waitStep++)
        {
            await Task.Delay(25);
        }

        if (streamingContainmentFailure is not null)
            throw new InvalidOperationException($"Per-frame active streaming bubble containment failed: {streamingContainmentFailure}");
        if (displayedDeltas.Count < 3 || displayedDeltas.Any(d => d is not (0 or 1)) || displayedDeltas.Sum() < 2 || checkedStreamingFrames < 2)
        {
            throw new InvalidOperationException(
                $"Expected active WPF FlowDocument displayed deltas strictly in {{0,1}} with per-frame containment "
                + $"(frames={displayedDeltas.Count}, sum={displayedDeltas.Sum()}, checkedFrames={checkedStreamingFrames}, "
                + $"pacerFrames={pacerDeltas.Count}, preferReducedMotion={Ui.PreferReducedMotion}, "
                + $"clientAreaAnim={SystemParameters.ClientAreaAnimation}, pending={retainedRow.Pacer.PendingSafeGraphemes}, "
                + $"revealed={retainedRow.Pacer.RevealedGraphemes}, rowVisible={IsChatRowVisible(retainedRow)}).");
        }
        if (pacerDeltas.Any(d => d is not (0 or 1)))
            throw new InvalidOperationException($"Pacer grapheme delta exceeded {{0, 1}}: [{string.Join(",", pacerDeltas)}].");
        if (viewportFollow.Mode != ChatFollowMode.Attached)
            throw new InvalidOperationException("Smooth attached follow must not self-interrupt during queued WPF ScrollChanged.");
        // Assert monotonic non-decreasing smooth-follow progression across ALL sampled frames
        // (while distinguishing WPF VirtualizingStackPanel offscreen-cache estimate re-basing where
        // ScrollableHeight & VerticalOffset shift identically and DistanceToBottom never regresses).
        void AssertScrollSamplesMonotonic(string phase)
        {
            for (int sIdx = 1; sIdx < scrollSamples.Count; sIdx++)
            {
                var prev = scrollSamples[sIdx - 1];
                var cur = scrollSamples[sIdx];
                double dOffset = cur.Offset - prev.Offset;
                double dScrollable = cur.Scrollable - prev.Scrollable;
                if (dOffset < -0.05)
                {
                    bool offscreenEstimateRebase = dScrollable < -0.05
                        && cur.Distance <= prev.Distance + 0.05
                        && Math.Abs(dOffset - dScrollable) <= 0.5;
                    if (!offscreenEstimateRebase)
                    {
                        throw new InvalidOperationException(
                            $"{phase}: Smooth follow moved backward at sample {sIdx}: offset {prev.Offset:F2} -> {cur.Offset:F2} "
                            + $"(scrollable {prev.Scrollable:F2} -> {cur.Scrollable:F2}, dist {prev.Distance:F2} -> {cur.Distance:F2}).");
                    }
                }
            }
        }
        AssertScrollSamplesMonotonic("initial-streaming");
        if (scroll.VerticalOffset < offsetBeforeAppend - 0.5)
            throw new InvalidOperationException("Smooth attached follow regressed behind initial offset.");

        // Wait for streamText0 (~38 graphemes) to finish revealing and for smooth attached follow to arrive & stop rendering!
        for (int waitStep = 0; waitStep < 140 && (retainedRow.Pacer.PendingSafeGraphemes > 0 || followRenderingSubscribed); waitStep++)
        {
            await Task.Delay(30);
        }
        chat.UpdateLayout();
        if (retainedRow.Pacer.PendingSafeGraphemes != 0)
            throw new InvalidOperationException($"Expected short streaming message to finish reveal (remaining={retainedRow.Pacer.PendingSafeGraphemes}).");
        {
            double rem = Math.Max(0, scroll.ScrollableHeight - scroll.VerticalOffset);
            if (rem > ChatViewportFollowController.ArrivalToleranceDip(GetDpiScaleY()) + 0.5 || followRenderingSubscribed)
                throw new InvalidOperationException($"Smooth attached follow did not arrive cleanly and stop rendering (rem={rem:F2}, active={followRenderingSubscribed}).");
            if (scroll.VerticalOffset <= offsetBeforeAppend + 1.0)
                throw new InvalidOperationException($"Expected smooth attached follow to advance viewport as multiline streaming row grew ({offsetBeforeAppend:F2} -> {scroll.VerticalOffset:F2}).");
        }

        // Keep per-frame containment hook ACTIVE through the unbroken long-URL streaming phase!
        int framesBeforeLongUrl = checkedStreamingFrames;
        nextRev++;
        using (var urlUpdateDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count - 1,
                    remove = 1,
                    items = new[]
                    {
                        new { id = "s-stream-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = streamText1 } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(urlUpdateDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        for (int waitStep = 0; waitStep < 260 && retainedRow.Pacer.PendingSafeGraphemes > 0; waitStep++)
        {
            await Task.Delay(30);
        }
        if (retainedRow.Pacer.PendingSafeGraphemes != 0)
            throw new InvalidOperationException($"Expected long-URL streaming phase to drain safe backlog (remaining={retainedRow.Pacer.PendingSafeGraphemes}).");
        if (streamingContainmentFailure is not null)
            throw new InvalidOperationException($"Per-frame long-URL streaming containment failed: {streamingContainmentFailure}");
        if (checkedStreamingFrames <= framesBeforeLongUrl + 5)
            throw new InvalidOperationException($"Expected per-frame containment checks across unbroken long-URL streaming (before={framesBeforeLongUrl}, after={checkedStreamingFrames}).");

        // Keep per-frame containment hook ACTIVE through the entire visible fenced-code streaming phase too!
        inCodeFencePhase = true;
        int framesBeforeCodeFence = checkedStreamingFrames;
        nextRev++;
        using (var codeUpdateDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count - 1,
                    remove = 1,
                    items = new[]
                    {
                        new { id = "s-stream-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = streamText2 } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(codeUpdateDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        for (int waitStep = 0; waitStep < 260 && retainedRow.Pacer.PendingSafeGraphemes > 0; waitStep++)
        {
            await Task.Delay(30);
        }
        retainedRow.OnDisplayedTextUpdatedForAcceptance = null;
        if (retainedRow.Pacer.PendingSafeGraphemes != 0)
            throw new InvalidOperationException($"Expected fenced-code streaming phase to drain safe backlog (remaining={retainedRow.Pacer.PendingSafeGraphemes}).");
        if (streamingContainmentFailure is not null)
            throw new InvalidOperationException($"Per-frame fenced-code streaming containment failed: {streamingContainmentFailure}");
        if (checkedStreamingFrames <= framesBeforeCodeFence + 20)
            throw new InvalidOperationException($"Expected per-frame containment checks across full visible fenced-code body (before={framesBeforeCodeFence}, after={checkedStreamingFrames}).");
        if (pacerDeltas.Any(d => d is not (0 or 1)))
            throw new InvalidOperationException("Pacer grapheme delta exceeded {0, 1} during long-URL or fenced-code streaming.");
        if (displayedDeltas.Any(d => d is not (0 or 1)))
            throw new InvalidOperationException("Active WPF FlowDocument visible grapheme delta exceeded {0, 1} during multiline or long-URL streaming.");
        if (!codeBodyStarted || codeBodyDisplayedDeltas.Count < 10 || codeBodyDisplayedDeltas.Any(d => d is not (0 or 1)))
            throw new InvalidOperationException($"Active WPF FlowDocument code-body grapheme delta failed (started={codeBodyStarted}, frames={codeBodyDisplayedDeltas.Count}).");
        AssertScrollSamplesMonotonic("full-streaming-multiline-url-code");

        // 4. Detach mid-transcript, capture anchor, and assert 0 physical px drift after EVERY single mutation
        //    (same-ID streaming update, head prepend 1, head prepend 2, structural same-context reset, and Idle flush).
        double detachOffset = Math.Max(120.0, scroll.ScrollableHeight * 0.45);
        ApplyProgrammaticVerticalOffset(scroll, detachOffset);
        chat.UpdateLayout();
        HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: true, metrics: GetViewportMetrics(scroll));
        for (int waitStep = 0; waitStep < 15 && viewportFollow.UserGestureActive; waitStep++)
        {
            await Task.Delay(25);
        }
        if (viewportFollow.UserGestureActive)
            throw new InvalidOperationException("Discrete upward detach left UserGestureActive stuck true after 80 ms.");
        var anchor = CaptureDetachedAnchors(scroll) ?? throw new InvalidOperationException("Failed to capture detached anchor.");
        if (viewportFollow.Mode != ChatFollowMode.Detached || scrollToLatestButton.Visibility != Visibility.Visible)
            throw new InvalidOperationException("Expected Detached mode with visible scroll-to-latest pill.");

        void AssertZeroPhysicalDrift(string stepName)
        {
            if (viewportFollow.Mode != ChatFollowMode.Detached)
                throw new InvalidOperationException($"{stepName}: passive mutation must NEVER reattach Detached mode.");
            int aIdx = FindRowIndexById(anchor.RowId);
            if (aIdx < 0 || chat.ItemContainerGenerator.ContainerFromIndex(aIdx) is not FrameworkElement aContainer)
                throw new InvalidOperationException($"{stepName}: detached anchor container lost.");
            double curTopY = aContainer.TranslatePoint(new Point(0, 0), scroll).Y;
            double driftPx = Math.Abs(curTopY - anchor.SignedViewportY) * GetDpiScaleY();
            if (driftPx >= 0.5)
                throw new InvalidOperationException($"{stepName}: detached anchor drifted by {driftPx:F2} physical px (expected 0 px).");
        }

        nextRev++;
        using (var updateDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count - 1,
                    remove = 1,
                    items = new[]
                    {
                        new { id = "s-stream-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = streamText3 } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(updateDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        if (!ReferenceEquals(retainedRow, messages[^1]))
            throw new InvalidOperationException("Same-ID streaming update must retain ChatRow presenter in place.");
        AssertZeroPhysicalDrift("after-same-id-stream-update");

        for (int p = 1; p <= 2; p++)
        {
            nextRev++;
            using (var prependDoc = JsonSerializer.SerializeToDocument(new
            {
                context = ctx,
                revision = nextRev,
                reset = false,
                edits = new[]
                {
                    new
                    {
                        at = 0,
                        remove = 0,
                        items = new[]
                        {
                            new { id = $"pre-{p}-u", role = "User", intermediate = false, blocks = new[] { new { Text = new { text = $"Prepended older user message {p}" } } } },
                            new { id = $"pre-{p}-a", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = $"Prepended older assistant reply {p} with multiple lines to shift content extent downward." } } } },
                        },
                    },
                },
            }))
            {
                conversation.Apply(prependDoc.RootElement);
                RenderMessages(wasReset: false);
            }
            AssertZeroPhysicalDrift($"after-prepend-{p}");
        }

        // Exercise structural same-context reset reconciliation while Detached (remove a non-anchor older row AND insert a
        // new non-anchor row so RenderMessages takes the general in-place reconciliation branch, not prefixIdsMatch!).
        var anchorRowBeforeReset = messages[FindRowIndexById(anchor.RowId)];
        var resetItems = new List<object>();
        foreach (var existing in conversation.Items)
        {
            string existingId = existing.Text("id");
            if (existingId == "pre-2-u") continue; // Remove a non-anchor older row to force non-prefix structural splice
            if (existingId == "s-stream-live")
            {
                resetItems.Add(new
                {
                    id = "reset-inserted-note",
                    role = "Assistant",
                    intermediate = false,
                    blocks = new[] { new { Text = new { text = "Structurally inserted row during same-context reset reconciliation." } } },
                });
            }
            resetItems.Add(existing);
        }
        nextRev++;
        using (var resetDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = true,
            edits = new[] { new { at = 0, remove = 0, items = resetItems } },
        }))
        {
            conversation.Apply(resetDoc.RootElement);
            RenderMessages(wasReset: true);
        }
        if (FindRowIndexById("pre-2-u") != -1 || FindRowIndexById("reset-inserted-note") < 0)
            throw new InvalidOperationException("Structural same-context reset did not apply removal/insertion.");
        if (!ReferenceEquals(anchorRowBeforeReset, messages[FindRowIndexById(anchor.RowId)])
            || !ReferenceEquals(retainedRow, messages[^1]))
        {
            throw new InvalidOperationException("Same-context reset must retain existing ChatRow presenters in place without clearing collection.");
        }
        AssertZeroPhysicalDrift("after-same-context-reset");

        // 5. Transition response_phase -> "Idle" (immediate 100% flush), verify smooth arrival, and check finalized bubble containment.
        string idleSnapJson = state.Raw().Replace("\"response_phase\":\"Responding\"", "\"response_phase\":\"Idle\"", StringComparison.Ordinal)
            .Replace("\"response_phase\": \"Responding\"", "\"response_phase\": \"Idle\"", StringComparison.Ordinal);
        using (var idleStateDoc = JsonDocument.Parse(idleSnapJson))
        {
            state = idleStateDoc.RootElement.Clone();
            RenderState();
        }
        if (retainedRow.IsActivelyStreaming || retainedRow.Pacer.VisibleText != streamText3)
            throw new InvalidOperationException("Transitioning to Idle must flush 100% of authoritative streaming text immediately.");
        AssertZeroPhysicalDrift("after-idle-flush");

        ExecuteExplicitReturnToLatest();
        AlignToRealBottomAtomic();
        if (followRenderingSubscribed || Math.Max(0, scroll.ScrollableHeight - scroll.VerticalOffset) > ChatViewportFollowController.ArrivalToleranceDip(GetDpiScaleY()) + 0.05)
            throw new InvalidOperationException("Explicit return arrival must settle within 0.5 px and stop rendering.");
        AssertRowBubbleContainment(FindRowIndexById("s-stream-live"), "after-finalized-return");

        // 6. Live WPF B-3 verification (Selection & Reduced Motion on active streaming "AB🇨" never expose lone 🇨
        //    in RichTextBox FlowDocument, and disabling Reduced Motion + appending "🇳!" advances strictly +1 to "AB🇨🇳")
        //    and live WPF N-1 verification (accessible Hyperlink for https vs plain Run fallback for javascript:).
        using (var activeAgainDoc = JsonDocument.Parse(activeSnapJson))
        {
            state = activeAgainDoc.RootElement.Clone();
            RenderState();
        }
        Ui.PreferReducedMotionOverrideForTests = true;
        nextRev++;
        using (var b3InitDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count,
                    remove = 0,
                    items = new[]
                    {
                        new { id = "s-b3-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = "AB\ud83c\udde8" } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(b3InitDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        AlignToRealBottomAtomic();
        chat.UpdateLayout();
        await Task.Delay(40);
        var b3Row = messages[^1];
        if (b3Row.Id != "s-b3-live" || !b3Row.IsActivelyStreaming || b3Row.Pacer.RevealedGraphemes != 2)
            throw new InvalidOperationException($"B-3 live Reduced Motion active streaming row cursor expected 2 (got {b3Row.Pacer.RevealedGraphemes}).");
        string ReadRowFlowText(int idx)
        {
            chat.UpdateLayout();
            if (chat.ItemContainerGenerator.ContainerFromIndex(idx) is not ListBoxItem c)
                throw new InvalidOperationException($"Row container missing at idx={idx}.");
            var ctrl = FindVisualChild<ChatItemControl>(c) ?? throw new InvalidOperationException($"ChatItemControl missing at idx={idx}.");
            var sb = new System.Text.StringBuilder();
            foreach (var rtb in ctrl.StreamingEditorsForAcceptance)
            {
                sb.Append(new TextRange(rtb.Document.ContentStart, rtb.Document.ContentEnd).Text.TrimEnd('\r', '\n'));
            }
            return sb.ToString();
        }
        string b3RmText = ReadRowFlowText(messages.Count - 1);
        if (b3RmText != "AB")
            throw new InvalidOperationException($"B-3 live WPF FlowDocument under Reduced Motion exposed incomplete cluster: '{b3RmText}'.");

        // Switch Reduced Motion OFF, trigger REAL WPF RichTextBox selection on active AB🇨
        // (must keep strictly "AB" & cursor=2), then clear selection and append 🇳! -> must reveal 🇨🇳 as strictly +1!
        Ui.PreferReducedMotionOverrideForTests = false;
        b3Row.Pacer.SetReducedMotion(false);
        if (chat.ItemContainerGenerator.ContainerFromIndex(messages.Count - 1) is not ListBoxItem b3Container
            || FindVisualChild<ChatItemControl>(b3Container) is not { } b3Ctrl
            || b3Ctrl.StreamingEditorsForAcceptance.Count == 0)
        {
            throw new InvalidOperationException("B-3 live RichTextBox missing.");
        }
        var b3Editor = b3Ctrl.StreamingEditorsForAcceptance[0];
        b3Editor.Selection.Select(b3Editor.Document.ContentStart, b3Editor.Document.ContentEnd);
        if (!b3Row.Pacer.SelectionActive || b3Row.Pacer.RevealedGraphemes != 2 || ReadRowFlowText(messages.Count - 1) != "AB")
            throw new InvalidOperationException($"B-3 live WPF selection on active AB🇨 exposed lone 🇨 or miscounted cursor (sel={b3Row.Pacer.SelectionActive}, cur={b3Row.Pacer.RevealedGraphemes}).");
        b3Editor.Selection.Select(b3Editor.Document.ContentStart, b3Editor.Document.ContentStart);
        if (b3Row.Pacer.SelectionActive)
            throw new InvalidOperationException("B-3 clearing WPF RichTextBox selection did not end pacer selection pause.");

        var b3StepDeltas = new List<int>();
        int b3PrevCur = b3Row.Pacer.RevealedGraphemes;
        b3Row.OnDisplayedTextUpdatedForAcceptance = _ =>
        {
            int cur = b3Row.Pacer.RevealedGraphemes;
            b3StepDeltas.Add(cur - b3PrevCur);
            b3PrevCur = cur;
        };
        nextRev++;
        using (var b3AppendDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count - 1,
                    remove = 1,
                    items = new[]
                    {
                        new { id = "s-b3-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = "AB\ud83c\udde8\ud83c\uddf3!" } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(b3AppendDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        for (int w = 0; w < 80 && b3Row.Pacer.PendingSafeGraphemes > 0; w++)
        {
            await Task.Delay(25);
        }
        b3Row.OnDisplayedTextUpdatedForAcceptance = null;
        string b3AfterFlagText = ReadRowFlowText(messages.Count - 1);
        if (b3AfterFlagText != "AB\ud83c\udde8\ud83c\uddf3!" || b3StepDeltas.Any(d => d is not (0 or 1)) || b3StepDeltas.Sum() != 2)
            throw new InvalidOperationException($"B-3 live WPF post-selection 🇳! append failed (text='{b3AfterFlagText}', deltas=[{string.Join(",", b3StepDeltas)}]).");

        // Finalize and verify N-1 accessible WPF Hyperlink vs non-allowed scheme plain Run fallback!
        ExecuteExplicitReturnToLatest();
        AlignToRealBottomAtomic();
        using (var idleFinalDoc = JsonDocument.Parse(idleSnapJson))
        {
            state = idleFinalDoc.RootElement.Clone();
            RenderState();
        }
        nextRev++;
        using (var linkDoc = JsonSerializer.SerializeToDocument(new
        {
            context = ctx,
            revision = nextRev,
            reset = false,
            edits = new[]
            {
                new
                {
                    at = conversation.Items.Count,
                    remove = 0,
                    items = new[]
                    {
                        new { id = "s-link-live", role = "Assistant", intermediate = false, blocks = new[] { new { Text = new { text = "See [Kite Docs](https://kite.invalid/docs) and [Unsafe](javascript:alert(1))." } } } },
                    },
                },
            },
        }))
        {
            conversation.Apply(linkDoc.RootElement);
            RenderMessages(wasReset: false);
        }
        AlignToRealBottomAtomic();
        AssertRowBubbleContainment(messages.Count - 1, "n1-accessible-links");
        if (chat.ItemContainerGenerator.ContainerFromIndex(messages.Count - 1) is not ListBoxItem linkContainer
            || FindVisualChild<ChatItemControl>(linkContainer) is not { } linkCtrl)
        {
            throw new InvalidOperationException("N-1 link acceptance row container missing.");
        }
        var hyperlinks = linkCtrl.StreamingEditorsForAcceptance
            .SelectMany(e => e.Document.Blocks.OfType<Paragraph>())
            .SelectMany(p => p.Inlines.OfType<Hyperlink>())
            .ToList();
        if (hyperlinks.Count != 1
            || hyperlinks[0].NavigateUri?.AbsoluteUri != "https://kite.invalid/docs"
            || !string.Equals(hyperlinks[0].ToolTip as string, "https://kite.invalid/docs", StringComparison.Ordinal)
            || hyperlinks[0].ContextMenu is null
            || hyperlinks[0].ContextMenu.Items.Count != 2)
        {
            throw new InvalidOperationException($"N-1 expected 1 accessible https Hyperlink with tooltip & 2-item context menu (got count={hyperlinks.Count}).");
        }
        string linkRowText = ReadRowFlowText(messages.Count - 1);
        if (!linkRowText.Contains("Unsafe (javascript:alert(1))", StringComparison.Ordinal))
            throw new InvalidOperationException($"N-1 expected readable non-clickable fallback for javascript: link (got '{linkRowText}').");

        Console.WriteLine(
            $"[ui-acceptance] Live §5.7/§5.8 check PASS (pacerFrames={pacerDeltas.Count}, visibleFrames={displayedDeltas.Count}, codeFrames={codeBodyDisplayedDeltas.Count}, containmentFrames={checkedStreamingFrames})");
    }

    private static T? FindVisualAncestor<T>(DependencyObject? child) where T : DependencyObject
    {
        var cur = child;
        while (cur is not null)
        {
            if (cur is T match) return match;
            cur = VisualTreeHelper.GetParent(cur);
        }
        return null;
    }

    private static T? FindVisualChild<T>(DependencyObject root) where T : DependencyObject
    {
        int count = VisualTreeHelper.GetChildrenCount(root);
        for (int i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T match) return match;
            var nested = FindVisualChild<T>(child);
            if (nested is not null) return nested;
        }
        return null;
    }

    private async Task Safe(object command)
    {
        _ = await TrySafeAsync(command);
    }

    private async Task<bool> TrySafeAsync(object command)
    {
        try
        {
            await Core.Call(command);
            return true;
        }
        catch (Exception error)
        {
            if (!closing) ShowConnectionError(error.Message);
            return false;
        }
    }

    private void ShowConnectionError(string message)
    {
        connectionBannerText.Text = message;
        connectionBannerText.Foreground = Ui.Error;
        connectionBanner.Visibility = Visibility.Visible;
    }

    private void ShowToast(string message)
    {
        if (string.IsNullOrWhiteSpace(message) || closing) return;
        toastBannerText.Text = message;
        toastBanner.Visibility = Visibility.Visible;
        toastTimer.Stop();
        toastTimer.Start();
    }

    private WorkspaceSessionKey? EffectiveSelectedSessionKey()
    {
        if (clearedSelectionLock.IsActive) return null;
        var coreKey = new WorkspaceSessionKey(HostId, SessionId);
        return coreKey.IsValid ? coreKey : null;
    }

    private bool IsCurrentSelectionCleared() => clearedSelectionLock.IsActive;

    private SessionListFilterCriteria CurrentSessionListCriteria() => new(
        ShowArchived: showArchivedSessions,
        Filter: activeSessionFilter,
        ProviderFilter: activeProviderFilter,
        Query: sessionSearch.Text.Trim(),
        GroupByProject: groupByProjectEnabled);

    private bool EffectiveSessionArchived(string hostId, JsonElement session) =>
        archiveCoordinator.EffectiveArchived(
            new WorkspaceSessionKey(hostId, session.Text("id")),
            session.Flag("archived"));

    private void SyncSessionListSelectionToCore()
    {
        var authoritative = EffectiveSelectedSessionKey();
        var itemKeys = new WorkspaceSessionKey?[sessions.Items.Count];
        int currentSelectedIndex = sessions.SelectedIndex;
        for (int i = 0; i < sessions.Items.Count; i++)
        {
            if (sessions.Items[i] is ListBoxItem { Tag: SessionTarget target })
            {
                itemKeys[i] = new WorkspaceSessionKey(target.Host, target.Id);
            }
        }

        var sync = SessionListSelectionReconciler.ReconcileSelectionIndex(itemKeys, currentSelectedIndex, authoritative);
        if (!sync.SelectionChanged) return;

        bool before = rendering;
        rendering = true;
        try
        {
            sessions.SelectedIndex = sync.TargetIndex;
            if (sync.TargetIndex < 0)
            {
                sessions.SelectedItem = null;
            }
        }
        finally
        {
            rendering = before;
        }
    }

    private bool IsConversationCurrentlyVisible()
    {
        if (closing || inboxWindowOpen || WindowState == WindowState.Minimized) return false;
        if (EffectiveSelectedSessionKey() is null) return false;
        return syntheticAcceptanceMode || IsActive;
    }

    private bool IsViewingSession(string hostId, string sessionId) =>
        IsConversationCurrentlyVisible()
        && hostId == HostId
        && sessionId == SessionId;

    private async Task SyncViewingStateAsync()
    {
        if (client is null || closing || syntheticAcceptanceMode) return;
        var active = EffectiveSelectedSessionKey();
        await viewingTracker.UpdateAsync(
            active?.HostId ?? "",
            active?.SessionId ?? "",
            IsConversationCurrentlyVisible(),
            (h, s, v) => client.SetViewingAsync(h, s, v));
    }

    private bool NeedsConversationSyncNow() =>
        state.ValueKind == JsonValueKind.Object
        && conversationSync.NeedsConversationSync(
            conversation,
            state.Text("conversation_context"),
            state.Number("conversation_revision"));

    private void ScheduleSyncRetry()
    {
        if (closing || client is null) return;
        int delayMs = conversationSync.RecordFailureBackoffMs();
        retryRefreshTimer.Stop();
        retryRefreshTimer.Interval = TimeSpan.FromMilliseconds(delayMs);
        retryRefreshTimer.Start();
    }

    private async Task Refresh(bool force = false)
    {
        if (client is null || closing) return;
        if (force)
        {
            // W-P2: Refresh(force: true) awaits any in-flight refresh before running a fresh forced pass.
            while (refreshing && activeRefreshTask is { } inFlight)
            {
                try { await inFlight; } catch { }
                if (client is null || closing) return;
            }
            var forcedTask = RefreshCoreAsync(force: true);
            activeRefreshTask = forcedTask;
            await forcedTask;
            return;
        }
        if (refreshing) return;
        if (!client.TakeDirty() && !NeedsConversationSyncNow()) return;
        var task = RefreshCoreAsync(force: false);
        activeRefreshTask = task;
        await task;
    }

    private async Task RefreshCoreAsync(bool force)
    {
        if (client is null || refreshing || closing) return;
        refreshing = true;
        try
        {
            bool hasPendingRetry = conversationSync.RetryBackoffMs > 0;
            long? afterRevision = force || hasPendingRetry
                ? null
                : state.ValueKind == JsonValueKind.Object ? state.Number("revision") : null;
            var next = await client.Call(new { op = "snapshot", after_revision = afterRevision });
            if (next.ValueKind == JsonValueKind.Object)
            {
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
                    }
                    await SyncViewingStateAsync();
                }
            }

            if (state.ValueKind != JsonValueKind.Object) return;

            // W-C1 / M1: Always sync conversation whenever rendered (context, revision) != snapshot,
            // even if op="snapshot" returned null because snapshot.revision did not advance.
            bool clearedSelection = IsCurrentSelectionCleared();
            string targetContext = clearedSelection ? "" : state.Text("conversation_context");
            long targetRevision = clearedSelection ? 0 : state.Number("conversation_revision");
            if (conversationSync.NeedsConversationSync(conversation, targetContext, targetRevision))
            {
                if (string.IsNullOrEmpty(targetContext))
                {
                    conversation.Reset();
                    RenderMessages(wasReset: true);
                    conversationSync.MarkRendered("", 0);
                }
                else
                {
                    var delta = await client.Call(new { op = "conversation", context = conversation.Context, revision = conversation.Revision });
                    if (delta.Text("context") != targetContext)
                    {
                        conversationSync.InvalidateMirror(conversation);
                        ScheduleSyncRetry();
                        return;
                    }
                    bool wasReset = delta.Flag("reset");
                    // W-P1: Accept reset:true whose revision matches the latest snapshot's conversation_revision.
                    conversation.Apply(delta, expectedResetRevision: targetRevision);
                    RenderMessages(wasReset);
                    conversationSync.MarkRendered(conversation.Context, conversation.Revision);
                }
            }
            else
            {
                conversationSync.ResetBackoff();
            }

            retryRefreshTimer.Stop();

            // §4.1.4 Reconcile pending find load-older intent AFTER any delta for this snapshot was applied,
            // so async history failure or empty page clears stale intent even without a revision bump.
            var historySnap = state.Field("history");
            findLoadOlderTracker.OnSnapshotState(
                state.Text("conversation_context"),
                state.Number("conversation_revision"),
                historySnap.Flag("loading"),
                historySnap.Flag("failed"),
                historySnap.Flag("has_older"));
        }
        catch (InvalidDataException error)
        {
            conversationSync.InvalidateMirror(conversation);
            if (!closing) ShowConnectionError(error.Message);
            ScheduleSyncRetry();
        }
        catch (Exception error)
        {
            if (!closing) ShowConnectionError(error.Message);
            ScheduleSyncRetry();
        }
        finally
        {
            refreshing = false;
            activeRefreshTask = null;
        }
    }

    private void RefreshRelativeTimes()
    {
        long bucket = DateTimeOffset.UtcNow.ToUnixTimeSeconds() / 30;
        if (bucket == relativeTimeBucket) return;
        relativeTimeBucket = bucket;
        if (state.ValueKind == JsonValueKind.Object)
        {
            sessionSignature = "";
            RenderSessions();
        }
    }

    private void RenderState()
    {
        rendering = true;
        try
        {
            archiveCoordinator.ReconcileWithSnapshot(state);
            clearedSelectionLock.ReconcileWithSnapshot(HostId, SessionId);
            bool selectionCleared = IsCurrentSelectionCleared();

            string nextContext = selectionCleared ? "" : state.Text("conversation_context");
            if (context != nextContext)
            {
                ResetSkillMenu();
                turnRail.DismissPreviewImmediate();
                sessionInfoPopup.IsOpen = false;
                ClearPendingFindLoadOlder();
                findController.ResetContext(nextContext);
                appliedFindQuery = "";
                findMatches = Array.Empty<ChatFindMatch>();
                selectedFindItemId = null;
                findCountText.Text = Strings.FindMatchCount(0, 0);
                timelineMetrics.SetHighlightedItem("");
                activeTurnId = null;
                StopFollowRendering();
                ClearPendingProgrammaticScroll();
                discreteGestureTimer.Stop();
                scrollbarDragActive = false;
                touchGestureActive = false;
                detachedAnchorCandidates.Clear();
                lastKnownViewportMetrics = default;
                viewportFollow.ResetForSession(nextContext);
                scrollToLatestButton.Visibility = Visibility.Collapsed;
                imeComposing = false;
                drafts[context] = draft.Text;
                context = nextContext;
                draft.Text = drafts.GetValueOrDefault(context, "");
                draftPlaceholder.Visibility = draft.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
                SyncLastDraftSnapshot();
                messages.Clear();
                // W-C2: Reset mirror alongside messages.Clear() so rapid A->B->A never skips re-materializing A.
                conversationSync.OnContextSwitched(conversation);
                lastInteriorGapSignature = "";
                lastTurnIntentSignature = "";
                currentTurns = Array.Empty<ChatTurnStop>();
                UpdateFindLoadOlderBanner();
                UpdateTranscriptLayoutAndRail();
            }

            var host = state.Array("hosts").FirstOrDefault(h => h.Text("id") == HostId);
            string hostName = host.ValueKind == JsonValueKind.Object ? host.Text("host") : "";
            string connection = state.Text("connection");
            bool connected = connection == "Connected";
            var failure = state.Field("failure");
            var activeSession = state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
            bool hasSession = !selectionCleared && activeSession.ValueKind == JsonValueKind.Object && SessionId.Length > 0;
            bool hasApproval = state.Field("approval").ValueKind == JsonValueKind.Object;
            bool hasQuestion = state.Field("question").ValueKind == JsonValueKind.Object;
            bool isPaused = state.Text("agent_pause") == "Paused";
            string responsePhase = state.Text("response_phase");
            bool hasActiveResponse = SessionStatusPresenter.IsActiveResponsePhase(responsePhase);
            // W-C9 (§5.7): Gate streaming reveal strictly on response_phase == "Responding" (not Sending/Thinking/Tool).
            bool isRespondingPhase = SessionStatusPresenter.IsRespondingPhase(responsePhase);
            SyncActiveStreamingRowFlag(isRespondingPhase);

            // §5.2 Live bottom response status indicator from snapshot.active_tool / snapshot.turn_intent.
            Visibility prevResponseStatusVisibility = responseStatusBar.Visibility;
            string? liveStatus = hasSession
                ? ResponseStatusPresenter.FormatLiveStatus(responsePhase, state.Field("active_tool"), state.Text("turn_intent"))
                : null;
            if (!string.IsNullOrEmpty(liveStatus))
            {
                responseStatusText.Text = liveStatus;
                responseStatusBar.Visibility = Visibility.Visible;
            }
            else
            {
                responseStatusBar.Visibility = Visibility.Collapsed;
            }
            if (responseStatusBar.Visibility != prevResponseStatusVisibility
                && viewportFollow.Mode == ChatFollowMode.Attached
                && !viewportFollow.IsAnimating
                && messages.Count > 0
                && lastKnownViewportMetrics.IsValid
                && lastKnownViewportMetrics.DistanceToBottom <= ChatViewportFollowController.ArrivalToleranceDip(lastKnownViewportMetrics.DpiScale))
            {
                // Keep the attached bottom row pinned synchronously when the live status bar opens/closes
                // so a newly appended streaming row is never pushed below the shrunk chat viewport.
                UpdateLayout();
                AlignToRealBottomAtomic();
            }

            // §3.1 Header title zone (+ Issue 4 150ms crossfade on in-session title updates)
            if (hasSession)
            {
                string rawTitle = activeSession.Text("title").Trim();
                string nextHeaderTitle = rawTitle.Length > 0 ? rawTitle : Strings.UntitledSession;
                string titleSessionKey = $"{HostId}/{SessionId}";
                bool titleChangedInSameSession = titleSessionKey == lastRenderedTitleSessionKey
                    && lastRenderedHeaderTitle.Length > 0
                    && !string.Equals(lastRenderedHeaderTitle, nextHeaderTitle, StringComparison.Ordinal);
                headerTitleText.Text = nextHeaderTitle;
                if (titleChangedInSameSession && !Ui.PreferReducedMotion)
                {
                    headerTitleText.BeginAnimation(
                        UIElement.OpacityProperty,
                        new DoubleAnimation(0.25, 1.0, TimeSpan.FromMilliseconds(150))
                        {
                            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
                        });
                }
                else
                {
                    headerTitleText.BeginAnimation(UIElement.OpacityProperty, null);
                    headerTitleText.Opacity = 1.0;
                }
                lastRenderedTitleSessionKey = titleSessionKey;
                lastRenderedHeaderTitle = nextHeaderTitle;

                headerSubtitleText.Text = hostName;
                headerSubtitleText.Margin = new Thickness(24, 2, 0, 0);
                headerSubtitleText.Visibility = hostName.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
                var activeStatus = SessionStatusPresenter.Resolve(
                    activeSession.Text("status"),
                    connected,
                    hasActiveResponse: hasActiveResponse,
                    hasApproval: hasApproval,
                    hasQuestion: hasQuestion,
                    isPaused: isPaused);
                headerHarnessHost.Child = ThemeIcons.BuildHarnessBadge(activeSession.Text("provider"), activeStatus, 16, Ui.Surface);
                headerHarnessHost.Visibility = Visibility.Visible;
                titleInfoButton.IsEnabled = true;
            }
            else
            {
                lastRenderedTitleSessionKey = "";
                lastRenderedHeaderTitle = "";
                headerTitleText.BeginAnimation(UIElement.OpacityProperty, null);
                headerTitleText.Opacity = 1.0;
                headerTitleText.Text = HostId.Length > 0 && hostName.Length > 0 ? hostName : Strings.WelcomeTitle;
                headerSubtitleText.Text = HostId.Length > 0 ? Strings.ConnectionLabel(connection) : Strings.WelcomeSubtitle;
                headerSubtitleText.Margin = new Thickness(0, 2, 0, 0);
                headerSubtitleText.Visibility = Visibility.Visible;
                headerHarnessHost.Child = null;
                headerHarnessHost.Visibility = Visibility.Collapsed;
                titleInfoButton.IsEnabled = false;
            }

            // §3.1 Sync progress bar on header bottom edge (2px Running when loading/connecting, else 0.5px Line)
            var h = state.Field("history");
            bool syncing = (!selectionCleared && h.Flag("loading")) || connection is "Connecting" or "Reconnecting";
            headerBottomDivider.Height = syncing ? 2.0 : 0.5;
            headerBottomDivider.Background = syncing ? Ui.Running : Ui.Line;

            // M2 interior gap divider & §5.2 turn intent refresh when snapshot updates without a conversation_revision bump.
            string gapSig = $"{h.Flag("interior_gap_failed")}:{h.Field("interior_gap_index").Raw()}";
            string turnIntentSig = state.Text("turn_intent").Trim();
            if (conversationSync.HasRendered
                && conversationSync.RenderedContext == context
                && (gapSig != lastInteriorGapSignature || turnIntentSig != lastTurnIntentSignature))
            {
                lastInteriorGapSignature = gapSig;
                lastTurnIntentSignature = turnIntentSig;
                RenderMessages(wasReset: false);
            }
            else
            {
                lastInteriorGapSignature = gapSig;
                lastTurnIntentSignature = turnIntentSig;
            }

            // Fixed-height connection status banner (§3.4 & §6)
            if (HostId.Length > 0 && !connected)
            {
                string phaseLabel = Strings.ConnectionLabel(connection);
                string detail = failure.ValueKind == JsonValueKind.Object ? " · " + FormatFailure(failure) : "";
                connectionBannerText.Text = phaseLabel + detail;
                connectionBannerText.Foreground = failure.ValueKind == JsonValueKind.Object ? Ui.Error : Ui.Warning;
                connectionBannerAction.Content = connection is "Connecting" or "Reconnecting" or "AwaitingTrust"
                    ? Strings.HostDisconnectAction
                    : Strings.HostConnectAction;
                connectionBanner.Visibility = Visibility.Visible;
            }
            else
            {
                connectionBanner.Visibility = Visibility.Collapsed;
            }

            // History error strip (only when history sync failed)
            if (!selectionCleared && h.Flag("failed"))
            {
                historyErrorText.Text = Strings.HistoryFailedPrefix + h.Text("details");
                historyErrorStrip.Visibility = Visibility.Visible;
            }
            else
            {
                historyErrorStrip.Visibility = Visibility.Collapsed;
            }

            // Update Find bar "load older" prompt visibility (§5.4)
            UpdateFindLoadOlderBanner();

            // §3.2 Sidebar Inbox badge: Warning when pending > 0, else Link unread badge when pending == 0 && unread_total > 0.
            var inboxSummary = InboxSnapshotSummary.FromSnapshot(state);
            sidebarInboxBadgeHost.Child = InboxProjection.SidebarInboxBadge(inboxSummary) is { } inboxBadge
                ? ThemeIcons.BuildCountBadge(inboxBadge.Count, inboxBadge.Tone)
                : null;

            RenderChatHeaderActions();
            RenderSessions();
            RenderComposer();
            RenderInteractions();
            UpdateComposerPrimaryAction();

            // Remote desktop state
            bool effectiveHasApproval = !selectionCleared && hasApproval;
            bool effectiveHasQuestion = !selectionCleared && hasQuestion;
            string activeTitle = hasSession ? activeSession.Text("title") : "";
            string activeSessionStatus = hasSession ? activeSession.Text("status") : "";
            desktopAgentStatus.Text = Strings.DesktopAgentStatusLabel(
                activeSessionStatus,
                effectiveHasApproval,
                effectiveHasQuestion,
                hasSession ? state.Text("response_phase") : "Idle");
            desktopAgentStatus.Foreground = effectiveHasApproval || effectiveHasQuestion || activeSessionStatus is "blocked" or "question"
                ? Ui.Warning
                : activeSessionStatus == "working" ? Ui.Running : Ui.Muted;
            desktopAgentTitle.Text = hasSession ? (activeTitle.Length > 0 ? activeTitle : Strings.UntitledSession) : Strings.ActiveSessionNone;
            handoffButton.IsEnabled = !handoffBusy && connected && hasSession && HostId.Length > 0 && SessionId.Length > 0;

            var desktop = state.Field("desktop");
            string desktopState = desktop.Text("status");
            bool desktopStreaming = desktopState == "Streaming";
            if (!desktopStreaming) input?.Release();
            if (media is not null && desktopState is "Starting" or "Streaming" && desktopPanel.Visibility != Visibility.Visible)
                desktopPanel.Visibility = Visibility.Visible;
            if (input is not null)
            {
                input.Width = (int)desktop.Number("source_width");
                input.Height = (int)desktop.Number("source_height");
                input.SetEnabled(desktopStreaming && desktop.Flag("takeover"));
            }
            desktopStatus.Text = connection == "Reconnecting" && desktopPanel.Visibility == Visibility.Visible && !desktopStreaming
                ? Strings.DesktopReconnectingWatchOnly
                : desktopState switch
                {
                    "Pairing" => Strings.DesktopPairingPinPrefix + desktop.Text("pin"),
                    "Starting" => Strings.DesktopConnecting,
                    "Streaming" => $"{desktop.Number("width")}×{desktop.Number("height")} · " + (desktop.Flag("takeover") ? Strings.DesktopOperate : Strings.DesktopWatchOnly),
                    "Failed" => Strings.DesktopFailed,
                    _ => Strings.DesktopDisconnected,
                };
            pair.Visibility = desktopState == "Pairing" ? Visibility.Visible : Visibility.Collapsed;
            operate.Content = desktop.Flag("takeover") ? Strings.DesktopReturnWatchOnly : Strings.DesktopEnterOperate;
            operate.IsEnabled = desktopStreaming;

            refreshInboxUi?.Invoke();
            refreshHostsUi?.Invoke();
        }
        finally { rendering = false; }
    }

    private void RenderChatHeaderActions()
    {
        if (state.ValueKind != JsonValueKind.Object) return;
        bool selectionCleared = IsCurrentSelectionCleared();
        var inboxSummary = InboxSnapshotSummary.FromSnapshot(state);
        var activeSession = selectionCleared
            ? default
            : state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
        int taskCount = !selectionCleared && activeSession.ValueKind == JsonValueKind.Object
            ? activeSession.Array("subagents").Count()
            : 0;
        double workspaceWidth = transcriptHost.ActualWidth > 0 ? transcriptHost.ActualWidth : Math.Max(420, ActualWidth - 272);

        var plan = ChatHeaderPlanner.Plan(
            viewportWidth: workspaceWidth,
            pendingCount: inboxSummary.PendingActionCount,
            unreadCount: inboxSummary.UnreadTotal,
            taskCount: taskCount,
            swarmCount: 0,
            hasDesktop: true,
            tasksPanelOpen: tasksDialogOpen);

        string sig = $"{plan.TwoRowHeader}|{plan.OverflowInboxCount}|{HostId}|{SessionId}|{selectionCleared}|{state.Text("connection")}|{state.Field("desktop").Text("status")}|"
            + string.Join(",", plan.VisibleActions.Select(a => $"{a.Kind}:{a.BadgeCount}:{a.BadgeTone}:{a.IsPanelOpen}"));
        if (sig == lastHeaderActionsSignature) return;
        lastHeaderActionsSignature = sig;

        bool wasTwoRow = chatHeaderGrid.RowDefinitions.Count > 1;
        if (wasTwoRow != plan.TwoRowHeader)
        {
            ApplyHeaderRowLayout(plan.TwoRowHeader);
        }

        headerActionsPanel.Children.Clear();
        bool connected = state.Text("connection") == "Connected";
        foreach (var action in plan.VisibleActions)
        {
            UIElement control = action.Kind switch
            {
                ChatHeaderActionKind.Inbox => WrapWithBadge(
                    Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconInbox, 13), Strings.InboxTooltip, OpenInbox),
                    action.BadgeCount,
                    action.BadgeTone),
                ChatHeaderActionKind.Tasks => WrapWithBadge(
                    BuildPanelToggleButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconTasks, 13), Strings.AssociatedTasksTooltip, OpenAssociatedTasksDialog, action.IsPanelOpen),
                    action.BadgeCount,
                    action.BadgeTone),
                ChatHeaderActionKind.Swarm => WrapWithBadge(
                    BuildPanelToggleButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconSwarm, 13), Strings.SwarmTooltip, OpenAssociatedTasksDialog, action.IsPanelOpen),
                    action.BadgeCount,
                    action.BadgeTone),
                ChatHeaderActionKind.Desktop => BuildDesktopHeaderButton(connected),
                ChatHeaderActionKind.More => BuildMoreHeaderButton(plan.OverflowInboxCount),
                _ => new Grid(),
            };
            if (control is FrameworkElement fe) fe.Margin = new Thickness(4, 0, 0, 0);
            headerActionsPanel.Children.Add(control);
        }
    }

    private static Button BuildPanelToggleButton(UIElement glyph, string tooltip, Func<Task> action, bool isOpen)
    {
        var button = Ui.IconButton(glyph, tooltip, action);
        // §3.2: Tasks/Swarm header buttons show a Selected plate ONLY while their panel is open.
        if (isOpen)
        {
            button.Background = Ui.Selected;
            button.Foreground = Ui.Text;
        }
        return button;
    }

    private static UIElement WrapWithBadge(Button button, int badgeCount, CountBadgeTone tone)
    {
        if (badgeCount <= 0) return button;
        var grid = new Grid { Width = 28, Height = 28 };
        grid.Children.Add(button);
        grid.Children.Add(ThemeIcons.BuildCountBadge(badgeCount, tone));
        return grid;
    }

    private Button BuildDesktopHeaderButton(bool connected)
    {
        var btn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconDesktop, 13), Strings.DesktopIconTooltip, OpenDesktop);
        btn.IsEnabled = connected && HostId.Length > 0;

        // §3.4: Desktop operate/watch-only toggle & disconnect belong on the Desktop button's context menu.
        var menu = new ContextMenu();
        btn.ContextMenu = menu;
        btn.ContextMenuOpening += (_, _) =>
        {
            menu.Items.Clear();
            var desktop = state.Field("desktop");
            bool streaming = desktop.Text("status") == "Streaming";
            bool takeover = desktop.Flag("takeover");
            if (streaming)
            {
                var toggleOp = new MenuItem { Header = takeover ? Strings.DesktopReturnWatchOnly : Strings.DesktopEnterOperate };
                toggleOp.Click += async (_, _) => await Safe(new { op = "set_takeover", host_id = HostId, enabled = !takeover });
                menu.Items.Add(toggleOp);

                var closeDesktop = new MenuItem { Header = Strings.DesktopClose };
                closeDesktop.Click += async (_, _) => await CloseDesktop();
                menu.Items.Add(closeDesktop);
            }
            else
            {
                var openDesktop = new MenuItem { Header = Strings.DesktopIconTooltip, IsEnabled = connected && HostId.Length > 0 };
                openDesktop.Click += async (_, _) => await OpenDesktop();
                menu.Items.Add(openDesktop);
            }
        };
        return btn;
    }

    private Button BuildMoreHeaderButton(int overflowInboxCount)
    {
        Button btn = null!;
        btn = Ui.IconButton(ThemeIcons.Glyph(ThemeIcons.IconMoreDots, 13), Strings.MoreMenuTooltip, () =>
        {
            OpenMainChatMoreMenu(btn, overflowInboxCount);
            return Task.CompletedTask;
        });
        moreHeaderButton = btn;
        lastOverflowInboxCount = overflowInboxCount;
        return btn;
    }

    private void OpenMainChatMoreMenu(Button anchor, int overflowInboxCount)
    {
        var menu = BuildMainChatMoreMenu(anchor, overflowInboxCount);
        menu.IsOpen = true;
    }

    private ContextMenu BuildMainChatMoreMenu(Button anchor, int overflowInboxCount)
    {
        var activeSession = state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
        bool selectionCleared = IsCurrentSelectionCleared();
        bool hasSession = !selectionCleared && activeSession.ValueKind == JsonValueKind.Object && SessionId.Length > 0;
        bool connected = state.Text("connection") == "Connected";
        bool isArchived = hasSession && EffectiveSessionArchived(HostId, activeSession);
        bool isArchiving = hasSession && archiveCoordinator.IsArchiving(new WorkspaceSessionKey(HostId, SessionId));
        bool isPaused = state.Text("agent_pause") == "Paused";

        var activeAgent = state.Array("agents").FirstOrDefault(a => a.Text("id") == AgentId);
        bool canPause = activeAgent.ValueKind == JsonValueKind.Object && activeAgent.Flag("can_pause");
        string providerId = hasSession ? activeSession.Text("provider") : (activeAgent.ValueKind == JsonValueKind.Object ? activeAgent.Text("agent") : "");
        var providerInfo = state.Array("providers").FirstOrDefault(p => p.Text("id") == providerId);
        bool supportsTerminal = (providerInfo.ValueKind == JsonValueKind.Object && providerInfo.Flag("terminal"))
            || state.Text("agent_output").Length > 0;

        var entries = MoreMenuPlanner.BuildDesktopMenu(
            hasSession: hasSession,
            hostConnected: connected,
            isArchived: isArchived,
            railVisible: railGeometry.RailVisible,
            canPause: canPause,
            isPaused: isPaused,
            supportsTerminal: supportsTerminal,
            overflowInboxCount: overflowInboxCount,
            isArchiving: isArchiving);

        var menu = new ContextMenu { PlacementTarget = anchor, Placement = PlacementMode.Bottom };
        int? lastGroup = null;
        string host = HostId, id = SessionId, agent = AgentId;

        foreach (var entry in entries)
        {
            if (lastGroup is not null && lastGroup != entry.Group)
            {
                menu.Items.Add(new Separator());
            }
            lastGroup = entry.Group;

            var mi = new MenuItem
            {
                Header = entry.Label,
                InputGestureText = entry.Shortcut ?? "",
                IsEnabled = entry.IsEnabled,
                Foreground = entry.IsDestructive ? Ui.Error : Ui.Text,
            };

            switch (entry.Id)
            {
                case MoreMenuItemId.InboxOverflow:
                    mi.Click += async (_, _) => await OpenInbox();
                    break;
                case MoreMenuItemId.FindInSession:
                    mi.Click += (_, _) => OpenFindBar();
                    break;
                case MoreMenuItemId.TurnsAndBookmarks:
                    mi.Click += (_, _) => OpenTurnsDialog();
                    break;
                case MoreMenuItemId.Handoff:
                    mi.Click += async (_, _) => await OpenSessionHandoff(host, id);
                    break;
                case MoreMenuItemId.PauseResumeAgent:
                    mi.Click += async (_, _) => await Safe(new { op = "set_agent_paused", host_id = host, agent_id = agent, paused = !isPaused });
                    break;
                case MoreMenuItemId.TerminalOutput:
                    mi.Click += (_, _) => OpenTerminalOutputDialog();
                    break;
                case MoreMenuItemId.ArchiveRestore:
                    mi.Click += async (_, _) => await ArchiveSessionAsync(host, id, !isArchived);
                    break;
                case MoreMenuItemId.Delete:
                    mi.Click += async (_, _) =>
                    {
                        if (Ui.ConfirmDestructive(this, Strings.SessionDeleteConfirmTitle, Strings.SessionDeleteConfirmMessage, Strings.ConfirmDeleteButton))
                        {
                            await Safe(new { op = "delete_session", host_id = host, session_id = id });
                            await Refresh(true);
                        }
                    };
                    break;
            }
            menu.Items.Add(mi);
        }

        return menu;
    }

    private void OpenSessionInfoPopover()
    {
        if (sessionInfoPopup.IsOpen)
        {
            sessionInfoPopup.IsOpen = false;
            return;
        }
        if (IsCurrentSelectionCleared()) return;
        var activeSession = state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
        if (activeSession.ValueKind != JsonValueKind.Object || SessionId.Length == 0) return;

        var host = state.Array("hosts").FirstOrDefault(h => h.Text("id") == HostId);
        string hostName = host.ValueKind == JsonValueKind.Object ? host.Text("host") : HostId;
        string connection = state.Text("connection");
        bool connected = connection == "Connected";
        bool hasApproval = state.Field("approval").ValueKind == JsonValueKind.Object;
        bool hasQuestion = state.Field("question").ValueKind == JsonValueKind.Object;
        bool isPaused = state.Text("agent_pause") == "Paused";
        bool hasActiveResponse = SessionStatusPresenter.IsActiveResponsePhase(state.Text("response_phase"));

        var statusPresentation = SessionStatusPresenter.Resolve(
            activeSession.Text("status"),
            connected,
            hasActiveResponse: hasActiveResponse,
            hasApproval: hasApproval,
            hasQuestion: hasQuestion,
            isPaused: isPaused);

        var info = SessionInfoPresenter.Build(
            activeSession,
            HostId,
            hostName,
            connection,
            state.Text("terminal_backend"),
            AgentId,
            statusPresentation,
            HostLabelById);

        var root = new StackPanel();

        // §3.5 Full selectable title + Copy & inline Rename buttons (calls rename_session with inline empty-title error)
        string currentHostId = HostId;
        string currentSessionId = SessionId;
        string originalTitle = info.FullTitle;
        string originalRawTitle = activeSession.Text("title").Trim();
        var titleRow = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        var titleButtons = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Top };
        var copyTitleBtn = new Button
        {
            Content = Strings.CopyButton,
            FontSize = 11,
            Padding = new Thickness(8, 3, 8, 3),
            Margin = new Thickness(6, 0, 0, 0),
        };
        var renameTitleBtn = new Button
        {
            Content = Strings.SessionRenameButton,
            FontSize = 11,
            Padding = new Thickness(8, 3, 8, 3),
            Margin = new Thickness(6, 0, 0, 0),
            IsEnabled = connected,
        };
        var saveTitleBtn = new Button
        {
            Content = Strings.SaveButton,
            FontSize = 11,
            Padding = new Thickness(8, 3, 8, 3),
            Margin = new Thickness(6, 0, 0, 0),
            Background = Ui.Action,
            Foreground = Ui.OnAction,
            FontWeight = FontWeights.SemiBold,
            BorderThickness = new Thickness(0),
            Visibility = Visibility.Collapsed,
        };
        var cancelTitleBtn = new Button
        {
            Content = Strings.CancelButton,
            FontSize = 11,
            Padding = new Thickness(8, 3, 8, 3),
            Margin = new Thickness(6, 0, 0, 0),
            Visibility = Visibility.Collapsed,
        };
        titleButtons.Children.Add(renameTitleBtn);
        titleButtons.Children.Add(copyTitleBtn);
        titleButtons.Children.Add(saveTitleBtn);
        titleButtons.Children.Add(cancelTitleBtn);
        DockPanel.SetDock(titleButtons, Dock.Right);
        titleRow.Children.Add(titleButtons);

        var fullTitleBox = new TextBox
        {
            Text = originalTitle,
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Text,
        };
        var renameErrorBlock = new TextBlock
        {
            FontSize = 11,
            Foreground = Ui.Error,
            Margin = new Thickness(0, 0, 0, 8),
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed,
        };
        bool editingTitle = false;
        bool savingTitle = false;

        void SetTitleEditMode(bool editing)
        {
            editingTitle = editing;
            fullTitleBox.IsReadOnly = !editing;
            fullTitleBox.Background = editing ? Ui.Field : Brushes.Transparent;
            fullTitleBox.BorderBrush = editing ? Ui.Focus : Brushes.Transparent;
            fullTitleBox.BorderThickness = new Thickness(editing ? 1 : 0);
            fullTitleBox.Padding = editing ? new Thickness(6, 4, 6, 4) : new Thickness(0);
            renameTitleBtn.Visibility = editing ? Visibility.Collapsed : Visibility.Visible;
            copyTitleBtn.Visibility = editing ? Visibility.Collapsed : Visibility.Visible;
            saveTitleBtn.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
            cancelTitleBtn.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
            if (!editing)
            {
                renameErrorBlock.Visibility = Visibility.Collapsed;
                renameErrorBlock.Text = "";
            }
            else
            {
                fullTitleBox.Text = originalRawTitle;
                fullTitleBox.Focus();
                fullTitleBox.SelectAll();
            }
        }

        async Task CommitSessionInfoRenameAsync()
        {
            if (savingTitle) return;
            var validation = SessionRenameValidator.Validate(fullTitleBox.Text);
            if (!validation.IsValid)
            {
                // Keep old title intact and display inline error per Issue 4 / #24 / #32.
                renameErrorBlock.Text = validation.ErrorMessage ?? Strings.SessionRenameEmptyError;
                renameErrorBlock.Visibility = Visibility.Visible;
                fullTitleBox.Focus();
                return;
            }
            savingTitle = true;
            saveTitleBtn.IsEnabled = false;
            cancelTitleBtn.IsEnabled = false;
            try
            {
                await Core.RenameSessionAsync(currentHostId, currentSessionId, validation.TrimmedTitle);
                originalTitle = validation.TrimmedTitle;
                originalRawTitle = validation.TrimmedTitle;
                fullTitleBox.Text = originalTitle;
                SetTitleEditMode(false);
                await Refresh(true);
            }
            catch (Exception error)
            {
                renameErrorBlock.Text = error.Message;
                renameErrorBlock.Visibility = Visibility.Visible;
            }
            finally
            {
                savingTitle = false;
                saveTitleBtn.IsEnabled = true;
                cancelTitleBtn.IsEnabled = true;
            }
        }

        copyTitleBtn.Click += (_, _) =>
        {
            Clipboard.SetText(originalTitle);
            copyTitleBtn.Content = Strings.CopiedStatus;
        };
        renameTitleBtn.Click += (_, _) => SetTitleEditMode(true);
        cancelTitleBtn.Click += (_, _) =>
        {
            fullTitleBox.Text = originalTitle;
            SetTitleEditMode(false);
        };
        saveTitleBtn.Click += async (_, _) => await CommitSessionInfoRenameAsync();
        fullTitleBox.PreviewKeyDown += async (_, e) =>
        {
            if (!editingTitle) return;
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                await CommitSessionInfoRenameAsync();
            }
            else if (e.Key == Key.Escape)
            {
                e.Handled = true;
                fullTitleBox.Text = originalTitle;
                SetTitleEditMode(false);
            }
        };

        titleRow.Children.Add(fullTitleBox);
        root.Children.Add(titleRow);
        root.Children.Add(renameErrorBlock);

        // §3.5 Key-value grid (label 12pt Muted width 72, value 13pt Text; empty rows omitted)
        var kvGrid = new Grid();
        kvGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(SessionInfoPresentation.LabelColumnWidth) });
        kvGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        for (int i = 0; i < info.Fields.Count; i++)
        {
            var field = info.Fields[i];
            kvGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var labelBlock = new TextBlock
            {
                Text = field.Label,
                FontSize = 12,
                Foreground = Ui.Muted,
                Margin = new Thickness(0, 3, 8, 3),
                VerticalAlignment = VerticalAlignment.Top,
            };
            Grid.SetRow(labelBlock, i);
            Grid.SetColumn(labelBlock, 0);
            kvGrid.Children.Add(labelBlock);

            UIElement valueEl;
            if (field.IsClickableHandoff)
            {
                string srcHost = field.HandoffHostId!;
                string srcSession = field.HandoffSessionId!;
                var linkBtn = new Button
                {
                    Content = field.Value,
                    Background = Brushes.Transparent,
                    BorderThickness = new Thickness(0),
                    Foreground = Ui.Link,
                    FontSize = 13,
                    Padding = new Thickness(0),
                    Margin = new Thickness(0, 2, 0, 2),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Cursor = Cursors.Hand,
                };
                linkBtn.Click += async (_, _) =>
                {
                    sessionInfoPopup.IsOpen = false;
                    await OpenSessionAndMarkReadAsync(srcHost, srcSession);
                };
                valueEl = linkBtn;
            }
            else if (field.Label == Strings.SessionInfoFieldProvider)
            {
                var provRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 3, 0, 3) };
                var neutralStatus = new SessionStatusPresentation(false, SessionStatusTone.None, null, false, "");
                var badge = ThemeIcons.BuildHarnessBadge(info.ProviderId, neutralStatus, 16, Ui.Surface);
                badge.Margin = new Thickness(0, 0, 6, 0);
                provRow.Children.Add(badge);
                provRow.Children.Add(new TextBlock
                {
                    Text = field.Value,
                    FontSize = 13,
                    Foreground = Ui.Text,
                    VerticalAlignment = VerticalAlignment.Center,
                });
                valueEl = provRow;
            }
            else
            {
                valueEl = new TextBlock
                {
                    Text = field.Value,
                    FontSize = 13,
                    Foreground = Ui.Text,
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 3, 0, 3),
                };
            }
            Grid.SetRow(valueEl, i);
            Grid.SetColumn(valueEl, 1);
            kvGrid.Children.Add(valueEl);
        }
        root.Children.Add(kvGrid);

        // §3.5 Footer links (no destructive actions)
        root.Children.Add(new Border { Height = 1, Background = Ui.Line, Margin = new Thickness(0, 10, 0, 8) });
        var footerRow = new StackPanel { Orientation = Orientation.Horizontal };
        var copyDiagLink = new Button
        {
            Content = Strings.SessionInfoCopyDiagnostics,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Foreground = Ui.Link,
            FontSize = 12,
            Padding = new Thickness(0, 2, 12, 2),
            Margin = new Thickness(0),
            Cursor = Cursors.Hand,
        };
        copyDiagLink.Click += (_, _) =>
        {
            if (info.DiagnosticsText.Length > 0) Clipboard.SetText(info.DiagnosticsText);
            copyDiagLink.Content = Strings.CopiedStatus;
        };
        footerRow.Children.Add(copyDiagLink);

        if (host.ValueKind == JsonValueKind.Object)
        {
            var hostObj = Host.From(host);
            var hostSettingsLink = new Button
            {
                Content = Strings.SessionInfoHostSettings,
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Foreground = Ui.Link,
                FontSize = 12,
                Padding = new Thickness(0, 2, 0, 2),
                Margin = new Thickness(0),
                Cursor = Cursors.Hand,
            };
            hostSettingsLink.Click += (_, _) =>
            {
                sessionInfoPopup.IsOpen = false;
                new HostEditor(this, Core, hostObj).ShowDialog();
            };
            footerRow.Children.Add(hostSettingsLink);
        }
        root.Children.Add(footerRow);

        sessionInfoBorder.Child = root;
        sessionInfoPopup.IsOpen = true;
    }

    private void OpenTerminalOutputDialog()
    {
        string output = state.Text("agent_output");
        var body = new DockPanel { Margin = new Thickness(16) };
        var text = new TextBox
        {
            Text = string.IsNullOrEmpty(output) ? Strings.TerminalOutputEmpty : output,
            IsReadOnly = true,
            TextWrapping = TextWrapping.NoWrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            Background = Ui.Background,
            Foreground = Ui.Text,
            BorderBrush = Ui.Line,
            FontFamily = new FontFamily("Cascadia Mono, Consolas"),
            FontSize = 12,
        };
        body.Children.Add(text);
        new Window
        {
            Owner = this,
            Title = Strings.TerminalOutputTitle,
            Width = 720,
            Height = 480,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Content = body,
        }.ShowDialog();
    }

    private Task OpenAssociatedTasksDialog()
    {
        var activeSession = state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId);
        if (activeSession.ValueKind != JsonValueKind.Object) return Task.CompletedTask;
        var related = activeSession.Array("subagents").ToArray();
        string host = HostId, parentId = SessionId;

        var body = new DockPanel { Margin = new Thickness(16) };
        var headerStack = new StackPanel { Margin = new Thickness(0, 0, 0, 10) };
        headerStack.Children.Add(Ui.Label(Strings.AssociatedTasksTitle, 18, Ui.Text));

        if (WorkflowStageSummary.From(activeSession.Field("workflow_summary")) is { } workflow)
        {
            var pills = new WrapPanel { Margin = new Thickness(0, 2, 0, 4) };
            void AddStagePill(string label, Brush fg)
            {
                pills.Children.Add(new Border
                {
                    Background = Ui.Field,
                    BorderBrush = Ui.Line,
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(8, 3, 8, 3),
                    Margin = new Thickness(0, 0, 6, 4),
                    Child = new TextBlock { Text = label, FontSize = 11, Foreground = fg },
                });
            }
            if (workflow.Running > 0) AddStagePill(Strings.WorkflowStageRunning(workflow.Running), Ui.Running);
            if (workflow.WaitingApproval > 0) AddStagePill(Strings.WorkflowStageWaitingApproval(workflow.WaitingApproval), Ui.Warning);
            if (workflow.WaitingQuestion > 0) AddStagePill(Strings.WorkflowStageWaitingQuestion(workflow.WaitingQuestion), Ui.Warning);
            if (workflow.Completed > 0) AddStagePill(Strings.WorkflowStageCompleted(workflow.Completed), Ui.Success);
            if (workflow.Failed > 0) AddStagePill(Strings.WorkflowStageFailed(workflow.Failed), Ui.Error);
            headerStack.Children.Add(pills);
        }

        DockPanel.SetDock(headerStack, Dock.Top);
        body.Children.Add(headerStack);

        var dialog = new Window
        {
            Owner = this,
            Title = Strings.AssociatedTasksTitle,
            Width = 560,
            Height = 480,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Content = body,
        };

        var listStack = new StackPanel();
        foreach (var child in related)
        {
            string caption = SubagentDisplayInfo.FormatCaption(child, ProviderLabel, Strings.AssociatedStatusLabel);
            var btn = Ui.Button(caption, async () =>
            {
                await InspectAssociatedTask(host, parentId, child);
            });
            btn.HorizontalAlignment = HorizontalAlignment.Stretch;
            btn.HorizontalContentAlignment = HorizontalAlignment.Left;
            btn.Margin = new Thickness(0, 0, 0, 6);
            listStack.Children.Add(btn);
        }
        body.Children.Add(new ScrollViewer { Content = listStack });
        tasksDialogOpen = true;
        RenderChatHeaderActions();
        try { dialog.ShowDialog(); }
        finally
        {
            tasksDialogOpen = false;
            RenderChatHeaderActions();
        }
        return Task.CompletedTask;
    }

    private Task OpenHostsDialog()
    {
        var body = new DockPanel { Margin = new Thickness(18) };
        var hostList = new ListBox { MaxHeight = 240, Margin = new Thickness(0, 6, 0, 10) };
        var window = new Window
        {
            Owner = this,
            Title = Strings.HostsDialogTitle,
            Width = 500,
            SizeToContent = SizeToContent.Height,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Content = body,
        };

        Host? SelectedHost() => (hostList.SelectedItem as ListBoxItem)?.Tag as Host;

        void RebuildHostList()
        {
            string? previous = SelectedHost()?.id ?? HostId;
            hostList.Items.Clear();
            foreach (var h in state.Array("hosts"))
            {
                var host = Host.From(h);
                var connInfo = state.Array("host_connections").FirstOrDefault(c => c.Text("host_id") == host.id);
                string conn = connInfo.Text("connection");
                string backend = conn == "Connected" ? " · " + Strings.TerminalBackendLabel(connInfo.Text("terminal_backend")) : "";
                var item = new ListBoxItem
                {
                    Content = new TextBlock
                    {
                        Text = (conn == "Connected" ? "● " : "○ ") + host.Title + backend,
                        Foreground = conn == "Connected" ? Ui.Text : Ui.Muted,
                        TextTrimming = TextTrimming.CharacterEllipsis,
                        Margin = new Thickness(6, 7, 6, 7),
                    },
                    Tag = host,
                    ToolTip = host.Title + backend,
                };
                hostList.Items.Add(item);
                if (host.id == previous) hostList.SelectedItem = item;
            }
            if (hostList.SelectedIndex < 0 && hostList.Items.Count > 0) hostList.SelectedIndex = 0;
        }

        var top = Ui.Label(Strings.HostsDialogTitle, 18, Ui.Text);
        DockPanel.SetDock(top, Dock.Top);
        body.Children.Add(top);

        var actions = new StackPanel();
        actions.Children.Add(Ui.Row(
            Ui.Button(Strings.HostConnectOpenAction, async () =>
            {
                if (SelectedHost() is not { } host) return;
                if (host.id != HostId) LoseInput();
                await Core.Call(new { op = "connect", host_id = host.id });
                await Refresh(true);
                RebuildHostList();
            }),
            Ui.Button(Strings.HostDisconnectAction, async () =>
            {
                if (SelectedHost() is not { } host) return;
                if (host.id == HostId) LoseInput();
                await Core.Call(new { op = "disconnect_host", host_id = host.id });
                await Refresh(true);
                RebuildHostList();
            }),
            Ui.Button(Strings.HostDetailsTitle, async () =>
            {
                if (SelectedHost() is not { } host) return;
                await Core.Call(new { op = "select_host", host_id = host.id });
                await Refresh(true);
                await HostResources();
            })));
        actions.Children.Add(Ui.Row(
            Ui.Button(Strings.HostAddButton, () =>
            {
                new HostEditor(window, Core, null).ShowDialog();
                _ = Refresh(true);
                return Task.CompletedTask;
            }),
            Ui.Button(Strings.HostEditButton, () =>
            {
                if (SelectedHost() is { } host)
                {
                    new HostEditor(window, Core, host).ShowDialog();
                    _ = Refresh(true);
                }
                return Task.CompletedTask;
            }),
            Ui.Button(Strings.HostRemoveAction, async () =>
            {
                if (SelectedHost() is { } host &&
                    Ui.ConfirmDestructive(window, Strings.HostRemoveConfirmTitle, Strings.HostRemoveConfirmMessage(host.Title), Strings.HostRemoveConfirmButton))
                {
                    await Core.Call(new { op = "remove_host", host_id = host.id });
                    await Refresh(true);
                    RebuildHostList();
                }
            }),
            Ui.Button(Strings.HostDeviceKeyButton, ShowKey),
            Ui.Button(Strings.HostDisconnectAllAction, async () =>
            {
                LoseInput();
                await Core.Call(new { op = "disconnect_all" });
                await Refresh(true);
                RebuildHostList();
            })));
        actions.Children.Add(new Separator { Margin = new Thickness(0, 6, 0, 6) });
        actions.Children.Add(Ui.Row(
            Ui.Button(Strings.StandaloneSettingsButton, () => OpenStandaloneSettingsDialog(window))));
        DockPanel.SetDock(actions, Dock.Bottom);
        body.Children.Add(actions);
        body.Children.Add(hostList);

        Action refreshAction = RebuildHostList;
        refreshHostsUi = refreshAction;
        RebuildHostList();
        window.Closed += (_, _) => { if (ReferenceEquals(refreshHostsUi, refreshAction)) refreshHostsUi = null; };
        window.ShowDialog();
        return Task.CompletedTask;
    }

    private Task OpenStandaloneSettingsDialog(Window owner)
    {
        new StandaloneSettingsDialog(owner, Core).ShowDialog();
        return Task.CompletedTask;
    }

    private async Task ToggleSelectedHostConnectionAsync()
    {
        if (HostId.Length == 0) return;
        string host = HostId;
        string conn = state.Text("connection");
        await Core.Call(new { op = conn is "Connected" or "Connecting" or "Reconnecting" or "AwaitingTrust" ? "disconnect_host" : "connect", host_id = host });
    }

    private static string FormatFailure(JsonElement failure) => (failure.Text("kind") is { Length: > 0 } kind ? kind : failure.Text("code")) switch
    {
        "Authentication" or "AuthRejected" => Strings.AuthFailureMessage(failure.Text("username")),
        "HostKeyChanged" => Strings.HostKeyChangedMessage(failure.Text("trusted_fingerprint"), failure.Text("presented_fingerprint")),
        _ => failure.Text("details"),
    };

    private void RenderFilterBar(int runningCount, int pendingCount)
    {
        filterBarHost.Children.Clear();

        Button optionsBtn = null!;
        optionsBtn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconSliders, 13), Strings.SessionListOptionsTooltip, () =>
        {
            OpenListOptionsMenu(optionsBtn);
            return Task.CompletedTask;
        });
        DockPanel.SetDock(optionsBtn, Dock.Right);
        filterBarHost.Children.Add(optionsBtn);

        if (showArchivedSessions)
        {
            // §2.4 Archived view shows "已归档会话 · 返回" in the filter bar slot.
            var archivedBar = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            archivedBar.Children.Add(new TextBlock
            {
                Text = Strings.ArchivedViewBanner,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = Ui.Muted,
                VerticalAlignment = VerticalAlignment.Center,
            });
            archivedBar.Children.Add(new TextBlock
            {
                Text = " · ",
                FontSize = 12,
                Foreground = Ui.Muted,
                VerticalAlignment = VerticalAlignment.Center,
            });
            var returnBtn = new Button
            {
                Content = Strings.ArchivedViewReturn,
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Foreground = Ui.Link,
                FontSize = 12,
                Padding = new Thickness(2, 2, 2, 2),
                Margin = new Thickness(0),
                Cursor = Cursors.Hand,
                VerticalAlignment = VerticalAlignment.Center,
            };
            returnBtn.Click += (_, _) =>
            {
                showArchivedSessions = false;
                sessionSignature = "";
                RenderSessions();
            };
            archivedBar.Children.Add(returnBtn);
            filterBarHost.Children.Add(archivedBar);
            return;
        }

        // §2.4 At most 3 filter items: 全部 · 运行中 · 待处理 (counts shown only on 运行中 & 待处理 when > 0)
        var pills = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        void AddPill(SessionListFilter filter, string label, int count)
        {
            bool active = activeSessionFilter == filter;
            string caption = filter != SessionListFilter.All && count > 0
                ? $"{label} {Strings.FormatCountBadge(count)}"
                : label;
            var btn = new Button
            {
                Content = caption,
                FontSize = 12,
                FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal,
                Background = active ? Ui.Selected : Brushes.Transparent,
                Foreground = active ? Ui.Link : Ui.Muted,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(8, 4, 8, 4),
                Margin = new Thickness(0, 0, 4, 0),
                Cursor = Cursors.Hand,
            };
            btn.Click += (_, _) =>
            {
                if (activeSessionFilter == filter) return;
                activeSessionFilter = filter;
                sessionSignature = "";
                RenderSessions();
            };
            pills.Children.Add(btn);
        }

        AddPill(SessionListFilter.All, Strings.SessionFilterAll, 0);
        AddPill(SessionListFilter.Running, Strings.SessionFilterRunning, runningCount);
        AddPill(SessionListFilter.Pending, Strings.SessionFilterPending, pendingCount);
        filterBarHost.Children.Add(pills);
    }

    private void OpenListOptionsMenu(Button anchor)
    {
        // §2.4 Single "list options" menu: Provider filter, Group by project, Sort ▸, Show archived.
        var menu = new ContextMenu { PlacementTarget = anchor, Placement = PlacementMode.Bottom };

        var providerMenu = new MenuItem { Header = Strings.SessionListProviderFilter };
        var allProvidersItem = new MenuItem { Header = Strings.SessionListProviderAll, IsCheckable = true, IsChecked = activeProviderFilter is null };
        allProvidersItem.Click += (_, _) => { activeProviderFilter = null; sessionSignature = ""; RenderSessions(); };
        providerMenu.Items.Add(allProvidersItem);

        var providerIds = state.Array("host_connections")
            .SelectMany(h => h.Array("providers").Select(p => p.Text("id"))
                .Concat(h.Array("sessions").Select(s => s.Text("provider"))))
            .Where(id => id.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(id => id, StringComparer.OrdinalIgnoreCase)
            .ToArray();
        foreach (string pid in providerIds)
        {
            string captured = pid;
            var pItem = new MenuItem
            {
                Header = ProviderLabel(pid),
                IsCheckable = true,
                IsChecked = string.Equals(activeProviderFilter, pid, StringComparison.OrdinalIgnoreCase),
            };
            pItem.Click += (_, _) => { activeProviderFilter = captured; sessionSignature = ""; RenderSessions(); };
            providerMenu.Items.Add(pItem);
        }
        menu.Items.Add(providerMenu);

        var groupItem = new MenuItem { Header = Strings.GroupByProject, IsCheckable = true, IsChecked = groupByProjectEnabled };
        groupItem.Click += (_, _) => { groupByProjectEnabled = !groupByProjectEnabled; sessionSignature = ""; RenderSessions(); };
        menu.Items.Add(groupItem);

        var sortMenu = new MenuItem { Header = Strings.SessionListSortMenu };
        (string Key, string Label)[] sorts =
        [
            ("Newest", Strings.SortNewest),
            ("Oldest", Strings.SortOldest),
            ("RecentActivity", Strings.SortRecentActivity),
            ("Title", Strings.SortTitle),
        ];
        foreach (var (key, label) in sorts)
        {
            string captured = key;
            var sItem = new MenuItem
            {
                Header = label,
                IsCheckable = true,
                IsChecked = string.Equals(currentSortOrder, key, StringComparison.OrdinalIgnoreCase),
            };
            sItem.Click += async (_, _) =>
            {
                currentSortOrder = captured;
                await Safe(new { op = "set_workspace_sort", order = captured });
            };
            sortMenu.Items.Add(sItem);
        }
        menu.Items.Add(sortMenu);

        menu.Items.Add(new Separator());
        var archivedItem = new MenuItem { Header = Strings.ShowArchivedSessions, IsCheckable = true, IsChecked = showArchivedSessions };
        archivedItem.Click += (_, _) =>
        {
            showArchivedSessions = !showArchivedSessions;
            if (showArchivedSessions) activeSessionFilter = SessionListFilter.All;
            sessionSignature = "";
            RenderSessions();
        };
        menu.Items.Add(archivedItem);

        // §2.4 / Issue 2: "全部标为已读" in list options menu whenever unread_total > 0.
        if (InboxSnapshotSummary.FromSnapshot(state).UnreadTotal > 0)
        {
            menu.Items.Add(new Separator());
            var markAllReadItem = new MenuItem { Header = Strings.InboxMarkAllRead };
            markAllReadItem.Click += async (_, _) =>
            {
                await Core.MarkAllNotificationsReadAsync();
                cachedNotices = await Core.GetNotificationsAsync();
                await Refresh(true);
            };
            menu.Items.Add(markAllReadItem);
        }

        menu.IsOpen = true;
    }

    private void RenderSessions()
    {
        var order = state.Field("workspace_session_order");
        if (order.ValueKind != JsonValueKind.Array) return;

        string query = sessionSearch.Text.Trim();
        var effectiveSelected = EffectiveSelectedSessionKey();
        string selectedHost = effectiveSelected?.HostId ?? "";
        string selectedId = effectiveSelected?.SessionId ?? "";
        string ordering = state.Text("workspace_session_sort");
        if (ordering.Length > 0) currentSortOrder = ordering;
        var workspaces = state.Array("host_connections").ToArray();
        var pendingActions = state.Array("pending_actions").ToArray();

        bool viewingConversation = IsConversationCurrentlyVisible();
        string pendingSig = string.Join(",", pendingActions.Select(p => p.Text("host_id") + "/" + p.Text("session_id") + ":" + p.Text("kind")));
        string archiveSig = archiveCoordinator.BuildOverrideSignature();
        bool selectionCleared = IsCurrentSelectionCleared();
        string signature = $"{order.Raw()}|{state.Field("hosts").Raw()}|{state.Field("control_room").Field("hosts").Raw()}|{selectedHost}|{selectedId}|{selectionCleared}|{archiveSig}|{viewingConversation}|{state.Number("unread_total")}|{ordering}|{showArchivedSessions}|{groupByProjectEnabled}|{activeSessionFilter}|{activeProviderFilter}|{query}|{state.Text("response_phase")}|{state.Text("agent_pause")}|{relativeTimeBucket}|{pendingSig}|"
            + string.Concat(workspaces.Select(h => h.Text("connection") + h.Field("sessions").Raw()));
        if (signature == sessionSignature)
        {
            // Never let signature early-return leave WPF ListBox.SelectedItem desynced from Core truth.
            SyncSessionListSelectionToCore();
            return;
        }

        var hostNames = state.Array("hosts").ToDictionary(h => h.Text("id"), h => h.Text("host"));
        var hostAliases = state.Array("hosts").ToDictionary(h => h.Text("id"), SessionHostFormatter.ExtractAlias);
        var controlRoomHostLabels = SessionHostFormatter.ResolveControlRoomHostLabels(state);
        var connections = workspaces.ToDictionary(w => w.Text("host_id"), w => w.Text("connection"));
        var rows = workspaces.SelectMany(w => w.Array("sessions")
            .Select(s => (Key: new SessionTarget(w.Text("host_id"), s.Text("id")), Session: s)))
            .ToDictionary(r => r.Key, r => r.Session);

        // §2.2 Multi-host gate computed once at workspace level from non-archived sessions;
        // invariant across filters, search, archived view, and project grouping.
        bool showHostCue = SessionHostFormatter.ShouldShowHostCue(state);

        var approvalTargets = pendingActions.Where(p => p.Text("kind") == "Approval")
            .Select(p => new SessionTarget(p.Text("host_id"), p.Text("session_id")))
            .ToHashSet();
        var questionTargets = pendingActions.Where(p => p.Text("kind") == "Question")
            .Select(p => new SessionTarget(p.Text("host_id"), p.Text("session_id")))
            .ToHashSet();

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        bool activeHasResponse = SessionStatusPresenter.IsActiveResponsePhase(state.Text("response_phase"));
        bool activeIsPaused = state.Text("agent_pause") == "Paused";

        bool before = rendering;
        rendering = true;
        try
        {
            var candidates = new List<(SessionTarget Target, JsonElement Session, SessionRowPresentation Presentation, bool Connected, int RawUnread, bool IsArchiving)>();
            int runningCount = 0;
            int pendingCount = 0;

            foreach (var key in order.Array())
            {
                var target = new SessionTarget(key.Text("host_id"), key.Text("session_id"));
                if (!rows.TryGetValue(target, out var session) || !hostNames.TryGetValue(target.Host, out var hostName)) continue;
                var sessionKey = new WorkspaceSessionKey(target.Host, target.Id);
                bool selected = effectiveSelected == sessionKey;
                bool isViewingThis = viewingConversation && selected;
                bool isArchived = archiveCoordinator.EffectiveArchived(sessionKey, session.Flag("archived"));
                bool isArchiving = archiveCoordinator.IsArchiving(sessionKey);
                if (showArchivedSessions != isArchived) continue;
                if (session.Flag("delegated_child") && query.Length == 0 && !selected) continue;
                if (!string.IsNullOrEmpty(activeProviderFilter) && !string.Equals(session.Text("provider"), activeProviderFilter, StringComparison.OrdinalIgnoreCase)) continue;
                if (!MatchesSession(session, hostName, query)) continue;

                bool connected = connections[target.Host] == "Connected";
                // U2 & U4: Read session.unread_count directly from Rust JSON; suppress ONLY while actually viewing.
                int rawUnread = (int)Math.Clamp(session.Number("unread_count"), 0, int.MaxValue);
                var presentation = SessionRowPresenter.Build(
                    session,
                    target.Host,
                    hostName,
                    connected,
                    selected,
                    unreadCount: rawUnread,
                    nowMs: nowMs,
                    hasActiveResponse: selected && activeHasResponse,
                    hasApproval: approvalTargets.Contains(target) || (selected && state.Field("approval").ValueKind == JsonValueKind.Object),
                    hasQuestion: questionTargets.Contains(target) || (selected && state.Field("question").ValueKind == JsonValueKind.Object),
                    isPaused: selected && activeIsPaused,
                    showHostCue: showHostCue,
                    hostAlias: hostAliases.GetValueOrDefault(target.Host),
                    controlRoomHostLabel: controlRoomHostLabels.GetValueOrDefault(target.Host),
                    isViewingConversation: isViewingThis,
                    archivedOverride: isArchived);

                if (!isArchived)
                {
                    if (presentation.Status.IsRunning) runningCount++;
                    // U6: 待处理 = Approval + Question only.
                    if (presentation.Status.IsPendingAction) pendingCount++;
                }

                if (!SessionRowPresenter.MatchesFilter(presentation.Status, activeSessionFilter, isArchived)) continue;
                candidates.Add((target, session, presentation, connected, rawUnread, isArchiving));
            }

            RenderFilterBar(runningCount, pendingCount);

            var desiredItems = new List<ListBoxItem>();
            var visibleKeys = new List<WorkspaceSessionKey>();
            var nextRenderedRows = new Dictionary<WorkspaceSessionKey, (string RowSignature, ListBoxItem Item)>();
            var nextRenderedHeaders = new Dictionary<string, (string Title, int Count, ListBoxItem Item)>(StringComparer.Ordinal);
            ListBoxItem? selectedItem = null;

            ListBoxItem GetOrBuildRow((SessionTarget Target, JsonElement Session, SessionRowPresentation Presentation, bool Connected, int RawUnread, bool IsArchiving) row)
            {
                var rowKey = new WorkspaceSessionKey(row.Target.Host, row.Target.Id);
                string coreStatus = row.Session.Text("status");
                string rawTitle = row.Session.Text("title").Trim();
                var m = row.Presentation;
                string rowSig = $"{m.ProviderId}|{m.Title}|{rawTitle}|{m.RelativeTime}|{(int)m.Status.Tone}|{m.Status.ShowDot}|{m.Status.Label}|{m.Status.DimIcon}|{m.Preview}|{m.HostCue}|{m.UnreadCount}|{m.IsSelected}|{m.IsArchived}|{row.Connected}|{coreStatus}|{row.RawUnread}|{row.IsArchiving}|{m.Tooltip}|{m.AccessibilityLabel}";
                ListBoxItem item;
                if (renderedSessionRows.TryGetValue(rowKey, out var cached) && cached.RowSignature == rowSig)
                {
                    item = cached.Item;
                }
                else
                {
                    item = BuildSessionRow(row.Target, row.Session, row.Presentation, row.Connected, row.RawUnread, row.IsArchiving);
                }
                nextRenderedRows[rowKey] = (rowSig, item);
                visibleKeys.Add(rowKey);
                if (row.Presentation.IsSelected) selectedItem = item;
                return item;
            }

            if (groupByProjectEnabled && candidates.Count > 0)
            {
                var projectGroups = ProjectGrouping.Group(
                    candidates,
                    Strings.ProjectGroupOther,
                    row => GitWorkspaceSummary.From(row.Session.Field("git_workspace")));
                foreach (var group in projectGroups)
                {
                    ListBoxItem headerItem;
                    if (renderedGroupHeaders.TryGetValue(group.Key, out var cachedHeader)
                        && cachedHeader.Title == group.Title
                        && cachedHeader.Count == group.Items.Count)
                    {
                        headerItem = cachedHeader.Item;
                    }
                    else
                    {
                        // §2.4: Group header 12pt SemiBold Muted, repo name left + count right (no Link/Action color).
                        var groupHeader = new DockPanel { Margin = new Thickness(12, 10, 12, 4) };
                        var countLabel = new TextBlock
                        {
                            Text = group.Items.Count.ToString(CultureInfo.InvariantCulture),
                            FontSize = 12,
                            FontWeight = FontWeights.SemiBold,
                            Foreground = Ui.Muted,
                        };
                        DockPanel.SetDock(countLabel, Dock.Right);
                        groupHeader.Children.Add(countLabel);
                        groupHeader.Children.Add(new TextBlock
                        {
                            Text = group.Title,
                            FontSize = 12,
                            FontWeight = FontWeights.SemiBold,
                            Foreground = Ui.Muted,
                            TextTrimming = TextTrimming.CharacterEllipsis,
                        });
                        headerItem = new ListBoxItem { Content = groupHeader, IsEnabled = false, Focusable = false };
                    }
                    nextRenderedHeaders[group.Key] = (group.Title, group.Items.Count, headerItem);
                    desiredItems.Add(headerItem);

                    foreach (var row in group.Items)
                    {
                        desiredItems.Add(GetOrBuildRow(row));
                    }
                }
            }
            else
            {
                foreach (var row in candidates)
                {
                    desiredItems.Add(GetOrBuildRow(row));
                }
            }

            if (desiredItems.Count == 0)
            {
                desiredItems.Add(new ListBoxItem
                {
                    Content = new TextBlock
                    {
                        Text = query.Length == 0 ? Strings.SessionsEmpty : Strings.SessionsNoMatch,
                        FontSize = 12,
                        Foreground = Ui.Muted,
                        Margin = new Thickness(12, 12, 12, 12),
                    },
                    IsEnabled = false,
                    Focusable = false,
                });
            }

            renderedSessionRows.Clear();
            foreach (var kv in nextRenderedRows)
            {
                renderedSessionRows[kv.Key] = kv.Value;
            }
            renderedGroupHeaders.Clear();
            foreach (var kv in nextRenderedHeaders)
            {
                renderedGroupHeaders[kv.Key] = kv.Value;
            }
            lastVisibleSessionKeys = visibleKeys;

            SessionListDiffReconciler.ReconcileInPlace(sessions.Items, desiredItems);
            sessions.SelectedItem = selectedItem;
            sessionSignature = signature;
        }
        finally { rendering = before; }
    }

    private static bool MatchesSession(JsonElement session, string host, string query) =>
        SessionListMatcher.MatchesQuery(session, host, query);

    /// <summary>§2.1 &amp; §2.2 strict 2-line, 52 DIP, borderless session row with right-click menu (§2.3).</summary>
    private ListBoxItem BuildSessionRow(SessionTarget target, JsonElement session, SessionRowPresentation model, bool connected, int rawUnreadCount, bool isArchiving = false)
    {
        string host = target.Host, id = target.Id;
        string coreStatus = session.Text("status");
        string rawSessionTitle = session.Text("title").Trim();

        var grid = new Grid { ClipToBounds = false };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        // Leading 28×28 harness icon + bottom-right 8px status dot + top-right Link unread count badge (§1.4 & §2.1)
        var icon = ThemeIcons.BuildHarnessBadge(
            model.ProviderId,
            model.Status,
            SessionRowPresentation.DesktopHarnessIconSize,
            model.IsSelected ? Ui.Selected : Ui.Surface,
            model.UnreadCount);
        icon.Margin = new Thickness(0, 0, SessionRowPresentation.DesktopIconGap, 0);
        Grid.SetColumn(icon, 0);
        grid.Children.Add(icon);

        // Two-line text column
        var linesGrid = new Grid { VerticalAlignment = VerticalAlignment.Center };
        linesGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        linesGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        // Line 1: Title (14pt Medium / SemiBold if selected) + Relative Time (11pt Muted tabular; zero unread dot on L1/L2)
        var line1 = new DockPanel();
        TextBlock? timeBlock = null;
        if (model.RelativeTime.Length > 0)
        {
            timeBlock = new TextBlock
            {
                Text = model.RelativeTime,
                FontSize = 11,
                Foreground = Ui.Muted,
                TextWrapping = TextWrapping.NoWrap,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(8, 0, 0, 0),
            };
            Typography.SetNumeralAlignment(timeBlock, FontNumeralAlignment.Tabular);
            DockPanel.SetDock(timeBlock, Dock.Right);
            line1.Children.Add(timeBlock);
        }
        var titleBlock = new TextBlock
        {
            Text = model.Title,
            FontSize = 14,
            FontWeight = model.IsSelected ? FontWeights.SemiBold : FontWeights.Medium,
            Foreground = Ui.Text,
            TextWrapping = TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        line1.Children.Add(titleBlock);
        Grid.SetRow(line1, 0);
        linesGrid.Children.Add(line1);

        // Line 2: [Status label · ] Preview (12pt Muted) + optional multi-host cue (11pt Muted tabular, middle-truncated, right-aligned with time)
        var line2 = new DockPanel { Margin = new Thickness(0, SessionRowPresentation.DesktopLineSpacing, 0, 0), MinHeight = 16 };
        TextBlock? hostBlock = null;
        if (model.HostCue is { Length: > 0 } rawHostCue)
        {
            double initialColWidth = EstimateSessionTextColumnWidth();
            double initialMaxWidth = SessionRowPresentation.ComputeHostCueMaxWidth(initialColWidth);
            hostBlock = new TextBlock
            {
                FontSize = 11,
                FontWeight = FontWeights.Normal,
                Foreground = Ui.Muted,
                TextWrapping = TextWrapping.NoWrap,
                TextTrimming = TextTrimming.None,
                MaxWidth = initialMaxWidth,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Right,
                Margin = new Thickness(SessionRowPresentation.HostCueLeadingGap, 0, 0, 0),
            };
            Typography.SetNumeralAlignment(hostBlock, FontNumeralAlignment.Tabular);
            hostBlock.Text = MiddleTruncateHostLabel(rawHostCue, initialMaxWidth, hostBlock);

            double lastMeasuredColWidth = -1;
            string capturedHostCue = rawHostCue;
            var capturedHostBlock = hostBlock;
            linesGrid.SizeChanged += (_, e) =>
            {
                double colW = e.NewSize.Width;
                if (colW <= 0 || Math.Abs(colW - lastMeasuredColWidth) <= 0.5) return;
                lastMeasuredColWidth = colW;
                double maxW = SessionRowPresentation.ComputeHostCueMaxWidth(colW);
                capturedHostBlock.MaxWidth = maxW;
                capturedHostBlock.Text = MiddleTruncateHostLabel(capturedHostCue, maxW, capturedHostBlock);
            };

            DockPanel.SetDock(hostBlock, Dock.Right);
            line2.Children.Add(hostBlock);
        }

        var line2Block = new TextBlock
        {
            FontSize = 12,
            TextWrapping = TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (!string.IsNullOrEmpty(model.Status.Label))
        {
            line2Block.Inlines.Add(new Run(model.Status.Label)
            {
                Foreground = ThemeIcons.ToneBrush(model.Status.Tone),
            });
            if (!string.IsNullOrEmpty(model.Preview))
            {
                line2Block.Inlines.Add(new Run(" · ") { Foreground = Ui.Muted });
            }
        }
        if (!string.IsNullOrEmpty(model.Preview))
        {
            line2Block.Inlines.Add(new Run(model.Preview) { Foreground = Ui.Muted });
        }
        line2.Children.Add(line2Block);
        Grid.SetRow(line2, 1);
        linesGrid.Children.Add(line2);

        Grid.SetColumn(linesGrid, 1);
        grid.Children.Add(linesGrid);

        // §2.1: 52 DIP minimum height at default text scale; grows with system font size without clipping, never grows for content.
        var rowPlate = new Border
        {
            MinHeight = SessionRowPresentation.DesktopRowHeight,
            Padding = new Thickness(
                SessionRowPresentation.DesktopHorizontalPadding,
                SessionRowPresentation.DesktopVerticalPadding,
                SessionRowPresentation.DesktopHorizontalPadding,
                SessionRowPresentation.DesktopVerticalPadding),
            CornerRadius = new CornerRadius(SessionRowPresentation.DesktopCornerRadius),
            BorderThickness = new Thickness(0),
            Background = model.IsSelected ? Ui.Selected : Brushes.Transparent,
            Cursor = Cursors.Hand,
            ClipToBounds = false,
            Child = grid,
        };
        rowPlate.Tag = new SessionRowVisualHandles(rowPlate, icon, linesGrid, titleBlock, timeBlock, hostBlock, model.SessionId, model.UnreadCount);

        if (!model.IsSelected)
        {
            rowPlate.MouseEnter += (_, _) =>
            {
                rowPlate.Background = Ui.HoverLayer;
                ThemeIcons.UpdateHarnessRing(icon, Ui.HoverLayer);
            };
            rowPlate.MouseLeave += (_, _) =>
            {
                rowPlate.Background = Brushes.Transparent;
                ThemeIcons.UpdateHarnessRing(icon, Ui.Surface);
            };
        }

        // §2.1: 2 DIP vertical gap between consecutive session rows.
        var item = new ListBoxItem
        {
            Content = rowPlate,
            Tag = target,
            ToolTip = model.Tooltip,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Margin = new Thickness(0, 1, 0, 1),
        };
        AutomationProperties.SetName(item, model.AccessibilityLabel);

        // §2.3 Right-click context menu in exact spec order:
        // [MarkRead if unread > 0] | Rename | Handoff | [Resume if released] | Separator | Archive/Restore | Delete.
        var contextMenu = new ContextMenu();
        foreach (var entry in SessionRowPresenter.BuildContextMenu(connected, model.IsArchived, coreStatus, rawUnreadCount, isArchiving))
        {
            if (entry.Kind == SessionContextActionKind.Separator)
            {
                contextMenu.Items.Add(new Separator());
                continue;
            }
            var mi = new MenuItem
            {
                Header = entry.Label,
                IsEnabled = entry.IsEnabled,
                Foreground = entry.IsDestructive ? Ui.Error : Ui.Text,
            };
            switch (entry.Kind)
            {
                case SessionContextActionKind.MarkRead:
                    mi.Click += async (_, _) => await MarkSessionReadAndRefreshLocalAsync(host, id);
                    break;
                case SessionContextActionKind.Rename:
                    mi.Click += async (_, _) => await OpenRenameSessionDialogAsync(host, id, rawSessionTitle);
                    break;
                case SessionContextActionKind.Handoff:
                    mi.Click += async (_, _) => await OpenSessionHandoff(host, id);
                    break;
                case SessionContextActionKind.Resume:
                    // Issue 2: Resume session also acknowledges unread notices first.
                    mi.Click += async (_, _) => await ResumeSessionAndMarkReadAsync(host, id);
                    break;
                case SessionContextActionKind.ArchiveOrRestore:
                    bool nextArchived = !model.IsArchived;
                    mi.Click += async (_, _) => await ArchiveSessionAsync(host, id, nextArchived);
                    break;
                case SessionContextActionKind.Delete:
                    mi.Click += async (_, _) =>
                    {
                        if (Ui.ConfirmDestructive(this, Strings.SessionDeleteConfirmTitle, Strings.SessionDeleteConfirmMessage, Strings.ConfirmDeleteButton))
                        {
                            await Safe(new { op = "delete_session", host_id = host, session_id = id });
                            await Refresh(true);
                        }
                    };
                    break;
            }
            contextMenu.Items.Add(mi);
        }
        item.ContextMenu = contextMenu;
        return item;
    }

    private Task OpenRenameSessionDialogAsync(string hostId, string sessionId, string currentRawTitle)
    {
        if (client is null || closing || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId))
            return Task.CompletedTask;

        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(Ui.Label(Strings.SessionRenameTitle, 16, Ui.Text));
        var inputBox = new TextBox
        {
            Text = currentRawTitle,
            Margin = new Thickness(0, 6, 0, 4),
            ToolTip = Strings.SessionRenamePlaceholder,
        };
        panel.Children.Add(inputBox);

        var errorLabel = new TextBlock
        {
            FontSize = 12,
            Foreground = Ui.Error,
            Margin = new Thickness(0, 0, 0, 8),
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed,
        };
        panel.Children.Add(errorLabel);

        var dialog = new Window
        {
            Owner = this,
            Title = Strings.SessionRenameTitle,
            Width = 420,
            SizeToContent = SizeToContent.Height,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            Content = panel,
        };

        var cancelBtn = new Button
        {
            Content = Strings.CancelButton,
            IsCancel = true,
            Background = Ui.Field,
            Foreground = Ui.Text,
        };
        cancelBtn.Click += (_, _) => dialog.Close();

        bool saving = false;
        Button saveBtn = null!;
        async Task SubmitAsync()
        {
            if (saving) return;
            var validation = SessionRenameValidator.Validate(inputBox.Text);
            if (!validation.IsValid)
            {
                // Keep old title and show inline error when empty.
                errorLabel.Text = validation.ErrorMessage ?? Strings.SessionRenameEmptyError;
                errorLabel.Visibility = Visibility.Visible;
                inputBox.Focus();
                return;
            }
            saving = true;
            saveBtn.IsEnabled = false;
            cancelBtn.IsEnabled = false;
            try
            {
                await Core.RenameSessionAsync(hostId, sessionId, validation.TrimmedTitle);
                dialog.Close();
                await Refresh(true);
            }
            catch (Exception error)
            {
                errorLabel.Text = error.Message;
                errorLabel.Visibility = Visibility.Visible;
            }
            finally
            {
                saving = false;
                saveBtn.IsEnabled = true;
                cancelBtn.IsEnabled = true;
            }
        }

        saveBtn = new Button
        {
            Content = Strings.SaveButton,
            Background = Ui.Action,
            Foreground = Ui.OnAction,
            FontWeight = FontWeights.SemiBold,
            BorderThickness = new Thickness(0),
            Margin = new Thickness(0),
        };
        saveBtn.Click += async (_, _) => await SubmitAsync();
        inputBox.PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                await SubmitAsync();
            }
        };

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 8, 0, 0),
        };
        actions.Children.Add(cancelBtn);
        actions.Children.Add(saveBtn);
        panel.Children.Add(actions);

        dialog.Loaded += (_, _) =>
        {
            inputBox.Focus();
            inputBox.SelectAll();
        };
        dialog.ShowDialog();
        return Task.CompletedTask;
    }

    private double EstimateSessionTextColumnWidth()
    {
        double listWidth = sessions.ActualWidth > 0 ? sessions.ActualWidth : 259.0;
        double reserved = SessionRowPresentation.DesktopHorizontalPadding * 2
            + SessionRowPresentation.DesktopHarnessIconSize
            + SessionRowPresentation.DesktopIconGap;
        double available = listWidth - reserved;
        return available > 60.0 ? available : SessionRowPresentation.DefaultDesktopTextColumnWidth;
    }

    private static string MiddleTruncateHostLabel(string text, double maxWidth, TextBlock target)
    {
        if (string.IsNullOrEmpty(text) || maxWidth <= 0) return "";
        var typeface = new Typeface(target.FontFamily, target.FontStyle, target.FontWeight, target.FontStretch);
        double fontSize = target.FontSize;
        double pixelsPerDip = VisualTreeHelper.GetDpi(target).PixelsPerDip;
        if (pixelsPerDip <= 0) pixelsPerDip = 1.0;

        // Reserve 1 DIP safety margin so Tabular numeral glyphs never clip against MaxWidth.
        double budget = Math.Max(0.0, maxWidth - 1.0);
        return SessionHostFormatter.MiddleTruncate(text, budget, candidate =>
        {
            var ft = new FormattedText(
                candidate,
                CultureInfo.CurrentCulture,
                FlowDirection.LeftToRight,
                typeface,
                fontSize,
                Brushes.Transparent,
                new NumberSubstitution(),
                pixelsPerDip);
            return ft.WidthIncludingTrailingWhitespace;
        });
    }

    private async Task InspectAssociatedTask(string host, string parent, JsonElement task)
    {
        var detail = new Window
        {
            Owner = this,
            Title = task.Text("name"),
            Width = 640,
            Height = 480,
            Background = Ui.Background,
            Foreground = Ui.Text,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
        };
        var body = new DockPanel { Margin = new Thickness(12) };
        var header = new StackPanel();
        var subtitleParts = new List<string>();
        if (task.Text("machine") is { Length: > 0 } machine) subtitleParts.Add(machine);
        if (task.Text("provider") is { Length: > 0 } childProvider) subtitleParts.Add(ProviderLabel(childProvider));
        string roleTag = SubagentDisplayInfo.FormatRoleAndLabel(task);
        if (roleTag.Length > 0) subtitleParts.Add(roleTag);
        subtitleParts.Add(Strings.AssociatedStatusLabel(task.Text("status")));
        header.Children.Add(Ui.Label(string.Join(" · ", subtitleParts), 12, Ui.Muted));
        if (SubagentDisplayInfo.PermissionBadge(task) is { Length: > 0 } policyBadge)
        {
            bool isAuto = string.Equals(task.Text("delegation_policy"), "auto", StringComparison.OrdinalIgnoreCase);
            header.Children.Add(Ui.Label($"[{policyBadge}]", 12, isAuto ? Ui.Warning : Ui.Link));
        }
        string target = task.Text("host_id"), session = task.Text("session_id");
        if (target.Length > 0 && session.Length > 0)
        {
            bool childConnected = task.Field("connected").ValueKind == JsonValueKind.True
                || (task.Field("connected").ValueKind != JsonValueKind.False
                    && state.Array("host_connections").Any(c => c.Text("host_id") == target && c.Text("connection") == "Connected"));
            var open = Ui.Button(Strings.OpenChildSessionButton, async () =>
            {
                await OpenSessionAndMarkReadAsync(target, session);
                detail.Close();
            });
            open.IsEnabled = childConnected;
            header.Children.Add(open);
        }
        DockPanel.SetDock(header, Dock.Top);
        body.Children.Add(header);
        var preview = new ListBox { ItemTemplate = chat.ItemTemplate, ItemContainerStyle = chat.ItemContainerStyle };
        body.Children.Add(preview);
        detail.Content = body;
        detail.Loaded += async (_, _) =>
        {
            try
            {
                var page = await Core.Call(new { op = "inspect_subagent", host_id = host, parent_id = parent, child_id = task.Text("id") });
                var grouped = TranscriptEntryGrouper.Group(page.Array("items").ToArray());
                preview.ItemsSource = grouped.Select(entry => new ChatRow(
                    id: entry.Id,
                    groupItems: entry.Items,
                    isToolGroupRow: entry.IsToolGroup,
                    openAttachment: null,
                    context: "")).ToArray();
                if (page.Flag("has_older")) header.Children.Add(Ui.Label(Strings.AssociatedTasksRecentHint, 12, Ui.Muted));
            }
            catch { header.Children.Add(Ui.Label(Strings.AssociatedTasksLoadFailed, 12, Ui.Muted)); }
        };
        detail.ShowDialog();
    }

    private void RenderComposer()
    {
        bool selectionCleared = IsCurrentSelectionCleared();
        var composer = state.Field("composer");
        if (selectionCleared)
        {
            modelSignature = "";
            models.ItemsSource = Array.Empty<Selection>();
            models.Visibility = Visibility.Collapsed;
            efforts.ItemsSource = Array.Empty<string>();
            efforts.Visibility = Visibility.Collapsed;
            uploadPanel.Children.Clear();
            composerAddButton.IsEnabled = false;
            composerSettingsButton.Visibility = Visibility.Collapsed;
            RenderSelectedSkillChips();
            if (skillPopup.IsOpen) CloseSkillMenu();
            return;
        }

        string signature = composer.Field("models").Raw() + composer.Text("model") + composer.Text("effort");
        if (signature != modelSignature)
        {
            modelSignature = signature;
            var modelItems = composer.Array("models").Select(m => new Selection(m.Text("model"), m.Text("name"))).ToList();
            models.ItemsSource = modelItems;
            models.SelectedValue = composer.Text("model");
            models.Visibility = modelItems.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            UpdateEfforts();
            efforts.SelectedItem = composer.Text("effort");
        }

        uploadPanel.Children.Clear();
        foreach (var upload in composer.Array("uploads"))
        {
            string id = upload.Field("file").Text("id"), host = HostId, agent = AgentId;
            string prefix = upload.Flag("failed") ? Strings.UploadStatusFailed : upload.Flag("ready") ? Strings.UploadStatusReady : Strings.UploadStatusUploading;
            uploadPanel.Children.Add(Ui.Button(prefix + upload.Field("file").Text("name") + "  ×", async () => await Core.Call(new { op = "remove_attachment", host_id = host, agent_id = agent, upload_id = id })));
        }

        bool canChoose = CanChooseSkills();
        composerAddButton.IsEnabled = state.Text("connection") == "Connected" && AgentId.Length > 0;
        composerSettingsButton.Visibility = AgentId.Length > 0
            && (composer.Array("settings").Any() || composer.Field("usage").ValueKind == JsonValueKind.Object)
            ? Visibility.Visible
            : Visibility.Collapsed;

        RenderSelectedSkillChips();
        if (!canChoose && skillPopup.IsOpen) CloseSkillMenu();
        else if (skillPopup.IsOpen) RenderSkillMenu();
    }

    private void UpdateComposerPrimaryAction()
    {
        bool selectionCleared = IsCurrentSelectionCleared();
        bool connected = state.ValueKind == JsonValueKind.Object && state.Text("connection") == "Connected";
        bool hasAgent = !selectionCleared && AgentId.Length > 0;
        var composer = state.ValueKind == JsonValueKind.Object ? state.Field("composer") : default;
        bool hasPayload = !selectionCleared && (!string.IsNullOrWhiteSpace(draft.Text)
            || composer.Array("uploads").Any()
            || composer.Field("skills").Array("selected").Any());
        var activeSession = !selectionCleared && state.ValueKind == JsonValueKind.Object
            ? state.Array("sessions").FirstOrDefault(s => s.Text("id") == SessionId)
            : default;
        string sessionStatus = activeSession.ValueKind == JsonValueKind.Object ? activeSession.Text("status") : "";
        bool isAgentRunning = !selectionCleared && (sessionStatus is "working" or "starting"
            || SessionStatusPresenter.IsActiveResponsePhase(state.Text("response_phase")));

        currentComposerActionMode = ComposerActionState.Resolve(
            connected,
            hasAgent,
            hasPayload,
            sending.Contains(context),
            isAgentRunning);

        switch (currentComposerActionMode)
        {
            case ComposerActionMode.SendEnabled:
                primaryActionButton.IsEnabled = true;
                primaryActionButton.ToolTip = Strings.SendTooltip;
                AutomationProperties.SetName(primaryActionButton, Strings.SendAction);
                primaryActionCircle.Background = Ui.Action;
                primaryActionCircle.BorderThickness = new Thickness(0);
                primaryActionCircle.Child = ThemeIcons.StrokeGlyph(ThemeIcons.IconSendArrow, 15, 2.0, Ui.OnAction);
                break;

            case ComposerActionMode.InterruptRunning:
                primaryActionButton.IsEnabled = true;
                primaryActionButton.ToolTip = Strings.InterruptTooltip;
                AutomationProperties.SetName(primaryActionButton, Strings.InterruptAction);
                primaryActionCircle.Background = Ui.Selected;
                primaryActionCircle.BorderBrush = Ui.Link;
                primaryActionCircle.BorderThickness = new Thickness(1);
                primaryActionCircle.Child = new System.Windows.Shapes.Rectangle
                {
                    Width = 11,
                    Height = 11,
                    RadiusX = 2,
                    RadiusY = 2,
                    Fill = Ui.Link,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                break;

            default:
                primaryActionButton.IsEnabled = false;
                primaryActionButton.ToolTip = Strings.SendTooltip;
                AutomationProperties.SetName(primaryActionButton, Strings.SendAction);
                primaryActionCircle.Background = Ui.Surface;
                primaryActionCircle.BorderBrush = Ui.Outline;
                primaryActionCircle.BorderThickness = new Thickness(1);
                primaryActionCircle.Child = ThemeIcons.StrokeGlyph(ThemeIcons.IconSendArrow, 15, 2.0, Ui.DisabledForeground);
                break;
        }
    }

    private Task OpenComposerAddMenuAsync()
    {
        var menu = new ContextMenu { PlacementTarget = composerAddButton, Placement = PlacementMode.Top };
        var attachItem = new MenuItem
        {
            Header = Strings.AddAttachmentMenu,
            IsEnabled = state.Text("connection") == "Connected" && AgentId.Length > 0,
        };
        attachItem.Click += async (_, _) => await Upload();
        menu.Items.Add(attachItem);

        if (CanChooseSkills())
        {
            var skillsItem = new MenuItem { Header = Strings.SkillsMenuAction };
            skillsItem.Click += async (_, _) => await Skills();
            menu.Items.Add(skillsItem);
        }
        menu.IsOpen = true;
        return Task.CompletedTask;
    }

    private void UpdateEfforts()
    {
        bool before = rendering;
        rendering = true;
        var model = state.Field("composer").Array("models").FirstOrDefault(m => m.Text("model") == models.SelectedValue as string);
        var effortList = model.Array("efforts").Select(e => e.Text()).ToList();
        efforts.ItemsSource = effortList;
        efforts.SelectedItem = model.Text("default_effort");
        efforts.Visibility = effortList.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        rendering = before;
    }

    private async Task SetModel()
    {
        if (models.SelectedValue is string model && AgentId.Length > 0)
        {
            await Safe(new { op = "set_chat_model", host_id = HostId, agent_id = AgentId, model, effort = efforts.SelectedItem as string ?? "" });
        }
    }

    private async Task LoadOlderHistory(bool userInitiatedOrdinaryPaging = true)
    {
        if (userInitiatedOrdinaryPaging)
        {
            ClearPendingFindLoadOlder();
        }
        var h = state.Field("history");
        if (requestingOlder || !h.Flag("has_older") || h.Flag("loading") ||
            state.Text("conversation_context") != conversation.Context) return;
        requestingOlder = true;
        try { await Core.Call(new { op = "load_older_history", context = conversation.Context }); }
        finally { requestingOlder = false; }
    }

    private static double GetMonotonicMs() => Stopwatch.GetTimestamp() * 1000.0 / Stopwatch.Frequency;

    private double GetDpiScaleY()
    {
        var source = PresentationSource.FromVisual(this);
        return source?.CompositionTarget is { } target && target.TransformToDevice.M22 > 0
            ? target.TransformToDevice.M22
            : 1.0;
    }

    private ViewportMetrics GetViewportMetrics(ScrollViewer? scroll = null)
    {
        scroll ??= FindScroll(chat);
        double dpi = GetDpiScaleY();
        if (scroll is null || scroll.ViewportHeight <= 0)
        {
            return new ViewportMetrics(0, 0, 0, TailRealized: false, DpiScale: dpi);
        }
        bool tailRealized = messages.Count == 0
            || chat.ItemContainerGenerator.ContainerFromIndex(messages.Count - 1) is FrameworkElement;
        return new ViewportMetrics(
            ExtentHeight: scroll.ExtentHeight,
            ViewportHeight: scroll.ViewportHeight,
            PresentedOffset: scroll.VerticalOffset,
            TailRealized: tailRealized,
            DpiScale: dpi);
    }

    private void NotifyStreamingRowsViewportVisibilityChanged()
    {
        for (int i = 0; i < messages.Count; i++)
        {
            if (messages[i].IsActivelyStreaming)
            {
                messages[i].NotifyViewportVisibilityChanged();
            }
        }
    }

    private int FindRowIndexById(string rowId)
    {
        if (string.IsNullOrEmpty(rowId)) return -1;
        for (int i = 0; i < messages.Count; i++)
        {
            if (messages[i].ContainsItemId(rowId)) return i;
        }
        return -1;
    }

    private string ResolveActiveStreamingItemId()
    {
        if (conversation.Items.Count == 0) return "";
        var last = conversation.Items[^1];
        return ChatItemPresentation.Classify(last).Kind == ChatItemRenderKind.AssistantBubble
            ? last.Text("id")
            : "";
    }

    private void SyncActiveStreamingRowFlag(bool isRespondingPhase)
    {
        if (messages.Count == 0) return;
        string activeStreamId = isRespondingPhase ? ResolveActiveStreamingItemId() : "";
        for (int i = 0; i < messages.Count; i++)
        {
            var row = messages[i];
            if (row.IsInteriorGapDivider) continue;
            bool shouldStream = activeStreamId.Length > 0
                && i == messages.Count - 1
                && row.IsAssistantBubbleRow
                && row.Id == activeStreamId;
            if (row.IsActivelyStreaming != shouldStream)
            {
                row.UpdateGroupInPlace(row.GroupItems, row.IsToolGroupRow, row.RawJson, shouldStream, row.TurnIntent);
            }
        }
    }

    private void ClearPendingProgrammaticScroll()
    {
        pendingProgrammaticStartOffset = null;
        pendingProgrammaticTargetOffset = null;
    }

    private void CancelQueuedProgrammaticScroll(ScrollViewer? scroll)
    {
        bool hadPending = pendingProgrammaticTargetOffset.HasValue;
        pendingProgrammaticStartOffset = null;
        pendingProgrammaticTargetOffset = null;
        if (hadPending && scroll is not null)
        {
            // Explicitly supersede any already-queued WPF ScrollToVerticalOffset with the current offset
            // so a late queued follow step can never override user input or fire a spoofed ScrollChanged.
            double current = scroll.VerticalOffset;
            programmaticScroll = true;
            try
            {
                scroll.ScrollToVerticalOffset(current);
                scroll.UpdateLayout();
            }
            finally { programmaticScroll = false; }
        }
    }

    private bool ConsumeIfQueuedProgrammaticScroll(ScrollChangedEventArgs e)
    {
        if (!pendingProgrammaticTargetOffset.HasValue || scrollbarDragActive || touchGestureActive)
        {
            return false;
        }
        double target = pendingProgrammaticTargetOffset.Value;
        double start = pendingProgrammaticStartOffset ?? target;
        double lo = Math.Min(start, target) - 0.75;
        double hi = Math.Max(start, target) + 0.75;
        if (e.VerticalOffset >= lo && e.VerticalOffset <= hi)
        {
            if (Math.Abs(e.VerticalOffset - target) <= 0.75)
            {
                ClearPendingProgrammaticScroll();
            }
            else
            {
                pendingProgrammaticStartOffset = e.VerticalOffset;
            }
            return true;
        }
        ClearPendingProgrammaticScroll();
        return false;
    }

    private TranscriptScrollAnchor? CaptureDetachedAnchors(ScrollViewer? scroll = null)
    {
        scroll ??= FindScroll(chat);
        if (scroll is null || messages.Count == 0) return viewportFollow.Anchor;
        var list = new List<TranscriptScrollAnchor>();
        for (int i = 0; i < messages.Count; i++)
        {
            if (chat.ItemContainerGenerator.ContainerFromIndex(i) is not FrameworkElement container) continue;
            if (!container.IsVisible || container.ActualHeight <= 0) continue;
            double topY = container.TranslatePoint(new Point(0, 0), scroll).Y;
            if (topY + container.ActualHeight <= 0.5) continue;
            if (topY >= scroll.ViewportHeight && list.Count > 0) break;
            list.Add(new TranscriptScrollAnchor(context, messages[i].Id, topY));
        }
        if (list.Count > 0)
        {
            detachedAnchorCandidates = list;
            viewportFollow.SetAnchor(list[0]);
            return list[0];
        }
        return viewportFollow.Anchor;
    }

    private void RestoreDetachedAnchorBeforePaint(IReadOnlyList<TranscriptScrollAnchor>? candidates)
    {
        if (viewportFollow.Mode != ChatFollowMode.Detached) return;
        var scroll = FindScroll(chat);
        if (scroll is null || messages.Count == 0) return;

        // §5.8 Pick the first surviving visible anchor (falling back to surviving visible neighbor if primary row was removed).
        TranscriptScrollAnchor? chosen = null;
        int idx = -1;
        if (candidates is not null)
        {
            foreach (var cand in candidates)
            {
                if (cand.Context != context) continue;
                int found = FindRowIndexById(cand.RowId);
                if (found >= 0)
                {
                    chosen = cand;
                    idx = found;
                    break;
                }
            }
        }
        if (chosen is null && viewportFollow.Anchor is { } single && single.Context == context)
        {
            int found = FindRowIndexById(single.RowId);
            if (found >= 0)
            {
                chosen = single;
                idx = found;
            }
        }

        if (chosen is null || idx < 0)
        {
            viewportFollow.OnPassiveLayoutOrClamp(GetViewportMetrics(scroll));
            lastKnownViewportMetrics = GetViewportMetrics(scroll);
            SyncScrollToLatestButton();
            return;
        }

        chat.UpdateLayout();
        // Up to 6 synchronous pre-paint passes (including estimated offset seek if container wasn't realized)
        // so virtualized container height convergence settles to 0 physical px drift before painting.
        for (int pass = 0; pass < 6; pass++)
        {
            FrameworkElement? container = chat.ItemContainerGenerator.ContainerFromIndex(idx) as FrameworkElement;
            if (container is null)
            {
                ClearPendingProgrammaticScroll();
                programmaticScroll = true;
                try
                {
                    if (pass > 0 && messages.Count > 0 && scroll.ExtentHeight > 0)
                    {
                        double estOffset = Math.Clamp((idx / (double)messages.Count) * scroll.ExtentHeight, 0.0, scroll.ScrollableHeight);
                        scroll.ScrollToVerticalOffset(estOffset);
                        chat.UpdateLayout();
                    }
                    chat.ScrollIntoView(messages[idx]);
                    chat.UpdateLayout();
                }
                finally { programmaticScroll = false; }
                container = chat.ItemContainerGenerator.ContainerFromIndex(idx) as FrameworkElement;
            }
            if (container is null) continue;

            double currentY = container.TranslatePoint(new Point(0, 0), scroll).Y;
            double drift = currentY - chosen.SignedViewportY;
            if (Math.Abs(drift) <= 0.01) break;

            double target = Math.Clamp(scroll.VerticalOffset + drift, 0.0, scroll.ScrollableHeight);
            programmaticScroll = true;
            try
            {
                ClearPendingProgrammaticScroll();
                scroll.ScrollToVerticalOffset(target);
                chat.UpdateLayout();
            }
            finally { programmaticScroll = false; }
        }

        var metrics = GetViewportMetrics(scroll);
        viewportFollow.SetAnchor(chosen);
        viewportFollow.OnPassiveLayoutOrClamp(metrics);
        lastKnownViewportMetrics = metrics;
        SyncScrollToLatestButton();
    }

    private void AlignToRealBottomAtomic()
    {
        StopFollowRendering();
        ClearPendingProgrammaticScroll();
        var scroll = FindScroll(chat);
        if (scroll is null || messages.Count == 0) return;
        programmaticScroll = true;
        try
        {
            scroll.ScrollToEnd();
            chat.UpdateLayout();
            scroll.ScrollToVerticalOffset(scroll.ScrollableHeight);
            chat.UpdateLayout();
            scroll.ScrollToVerticalOffset(scroll.ScrollableHeight);
            chat.UpdateLayout();
        }
        finally { programmaticScroll = false; }
        var metrics = GetViewportMetrics(scroll);
        viewportFollow.OnPassiveLayoutOrClamp(metrics);
        lastKnownViewportMetrics = metrics;
        SyncScrollToLatestButton();
        NotifyStreamingRowsViewportVisibilityChanged();
    }

    private void HandleImmediateUpwardDetach(double currentOffset, bool isDiscreteInput, ViewportMetrics? metrics = null)
    {
        var scroll = FindScroll(chat);
        CancelQueuedProgrammaticScroll(scroll);
        StopFollowRendering();
        var effectiveMetrics = metrics ?? GetViewportMetrics(scroll);
        viewportFollow.OnUserUpwardInput(currentOffset, isDiscreteInput, isDiscreteInput ? GetMonotonicMs() : null, effectiveMetrics);
        // §5.8 Discrete upward wheel/keyboard input MUST close after 80 ms so UserGestureActive never sticks.
        if (isDiscreteInput)
        {
            RestartDiscreteGestureTimer();
        }
        else
        {
            discreteGestureTimer.Stop();
        }
        CaptureDetachedAnchors(scroll);
        var updatedMetrics = GetViewportMetrics(scroll);
        viewportFollow.OnPassiveLayoutOrClamp(updatedMetrics);
        lastKnownViewportMetrics = updatedMetrics;
        SyncScrollToLatestButton();
    }

    private void ResumeFollowIfAttachedWithLag(ViewportMetrics metrics)
    {
        if (viewportFollow.Mode == ChatFollowMode.Attached
            && !viewportFollow.UserGestureActive
            && !viewportFollow.SelectionActive
            && (!metrics.TailRealized || metrics.DistanceToBottom > ChatViewportFollowController.ArrivalToleranceDip(metrics.DpiScale)))
        {
            EnsureFollowRenderingSubscribed();
        }
    }

    private void RestartDiscreteGestureTimer()
    {
        discreteGestureTimer.Stop();
        discreteGestureTimer.Start();
    }

    private void OnDiscreteGestureIdleTimeout()
    {
        discreteGestureTimer.Stop();
        if (closing || scrollbarDragActive || touchGestureActive) return;
        var metrics = GetViewportMetrics();
        viewportFollow.OnUserGestureEnded(metrics);
        ResumeFollowIfAttachedWithLag(metrics);
        lastKnownViewportMetrics = metrics;
        SyncScrollToLatestButton();
    }

    private void EnsureFollowRenderingSubscribed()
    {
        if (closing || viewportFollow.Mode != ChatFollowMode.Attached) return;
        if (Ui.PreferReducedMotion)
        {
            var scroll = FindScroll(chat);
            if (scroll is not null)
            {
                var step = viewportFollow.StepAnimationFrame(0, GetViewportMetrics(scroll), reducedMotion: true);
                if (step.ShouldApplyOffset)
                {
                    ApplyProgrammaticVerticalOffset(scroll, step.NextOffset);
                }
            }
            StopFollowRendering();
            SyncScrollToLatestButton();
            return;
        }
        if (followRenderingSubscribed) return;
        followRenderingSubscribed = true;
        lastFollowRenderingTime = TimeSpan.MinValue;
        lastFollowStopwatchTicks = Stopwatch.GetTimestamp();
        CompositionTarget.Rendering += OnFollowRendering;
    }

    private void StopFollowRendering()
    {
        if (!followRenderingSubscribed) return;
        followRenderingSubscribed = false;
        CompositionTarget.Rendering -= OnFollowRendering;
    }

    private void OnFollowRendering(object? sender, EventArgs e)
    {
        if (e is RenderingEventArgs args)
        {
            if (args.RenderingTime == lastFollowRenderingTime) return;
            lastFollowRenderingTime = args.RenderingTime;
        }

        var scroll = FindScroll(chat);
        if (closing || scroll is null || viewportFollow.Mode != ChatFollowMode.Attached)
        {
            StopFollowRendering();
            return;
        }

        long nowTicks = Stopwatch.GetTimestamp();
        double elapsedMs = lastFollowStopwatchTicks > 0
            ? (nowTicks - lastFollowStopwatchTicks) * 1000.0 / Stopwatch.Frequency
            : (1000.0 / 60.0);
        lastFollowStopwatchTicks = nowTicks;

        var step = viewportFollow.StepAnimationFrame(elapsedMs, GetViewportMetrics(scroll), Ui.PreferReducedMotion);
        if (step.ShouldApplyOffset)
        {
            ApplyProgrammaticVerticalOffset(scroll, step.NextOffset);
            NotifyStreamingRowsViewportVisibilityChanged();
        }
        if (!step.KeepScheduling)
        {
            StopFollowRendering();
        }
        SyncScrollToLatestButton();
    }

    private void ApplyProgrammaticVerticalOffset(ScrollViewer scroll, double offset)
    {
        double clamped = Math.Clamp(offset, 0.0, scroll.ScrollableHeight);
        pendingProgrammaticStartOffset = scroll.VerticalOffset;
        pendingProgrammaticTargetOffset = clamped;
        programmaticScroll = true;
        try { scroll.ScrollToVerticalOffset(clamped); }
        finally { programmaticScroll = false; }
    }

    private void ExecuteExplicitReturnToLatest(string? requiredContext = null, long? requiredGeneration = null)
    {
        var scroll = FindScroll(chat);
        var metrics = GetViewportMetrics(scroll);
        var decision = viewportFollow.RequestExplicitReturnToLatest(metrics, Ui.PreferReducedMotion, requiredContext, requiredGeneration);
        if (!decision.Accepted) return;

        discreteGestureTimer.Stop();
        SyncScrollToLatestButton();

        if (decision.AtomicJump)
        {
            AlignToRealBottomAtomic();
        }
        else if (decision.StartAnimation)
        {
            EnsureFollowRenderingSubscribed();
        }

        if (currentTurns.Count > 0)
        {
            activeTurnId = currentTurns[^1].Id;
            turnRail.UpdateState(railGeometry, currentTurns, activeTurnId, bookmarkStore.GetBookmarks(context));
        }
    }

    private void SyncScrollToLatestButton()
    {
        scrollToLatestButton.Visibility = viewportFollow.ShowScrollToLatestPill
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    private void OnSystemParametersChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(SystemParameters.ClientAreaAnimation)) return;
        Dispatcher.BeginInvoke(new Action(() =>
        {
            if (closing) return;
            var scroll = FindScroll(chat);
            if (scroll is null) return;
            var step = viewportFollow.OnReducedMotionChanged(Ui.PreferReducedMotion, GetViewportMetrics(scroll));
            if (step.ShouldApplyOffset)
            {
                StopFollowRendering();
                ApplyProgrammaticVerticalOffset(scroll, step.NextOffset);
            }
            SyncScrollToLatestButton();
        }));
    }

    private void ClearStaleScrollbarDrag()
    {
        if (!scrollbarDragActive || closing) return;
        scrollbarDragActive = false;
        if (touchGestureActive) return;
        var metrics = GetViewportMetrics();
        viewportFollow.OnUserGestureEnded(metrics);
        ResumeFollowIfAttachedWithLag(metrics);
        if (viewportFollow.Mode == ChatFollowMode.Detached)
        {
            CaptureDetachedAnchors();
        }
        SyncScrollToLatestButton();
    }

    private void ClearStalePointerOrTouchGestures(bool forceEndUserGesture = false)
    {
        bool wasActive = touchGestureActive || scrollbarDragActive;
        touchGestureActive = false;
        scrollbarDragActive = false;
        if ((!wasActive && !(forceEndUserGesture && viewportFollow.UserGestureActive)) || closing) return;
        var metrics = GetViewportMetrics();
        viewportFollow.OnUserGestureEnded(metrics);
        ResumeFollowIfAttachedWithLag(metrics);
        if (viewportFollow.Mode == ChatFollowMode.Detached)
        {
            CaptureDetachedAnchors();
        }
        SyncScrollToLatestButton();
    }

    private void OnChatRowSelectionChanged(bool hasSelection)
    {
        if (hasSelection)
        {
            discreteGestureTimer.Stop();
            CancelQueuedProgrammaticScroll(FindScroll(chat));
            StopFollowRendering();
            viewportFollow.OnSelectionOrInspectStarted();
            CaptureDetachedAnchors();
            viewportFollow.OnPassiveLayoutOrClamp(GetViewportMetrics());
            SyncScrollToLatestButton();
        }
        else
        {
            viewportFollow.OnSelectionEnded();
        }
    }

    private void OnChatRowRevealedLayoutChanged(ChatRow row)
    {
        if (closing || row.Context != context) return;
        var scroll = FindScroll(chat);
        if (scroll is null) return;

        if (viewportFollow.Mode == ChatFollowMode.Attached)
        {
            chat.UpdateLayout();
            var metrics = GetViewportMetrics(scroll);
            viewportFollow.OnPassiveLayoutOrClamp(metrics);
            lastKnownViewportMetrics = metrics;
            if (metrics.DistanceToBottom > ChatViewportFollowController.ArrivalToleranceDip(metrics.DpiScale))
            {
                EnsureFollowRenderingSubscribed();
            }
        }
        else
        {
            // §5.8 Detached: downward growth below the viewport accumulates silently with 0.0 drift.
            var anchor = viewportFollow.Anchor;
            if (anchor is not null && anchor.Context == context)
            {
                // W-C7: Reference lookup avoids stale/duplicate ID confusion on recycled or swapped rows.
                int rowIdx = messages.IndexOf(row);
                int anchorIdx = FindRowIndexById(anchor.RowId);
                if (rowIdx >= 0 && anchorIdx >= 0 && rowIdx < anchorIdx)
                {
                    RestoreDetachedAnchorBeforePaint(detachedAnchorCandidates);
                }
                else
                {
                    var metrics = GetViewportMetrics(scroll);
                    viewportFollow.OnPassiveLayoutOrClamp(metrics);
                    lastKnownViewportMetrics = metrics;
                    SyncScrollToLatestButton();
                }
            }
            else
            {
                var metrics = GetViewportMetrics(scroll);
                viewportFollow.OnPassiveLayoutOrClamp(metrics);
                lastKnownViewportMetrics = metrics;
                SyncScrollToLatestButton();
            }
        }
    }

    private bool IsChatRowVisible(ChatRow row)
    {
        if (closing || WindowState == WindowState.Minimized || !chat.IsVisible) return false;
        var scroll = FindScroll(chat);
        if (scroll is null) return true;
        // W-C7: Reference lookup ensures we check the exact mounted ChatRow instance.
        int idx = messages.IndexOf(row);
        if (idx < 0) return false;
        if (chat.ItemContainerGenerator.ContainerFromIndex(idx) is not FrameworkElement container || !container.IsVisible)
        {
            return false;
        }
        double topY = container.TranslatePoint(new Point(0, 0), scroll).Y;
        double bottomY = topY + container.ActualHeight;
        double bottomEdge = scroll.ViewportHeight
            + (viewportFollow.Mode == ChatFollowMode.Attached && messages.Count > 0 && ReferenceEquals(row, messages[^1]) ? 2.0 : 0.0);
        return bottomY > 0.0 && topY < bottomEdge;
    }

    private async Task RetryInteriorGapAsync()
    {
        if (client is null || closing) return;
        ClearPendingFindLoadOlder();
        await Safe(new { op = "retry_history" });
        await Refresh(true);
    }

    private ChatRow CreateDisplayRow(
        TranscriptDisplayEntry entry,
        string origin,
        bool isActivelyStreaming,
        bool isNewlyCreatedActiveStreaming,
        string? turnIntent,
        ChatRow? carryCursorFromRow = null)
    {
        if (entry.IsInteriorGap)
        {
            return ChatRow.CreateInteriorGapRow(origin, RetryInteriorGapAsync, timelineMetrics);
        }
        return new ChatRow(
            id: entry.Id,
            groupItems: entry.Items,
            isToolGroupRow: entry.IsToolGroup,
            openAttachment: file => OpenAttachment(origin, file),
            context: origin,
            loadToolText: id => LoadToolText(origin, id),
            metrics: timelineMetrics,
            isActivelyStreaming: isActivelyStreaming,
            isNewlyCreatedActiveStreaming: isNewlyCreatedActiveStreaming,
            onSelectionChanged: OnChatRowSelectionChanged,
            onRevealedLayoutChanged: OnChatRowRevealedLayoutChanged,
            isRowVisible: IsChatRowVisible,
            turnIntent: entry.IsToolGroup ? turnIntent : null,
            carryCursorFromRow: carryCursorFromRow);
    }

    private void RenderMessages(bool wasReset)
    {
        var viewport = FindScroll(chat);
        int oldCount = messages.Count;
        string origin = conversation.Context;
        bool isNewSessionOpen = oldCount == 0 || (messages.Count > 0 && messages[0].Context != origin);

        // §5.8 & §4.1.1: Capture detached anchor candidates BEFORE same-context resets or splices!
        IReadOnlyList<TranscriptScrollAnchor>? savedAnchors = null;
        if (!isNewSessionOpen && viewportFollow.Mode == ChatFollowMode.Detached)
        {
            CaptureDetachedAnchors(viewport);
            savedAnchors = detachedAnchorCandidates.ToArray();
        }

        // Issue 1 (M2) + Issue 3 (Windows ToolGroup parity): collapse consecutive Role::Tool items into
        // ToolGroups and insert the inline interior gap divider when history.interior_gap_failed is set.
        var historyObj = state.ValueKind == JsonValueKind.Object ? state.Field("history") : default;
        bool interiorGapFailed = historyObj.ValueKind == JsonValueKind.Object && historyObj.Flag("interior_gap_failed");
        long? interiorGapIndex = historyObj.ValueKind == JsonValueKind.Object
            && historyObj.Field("interior_gap_index").ValueKind == JsonValueKind.Number
            ? historyObj.Number("interior_gap_index")
            : null;
        string? snapshotTurnIntent = state.ValueKind == JsonValueKind.Object
            && state.Text("turn_intent").Trim() is { Length: > 0 } cleanTurnIntent
            ? cleanTurnIntent
            : null;

        var entries = TranscriptEntryGrouper.Group(conversation.Items, interiorGapFailed, interiorGapIndex);

        int lastUserEntryIndex = -1;
        for (int i = entries.Count - 1; i >= 0; i--)
        {
            if (!entries[i].IsToolGroup && !entries[i].IsInteriorGap && entries[i].Items.Count > 0
                && ChatItemPresentation.Classify(entries[i].Items[0]).Kind == ChatItemRenderKind.UserBubble)
            {
                lastUserEntryIndex = i;
                break;
            }
        }

        string? TurnIntentFor(int index, TranscriptDisplayEntry entry) =>
            entry.IsToolGroup && index > lastUserEntryIndex ? snapshotTurnIntent : null;

        // W-C9: Gate streaming reveal strictly on response_phase == "Responding".
        bool isResponding = state.ValueKind == JsonValueKind.Object
            && SessionStatusPresenter.IsRespondingPhase(state.Text("response_phase"));
        string activeStreamId = isResponding ? ResolveActiveStreamingItemId() : "";

        bool IsStreamingEntry(int index, TranscriptDisplayEntry entry) =>
            activeStreamId.Length > 0
            && index == entries.Count - 1
            && !entry.IsToolGroup
            && !entry.IsInteriorGap
            && entry.Id == activeStreamId;

        // W-C8: Preserve RevealedGraphemes across live -> persisted trailing assistant ID swaps.
        ChatRow? previousTrailingAssistant = !isNewSessionOpen && messages.Count > 0 && messages[^1].IsAssistantBubbleRow
            ? messages[^1]
            : null;

        // Reconcile messages while retaining row presenters by stable ID (§5.7, §5.8 & §4.1.1):
        // - New session open: build cleanly without replaying existing/already-streaming snapshots.
        // - Same-context reset / general splice: retain unchanged ChatRow presenters by ID!
        // - Pure head-prepend: insert prepended rows at head without tearing down existing visible rows.
        // - Same-ID streaming / suffix append (non-reset): UpdateGroupInPlace with zero suffix remove/recreate.
        if (isNewSessionOpen)
        {
            messages.Clear();
            for (int i = 0; i < entries.Count; i++)
            {
                var entry = entries[i];
                bool isStreamingRow = IsStreamingEntry(i, entry);
                messages.Add(CreateDisplayRow(
                    entry,
                    origin,
                    isStreamingRow,
                    isNewlyCreatedActiveStreaming: false,
                    turnIntent: TurnIntentFor(i, entry)));
            }
        }
        else
        {
            int newCount = entries.Count;
            int prependCount = 0;
            if (!wasReset && conversation.LastPrependedItemIds.Count > 0 && newCount > oldCount)
            {
                int candidateShift = newCount - oldCount;
                bool tailMatches = true;
                for (int i = 0; i < oldCount; i++)
                {
                    if (messages[i].Id != entries[candidateShift + i].Id
                        || messages[i].IsToolGroupRow != entries[candidateShift + i].IsToolGroup
                        || messages[i].IsInteriorGapDivider != entries[candidateShift + i].IsInteriorGap)
                    {
                        tailMatches = false;
                        break;
                    }
                }
                if (tailMatches) prependCount = candidateShift;
            }

            if (prependCount > 0)
            {
                for (int i = 0; i < prependCount; i++)
                {
                    var entry = entries[i];
                    messages.Insert(i, CreateDisplayRow(
                        entry,
                        origin,
                        isActivelyStreaming: false,
                        isNewlyCreatedActiveStreaming: false,
                        turnIntent: TurnIntentFor(i, entry)));
                }
                for (int i = prependCount; i < newCount; i++)
                {
                    var entry = entries[i];
                    if (entry.IsInteriorGap) continue;
                    string? rowTurnIntent = TurnIntentFor(i, entry);
                    bool isStreamingRow = IsStreamingEntry(i, entry);
                    messages[i].UpdateGroupInPlace(
                        entry.Items,
                        entry.IsToolGroup,
                        ChatRow.ComputeGroupRawSignature(entry.Items, rowTurnIntent),
                        isStreamingRow,
                        rowTurnIntent);
                }
            }
            else
            {
                // W-C8: Gate prefixIdsMatch with !wasReset so a same-context reset never replays new rows from 0.
                bool prefixIdsMatch = !wasReset && newCount >= oldCount;
                if (prefixIdsMatch)
                {
                    for (int i = 0; i < oldCount; i++)
                    {
                        if (messages[i].Id != entries[i].Id
                            || messages[i].IsToolGroupRow != entries[i].IsToolGroup
                            || messages[i].IsInteriorGapDivider != entries[i].IsInteriorGap)
                        {
                            prefixIdsMatch = false;
                            break;
                        }
                    }
                }

                if (prefixIdsMatch)
                {
                    for (int i = 0; i < oldCount; i++)
                    {
                        var entry = entries[i];
                        if (entry.IsInteriorGap) continue;
                        string? rowTurnIntent = TurnIntentFor(i, entry);
                        bool isStreamingRow = IsStreamingEntry(i, entry);
                        messages[i].UpdateGroupInPlace(
                            entry.Items,
                            entry.IsToolGroup,
                            ChatRow.ComputeGroupRawSignature(entry.Items, rowTurnIntent),
                            isStreamingRow,
                            rowTurnIntent);
                    }
                    for (int i = oldCount; i < newCount; i++)
                    {
                        var entry = entries[i];
                        bool isStreamingRow = IsStreamingEntry(i, entry);
                        messages.Add(CreateDisplayRow(
                            entry,
                            origin,
                            isStreamingRow,
                            isNewlyCreatedActiveStreaming: !wasReset && isStreamingRow,
                            turnIntent: TurnIntentFor(i, entry)));
                    }
                }
                else
                {
                    // Same-context reset or general splice: reconcile ObservableCollection IN PLACE
                    // without messages.Clear() so mounted ChatItemControls & tool expansion states survive!
                    var nextIds = new HashSet<string>(StringComparer.Ordinal);
                    for (int i = 0; i < newCount; i++)
                    {
                        string id = entries[i].Id;
                        if (id.Length > 0) nextIds.Add(id);
                    }
                    bool trailingAssistantSwapped = previousTrailingAssistant is not null
                        && previousTrailingAssistant.Id.Length > 0
                        && !nextIds.Contains(previousTrailingAssistant.Id);

                    for (int i = messages.Count - 1; i >= 0; i--)
                    {
                        if (messages[i].Id.Length == 0 || !nextIds.Contains(messages[i].Id))
                        {
                            messages.RemoveAt(i);
                        }
                    }
                    for (int i = 0; i < newCount; i++)
                    {
                        var entry = entries[i];
                        string id = entry.Id;
                        string? rowTurnIntent = TurnIntentFor(i, entry);
                        bool isStreamingRow = IsStreamingEntry(i, entry);
                        if (i < messages.Count
                            && id.Length > 0
                            && messages[i].Id == id
                            && messages[i].IsToolGroupRow == entry.IsToolGroup
                            && messages[i].IsInteriorGapDivider == entry.IsInteriorGap)
                        {
                            if (!entry.IsInteriorGap)
                            {
                                messages[i].UpdateGroupInPlace(
                                    entry.Items,
                                    entry.IsToolGroup,
                                    ChatRow.ComputeGroupRawSignature(entry.Items, rowTurnIntent),
                                    isStreamingRow,
                                    rowTurnIntent);
                            }
                            continue;
                        }
                        int existingIdx = -1;
                        if (id.Length > 0)
                        {
                            for (int j = i + 1; j < messages.Count; j++)
                            {
                                if (messages[j].Id == id
                                    && messages[j].IsToolGroupRow == entry.IsToolGroup
                                    && messages[j].IsInteriorGapDivider == entry.IsInteriorGap)
                                {
                                    existingIdx = j;
                                    break;
                                }
                            }
                        }
                        if (existingIdx >= 0)
                        {
                            messages.Move(existingIdx, i);
                            if (!entry.IsInteriorGap)
                            {
                                messages[i].UpdateGroupInPlace(
                                    entry.Items,
                                    entry.IsToolGroup,
                                    ChatRow.ComputeGroupRawSignature(entry.Items, rowTurnIntent),
                                    isStreamingRow,
                                    rowTurnIntent);
                            }
                        }
                        else
                        {
                            ChatRow? carryCursor = trailingAssistantSwapped
                                && i == newCount - 1
                                && !entry.IsToolGroup
                                && !entry.IsInteriorGap
                                && entry.Items.Count > 0
                                && ChatItemPresentation.Classify(entry.Items[0]).Kind == ChatItemRenderKind.AssistantBubble
                                ? previousTrailingAssistant
                                : null;
                            messages.Insert(i, CreateDisplayRow(
                                entry,
                                origin,
                                isStreamingRow,
                                isNewlyCreatedActiveStreaming: !wasReset && isStreamingRow && carryCursor is null,
                                turnIntent: rowTurnIntent,
                                carryCursorFromRow: carryCursor));
                        }
                    }
                    while (messages.Count > newCount)
                    {
                        messages.RemoveAt(messages.Count - 1);
                    }
                }
            }
        }

        // Rebuild turn index & refresh rail without moving activeTurnId during passive streaming (§4.3).
        currentTurns = ChatTurnIndex.Build(conversation.Items);
        if (activeTurnId is null && currentTurns.Count > 0 && viewportFollow.Mode == ChatFollowMode.Attached)
        {
            activeTurnId = currentTurns[^1].Id;
        }
        else if (activeTurnId is not null && !currentTurns.Any(t => t.Id == activeTurnId))
        {
            activeTurnId = currentTurns.Count > 0 ? currentTurns[^1].Id : null;
        }
        UpdateTranscriptLayoutAndRail();

        // Handle "Load older and continue" explicit find operation (§4.1.4) off the UI thread.
        var historyLoadingNow = state.ValueKind == JsonValueKind.Object && state.Field("history").Flag("loading");
        var prependOutcome = findLoadOlderTracker.OnConversationDelta(
            conversation.Context,
            conversation.Revision,
            wasReset,
            conversation.LastPrependedItemIds,
            historyLoadingNow);
        if (prependOutcome.PendingPrependJump is { } pendingJump)
        {
            ScheduleFindSearch(navigateToFirst: false, immediate: true, passiveCoalesced: false, pendingPrependJump: pendingJump);
        }
        else if (findBarBorder.Visibility == Visibility.Visible)
        {
            ScheduleFindSearch(navigateToFirst: false, immediate: false, passiveCoalesced: true);
        }

        if (isNewSessionOpen && viewportFollow.Mode == ChatFollowMode.Attached)
        {
            AlignToRealBottomAtomic();
            return;
        }

        if (viewportFollow.Mode == ChatFollowMode.Detached)
        {
            RestoreDetachedAnchorBeforePaint(savedAnchors ?? detachedAnchorCandidates);
            NotifyStreamingRowsViewportVisibilityChanged();
            return;
        }

        if (viewport is not null && messages.Count > 0)
        {
            chat.UpdateLayout();
            var metrics = GetViewportMetrics(viewport);
            viewportFollow.OnPassiveLayoutOrClamp(metrics);
            lastKnownViewportMetrics = metrics;
            if (metrics.DistanceToBottom > ChatViewportFollowController.ArrivalToleranceDip(metrics.DpiScale))
            {
                EnsureFollowRenderingSubscribed();
            }
            SyncScrollToLatestButton();
            NotifyStreamingRowsViewportVisibilityChanged();
        }
    }

    private void UpdateTranscriptLayoutAndRail()
    {
        double vw = transcriptHost.ActualWidth;
        double vh = transcriptHost.ActualHeight;
        if (vw <= 0 || vh <= 0) return;

        bool wasRailVisible = railGeometry.RailVisible;
        var nextGeom = TurnRailGeometry.Compute(vw, vh, currentTurns.Count, previouslyVisible: wasRailVisible);

        var scroll = FindScroll(chat);
        var preResizeMetrics = lastKnownViewportMetrics.IsValid ? lastKnownViewportMetrics : GetViewportMetrics(scroll);
        IReadOnlyList<TranscriptScrollAnchor>? savedAnchors = viewportFollow.Mode == ChatFollowMode.Detached && detachedAnchorCandidates.Count > 0
            ? detachedAnchorCandidates.ToArray()
            : (viewportFollow.Mode == ChatFollowMode.Detached && scroll is not null && messages.Count > 0
                ? (CaptureDetachedAnchors(scroll) is not null ? detachedAnchorCandidates.ToArray() : null)
                : null);

        railGeometry = nextGeom;
        double scrollViewportWidth = scroll is { ViewportWidth: > 0 } ? scroll.ViewportWidth : vw;
        timelineMetrics.UpdateGeometry(railGeometry, scrollViewportWidth);
        turnRail.UpdateState(railGeometry, currentTurns, activeTurnId, bookmarkStore.GetBookmarks(context));

        if (wasRailVisible != nextGeom.RailVisible)
        {
            lastHeaderActionsSignature = "";
        }

        if (scroll is not null && messages.Count > 0)
        {
            bool viewportResized = Math.Abs(preResizeMetrics.ViewportHeight - scroll.ViewportHeight) > 0.25
                || Math.Abs(preResizeMetrics.ExtentHeight - scroll.ExtentHeight) > 0.25;
            if (viewportFollow.Mode == ChatFollowMode.Detached)
            {
                if (wasRailVisible != nextGeom.RailVisible || viewportResized)
                {
                    RestoreDetachedAnchorBeforePaint(savedAnchors);
                }
            }
            else if (wasRailVisible != nextGeom.RailVisible || viewportResized)
            {
                chat.UpdateLayout();
                double targetOffset = viewportFollow.ComputeOffsetForViewportResize(
                    preResizeMetrics,
                    scroll.ScrollableHeight,
                    restoredAnchorRowContentTop: null,
                    Ui.PreferReducedMotion);
                if (Math.Abs(targetOffset - scroll.VerticalOffset) > 0.25)
                {
                    ApplyProgrammaticVerticalOffset(scroll, targetOffset);
                }
            }
            lastKnownViewportMetrics = GetViewportMetrics(scroll);
        }
    }

    private async void OnTranscriptScrollChanged(object sender, ScrollChangedEventArgs e)
    {
        var scroll = FindScroll(chat);
        if (scroll is null || !ReferenceEquals(e.OriginalSource, scroll)) return;

        bool isResize = Math.Abs(e.ViewportWidthChange) > 0.01 || Math.Abs(e.ViewportHeightChange) > 0.01;
        if (isResize)
        {
            UpdateTranscriptLayoutAndRail();
        }

        // Ignore our own synchronous OR layout-queued programmatic scroll offsets (prevents smooth follow self-interruption!).
        if (programmaticScroll || ConsumeIfQueuedProgrammaticScroll(e))
        {
            var metricsNow = GetViewportMetrics(scroll);
            lastKnownViewportMetrics = metricsNow;
            // W-C4: Never swallow ExtentHeightChange during programmatic scroll so attached streaming tails
            // stay tracked and never remain offscreen & unrevealed.
            if (Math.Abs(e.ExtentHeightChange) > 0.01 && viewportFollow.Mode == ChatFollowMode.Attached)
            {
                viewportFollow.OnPassiveLayoutOrClamp(metricsNow);
                ResumeFollowIfAttachedWithLag(metricsNow);
                SyncScrollToLatestButton();
            }
            NotifyStreamingRowsViewportVisibilityChanged();
            return;
        }

        var metrics = GetViewportMetrics(scroll);
        double msSinceDirectInput = lastDirectUserInputTicks > 0
            ? (Stopwatch.GetTimestamp() - lastDirectUserInputTicks) * 1000.0 / Stopwatch.Frequency
            : double.PositiveInfinity;
        bool recentDirectInput = msSinceDirectInput <= 100.0;
        bool userDrivenVertical = (Math.Abs(e.ExtentHeightChange) < 0.01
                || scrollbarDragActive
                || touchGestureActive
                || viewportFollow.UserGestureActive
                || recentDirectInput)
            && !isResize
            && Math.Abs(e.VerticalChange) > 0.01;

        if (userDrivenVertical)
        {
            turnRail.DismissPreviewImmediate();
            bool discrete = !scrollbarDragActive && !touchGestureActive;
            if (e.VerticalChange < 0)
            {
                // §5.8 Any intentional upward movement immediately detaches (or preserves intra-gesture hysteresis if Detached & D<=48).
                HandleImmediateUpwardDetach(scroll.VerticalOffset, isDiscreteInput: discrete, metrics: metrics);
            }
            else if (e.VerticalChange > 0)
            {
                CancelQueuedProgrammaticScroll(scroll);
                StopFollowRendering();
                viewportFollow.OnUserDownwardInput(metrics, isDiscreteInput: discrete, nowMs: GetMonotonicMs());
                if (viewportFollow.Mode == ChatFollowMode.Detached)
                {
                    CaptureDetachedAnchors(scroll);
                }
                if (discrete)
                {
                    RestartDiscreteGestureTimer();
                }
                SyncScrollToLatestButton();
            }

            UpdateActiveTurnFromViewport(scroll);
        }
        else if (Math.Abs(e.ExtentHeightChange) > 0.01)
        {
            // Passive layout/content growth or clamp NEVER auto-reattaches Detached state (§5.8).
            // Any user scroll coinciding with an extent-height change was already handled by userDrivenVertical above.
            // Pure passive extent-height growth (VerticalChange == 0) still restores detached anchors even during an
            // active touch/thumb hold so zero-perception accumulation holds under every condition.
            bool passiveOnly = Math.Abs(e.VerticalChange) <= 0.01;
            if (viewportFollow.Mode == ChatFollowMode.Detached
                && (detachedAnchorCandidates.Count > 0 || viewportFollow.Anchor is not null)
                && (passiveOnly || (!scrollbarDragActive && !touchGestureActive)))
            {
                RestoreDetachedAnchorBeforePaint(detachedAnchorCandidates);
            }
            else if (!scrollbarDragActive && !touchGestureActive)
            {
                viewportFollow.OnPassiveLayoutOrClamp(metrics);
                ResumeFollowIfAttachedWithLag(metrics);
                SyncScrollToLatestButton();
            }
        }

        lastKnownViewportMetrics = GetViewportMetrics(scroll);

        // §5.7 Restart streaming reveal if an offscreen streaming row just scrolled back into the viewport.
        NotifyStreamingRowsViewportVisibilityChanged();

        if (e.VerticalChange < 0 && e.VerticalOffset <= 2.0 && Math.Abs(e.ExtentHeightChange) < 0.01 && !isResize)
        {
            await LoadOlderHistory();
        }
    }

    /// <summary>§4.3: Current turn = last turn whose user message top edge lies within the top 1/3 of the viewport.</summary>
    private void UpdateActiveTurnFromViewport(ScrollViewer scroll)
    {
        if (currentTurns.Count == 0 || messages.Count == 0) return;
        double thresholdY = Math.Max(40.0, scroll.ActualHeight / 3.0);
        string? candidateItemId = null;
        string? firstVisibleItemId = null;

        for (int i = 0; i < messages.Count; i++)
        {
            if (chat.ItemContainerGenerator.ContainerFromIndex(i) is not FrameworkElement container) continue;
            if (!container.IsVisible) continue;
            var pos = container.TranslatePoint(new Point(0, 0), chat);
            firstVisibleItemId ??= messages[i].Id;
            if (pos.Y <= thresholdY)
            {
                candidateItemId = messages[i].Id;
            }
            else if (pos.Y > thresholdY)
            {
                break;
            }
        }

        if (candidateItemId is null)
        {
            if (firstVisibleItemId is not null)
            {
                candidateItemId = firstVisibleItemId;
            }
            else
            {
                double ratio = scroll.ExtentHeight > 0 ? scroll.VerticalOffset / scroll.ExtentHeight : 0.0;
                int fallbackIndex = Math.Clamp((int)Math.Floor(ratio * messages.Count), 0, messages.Count - 1);
                candidateItemId = messages[fallbackIndex].Id;
            }
        }

        string? nextTurn = ChatTurnIndex.TurnIdContaining(candidateItemId, conversation.Items, currentTurns);
        if (nextTurn is not null && nextTurn != activeTurnId)
        {
            activeTurnId = nextTurn;
            turnRail.UpdateState(railGeometry, currentTurns, activeTurnId, bookmarkStore.GetBookmarks(context));
        }
    }

    private void JumpToTurn(string turnItemId)
    {
        if (string.IsNullOrEmpty(turnItemId)) return;
        int idx = FindRowIndexById(turnItemId);
        if (idx < 0) return;

        // §4.1.4 B-8: Newer explicit user navigation invalidates any in-flight find load-older/jump intent.
        findLoadOlderTracker.RecordUserNavigation();

        // §4.6 / §5.8 Explicit navigation immediately detaches and cancels queued/active follow animations.
        discreteGestureTimer.Stop();
        CancelQueuedProgrammaticScroll(FindScroll(chat));
        StopFollowRendering();
        viewportFollow.OnExplicitHistoryNavigation();
        activeTurnId = turnItemId;
        programmaticScroll = true;
        try
        {
            chat.ScrollIntoView(messages[idx]);
            chat.UpdateLayout();
        }
        finally { programmaticScroll = false; }
        CaptureDetachedAnchors();
        viewportFollow.OnPassiveLayoutOrClamp(GetViewportMetrics());
        SyncScrollToLatestButton();
        turnRail.UpdateState(railGeometry, currentTurns, activeTurnId, bookmarkStore.GetBookmarks(context));
    }

    private void StepActiveTurn(int delta)
    {
        if (currentTurns.Count == 0) return;
        int currentIdx = -1;
        for (int i = 0; i < currentTurns.Count; i++)
        {
            if (currentTurns[i].Id == activeTurnId) { currentIdx = i; break; }
        }
        int nextIdx = currentIdx < 0
            ? (delta < 0 ? currentTurns.Count - 1 : 0)
            : Math.Clamp(currentIdx + delta, 0, currentTurns.Count - 1);
        JumpToTurn(currentTurns[nextIdx].Id);
    }

    private void ToggleBookmark(string turnItemId)
    {
        bookmarkStore.Toggle(context, turnItemId);
        turnRail.UpdateState(railGeometry, currentTurns, activeTurnId, bookmarkStore.GetBookmarks(context));
    }

    private void OpenTurnsDialog()
    {
        TurnRailControl.ShowTurnsDialog(
            this,
            currentTurns,
            activeTurnId,
            id => bookmarkStore.IsBookmarked(context, id),
            ToggleBookmark,
            JumpToTurn);
    }

    private void ScrollToLatestAndFollow()
    {
        // §4.1.4 B-8: Explicit return-to-latest invalidates any pending find jump intent.
        findLoadOlderTracker.RecordUserNavigation();
        ExecuteExplicitReturnToLatest();
    }

    // §5.4 In-session Find bar operations (off-UI-thread debounced/coalesced search over immutable snapshots)
    private void OpenFindBar()
    {
        findBarBorder.Visibility = Visibility.Visible;
        ScheduleFindSearch(navigateToFirst: false, immediate: true, passiveCoalesced: false);
        UpdateFindLoadOlderBanner();
        findInput.Focus();
        findInput.SelectAll();
    }

    private void CloseFindBar()
    {
        ClearPendingFindLoadOlder();
        findController.CancelPending();
        appliedFindQuery = "";
        findMatches = Array.Empty<ChatFindMatch>();
        selectedFindItemId = null;
        findBarBorder.Visibility = Visibility.Collapsed;
        timelineMetrics.SetHighlightedItem("");
    }

    private void ScheduleFindSearch(
        bool navigateToFirst,
        bool immediate,
        bool passiveCoalesced,
        FindPendingPrependJump? pendingPrependJump = null)
    {
        string targetContext = conversation.Context;
        long targetRevision = conversation.Revision;
        var snapshot = conversation.ImmutableSnapshot;
        string query = findInput.Text;
        bool includeTools = findIncludeTools.IsChecked == true;
        long navGen = findLoadOlderTracker.UserNavigationGeneration;
        UpdateFindLoadOlderBanner();

        _ = findController.ScheduleSearchAsync(
            targetContext,
            targetRevision,
            snapshot,
            query,
            includeTools,
            navigateToFirst,
            immediate,
            passiveCoalesced,
            result => Dispatcher.BeginInvoke(DispatcherPriority.Normal, new Action(() => ApplyFindSearchResult(result))),
            userNavigationGeneration: navGen,
            pendingPrependJump: pendingPrependJump);
    }

    private void ApplyFindSearchResult(ChatFindSearchResult result)
    {
        if (closing
            || findBarBorder.Visibility != Visibility.Visible
            || result.Context != conversation.Context
            || result.Query != findInput.Text
            || result.IncludeTools != (findIncludeTools.IsChecked == true))
        {
            return;
        }

        bool isActivePrependResult = result.PendingPrependJump is { } jump
            && findLoadOlderTracker.TryConsumePendingPrependJump(
                jump.RequestGeneration,
                conversation.Context,
                findInput.Text,
                findIncludeTools.IsChecked == true);

        if (!isActivePrependResult && result.Generation != findController.CurrentGeneration)
        {
            return;
        }

        if (result.Generation >= lastAppliedFindGeneration)
        {
            lastAppliedFindGeneration = result.Generation;
            appliedFindQuery = result.Query;
            appliedFindIncludeTools = result.IncludeTools;
            findMatches = result.Matches;
        }
        UpdateFindLoadOlderBanner();

        if (isActivePrependResult && result.PrependedMatch is { } prependedMatch)
        {
            SelectFindMatchById(prependedMatch.ItemId, scrollToMatch: true);
            return;
        }

        if (findMatches.Count == 0)
        {
            selectedFindItemId = null;
            findCountText.Text = Strings.FindMatchCount(0, 0);
            timelineMetrics.SetHighlightedItem("");
            return;
        }

        int currentIdx = -1;
        if (!string.IsNullOrEmpty(selectedFindItemId))
        {
            for (int i = 0; i < findMatches.Count; i++)
            {
                if (findMatches[i].ItemId == selectedFindItemId) { currentIdx = i; break; }
            }
        }

        if (currentIdx < 0)
        {
            if (result.NavigateToFirst && result.UserNavigationGeneration == findLoadOlderTracker.UserNavigationGeneration)
            {
                SelectFindMatchById(findMatches[0].ItemId, scrollToMatch: true);
                return;
            }
            // §4.1.4 Passive refresh preserves selection when possible and never jumps when selection disappears.
            selectedFindItemId = null;
            findCountText.Text = Strings.FindMatchCount(0, findMatches.Count);
            timelineMetrics.SetHighlightedItem("");
            return;
        }

        findCountText.Text = Strings.FindMatchCount(currentIdx + 1, findMatches.Count);
        timelineMetrics.SetHighlightedItem(findMatches[currentIdx].ItemId);
    }

    private void StepFindMatch(int delta)
    {
        // §4.1.4 B-8: Explicit Next/Prev match stepping invalidates any in-flight load-older/prepend jump intent.
        findLoadOlderTracker.RecordUserNavigation();
        if (findInput.Text != appliedFindQuery || (findIncludeTools.IsChecked == true) != appliedFindIncludeTools)
        {
            ScheduleFindSearch(navigateToFirst: true, immediate: true, passiveCoalesced: false);
            return;
        }
        if (findMatches.Count == 0) return;
        int currentIdx = -1;
        for (int i = 0; i < findMatches.Count; i++)
        {
            if (findMatches[i].ItemId == selectedFindItemId) { currentIdx = i; break; }
        }
        int nextIdx = currentIdx < 0 ? 0 : ChatFindEngine.StepMatch(currentIdx, findMatches.Count, delta);
        if (nextIdx >= 0 && nextIdx < findMatches.Count)
        {
            SelectFindMatchById(findMatches[nextIdx].ItemId, scrollToMatch: true);
        }
    }

    private void SelectFindMatchById(string itemId, bool scrollToMatch)
    {
        int matchIdx = -1;
        for (int i = 0; i < findMatches.Count; i++)
        {
            if (findMatches[i].ItemId == itemId) { matchIdx = i; break; }
        }
        if (matchIdx < 0) return;

        selectedFindItemId = itemId;
        findCountText.Text = Strings.FindMatchCount(matchIdx + 1, findMatches.Count);
        timelineMetrics.SetHighlightedItem(itemId);

        if (scrollToMatch)
        {
            int rowIdx = FindRowIndexById(itemId);
            if (rowIdx >= 0)
            {
                discreteGestureTimer.Stop();
                CancelQueuedProgrammaticScroll(FindScroll(chat));
                StopFollowRendering();
                viewportFollow.OnExplicitHistoryNavigation();
                programmaticScroll = true;
                try
                {
                    chat.ScrollIntoView(messages[rowIdx]);
                    chat.UpdateLayout();
                }
                finally { programmaticScroll = false; }
                CaptureDetachedAnchors();
                viewportFollow.OnPassiveLayoutOrClamp(GetViewportMetrics());
                SyncScrollToLatestButton();
            }
        }
    }

    private void UpdateFindLoadOlderBanner()
    {
        if (findBarBorder.Visibility != Visibility.Visible || state.ValueKind != JsonValueKind.Object)
        {
            findLoadOlderButton.Visibility = Visibility.Collapsed;
            return;
        }
        var h = state.Field("history");
        bool hasQuery = !string.IsNullOrWhiteSpace(findInput.Text);
        bool hasOlder = h.Flag("has_older");
        bool loading = h.Flag("loading") || requestingOlder;
        findLoadOlderButton.Visibility = hasOlder ? Visibility.Visible : Visibility.Collapsed;
        findLoadOlderButton.IsEnabled = hasQuery && !loading;
        findLoadOlderButton.Content = loading ? Strings.FindLoadingOlder : Strings.FindLoadedOnlyAction;
    }

    private async Task LoadOlderForFindAsync()
    {
        string query = findInput.Text.Trim();
        var h = state.Field("history");
        if (query.Length == 0 || requestingOlder || !h.Flag("has_older") || h.Flag("loading")) return;

        long reqGen = findLoadOlderTracker.Begin(
            conversation.Context,
            query,
            findIncludeTools.IsChecked == true,
            conversation.Revision);
        UpdateFindLoadOlderBanner();
        try
        {
            await LoadOlderHistory(userInitiatedOrdinaryPaging: false);
            if (activeRefreshTask is { } inFlight)
            {
                try { await inFlight; } catch { }
            }
            await Refresh(true);
            var hAfter = state.Field("history");
            findLoadOlderTracker.OnRpcCompleted(
                reqGen,
                hAfter.Flag("loading"),
                hAfter.Flag("failed"),
                state.Number("conversation_revision"));
        }
        catch
        {
            ClearPendingFindLoadOlder();
        }
        finally
        {
            UpdateFindLoadOlderBanner();
        }
    }

    private void ClearPendingFindLoadOlder()
    {
        findLoadOlderTracker.Cancel();
    }

    private static ScrollViewer? FindScroll(DependencyObject parent)
    {
        for (int n = 0; n < VisualTreeHelper.GetChildrenCount(parent); n++)
        {
            var child = VisualTreeHelper.GetChild(parent, n);
            if (child is ScrollViewer scroll) return scroll;
            if (FindScroll(child) is { } found) return found;
        }
        return null;
    }

    private void RenderInteractions()
    {
        bool selectionCleared = IsCurrentSelectionCleared();
        var approval = state.Field("approval");
        var question = state.Field("question");
        var trust = state.Field("pending_host_key");
        var failure = state.Field("failure");
        bool hostKeyChanged = failure.ValueKind == JsonValueKind.Object && failure.Text("kind") == "HostKeyChanged";
        string signature = $"{selectionCleared}|{context}|{HostId}|{(selectionCleared ? "" : approval.Raw())}|{(selectionCleared ? "" : question.Raw())}|{trust.Raw()}|{(hostKeyChanged ? failure.Raw() : "")}";
        if (signature == interactionSignature) return;
        interactionSignature = signature;
        interactions.Children.Clear();
        string host = HostId, agent = AgentId;
        if (trust.ValueKind == JsonValueKind.Object)
        {
            string id = trust.Text("host_id"), fingerprint = trust.Text("fingerprint");
            interactions.Children.Add(Ui.Label(Strings.TrustHostPromptPrefix + trust.Text("address"), 15));
            interactions.Children.Add(new TextBox { Text = fingerprint, IsReadOnly = true });
            interactions.Children.Add(Ui.Row(
                Ui.Button(Strings.TrustAndConnectButton, async () => await Core.Call(new { op = "trust_host", host_id = id, fingerprint })),
                Ui.Button(Strings.CancelConnectButton, async () => await Core.Call(new { op = "disconnect_host", host_id = id }))));
        }
        if (hostKeyChanged && host.Length > 0)
        {
            interactions.Children.Add(Ui.Label(Strings.HostKeyChangedHeading, 15, Ui.Error));
            interactions.Children.Add(Ui.Label(FormatFailure(failure), 13, Ui.Muted));
            interactions.Children.Add(Ui.Button(Strings.ResetHostTrustButton, async () => await Core.Call(new { op = "forget_host", host_id = host })));
        }
        if (!selectionCleared && approval.ValueKind == JsonValueKind.Object)
        {
            string request = approval.Text("id");
            interactions.Children.Add(Ui.Label(approval.Text("prompt"), 15, Ui.Warning));
            var details = new TextBox
            {
                Text = approval.Text("explanation") + "\n" + approval.Text("command") + "\n" + approval.Text("working_directory") + "\n" + string.Join("\n", approval.Array("details").Select(d => d.Text("name") + ": " + d.Text("value"))),
                IsReadOnly = true,
                MaxHeight = 160,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                TextWrapping = TextWrapping.Wrap,
            };
            interactions.Children.Add(details);
            var choices = new WrapPanel { Margin = new Thickness(0, 6, 0, 6) };
            int n = 0;
            foreach (var choice in approval.Array("choices"))
            {
                int selected = n++;
                choices.Children.Add(Ui.Button(choice.Text("label"), async () => await Core.Call(new { op = "respond_approval", host_id = host, agent_id = agent, request_id = request, choice = selected })));
            }
            interactions.Children.Add(choices);
        }
        if (!selectionCleared && question.ValueKind == JsonValueKind.Object)
        {
            string request = question.Text("id");
            var answers = new List<(string Id, Func<string> Value)>();
            foreach (var field in question.Array("fields"))
            {
                interactions.Children.Add(Ui.Label(field.Text("text")));
                if (field.Flag("secret"))
                {
                    var secret = new PasswordBox();
                    interactions.Children.Add(secret);
                    answers.Add((field.Text("id"), () => secret.Password));
                }
                else if (field.Array("options").Any() && field.Flag("multi_select"))
                {
                    var boxes = new List<(string Label, CheckBox Box)>();
                    foreach (var o in field.Array("options"))
                    {
                        var label = o.Text("label");
                        var desc = o.Text("description");
                        var box = new CheckBox { Content = string.IsNullOrWhiteSpace(desc) ? label : label + "  " + desc, Foreground = Ui.Text, Margin = new Thickness(0, 0, 0, 4) };
                        interactions.Children.Add(box);
                        boxes.Add((label, box));
                    }
                    TextBox? other = null;
                    if (field.Flag("allow_other"))
                    {
                        other = new TextBox { Margin = new Thickness(0, 4, 0, 8) };
                        interactions.Children.Add(other);
                    }
                    answers.Add((field.Text("id"), () => string.Join("\n", boxes.Where(b => b.Box.IsChecked == true).Select(b => b.Label).Concat(other != null && !string.IsNullOrWhiteSpace(other.Text) ? [other.Text.Trim()] : Array.Empty<string>()))));
                }
                else if (field.Array("options").Any())
                {
                    var choice = new ComboBox { ItemsSource = field.Array("options").Select(o => new Selection(o.Text("label"), o.Text("label") + "  " + o.Text("description"))).ToList(), DisplayMemberPath = "Label", SelectedValuePath = "Id", IsEditable = field.Flag("allow_other"), Margin = new Thickness(0, 0, 0, 8) };
                    interactions.Children.Add(choice);
                    answers.Add((field.Text("id"), () => choice.SelectedValue as string ?? choice.Text));
                }
                else
                {
                    var text = new TextBox();
                    interactions.Children.Add(text);
                    answers.Add((field.Text("id"), () => text.Text));
                }
            }
            interactions.Children.Add(Ui.Button(Strings.SubmitAnswerButton, async () =>
            {
                var values = answers.Select(a => new { question_id = a.Id, value = a.Value() }).ToArray();
                if (values.Any(v => string.IsNullOrWhiteSpace(v.value))) throw new InvalidOperationException(Strings.AnswerAllQuestionsError);
                await Core.Call(new { op = "answer_question", host_id = host, agent_id = agent, request_id = request, answers = values });
            }));
        }
    }

    private async Task SendGuarded()
    {
        try { await Send(); }
        catch (Exception error) { ShowConnectionError(error.Message); }
    }

    private async Task Send()
    {
        if (IsCurrentSelectionCleared()) return;
        CloseSkillMenu();
        string host = HostId, agent = AgentId, origin = context, text = draft.Text;
        if (agent.Length == 0 || (!state.Field("composer").Array("uploads").Any() && string.IsNullOrWhiteSpace(text) && !state.Field("composer").Field("skills").Array("selected").Any())) return;
        if (!sending.Add(origin)) return;
        // §5.8 Capture (context, navigationGeneration) before send; reattach ONLY on confirmed submission.
        var sendIntent = viewportFollow.CaptureSendIntent();
        UpdateComposerPrimaryAction();
        RenderSelectedSkillChips();
        if (skillPopup.IsOpen) RenderSkillMenu();
        try
        {
            drafts[origin] = text;
            await Core.Call(new { op = "prompt_agent", host_id = host, agent_id = agent, text });
            if (drafts.GetValueOrDefault(origin) == text) drafts.Remove(origin);
            if (context == origin && draft.Text == text)
            {
                draft.Clear();
                SyncLastDraftSnapshot();
            }
            // Confirmed send: restore follow only if user hasn't navigated away or switched session.
            ExecuteExplicitReturnToLatest(sendIntent.Context, sendIntent.NavigationGeneration);
        }
        finally
        {
            sending.Remove(origin);
            UpdateComposerPrimaryAction();
            RenderSelectedSkillChips();
            if (skillPopup.IsOpen) RenderSkillMenu();
        }
    }

    private Task ShowKey()
    {
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(Ui.Label(Strings.DeviceKeyHeading, 20));
        panel.Children.Add(Ui.Label(Strings.DeviceKeyHelp, 13, Ui.Muted));
        var deviceKey = state.Field("device_key");
        string fingerprint = deviceKey.Text("fingerprint");
        string key = deviceKey.Text("public_key_openssh");
        string deviceId = state.Text("device_id");
        if (fingerprint.Length > 0) panel.Children.Add(Ui.Label(Strings.DeviceKeyFingerprintPrefix + fingerprint, 12, Ui.Muted));
        panel.Children.Add(new TextBox { Text = key, IsReadOnly = true, TextWrapping = TextWrapping.Wrap, MinHeight = 110 });
        if (deviceId.Length > 0) panel.Children.Add(Ui.Label(Strings.DeviceKeyIdPrefix + deviceId, 12, Ui.Muted));
        panel.Children.Add(Ui.Button(Strings.DeviceKeyCopyButton, () => { if (key.Length > 0) Clipboard.SetText(key); return Task.CompletedTask; }));
        new Window { Title = Strings.DeviceKeyWindowTitle, Owner = this, Content = panel, Width = 620, SizeToContent = SizeToContent.Height, WindowStartupLocation = WindowStartupLocation.CenterOwner }.ShowDialog();
        return Task.CompletedTask;
    }

    private static string ProviderLabel(string id) => Strings.ProviderUsageName(id);

    private async Task CreateSession()
    {
        string recommended = (await Core.Call(new { op = "recommend_session_host" })).Text();
        var connected = state.Array("host_connections").Where(h => h.Text("connection") == "Connected")
            .ToDictionary(h => h.Text("host_id"));
        var availableHosts = state.Array("hosts").Select(Host.From).Where(h => connected.ContainsKey(h.id))
            .Select(h => new Selection(h.id, h.Title)).ToArray();
        if (availableHosts.Length == 0) throw new InvalidOperationException(Strings.NewSessionConnectHostFirst);
        var panel = new StackPanel { Margin = new Thickness(24) };
        var machine = new ComboBox { ItemsSource = availableHosts, DisplayMemberPath = "Label", SelectedValuePath = "Id" };
        var providers = new ComboBox { DisplayMemberPath = "Label", SelectedValuePath = "Id" };
        panel.Children.Add(Ui.Label(Strings.NewSessionHostLabel, 12, Ui.Muted));
        panel.Children.Add(machine);
        panel.Children.Add(Ui.Label(Strings.NewSessionHarnessLabel, 12, Ui.Muted));
        panel.Children.Add(providers);
        var cwd = Ui.FieldInput(panel, Strings.NewSessionCwdLabel);

        var worktreePanel = new StackPanel();
        var worktrees = new Expander { Header = Strings.WorktreeSectionTitle, Content = worktreePanel, Foreground = Ui.Text };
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

        var window = new Window { Title = Strings.NewSessionDialogTitle, Owner = this, Width = 520, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner };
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
            var branchBox = Ui.FieldInput(wtPanel, Strings.WorktreeBranchLabel);
            var baseRefBox = Ui.FieldInput(wtPanel, Strings.WorktreeBaseRefLabel);
            var createBranchBox = new CheckBox { Content = Strings.WorktreeCreateBranchToggle, IsChecked = true, Foreground = Ui.Text, Margin = new Thickness(0, 0, 0, 10) };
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
                if (!Ui.ConfirmDestructive(window, Strings.WorktreeRemoveDirtyTitle, Strings.WorktreeRemoveDirtyConfirm, Strings.WorktreeForceRemoveButton))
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
        var createBtn = Ui.Button(Strings.NewSessionCreateButton, async () =>
        {
            if (machine.SelectedValue is not string host || providers.SelectedValue is not string provider || !cwd.Text.StartsWith('/'))
                throw new InvalidOperationException(Strings.NewSessionValidationError);
            sessionReadCoordinator.BeginNavigation();
            await Core.Call(new { op = "create_session", host_id = host, provider, cwd = cwd.Text, title = "" });
            clearedSelectionLock.ReleaseOnNavigation();
            window.Close();
            await Refresh(true);
        });
        createBtn.Background = Ui.Action;
        createBtn.Foreground = Ui.OnAction;
        createBtn.FontWeight = FontWeights.SemiBold;
        panel.Children.Add(createBtn);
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
            ShowConnectionError(Strings.SessionHandoffNoTargetHosts);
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
                && !Ui.ConfirmDestructive(window, Strings.SessionHandoffSendConfirmTitle, Strings.SessionHandoffSendConfirmMessage, Strings.SessionHandoffSendConfirmButton))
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
                clearedSelectionLock.ReleaseOnNavigation();
                await Refresh(true);
                if (!result.Sent
                    && !string.IsNullOrEmpty(result.InitialDraft)
                    && HostId == result.HostId
                    && SessionId == result.SessionId)
                {
                    draft.Text = result.InitialDraft;
                    drafts[context] = draft.Text;
                    draft.Focus();
                    draft.CaretIndex = draft.Text.Length;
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
                    sourceBox.Children.Add(Ui.Label(ws.BadgeText, 11, ws.WriteLocked ? Ui.Warning : Ui.Link));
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
        string host = HostId, agent = AgentId;
        var dialog = new OpenFileDialog { Multiselect = true, Title = Strings.AddAttachmentTitle };
        if (dialog.ShowDialog(this) != true) return;
        foreach (string path in dialog.FileNames)
        {
            string mime = Path.GetExtension(path).ToLowerInvariant() switch
            {
                ".png" => "image/png",
                ".jpg" or ".jpeg" => "image/jpeg",
                ".webp" => "image/webp",
                ".wav" => "audio/wav",
                ".mp3" => "audio/mpeg",
                ".txt" or ".md" => "text/plain",
                _ => "application/octet-stream",
            };
            await Core.Call(new { op = "upload_attachment", host_id = host, agent_id = agent, local_path = path, name = Path.GetFileName(path), mime, retry_id = (string?)null });
        }
    }

    private async Task<string> LoadToolText(string origin, string id)
    {
        if (origin != conversation.Context) throw new InvalidOperationException(Strings.ConversationChangedError);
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
            fleetBar.Children.Add(Ui.Label(fleetStats, 13, Ui.Running));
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
                    host.Connection == "Connected" ? Ui.Muted : Ui.Warning));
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
            catch { progress.Text = Strings.ControlRoomFailed; }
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
        string host = HostId, agent = AgentId;
        var panel = new StackPanel { Margin = new Thickness(24) };
        var window = new Window { Title = Strings.ComposerSettingsTitle, Owner = this, Width = 500, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner };
        foreach (var setting in state.Field("composer").Array("settings"))
        {
            string id = setting.Text("id");
            panel.Children.Add(Ui.Label(id == "service_tier" ? Strings.ComposerSettingsSpeed : setting.Text("name")));
            var select = new ComboBox { ItemsSource = setting.Array("options").Select(o => new Selection(o.Text("value"), o.Text("name"))).ToList(), DisplayMemberPath = "Label", SelectedValuePath = "Id", SelectedValue = setting.Text("current_value"), Margin = new Thickness(0, 0, 0, 12) };
            select.SelectionChanged += async (_, _) => { if (select.SelectedValue is string value) await Safe(new { op = "set_chat_setting", host_id = host, agent_id = agent, setting = id, value }); };
            panel.Children.Add(select);
        }
        var usage = state.Field("composer").Field("usage");
        panel.Children.Add(Ui.Label(Strings.ComposerUsageHeaderPrefix + usage.Text("status"), 15));
        AddUsageBuckets(panel, usage);
        panel.Children.Add(Ui.Button(Strings.ComposerRefreshUsage, async () => { await Core.Call(new { op = "refresh_account_usage" }); await Refresh(true); }));
        window.ShowDialog();
        return Task.CompletedTask;
    }

    private static void AddUsageBuckets(Panel panel, JsonElement usage)
    {
        foreach (var bucket in usage.Array("buckets"))
        {
            string bucketTitle = bucket.Text("name");
            if (string.IsNullOrEmpty(bucketTitle)) bucketTitle = bucket.Text("id");
            panel.Children.Add(Ui.Label(bucketTitle, 14));
            foreach (var key in new[] { "primary", "secondary" })
            {
                var windowInfo = bucket.Field(key);
                if (windowInfo.ValueKind != JsonValueKind.Object) continue;
                string duration = FormatWindowDuration(windowInfo.Field("duration_mins"));
                string percent = windowInfo.Field("remaining_percent").ValueKind == JsonValueKind.Number
                    ? Strings.UsageRemainingAndUsed(windowInfo.Field("remaining_percent").GetInt32(), Math.Clamp(100 - windowInfo.Field("remaining_percent").GetInt32(), 0, 100))
                    : Strings.UsageUnknown;
                long resetAt = windowInfo.Number("resets_at");
                string reset = resetAt > 0 && resetAt <= 253402300799
                    ? " · " + DateTimeOffset.FromUnixTimeSeconds(resetAt).ToLocalTime().ToString("g") + Strings.UsageResetSuffix
                    : "";
                panel.Children.Add(Ui.Label($"{duration} · {percent}{reset}", 12, Ui.Muted));
            }
        }
    }

    private static string FormatWindowDuration(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Number) return Strings.UsageWindowFallback;
        long mins = value.GetInt64();
        if (mins > 0 && mins % 1440 == 0) return Strings.DurationDays(mins / 1440);
        if (mins > 0 && mins % 60 == 0) return Strings.DurationHours(mins / 60);
        return Strings.DurationMinutes(mins);
    }

    private void BuildSkillPopup()
    {
        skillPopupBorder.Background = Ui.Surface;
        skillPopupBorder.BorderBrush = Ui.Outline;
        skillMenuTitle.Foreground = Ui.Text;
        skillMenuStatus.Foreground = Ui.Muted;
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
            BorderThickness = new Thickness(0),
            Foreground = Ui.Muted,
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
            BorderThickness = new Thickness(0),
            Foreground = Ui.Link,
        };
        skillRefreshButton.Click += async (_, _) => await RefreshSkillsAsync();
        DockPanel.SetDock(skillRefreshButton, Dock.Right);
        header.Children.Add(skillRefreshButton);
        header.Children.Add(skillMenuTitle);

        var body = new StackPanel();
        body.Children.Add(header);
        body.Children.Add(new Border { Height = 1, Background = Ui.Line });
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
        if (IsCurrentSelectionCleared()) return false;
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
        !IsCurrentSelectionCleared() && state.ValueKind == JsonValueKind.Object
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
            dismissedSlashStarts, lastDraftText, lastDraftSelectionStart, lastDraftSelectionEnd, currentText, selStart, selEnd);
        if (textChanged) manualSkillMenuOpen = false;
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
        if (next < skillMenuList.Items.Count) skillMenuList.ScrollIntoView(skillMenuList.Items[next]);
    }

    private void ApplySkillRowHighlights(int activeIndex)
    {
        for (int i = 0; i < skillRowBorders.Count; i++)
        {
            bool highlighted = i == activeIndex;
            skillRowBorders[i].Background = highlighted ? Ui.Selected : Brushes.Transparent;
            skillRowIndicators[i].Background = highlighted ? Ui.Focus : Brushes.Transparent;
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
            chipContent.Children.Add(new TextBlock { Text = "✦ ", Foreground = Ui.Link, FontSize = 11, VerticalAlignment = VerticalAlignment.Center });
            chipContent.Children.Add(new TextBlock { Text = skill.PresentationName, Foreground = Ui.Text, FontSize = 12, FontWeight = FontWeights.Medium, MaxWidth = 180, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
            chipContent.Children.Add(new TextBlock { Text = "  ×", Foreground = Ui.Muted, FontSize = 12, VerticalAlignment = VerticalAlignment.Center });
            var chip = new Border
            {
                Child = chipContent,
                Background = Ui.Selected,
                BorderBrush = Ui.Link,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(6),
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
            skillMenuStatus.Foreground = Ui.Muted;
            skillMenuStatus.Visibility = Visibility.Visible;
        }
        else if (details.Length > 0)
        {
            skillMenuStatus.Text = loaded ? Strings.SkillsPartialError : Strings.SkillsLoadError;
            skillMenuStatus.Foreground = Ui.Error;
            skillMenuStatus.Visibility = Visibility.Visible;
        }
        else if (!loading && loaded && matches.Count == 0)
        {
            skillMenuStatus.Text = string.IsNullOrEmpty(query) ? Strings.SkillsEmpty : Strings.SkillsNoMatch;
            skillMenuStatus.Foreground = Ui.Muted;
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
                Background = isHighlighted ? Ui.Focus : Brushes.Transparent,
            };
            var textCol = new StackPanel();
            textCol.Children.Add(new TextBlock { Text = skill.PresentationName, Foreground = Ui.Text, FontSize = 13, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis });
            string desc = skill.PresentationDescription;
            textCol.Children.Add(new TextBlock { Text = string.IsNullOrWhiteSpace(desc) ? Strings.SkillsNoDescription : desc, Foreground = Ui.Muted, FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(0, 2, 0, 0) });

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
                var check = new TextBlock { Text = "✓", Foreground = Ui.Link, FontSize = 13, FontWeight = FontWeights.Bold, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 4, 0) };
                Grid.SetColumn(check, 2);
                rowGrid.Children.Add(check);
            }

            var rowBorder = new Border
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(8, 6, 8, 6),
                Background = isHighlighted ? Ui.Selected : Brushes.Transparent,
                Opacity = canMutate ? 1.0 : 0.55,
                Cursor = canMutate ? Cursors.Hand : Cursors.Arrow,
                Child = rowGrid,
            };
            rowBorder.MouseEnter += (_, _) => { highlightedSkillPath = skill.Path; ApplySkillRowHighlights(rowIndex); };
            rowBorder.PreviewMouseLeftButtonDown += async (_, e) => { e.Handled = true; if (CanMutateSkills()) await PickSkillAsync(skill); };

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
            UpdateComposerPrimaryAction();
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
                dismissedSlashStarts, previousText, trigger.Start, removedEnd, cleaned.Text, cleaned.Cursor, cleaned.Cursor);
            rendering = true;
            try
            {
                draft.Text = cleaned.Text;
                draft.CaretIndex = cleaned.Cursor;
                drafts[context] = cleaned.Text;
                draftPlaceholder.Visibility = cleaned.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
                SyncLastDraftSnapshot();
            }
            finally { rendering = false; }
            CloseSkillMenu();
            draft.Focus();
            if (!alreadySelected) await SelectSkillAsync(skill.Path, selected: true);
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
        string host = HostId;
        if (host.Length == 0) return;
        await Core.Call(new { op = "refresh_host_resources", host_id = host });
        await Refresh(true);
        var resources = state.Field("host_resources");
        var panel = new StackPanel { Margin = new Thickness(24) };
        panel.Children.Add(Ui.Label(Strings.HostDetailsHeading, 20));
        if (!resources.Flag("available"))
        {
            panel.Children.Add(Ui.Label(resources.Text("problem").Length > 0 ? resources.Text("problem") : Strings.HostDetailsNoResources));
        }
        else
        {
            const double gb = 1073741824d;
            static string OptNum(JsonElement e, string unit) =>
                e.ValueKind == JsonValueKind.Number && e.TryGetDouble(out double v)
                    ? $"{v.ToString("F1", CultureInfo.InvariantCulture)}{unit}" : "—";
            var gpu = resources.Field("gpu");
            var profile = resources.Field("power_profile");
            var profileParts = new[] { profile.Text("platform_profile"), profile.Text("epp"), profile.Text("driver") }
                .Where(s => s.Length > 0).Distinct().ToArray();
            string profileText = profileParts.Length > 0 ? string.Join(" / ", profileParts) : "—";
            panel.Children.Add(Ui.Label(Strings.HostResourcesSummary(
                OptNum(resources.Field("cpu_percent"), "%"),
                resources.Number("cpu_cores"),
                resources.Number("cpu_threads"),
                OptNum(resources.Field("cpu_temp_c"), "°C"),
                OptNum(gpu.Field("temperature_c"), "°C"),
                OptNum(resources.Field("storage_temp_c"), "°C"),
                OptNum(resources.Field("package_power_watts"), " W"),
                profileText,
                OptNum(gpu.Field("utilization_percent"), "%"),
                resources.Array("history").Count(),
                resources.Number("memory_available_bytes") / gb,
                resources.Number("memory_total_bytes") / gb,
                resources.Number("agent_memory_used_bytes") / gb,
                resources.Number("agent_process_count"))));
            bool budgetSupported = resources.Field("budget_supported").ValueKind != JsonValueKind.False;
            if (budgetSupported)
            {
                var limit = Ui.FieldInput(panel, Strings.HostMemoryBudgetLabel, (resources.Number("agent_memory_limit_bytes") / gb).ToString("F1", CultureInfo.InvariantCulture));
                panel.Children.Add(Ui.Button(Strings.HostMemoryBudgetSave, async () =>
                {
                    if (!double.TryParse(limit.Text, NumberStyles.Float, CultureInfo.InvariantCulture, out double n) || !double.IsFinite(n) || n <= 0 || n > 1048576)
                        throw new InvalidOperationException(Strings.HostMemoryBudgetInvalid);
                    await Core.Call(new { op = "set_agent_memory_limit", host_id = host, bytes = checked((ulong)(n * gb)) });
                }));
            }
            else
            {
                panel.Children.Add(Ui.Label(Strings.HostMemoryBudgetUnsupported, 12, Ui.Muted));
            }
        }
        string backend = state.Text("terminal_backend");
        panel.Children.Add(Ui.Label(Strings.RuntimeBackendPrefix + Strings.TerminalBackendLabel(backend), 12, Ui.Muted));
        if (backend == "None") panel.Children.Add(Ui.Label(Strings.TerminalBackendNoneHint, 12, Ui.Muted));
        panel.Children.Add(Ui.Label(Strings.DeviceKeyFingerprintPrefix + (state.Text("host_key_fingerprint") is { Length: > 0 } fp ? fp : "—"), 12, Ui.Muted));
        new Window { Title = Strings.HostDetailsTitle, Owner = this, Width = 560, SizeToContent = SizeToContent.Height, Content = panel, WindowStartupLocation = WindowStartupLocation.CenterOwner }.ShowDialog();
    }

    private async Task OpenDesktop()
    {
        if (media is null) { media = new MediaReceiver(screen); input = new RemoteInput(inputSurface, media.Target); }
        desktopPanel.Visibility = Visibility.Visible;
        var desktop = state.Field("desktop").Text("status");
        if (desktop is "Idle" or "Failed") await Core.Call(new { op = "start_desktop", host_id = HostId, media_target = media.Target });
        await Refresh(true);
        if (state.Field("desktop").Text("status") == "Pairing")
        {
            string host = HostId, pin = state.Field("desktop").Text("pin");
            if (MessageBox.Show(this, Strings.DesktopPairingPrompt(pin), Strings.DesktopPairingTitle, MessageBoxButton.YesNo) == MessageBoxResult.Yes)
            {
                await Core.Call(new { op = "approve_pairing", host_id = host, pin });
            }
        }
    }

    private async Task CloseDesktop()
    {
        LoseInput();
        if (fullscreen is not null) fullscreen.Close();
        string host = HostId;
        await Core.Call(new { op = "stop_desktop", host_id = host });
        desktopPanel.Visibility = Visibility.Collapsed;
    }

    private void LoseInput()
    {
        bool wasEnabled = input?.Enabled == true;
        input?.Release();
        if (wasEnabled && client is not null)
        {
            string host = HostId;
            _ = Safe(new { op = "set_takeover", host_id = host, enabled = false });
        }
    }

    private void ToggleFullscreen()
    {
        if (fullscreen is not null) { fullscreen.Close(); return; }
        LoseInput();
        desktopPanel.Child = null;
        fullscreen = new Window { Title = Strings.DesktopFullscreenTitle, Content = desktopRoot, WindowState = WindowState.Maximized, WindowStyle = WindowStyle.None, Background = Brushes.Black };
        fullscreen.Deactivated += (_, _) => LoseInput();
        fullscreen.Closed += (_, _) => { LoseInput(); if (fullscreen is { } window) window.Content = null; fullscreen = null; desktopPanel.Child = desktopRoot; };
        fullscreen.PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == Key.Escape && Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) { e.Handled = true; fullscreen?.Close(); }
            else if (e.Key == Key.D && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift)) { e.Handled = true; await ToggleDesktopShortcutAsync(); }
        };
        fullscreen.Show();
    }

    private async Task MarkSessionReadAndRefreshLocalAsync(string hostId, string sessionId)
    {
        if (client is null || closing) return;
        await client.MarkSessionNotificationsReadAsync(hostId, sessionId);
        cachedNotices = await client.GetNotificationsAsync();
        client.MarkDirty();
        await Refresh(true);
        refreshInboxUi?.Invoke();
    }

    private async Task OpenSessionAndMarkReadAsync(string hostId, string sessionId)
    {
        if (client is null || closing || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId)) return;
        long gen = sessionReadCoordinator.BeginNavigation();
        try
        {
            // §2.1 & §2.3: Always mark session read BEFORE and independently of open_session succeeding.
            var outcome = await sessionReadCoordinator.OpenLatestAndAcknowledgeAsync(
                hostId,
                sessionId,
                openSessionAsync: async (h, s) =>
                {
                    try
                    {
                        await Core.Call(new { op = "open_session", host_id = h, session_id = s });
                        return true;
                    }
                    catch (Exception error)
                    {
                        if (!closing && sessionReadCoordinator.IsCurrent(gen))
                        {
                            ShowConnectionError(error.Message);
                        }
                        return false;
                    }
                },
                markReadAsync: async (h, s) =>
                {
                    await client.MarkSessionNotificationsReadAsync(h, s);
                    cachedNotices = await client.GetNotificationsAsync();
                    client.MarkDirty();
                },
                existingGeneration: gen);

            if (outcome.Status == SessionOpenStatus.Superseded)
            {
                return;
            }

            if (outcome.Opened)
            {
                clearedSelectionLock.ReleaseOnNavigation();
            }

            await Refresh(true);
            // Force-reconcile WPF ListBox.SelectedItem to Core truth even when signature == sessionSignature.
            SyncSessionListSelectionToCore();

            if (outcome.Opened)
            {
                await SyncViewingStateAsync();
            }
            else if (outcome.Status == SessionOpenStatus.TimedOut)
            {
                ShowToast(Strings.SessionOpenTimeout);
            }
            else
            {
                ShowToast(Strings.SessionGoneMarkedRead);
            }
        }
        catch
        {
            if (sessionReadCoordinator.IsCurrent(gen))
            {
                SyncSessionListSelectionToCore();
            }
        }
    }

    private async Task ResumeSessionAndMarkReadAsync(string hostId, string sessionId)
    {
        if (client is null || closing || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId)) return;
        long gen = sessionReadCoordinator.BeginNavigation();
        try
        {
            var outcome = await sessionReadCoordinator.OpenLatestAndAcknowledgeAsync(
                hostId,
                sessionId,
                openSessionAsync: async (h, s) =>
                {
                    try
                    {
                        await Core.Call(new { op = "resume_session", host_id = h, session_id = s });
                        return true;
                    }
                    catch (Exception error)
                    {
                        if (!closing && sessionReadCoordinator.IsCurrent(gen))
                        {
                            ShowConnectionError(error.Message);
                        }
                        return false;
                    }
                },
                markReadAsync: async (h, s) =>
                {
                    await client.MarkSessionNotificationsReadAsync(h, s);
                    cachedNotices = await client.GetNotificationsAsync();
                    client.MarkDirty();
                },
                existingGeneration: gen);

            if (outcome.Status == SessionOpenStatus.Superseded)
            {
                return;
            }

            if (outcome.Opened)
            {
                clearedSelectionLock.ReleaseOnNavigation();
            }

            await Refresh(true);
            SyncSessionListSelectionToCore();

            if (outcome.Opened)
            {
                await SyncViewingStateAsync();
            }
            else if (outcome.Status == SessionOpenStatus.TimedOut)
            {
                ShowToast(Strings.SessionOpenTimeout);
            }
            else
            {
                ShowToast(Strings.SessionGoneMarkedRead);
            }
        }
        catch
        {
            if (sessionReadCoordinator.IsCurrent(gen))
            {
                SyncSessionListSelectionToCore();
            }
        }
    }

    private async Task ArchiveSessionAsync(string hostId, string sessionId, bool targetArchived)
    {
        if (client is null || closing || string.IsNullOrEmpty(hostId) || string.IsNullOrEmpty(sessionId)) return;
        var targetKey = new WorkspaceSessionKey(hostId, sessionId);
        if (archiveCoordinator.IsArchiving(targetKey)) return;

        bool isCurrentSelection = EffectiveSelectedSessionKey() == targetKey;
        var criteria = CurrentSessionListCriteria();
        IReadOnlyList<WorkspaceSessionKey>? explicitVisible = showArchivedSessions == !targetArchived
            ? lastVisibleSessionKeys
            : null;
        var nextCandidate = isCurrentSelection && targetArchived
            ? SessionArchiveCoordinator.ResolveNextCandidateForArchive(
                state,
                targetKey,
                targetArchived: true,
                criteria,
                archiveCoordinator.EffectiveArchived,
                explicitVisibleOrder: explicitVisible,
                selectionCleared: IsCurrentSelectionCleared())
            : null;

        var result = await archiveCoordinator.ExecuteArchiveAsync(
            targetKey: targetKey,
            targetArchived: targetArchived,
            isCurrentlySelected: isCurrentSelection,
            nextCandidate: nextCandidate,
            openCoordinator: sessionReadCoordinator,
            onStateChanged: () =>
            {
                sessionSignature = "";
                if (isCurrentSelection || EffectiveSelectedSessionKey() == targetKey)
                {
                    RenderState();
                }
                else
                {
                    RenderSessions();
                }
            },
            onClearSelection: (_, clearedGen) =>
            {
                clearedSelectionLock.Enter(clearedGen);
                sessionSignature = "";
                RenderState();
            },
            onRestoreClearedSelection: (_, clearedGen) =>
            {
                if (clearedSelectionLock.RestoreOnArchiveFailure(clearedGen, sessionReadCoordinator.IsCurrent))
                {
                    sessionSignature = "";
                    RenderState();
                }
            },
            commitArchiveAsync: (h, s, archived, preferredNext) =>
            {
                var task = Core.Call(new
                {
                    op = "archive_session",
                    host_id = h,
                    session_id = s,
                    archived,
                    preferred_next = ArchivePreferredNextPayload.FromKey(preferredNext),
                });
                if (preferredNext is { IsValid: true })
                {
                    _ = RefreshAfterOptimisticArchiveDispatchAsync();
                }
                return task;
            },
            snapshotMatchesTarget: () =>
            {
                if (state.ValueKind != JsonValueKind.Object) return false;
                foreach (var conn in state.Array("host_connections"))
                {
                    if (conn.Text("host_id") != hostId) continue;
                    foreach (var s in conn.Array("sessions"))
                    {
                        if (s.Text("id") == sessionId)
                        {
                            return s.Flag("archived") == targetArchived;
                        }
                    }
                }
                return true;
            });

        if (result.Outcome == SessionArchiveOutcome.DuplicateIgnored || closing) return;

        // Immediately force-refresh instead of waiting for the 150ms background timer.
        client?.MarkDirty();
        await Refresh(true);
        SyncSessionListSelectionToCore();

        if (result.Outcome == SessionArchiveOutcome.Succeeded && !result.SnapshotAlreadyMatched)
        {
            _ = ClearSettledArchiveOverrideAfterDelayAsync(targetKey, result.Generation);
        }
        else if (result.Outcome == SessionArchiveOutcome.TimedOut)
        {
            ShowToast(targetArchived ? Strings.SessionArchiveTimeout : Strings.SessionRestoreTimeout);
        }
        else if (result.Outcome == SessionArchiveOutcome.Failed)
        {
            string detail = string.IsNullOrWhiteSpace(result.ErrorMessage)
                ? Strings.SessionArchiveFailedFallback
                : result.ErrorMessage;
            ShowToast(targetArchived ? Strings.SessionArchiveFailed(detail) : Strings.SessionRestoreFailed(detail));
        }
    }

    private async Task RefreshAfterOptimisticArchiveDispatchAsync()
    {
        try
        {
            await Task.Delay(25);
            if (!closing)
            {
                await Refresh(false);
            }
        }
        catch { /* Non-fatal optimistic switch refresh. */ }
    }

    private async Task ClearSettledArchiveOverrideAfterDelayAsync(WorkspaceSessionKey key, long generation)
    {
        try
        {
            await Task.Delay(2_000);
            if (!closing && archiveCoordinator.ClearSettledIfGeneration(key, generation))
            {
                sessionSignature = "";
                RenderSessions();
            }
        }
        catch { /* Non-fatal fallback cleanup. */ }
    }

    private async Task NavigateToSessionAsync(InboxNavigationTarget target, Window? closeWindow = null, string? noticeId = null)
    {
        if (string.IsNullOrEmpty(target.HostId) || string.IsNullOrEmpty(target.SessionId))
        {
            if (!string.IsNullOrEmpty(noticeId) && client is not null)
            {
                try
                {
                    await Core.AcknowledgeNotificationAsync(noticeId, read: true, alerted: true);
                    cachedNotices = await Core.GetNotificationsAsync();
                    await Refresh(true);
                    refreshInboxUi?.Invoke();
                }
                catch { /* Non-fatal. */ }
                ShowToast(Strings.SessionGoneMarkedRead);
            }
            return;
        }

        long gen = sessionReadCoordinator.BeginNavigation();

        // §2.1 & §2.3: Mark read + ack orphan notice id BEFORE and independently of open_session succeeding.
        var outcome = await sessionReadCoordinator.OpenLatestAndAcknowledgeAsync(
            target.HostId,
            target.SessionId,
            openSessionAsync: async (h, s) =>
            {
                try
                {
                    await Core.Call(new { op = "open_session", host_id = h, session_id = s });
                    return true;
                }
                catch
                {
                    return false;
                }
            },
            markReadAsync: async (h, s) =>
            {
                await Core.MarkSessionNotificationsReadAsync(h, s);
            },
            acknowledgeNoticeAsync: !string.IsNullOrEmpty(noticeId)
                ? () => Core.AcknowledgeNotificationAsync(noticeId, read: true, alerted: true)
                : null,
            existingGeneration: gen);

        if (outcome.Status == SessionOpenStatus.Superseded)
        {
            return;
        }

        if (outcome.Opened)
        {
            clearedSelectionLock.ReleaseOnNavigation();
        }

        try { cachedNotices = await Core.GetNotificationsAsync(); } catch { }
        await Refresh(true);
        SyncSessionListSelectionToCore();
        refreshInboxUi?.Invoke();

        if (outcome.Opened)
        {
            closeWindow?.Close();
            Activate();
            await SyncViewingStateAsync();
        }
        else if (outcome.Status == SessionOpenStatus.TimedOut)
        {
            ShowToast(Strings.SessionOpenTimeout);
        }
        else
        {
            ShowToast(Strings.SessionGoneMarkedRead);
        }
    }

    private async Task OpenInbox()
    {
        if (state.Flag("initialized")) cachedNotices = await Core.GetNotificationsAsync();
        inboxWindowOpen = true;
        sessionSignature = "";
        RenderSessions();
        await SyncViewingStateAsync();
        var window = BuildInboxWindow(out var rebuildAction);
        refreshInboxUi = rebuildAction;
        window.Closed += async (_, _) =>
        {
            if (ReferenceEquals(refreshInboxUi, rebuildAction)) refreshInboxUi = null;
            inboxWindowOpen = false;
            sessionSignature = "";
            RenderSessions();
            await SyncViewingStateAsync();
        };
        window.ShowDialog();
    }

    /// <summary>§2.1 &amp; §3.2 Inbox: Pending actions first, then Notice history (newest first, 6 DIP Link leading dot for unread records).</summary>
    private Window BuildInboxWindow(out Action rebuildAction)
    {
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
        window.Resources[typeof(ScrollBar)] = Ui.CreateSlimScrollBarStyle();
        string lastInboxSignature = "";
        void Rebuild()
        {
            var summary = InboxSnapshotSummary.FromSnapshot(state);
            int unreadNoticeCount = cachedNotices.Count(n => !n.Read);
            string signature = InboxProjection.BuildWindowSignature(state, summary, lastNotificationRevision, cachedNotices);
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
            markAll.IsEnabled = summary.UnreadTotal > 0 || unreadNoticeCount > 0;
            markAll.Margin = new Thickness(0, 0, 8, 0);
            var closeButton = Ui.Button(Strings.InboxClose, () => { window.Close(); return Task.CompletedTask; });
            closeButton.Margin = new Thickness(0);

            var headerActions = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                VerticalAlignment = VerticalAlignment.Center,
            };
            headerActions.Children.Add(markAll);
            headerActions.Children.Add(closeButton);

            var titleLabel = Ui.Label(Strings.InboxTitle, 18);
            titleLabel.FontWeight = FontWeights.SemiBold;
            titleLabel.Margin = new Thickness(0);
            titleLabel.VerticalAlignment = VerticalAlignment.Center;

            var headerBar = new DockPanel
            {
                LastChildFill = true,
                Margin = new Thickness(0, 0, 0, 12),
            };
            DockPanel.SetDock(headerActions, Dock.Right);
            headerBar.Children.Add(headerActions);
            headerBar.Children.Add(titleLabel);
            topPanel.Children.Add(headerBar);
            if (!string.IsNullOrWhiteSpace(summary.NotificationProblem))
            {
                var problemBanner = Ui.Label(Strings.InboxProblemBanner, 12, Ui.Warning);
                problemBanner.ToolTip = summary.NotificationProblem;
                topPanel.Children.Add(problemBanner);
            }

            content.Children.Clear();
            var hostById = state.Array("hosts")
                .ToDictionary(h => h.Text("id"), h => (Alias: SessionHostFormatter.ExtractAlias(h), Host: h.Text("host")));
            var controlRoomHostLabels = SessionHostFormatter.ResolveControlRoomHostLabels(state);

            // Section 1: Pending actions (待处理)
            string pendingHeader = summary.PendingActions.Count > 0
                ? $"{Strings.InboxPendingActionsHeader} · {summary.PendingActions.Count}"
                : Strings.InboxPendingActionsHeader;
            content.Children.Add(Ui.Label(pendingHeader, 13, summary.PendingActions.Count > 0 ? Ui.Warning : Ui.Muted));
            if (summary.PendingActions.Count > 0)
            {
                foreach (var action in summary.PendingActions)
                {
                    string actionTitle = InboxProjection.FormatSessionTitle(action.SessionTitle);
                    var hostEntry = hostById.GetValueOrDefault(action.HostId);
                    string? hostLabel = InboxProjection.FormatHostLabel(
                        hostEntry.Alias,
                        controlRoomHostLabels.GetValueOrDefault(action.HostId),
                        hostEntry.Host,
                        action.HostLabel);
                    string metaLine = string.Join(" · ", new[] { ProviderLabel(action.Provider), hostLabel }.Where(s => !string.IsNullOrWhiteSpace(s)));
                    string caption = $"[{Strings.PendingActionKindLabel(action.Kind)}] {actionTitle}"
                        + (metaLine.Length > 0 ? "\n" + metaLine : "")
                        + (string.IsNullOrWhiteSpace(action.Summary) ? "" : "\n" + action.Summary);
                    var button = Ui.Button(caption, () => NavigateToSessionAsync(action.Target, closeWindow: window));
                    button.Content = new TextBlock
                    {
                        Text = caption,
                        TextWrapping = TextWrapping.Wrap,
                        TextAlignment = TextAlignment.Left,
                        Foreground = Ui.Text,
                    };
                    button.HorizontalAlignment = HorizontalAlignment.Stretch;
                    button.HorizontalContentAlignment = HorizontalAlignment.Left;
                    button.Background = Ui.PendingCardBg;
                    button.Padding = new Thickness(12, 9, 12, 9);
                    button.Margin = new Thickness(0, 0, 0, 8);
                    content.Children.Add(button);
                }
            }
            else
            {
                content.Children.Add(Ui.Label(Strings.InboxEmptyPending, 13, Ui.Muted));
            }

            content.Children.Add(new Separator { Margin = new Thickness(0, 6, 0, 8) });

            // Section 2: Notice history (通知记录 — newest first, 6 DIP Link leading dot for unread records)
            content.Children.Add(Ui.Label(Strings.InboxHistoryHeader, 13, Ui.Muted));
            var history = InboxProjection.OrderHistory(cachedNotices);
            if (history.Count == 0)
            {
                content.Children.Add(Ui.Label(Strings.InboxEmptyAll, 13, Ui.Muted));
            }
            else
            {
                foreach (var notice in history)
                {
                    string noticeTitle = InboxProjection.FormatSessionTitle(notice.Title);
                    var hostEntry = hostById.GetValueOrDefault(notice.HostId);
                    string? hostLabel = InboxProjection.FormatHostLabel(
                        hostEntry.Alias,
                        controlRoomHostLabels.GetValueOrDefault(notice.HostId),
                        hostEntry.Host,
                        notice.HostLabel);
                    string? stamp = notice.CreatedMs > 0 && notice.CreatedMs <= 253402300799999
                        ? DateTimeOffset.FromUnixTimeMilliseconds(notice.CreatedMs).ToLocalTime().ToString("g")
                        : null;
                    string metaLine = string.Join(" · ", new[] { hostLabel, stamp }.Where(s => !string.IsNullOrWhiteSpace(s)));
                    string detail = string.Join(" · ", new[] { notice.Question, notice.Command, notice.Cwd }.Where(s => !string.IsNullOrWhiteSpace(s)));
                    string caption = $"{noticeTitle} · {Strings.NoticeKindLabel(notice.Kind)}"
                        + (metaLine.Length > 0 ? "\n" + metaLine : "")
                        + (detail.Length > 0 ? "\n" + detail : "");
                    var button = Ui.Button(caption, () => NavigateToSessionAsync(notice.Target, closeWindow: window, noticeId: notice.Id));
                    var textBlock = new TextBlock
                    {
                        Text = caption,
                        TextWrapping = TextWrapping.Wrap,
                        TextAlignment = TextAlignment.Left,
                        Foreground = Ui.Text,
                    };
                    if (!notice.Read)
                    {
                        var cardDock = new DockPanel { LastChildFill = true };
                        var unreadDot = new WpfEllipse
                        {
                            Width = 6,
                            Height = 6,
                            Fill = Ui.Link,
                            Margin = new Thickness(0, 5, 8, 0),
                            VerticalAlignment = VerticalAlignment.Top,
                        };
                        DockPanel.SetDock(unreadDot, Dock.Left);
                        cardDock.Children.Add(unreadDot);
                        cardDock.Children.Add(textBlock);
                        button.Content = cardDock;
                    }
                    else
                    {
                        button.Content = textBlock;
                    }
                    button.HorizontalAlignment = HorizontalAlignment.Stretch;
                    button.HorizontalContentAlignment = HorizontalAlignment.Left;
                    button.Background = Ui.Surface;
                    button.Padding = new Thickness(12, 9, 12, 9);
                    button.Margin = new Thickness(0, 0, 0, 8);
                    content.Children.Add(button);
                }
            }
        }
        DockPanel.SetDock(topPanel, Dock.Top); body.Children.Add(topPanel);
        var hint = Ui.Label(Strings.InboxNavigateOnlyHint, 11, Ui.Muted);
        hint.Margin = new Thickness(0, 10, 0, 0);
        DockPanel.SetDock(hint, Dock.Bottom); body.Children.Add(hint);
        body.Children.Add(new ScrollViewer
        {
            Content = content,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(0, 0, 4, 0),
        });
        rebuildAction = Rebuild;
        rebuildAction();
        return window;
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
            if (!closing) ShowConnectionError(error.Message);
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
        desktopStatus.Text = Strings.DesktopHandoffInProgress;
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
                desktopStatus.Text = Strings.DesktopHandoffUnavailable;
            }
            fullscreen?.Close();
            await Refresh(true);
            Activate();
            draft.Focus();
            draft.CaretIndex = draft.Text.Length;
        }
        catch (Exception error)
        {
            ShowConnectionError(Strings.DesktopHandoffFailedPrefix + error.Message);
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
        clipboardBusy = true;
        string host = HostId;
        string? local = null;
        try
        {
            if (Clipboard.ContainsText()) { local = Clipboard.GetText(); if (local.Length > 262144) return; }
            var remote = await Core.Call(new { op = "synchronize_clipboard", host_id = host, local });
            if (host == HostId && input.Enabled && clipboard.IsChecked == true && remote.ValueKind == JsonValueKind.String && (!Clipboard.ContainsText() ? local is null : Clipboard.GetText() == local))
                Clipboard.SetText(remote.Text());
        }
        catch (Exception error) { ShowConnectionError(Strings.ClipboardErrorPrefix + error.Message); }
        finally { clipboardBusy = false; }
    }

    private void NetworkChanged(object? sender, NetworkAvailabilityEventArgs e)
    {
        Dispatcher.BeginInvoke(async () => { if (client is not null && !closing) await Safe(new { op = "network_changed", available = e.IsAvailable }); });
    }

    private void OnClosing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        closing = true;
        viewingTracker.Reset();
        StopFollowRendering();
        discreteGestureTimer.Stop();
        retryRefreshTimer.Stop();
        toastTimer.Stop();
        SystemParameters.StaticPropertyChanged -= OnSystemParametersChanged;
        timer.Stop();
        clipboardTimer.Stop();
        relativeTimeTimer.Stop();
        turnRail.DisposeTimers();
        findController.Dispose();
        NetworkChange.NetworkAvailabilityChanged -= NetworkChanged;
        foreach (string tempFile in handoffTempFiles)
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch (IOException) { }
        }
        handoffTempFiles.Clear();
        input?.Dispose();
        fullscreen?.Close();
        media?.Dispose();
        client?.Dispose();
    }
}
