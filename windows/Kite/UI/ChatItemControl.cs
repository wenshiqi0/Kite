using System.ComponentModel;
using System.Diagnostics;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Threading;

namespace Kite;

/// <summary>Live §4.1 / §5.1 layout metrics shared across all virtualized ChatItemControl rows.</summary>
internal sealed class ChatTimelineMetrics : INotifyPropertyChanged
{
    private Thickness contentMargin = new(TurnRailGeometry.LeadingInset, 4, 0, 4);
    private double contentWidth = TurnRailGeometry.MaxContentColumnWidth;
    private double assistantBubbleMaxWidth = TurnRailGeometry.MaxAssistantBubbleWidth;
    private double userBubbleMaxWidth = TurnRailGeometry.MaxUserBubbleWidth;
    private string highlightedItemId = "";

    public event PropertyChangedEventHandler? PropertyChanged;

    public Thickness ContentMargin => contentMargin;
    public double ContentWidth => contentWidth;
    public double AssistantBubbleMaxWidth => assistantBubbleMaxWidth;
    public double UserBubbleMaxWidth => userBubbleMaxWidth;
    public string HighlightedItemId => highlightedItemId;

    public void UpdateGeometry(TurnRailGeometry geom, double scrollViewportWidth)
    {
        double availableInScroll = scrollViewportWidth > 0
            ? Math.Max(0.0, scrollViewportWidth - geom.ContentMinX)
            : geom.ContentWidth;
        double effectiveWidth = Math.Max(0.0, Math.Min(geom.ContentWidth, availableInScroll));
        double effectiveAssistant = Math.Min(TurnRailGeometry.MaxAssistantBubbleWidth, effectiveWidth);
        double effectiveUser = Math.Min(
            TurnRailGeometry.MaxUserBubbleWidth,
            effectiveWidth * (1.0 - TurnRailGeometry.UserBubbleLeadingClearanceRatio));
        var nextMargin = new Thickness(geom.ContentMinX, 4, 0, 4);

        bool changed = nextMargin != contentMargin
            || Math.Abs(effectiveWidth - contentWidth) > 0.25
            || Math.Abs(effectiveAssistant - assistantBubbleMaxWidth) > 0.25
            || Math.Abs(effectiveUser - userBubbleMaxWidth) > 0.25;
        if (!changed) return;

        contentMargin = nextMargin;
        contentWidth = effectiveWidth;
        assistantBubbleMaxWidth = effectiveAssistant;
        userBubbleMaxWidth = effectiveUser;

        Notify(nameof(ContentMargin));
        Notify(nameof(ContentWidth));
        Notify(nameof(AssistantBubbleMaxWidth));
        Notify(nameof(UserBubbleMaxWidth));
    }

    public void SetHighlightedItem(string itemId)
    {
        if (highlightedItemId == itemId) return;
        highlightedItemId = itemId;
        Notify(nameof(HighlightedItemId));
    }

    private void Notify(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

/// <summary>
/// Retained per-message presenter for virtualized WPF transcript rows (§5.7 &amp; §5.8).
/// Same-ID streaming updates mutate the row in place instead of removing/recreating containers,
/// keeping the row's single-grapheme reveal cursor and per-message committed-draw guard intact
/// across WPF container recycling.
/// </summary>
internal sealed class ChatRow
{
    public string Id { get; }
    public string Context { get; }
    public JsonElement Item { get; private set; }
    public IReadOnlyList<JsonElement> GroupItems { get; private set; }
    public bool IsToolGroupRow { get; private set; }
    public bool IsInteriorGapDivider { get; }
    public string? TurnIntent { get; private set; }
    public string RawJson { get; private set; }
    public bool IsActivelyStreaming { get; private set; }
    public bool IsNewlyCreatedActiveStreaming { get; }
    public Func<ChatAttachmentFile, Task>? OpenAttachment { get; }
    public Func<string, Task<string>>? LoadToolText { get; }
    public Func<Task>? OnRetryInteriorGap { get; }
    public ChatTimelineMetrics? Metrics { get; }
    public Action<bool>? OnSelectionChanged { get; }
    public Action<ChatRow>? OnRevealedLayoutChanged { get; }
    public Func<ChatRow, bool>? IsRowVisible { get; }
    public StrictSingleGraphemePacer Pacer { get; } = new();

    public bool IsAssistantBubbleRow =>
        !IsInteriorGapDivider
        && !IsToolGroupRow
        && Item.ValueKind == JsonValueKind.Object
        && ChatItemPresentation.Classify(Item).Kind == ChatItemRenderKind.AssistantBubble;

    /// <summary>§5.7 Retained per-message committed-frame guard so container recycling never reveals twice in one frame.</summary>
    internal TimeSpan LastCommittedRenderingTime { get; set; } = TimeSpan.MinValue;
    internal long LastCommitStopwatchTicks { get; set; } = Stopwatch.GetTimestamp();
    internal Action<string>? OnDisplayedTextUpdatedForAcceptance { get; set; }

    public event Action<ChatRow>? ContentUpdated;
    public event Action<ChatRow>? ViewportVisibilityChanged;

    public static ChatRow CreateInteriorGapRow(
        string context,
        Func<Task>? onRetryInteriorGap,
        ChatTimelineMetrics? metrics = null) =>
        new(context, onRetryInteriorGap, metrics);

    private ChatRow(string context, Func<Task>? onRetryInteriorGap, ChatTimelineMetrics? metrics)
    {
        Id = TranscriptDisplayEntry.InteriorGapId;
        Context = context;
        Item = default;
        GroupItems = Array.Empty<JsonElement>();
        IsToolGroupRow = false;
        IsInteriorGapDivider = true;
        RawJson = TranscriptDisplayEntry.InteriorGapId;
        OnRetryInteriorGap = onRetryInteriorGap;
        Metrics = metrics;
    }

    public ChatRow(
        JsonElement item,
        Func<ChatAttachmentFile, Task>? openAttachment,
        string context,
        Func<string, Task<string>>? loadToolText = null,
        ChatTimelineMetrics? metrics = null,
        bool isActivelyStreaming = false,
        bool isNewlyCreatedActiveStreaming = false,
        Action<bool>? onSelectionChanged = null,
        Action<ChatRow>? onRevealedLayoutChanged = null,
        Func<ChatRow, bool>? isRowVisible = null,
        ChatRow? carryCursorFromRow = null)
        : this(
            id: item.Text("id"),
            groupItems: [item],
            isToolGroupRow: ChatItemPresentation.Classify(item).Kind == ChatItemRenderKind.ToolGroup,
            openAttachment: openAttachment,
            context: context,
            loadToolText: loadToolText,
            metrics: metrics,
            isActivelyStreaming: isActivelyStreaming,
            isNewlyCreatedActiveStreaming: isNewlyCreatedActiveStreaming,
            onSelectionChanged: onSelectionChanged,
            onRevealedLayoutChanged: onRevealedLayoutChanged,
            isRowVisible: isRowVisible,
            turnIntent: null,
            carryCursorFromRow: carryCursorFromRow)
    {
    }

    public ChatRow(
        string id,
        IReadOnlyList<JsonElement> groupItems,
        bool isToolGroupRow,
        Func<ChatAttachmentFile, Task>? openAttachment,
        string context,
        Func<string, Task<string>>? loadToolText = null,
        ChatTimelineMetrics? metrics = null,
        bool isActivelyStreaming = false,
        bool isNewlyCreatedActiveStreaming = false,
        Action<bool>? onSelectionChanged = null,
        Action<ChatRow>? onRevealedLayoutChanged = null,
        Func<ChatRow, bool>? isRowVisible = null,
        string? turnIntent = null,
        ChatRow? carryCursorFromRow = null)
    {
        Id = id;
        Context = context;
        GroupItems = groupItems;
        Item = groupItems.Count > 0 ? groupItems[0] : default;
        IsToolGroupRow = isToolGroupRow;
        IsInteriorGapDivider = false;
        TurnIntent = turnIntent;
        RawJson = ComputeGroupRawSignature(groupItems, turnIntent);
        OpenAttachment = openAttachment;
        LoadToolText = loadToolText;
        Metrics = metrics;
        IsActivelyStreaming = isActivelyStreaming;
        IsNewlyCreatedActiveStreaming = isNewlyCreatedActiveStreaming;
        OnSelectionChanged = onSelectionChanged;
        OnRevealedLayoutChanged = onRevealedLayoutChanged;
        IsRowVisible = isRowVisible;
        SyncPacer(isInitialBind: true, carryCursorFromRow: carryCursorFromRow);
    }

    public static string ComputeGroupRawSignature(IReadOnlyList<JsonElement> items, string? turnIntent = null)
    {
        if (items.Count == 1 && string.IsNullOrEmpty(turnIntent))
        {
            return items[0].Raw();
        }
        return string.Join("\u001E", items.Select(i => i.Raw())) + "\u001F" + (turnIntent ?? "");
    }

    public bool ContainsItemId(string itemId)
    {
        if (string.IsNullOrEmpty(itemId)) return false;
        if (Id == itemId) return true;
        for (int i = 0; i < GroupItems.Count; i++)
        {
            if (GroupItems[i].Text("id") == itemId) return true;
        }
        return false;
    }

    public bool UpdateInPlace(JsonElement nextItem, string nextRawJson, bool isActivelyStreaming) =>
        UpdateGroupInPlace([nextItem], ChatItemPresentation.Classify(nextItem).Kind == ChatItemRenderKind.ToolGroup, nextRawJson, isActivelyStreaming, turnIntent: null);

    public bool UpdateGroupInPlace(
        IReadOnlyList<JsonElement> nextItems,
        bool isToolGroupRow,
        string nextRawJson,
        bool isActivelyStreaming,
        string? turnIntent = null)
    {
        if (IsInteriorGapDivider) return false;
        bool itemChanged = !string.Equals(RawJson, nextRawJson, StringComparison.Ordinal);
        bool streamChanged = IsActivelyStreaming != isActivelyStreaming;
        bool groupFlagChanged = IsToolGroupRow != isToolGroupRow;
        if (!itemChanged && !streamChanged && !groupFlagChanged) return false;
        GroupItems = nextItems;
        Item = nextItems.Count > 0 ? nextItems[0] : default;
        IsToolGroupRow = isToolGroupRow;
        TurnIntent = turnIntent;
        RawJson = nextRawJson;
        IsActivelyStreaming = isActivelyStreaming;
        SyncPacer(isInitialBind: false);
        ContentUpdated?.Invoke(this);
        return true;
    }

    /// <summary>Notifies a mounted control that viewport visibility may have changed (e.g. offscreen row scrolled into view).</summary>
    public void NotifyViewportVisibilityChanged() => ViewportVisibilityChanged?.Invoke(this);

    public IReadOnlyList<string> ExtractTopLevelTextBlocks()
    {
        var texts = new List<string>();
        if (Item.ValueKind != JsonValueKind.Object) return texts;
        foreach (var block in Item.Array("blocks"))
        {
            var text = block.Field("Text");
            if (text.ValueKind == JsonValueKind.Object)
            {
                texts.Add(text.Text("text"));
            }
        }
        return texts;
    }

    internal void SyncPacer(bool isInitialBind, ChatRow? carryCursorFromRow = null)
    {
        if (IsInteriorGapDivider || IsToolGroupRow || Item.ValueKind != JsonValueKind.Object)
        {
            return;
        }
        var classification = ChatItemPresentation.Classify(Item);
        bool eligibleStreaming = IsActivelyStreaming && classification.Kind == ChatItemRenderKind.AssistantBubble;
        var textBlocks = ExtractTopLevelTextBlocks();
        if (isInitialBind
            && carryCursorFromRow is not null
            && carryCursorFromRow.IsAssistantBubbleRow
            && carryCursorFromRow.Pacer.RevealedGraphemes > 0)
        {
            // W-C8: Preserve monotonic revealed grapheme cursor across live -> persisted ID swap sharing prefix.
            Pacer.CarryCursorFromIdSwap(
                newItemId: Id,
                blockTexts: textBlocks,
                priorRevealedGraphemes: carryCursorFromRow.Pacer.RevealedGraphemes,
                priorVisibleText: carryCursorFromRow.Pacer.VisibleText,
                streaming: eligibleStreaming,
                preferReducedMotion: Ui.PreferReducedMotion);
            LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
            return;
        }

        // §5.7: Segment each text block independently while sharing one message-wide grapheme budget.
        bool changed = Pacer.BindBlocks(
            itemId: Id,
            blockTexts: textBlocks,
            streaming: eligibleStreaming,
            isNewActiveStreamingItem: isInitialBind && IsNewlyCreatedActiveStreaming && eligibleStreaming,
            preferReducedMotion: Ui.PreferReducedMotion);
        if (isInitialBind || !eligibleStreaming)
        {
            LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
        }
        else if (changed && Pacer.PendingSafeGraphemes == 0)
        {
            LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
        }
    }
}

public sealed class ChatItemControl : ContentControl
{
    private static readonly IncrementalMarkdownEngine MarkdownEngine = new();

    private sealed class IncrementalRichTextHost
    {
        public RichTextBox Editor { get; }
        public Brush Foreground { get; }
        public string ConfigKey { get; }
        public List<string> MountedStableKeys { get; } = new();
        public int MountedTailBlockCount { get; set; }
        public string LastRenderedSource { get; set; } = "";
        public bool LastRenderedStreaming { get; set; }
        public IncrementalMarkdownResult? LastParsedResult { get; set; }

        public IncrementalRichTextHost(RichTextBox editor, Brush foreground, string configKey)
        {
            Editor = editor;
            Foreground = foreground;
            ConfigKey = configKey;
        }
    }

    private ChatTimelineMetrics? subscribedMetrics;
    private ChatRow? subscribedRow;
    private Border? highlightBorder;
    private Border? activeBubbleBorder;
    private string currentItemId = "";
    private ChatItemRenderKind renderedKind;
    private string renderedNonTextSignature = "";
    private readonly List<IncrementalRichTextHost> streamingTextHosts = new();
    private readonly DispatcherTimer watchdogTimer;
    private bool renderingSubscribed;
    private bool suppressSelectionChanged;
    private long lastStopwatchTicks;
    private double estimatedFramePeriodMs = 1000.0 / 60.0;

    public ChatItemControl()
    {
        watchdogTimer = new DispatcherTimer(
            TimeSpan.FromMilliseconds(100),
            DispatcherPriority.Render,
            (_, _) => OnStreamingWatchdogTick(),
            Dispatcher);
        watchdogTimer.Stop();

        DataContextChanged += (_, _) => BindRow();
        Loaded += (_, _) => OnControlLoaded();
        Unloaded += (_, _) => DetachAll();
    }

    private void OnControlLoaded()
    {
        if (subscribedRow is null && DataContext is ChatRow)
        {
            BindRow();
            return;
        }
        TryResumeStreamingIfVisible(subscribedRow);
    }

    private void DetachAll()
    {
        StopStreamingLoop();
        watchdogTimer.Stop();
        SystemParameters.StaticPropertyChanged -= OnSystemParametersChanged;
        if (subscribedRow is not null)
        {
            if (subscribedRow.Pacer.SelectionActive)
            {
                subscribedRow.Pacer.OnSelectionEnded();
                subscribedRow.OnSelectionChanged?.Invoke(false);
            }
            subscribedRow.ContentUpdated -= OnRowContentUpdated;
            subscribedRow.ViewportVisibilityChanged -= OnRowViewportVisibilityChanged;
            subscribedRow = null;
        }
        if (subscribedMetrics is not null)
        {
            subscribedMetrics.PropertyChanged -= OnMetricsChanged;
            subscribedMetrics = null;
        }
    }

    private void OnMetricsChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(ChatTimelineMetrics.HighlightedItemId) && highlightBorder is not null && subscribedMetrics is not null)
        {
            UpdateFindHighlight(subscribedMetrics.HighlightedItemId);
        }
    }

    private void OnSystemParametersChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(SystemParameters.ClientAreaAnimation) || subscribedRow is null) return;
        Dispatcher.BeginInvoke(new Action(() =>
        {
            if (subscribedRow is not { } row) return;
            bool flushed = row.Pacer.SetReducedMotion(Ui.PreferReducedMotion);
            if (Ui.PreferReducedMotion)
            {
                StopStreamingLoop();
                watchdogTimer.Stop();
                if (flushed)
                {
                    row.LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
                    ApplyIncrementalStreamingText(row);
                    row.OnRevealedLayoutChanged?.Invoke(row);
                }
            }
            else
            {
                TryResumeStreamingIfVisible(row);
            }
        }));
    }

    private void OnRowViewportVisibilityChanged(ChatRow row)
    {
        if (!ReferenceEquals(row, subscribedRow)) return;
        TryResumeStreamingIfVisible(row);
    }

    private void TryResumeStreamingIfVisible(ChatRow? row)
    {
        if (row is null || !row.IsActivelyStreaming || row.Pacer.SelectionActive || Ui.PreferReducedMotion)
        {
            StopStreamingLoop();
            watchdogTimer.Stop();
            return;
        }

        if (!IsLoaded)
        {
            StopStreamingLoop();
            watchdogTimer.Stop();
            return;
        }

        bool visible = row.IsRowVisible?.Invoke(row) ?? true;
        // §5.7: Offscreen -> onscreen reveals accumulated safe text immediately, then resumes single-grapheme for new input.
        if (row.Pacer.SetVisible(visible))
        {
            row.LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
            ApplyIncrementalStreamingText(row);
            row.OnRevealedLayoutChanged?.Invoke(row);
        }

        if (!row.Pacer.HasPendingWork)
        {
            StopStreamingLoop();
            watchdogTimer.Stop();
            return;
        }

        if (visible)
        {
            EnsureStreamingLoopRunning();
            EnsureWatchdogRunning();
        }
        else
        {
            StopStreamingLoop();
            watchdogTimer.Stop();
        }
    }

    private void EnsureWatchdogRunning()
    {
        if (!watchdogTimer.IsEnabled)
        {
            if (subscribedRow is not null)
            {
                subscribedRow.LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
            }
            watchdogTimer.Start();
        }
    }

    private void OnStreamingWatchdogTick()
    {
        if (subscribedRow is not { } row || !row.IsActivelyStreaming || row.Pacer.SelectionActive || Ui.PreferReducedMotion)
        {
            watchdogTimer.Stop();
            return;
        }

        bool visible = IsLoaded && (row.IsRowVisible?.Invoke(row) ?? true);
        if (!visible)
        {
            row.Pacer.SetVisible(false);
            StopStreamingLoop();
            watchdogTimer.Stop();
            return;
        }

        if (row.Pacer.SetVisible(true))
        {
            row.LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
            ApplyIncrementalStreamingText(row);
            row.OnRevealedLayoutChanged?.Invoke(row);
        }

        // §5.7 100 ms idle release for soft-held variation-selector clusters.
        if (row.Pacer.HasSoftHeldCluster && row.Pacer.AdvanceIdleTime(100.0))
        {
            EnsureStreamingLoopRunning();
        }

        if (!row.Pacer.HasPendingWork)
        {
            watchdogTimer.Stop();
            return;
        }

        // §5.7 M5 500 ms watchdog: if backlog > 0 and no grapheme committed for >= 500 ms while visible, flush to full.
        double elapsedSinceCommitMs = (Stopwatch.GetTimestamp() - row.LastCommitStopwatchTicks) * 1000.0 / Stopwatch.Frequency;
        if (elapsedSinceCommitMs >= StrictSingleGraphemePacer.WatchdogFlushMs
            && row.Pacer.FlushWatchdogIfStalled(elapsedSinceCommitMs, isVisible: true))
        {
            row.LastCommitStopwatchTicks = Stopwatch.GetTimestamp();
            ApplyIncrementalStreamingText(row);
            row.OnRevealedLayoutChanged?.Invoke(row);
            if (!row.Pacer.HasPendingWork)
            {
                StopStreamingLoop();
                watchdogTimer.Stop();
            }
            return;
        }

        if (row.Pacer.PendingSafeGraphemes > 0 && !renderingSubscribed)
        {
            EnsureStreamingLoopRunning();
        }
    }

    private void UpdateFindHighlight(string activeHighlightId)
    {
        if (highlightBorder is null) return;
        bool isMatch = !string.IsNullOrEmpty(activeHighlightId)
            && (subscribedRow?.ContainsItemId(activeHighlightId) == true || currentItemId == activeHighlightId);
        highlightBorder.BorderBrush = isMatch ? Ui.Focus : Brushes.Transparent;
        highlightBorder.BorderThickness = new Thickness(isMatch ? 2 : 0);
    }

    private void BindRow()
    {
        DetachAll();
        highlightBorder = null;
        activeBubbleBorder = null;
        streamingTextHosts.Clear();
        currentItemId = "";
        renderedNonTextSignature = "";

        if (DataContext is not ChatRow row)
        {
            Content = null;
            return;
        }

        subscribedRow = row;
        row.ContentUpdated += OnRowContentUpdated;
        row.ViewportVisibilityChanged += OnRowViewportVisibilityChanged;
        SystemParameters.StaticPropertyChanged += OnSystemParametersChanged;

        RenderFull(row);

        // W-C5: Recycled WPF ListBoxItem containers already have IsLoaded == true before Arrange runs,
        // so schedule a post-Arrange visibility check to guarantee the streaming driver starts.
        if (IsLoaded && row.IsActivelyStreaming && row.Pacer.HasPendingWork && !renderingSubscribed)
        {
            Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(() =>
            {
                if (ReferenceEquals(subscribedRow, row))
                {
                    TryResumeStreamingIfVisible(row);
                }
            }));
        }
    }

    private void OnRowContentUpdated(ChatRow row)
    {
        if (!ReferenceEquals(row, subscribedRow)) return;

        if (row.IsInteriorGapDivider || row.IsToolGroupRow)
        {
            RenderFull(row);
            row.OnRevealedLayoutChanged?.Invoke(row);
            return;
        }

        var classification = ChatItemPresentation.Classify(row.Item);
        string nextNonTextSig = ComputeNonTextBlocksSignature(row.Item, classification.Kind);

        // §5.7 / §5.8: Retain visual tree and RichTextBox in place ONLY when all non-Text blocks
        // (tools, attachments, skills, replies, embeds) are byte-identical so mixed-content rows never go stale.
        if (classification.Kind == ChatItemRenderKind.AssistantBubble
            && renderedKind == ChatItemRenderKind.AssistantBubble
            && string.Equals(nextNonTextSig, renderedNonTextSignature, StringComparison.Ordinal)
            && streamingTextHosts.Count > 0)
        {
            ApplyIncrementalStreamingText(row);
            if (row.IsActivelyStreaming && row.Pacer.HasPendingWork && !row.Pacer.SelectionActive && !Ui.PreferReducedMotion)
            {
                TryResumeStreamingIfVisible(row);
            }
            else
            {
                StopStreamingLoop();
                watchdogTimer.Stop();
            }
            row.OnRevealedLayoutChanged?.Invoke(row);
            return;
        }

        RenderFull(row);
        row.OnRevealedLayoutChanged?.Invoke(row);
    }

    private void RenderFull(ChatRow row)
    {
        StopStreamingLoop();
        watchdogTimer.Stop();
        if (row.Pacer.SelectionActive)
        {
            row.Pacer.OnSelectionEnded();
            row.OnSelectionChanged?.Invoke(false);
        }
        streamingTextHosts.Clear();
        highlightBorder = null;
        activeBubbleBorder = null;

        if (subscribedMetrics is not null)
        {
            subscribedMetrics.PropertyChanged -= OnMetricsChanged;
            subscribedMetrics = null;
        }

        currentItemId = row.Id;

        var contentColumn = new Grid();
        if (row.Metrics is { } metrics)
        {
            subscribedMetrics = metrics;
            metrics.PropertyChanged += OnMetricsChanged;
            contentColumn.HorizontalAlignment = HorizontalAlignment.Left;
            contentColumn.SetBinding(MarginProperty, new Binding(nameof(ChatTimelineMetrics.ContentMargin)) { Source = metrics });
            contentColumn.SetBinding(WidthProperty, new Binding(nameof(ChatTimelineMetrics.ContentWidth)) { Source = metrics });
        }
        else
        {
            contentColumn.Margin = new Thickness(TurnRailGeometry.LeadingInset, 4, TurnRailGeometry.LeadingInset, 4);
            contentColumn.HorizontalAlignment = HorizontalAlignment.Stretch;
        }

        // M2: Inline interior history gap divider ("部分消息未加载 · 重试").
        if (row.IsInteriorGapDivider)
        {
            contentColumn.Children.Add(BuildInteriorGapDivider(row));
            Content = contentColumn;
            return;
        }

        // §5.2 Windows parity: Grouped consecutive Role::Tool items render as a single semantic ToolGroup card.
        if (row.IsToolGroupRow)
        {
            renderedKind = ChatItemRenderKind.ToolGroup;
            renderedNonTextSignature = row.RawJson;
            highlightBorder = new Border
            {
                CornerRadius = new CornerRadius(15),
                Padding = new Thickness(0),
                Child = BuildToolGroup(row),
            };
            if (row.Metrics is not null)
            {
                UpdateFindHighlight(row.Metrics.HighlightedItemId);
            }
            contentColumn.Children.Add(highlightBorder);
            Content = contentColumn;
            return;
        }

        var classification = ChatItemPresentation.Classify(row.Item);
        renderedKind = classification.Kind;
        renderedNonTextSignature = ComputeNonTextBlocksSignature(row.Item, classification.Kind);
        var blocks = row.Item.Array("blocks").ToArray();

        // §6.1: Codex global AGENTS.md envelope folds to a single-line "已加载全局指令" notice
        // in both main chat and associated tasks while TurnIndex & Find keep excluding it.
        if (classification.Kind == ChatItemRenderKind.GlobalInstructionsNotice)
        {
            string notice = classification.NoticeText ?? Strings.GlobalInstructionsLoaded;
            var noticePill = new Border
            {
                Background = Ui.ToolSurface,
                BorderBrush = Ui.Line,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(10, 4, 10, 4),
                HorizontalAlignment = HorizontalAlignment.Left,
                Child = new TextBlock
                {
                    Text = notice,
                    FontSize = 12,
                    Foreground = Ui.Muted,
                    TextWrapping = TextWrapping.NoWrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                },
            };
            System.Windows.Automation.AutomationProperties.SetName(noticePill, notice);
            contentColumn.Children.Add(noticePill);
            Content = contentColumn;
            return;
        }

        bool isToolOrCard = classification.Kind is ChatItemRenderKind.ToolGroup or ChatItemRenderKind.SkillContextCard;
        UIElement visual = classification.Kind switch
        {
            ChatItemRenderKind.SkillContextCard => BuildSkillContextCard(blocks, row),
            ChatItemRenderKind.ToolGroup => BuildToolGroup(row),
            ChatItemRenderKind.UserBubble => BuildBubble(blocks, row, isUser: true, isError: false),
            ChatItemRenderKind.ErrorBubble => BuildBubble(blocks, row, isUser: false, isError: true),
            _ => BuildBubble(blocks, row, isUser: false, isError: false),
        };

        highlightBorder = new Border
        {
            CornerRadius = new CornerRadius(isToolOrCard ? 15 : 20),
            Padding = new Thickness(0),
            Child = visual,
        };
        if (row.Metrics is not null)
        {
            UpdateFindHighlight(row.Metrics.HighlightedItemId);
        }

        contentColumn.Children.Add(highlightBorder);
        Content = contentColumn;

        if (classification.Kind == ChatItemRenderKind.AssistantBubble)
        {
            TryResumeStreamingIfVisible(row);
        }
    }

    private static UIElement BuildInteriorGapDivider(ChatRow row)
    {
        var grid = new Grid { Margin = new Thickness(0, 8, 0, 8) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var leftLine = new Border
        {
            Height = 1,
            Background = Ui.Line,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 12, 0),
        };
        Grid.SetColumn(leftLine, 0);
        grid.Children.Add(leftLine);

        var retryButton = new Button
        {
            Content = Strings.HistoryInteriorGapRetry,
            Background = Ui.ToolSurface,
            Foreground = Ui.Link,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(1),
            FontSize = 12,
            Padding = new Thickness(12, 4, 12, 4),
            Margin = new Thickness(0),
            Cursor = System.Windows.Input.Cursors.Hand,
        };
        System.Windows.Automation.AutomationProperties.SetName(retryButton, Strings.HistoryInteriorGapRetry);
        bool retrying = false;
        retryButton.Click += async (_, _) =>
        {
            if (retrying || row.OnRetryInteriorGap is null) return;
            retrying = true;
            retryButton.IsEnabled = false;
            try { await row.OnRetryInteriorGap(); }
            finally { retrying = false; retryButton.IsEnabled = true; }
        };
        Grid.SetColumn(retryButton, 1);
        grid.Children.Add(retryButton);

        var rightLine = new Border
        {
            Height = 1,
            Background = Ui.Line,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(12, 0, 0, 0),
        };
        Grid.SetColumn(rightLine, 2);
        grid.Children.Add(rightLine);
        return grid;
    }

    private void EnsureStreamingLoopRunning()
    {
        if (renderingSubscribed) return;
        renderingSubscribed = true;
        lastStopwatchTicks = Stopwatch.GetTimestamp();
        CompositionTarget.Rendering += OnStreamingRendering;
    }

    private void StopStreamingLoop()
    {
        if (!renderingSubscribed) return;
        renderingSubscribed = false;
        CompositionTarget.Rendering -= OnStreamingRendering;
    }

    private void OnStreamingRendering(object? sender, EventArgs e)
    {
        if (subscribedRow is not { } row || !row.IsActivelyStreaming)
        {
            StopStreamingLoop();
            watchdogTimer.Stop();
            return;
        }

        // §5.7 Per-message committed-draw guard retained on ChatRow across WPF container recycling.
        if (e is RenderingEventArgs args)
        {
            if (args.RenderingTime == row.LastCommittedRenderingTime) return;
            row.LastCommittedRenderingTime = args.RenderingTime;
        }

        long nowTicks = Stopwatch.GetTimestamp();
        double elapsedMs = lastStopwatchTicks > 0
            ? (nowTicks - lastStopwatchTicks) * 1000.0 / Stopwatch.Frequency
            : estimatedFramePeriodMs;
        lastStopwatchTicks = nowTicks;

        if (elapsedMs >= 4.0 && elapsedMs <= 22.0)
        {
            estimatedFramePeriodMs = estimatedFramePeriodMs * 0.8 + elapsedMs * 0.2;
        }

        bool isVisible = IsLoaded && (row.IsRowVisible?.Invoke(row) ?? true);
        var step = row.Pacer.AdvanceFrame(elapsedMs, estimatedFramePeriodMs, Ui.PreferReducedMotion, isVisible);
        if (step.Changed)
        {
            row.LastCommitStopwatchTicks = nowTicks;
            ApplyIncrementalStreamingText(row);
            row.OnRevealedLayoutChanged?.Invoke(row);
        }
        if (row.OnDisplayedTextUpdatedForAcceptance is { } observer)
        {
            observer(ReadDisplayedFlowDocumentText());
        }
        if (!step.KeepScheduling)
        {
            StopStreamingLoop();
            if (!row.Pacer.HasPendingWork)
            {
                watchdogTimer.Stop();
            }
        }
    }

    private string ReadDisplayedFlowDocumentText()
    {
        if (streamingTextHosts.Count == 0) return "";
        var sb = new System.Text.StringBuilder();
        foreach (var host in streamingTextHosts)
        {
            var doc = host.Editor.Document;
            string raw = new TextRange(doc.ContentStart, doc.ContentEnd).Text;
            sb.Append(raw.TrimEnd('\r', '\n'));
        }
        return sb.ToString();
    }

    private void ApplyIncrementalStreamingText(ChatRow row)
    {
        if (streamingTextHosts.Count == 0) return;
        var fullBlocks = row.ExtractTopLevelTextBlocks();
        if (fullBlocks.Count != streamingTextHosts.Count) return;

        // §5.7: ALL active-streaming paths (incl. selection & Reduced Motion) MUST flow through
        // Pacer.GetVisibleBlocks() so incomplete trailing clusters are never exposed; only finalized
        // rows (!IsActivelyStreaming) bind fullBlocks directly.
        IReadOnlyList<string> visibleSlices = row.IsActivelyStreaming
            ? row.Pacer.GetVisibleBlocks()
            : fullBlocks;

        for (int i = 0; i < streamingTextHosts.Count; i++)
        {
            string vis = i < visibleSlices.Count ? visibleSlices[i] : "";
            UpdateIncrementalMarkdownHost(
                streamingTextHosts[i],
                vis,
                isStreaming: row.IsActivelyStreaming,
                fullAuthoritativeSource: fullBlocks[i]);
        }
    }

    private static string ComputeNonTextBlocksSignature(JsonElement item, ChatItemRenderKind kind)
    {
        var parts = new List<string> { kind.ToString() };
        foreach (var block in item.Array("blocks"))
        {
            if (block.Field("Text").ValueKind == JsonValueKind.Object)
            {
                parts.Add("T");
            }
            else
            {
                // Include full raw JSON of every non-Text block so any tool/attachment/embed update triggers RenderFull.
                parts.Add("NT:" + block.Raw());
            }
        }
        return string.Join("|", parts);
    }

    private UIElement BuildSkillContextCard(JsonElement[] blocks, ChatRow row)
    {
        var entries = blocks
            .Select(b => b.Field("SkillContext"))
            .Where(s => s.ValueKind == JsonValueKind.Object)
            .ToArray();
        string names = string.Join(" · ", entries.Select(e => e.Text("name")).Where(n => n.Length > 0));
        string headerLabel = names.Length > 0 ? $"{Strings.SkillContextTitle} · {names}" : Strings.SkillContextTitle;

        var detailPanel = new StackPanel { Margin = new Thickness(0, 6, 0, 0) };
        foreach (var entry in entries)
        {
            string path = entry.Text("path");
            if (path.Length > 0) detailPanel.Children.Add(Ui.Label(path, 11, Ui.Muted));
            string content = entry.Text("content");
            if (content.Length > 0) detailPanel.Children.Add(CreateMarkdownEditor(content, content, Ui.Text, "skill", isStreaming: false, row).Editor);
        }

        var expander = new Expander
        {
            Header = new TextBlock
            {
                Text = headerLabel,
                FontSize = 12,
                Foreground = Ui.Muted,
                TextWrapping = TextWrapping.NoWrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
            },
            Foreground = Ui.Muted,
            IsExpanded = false,
            Content = detailPanel,
        };

        return new Border
        {
            Background = Ui.ToolSurface,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(12, 6, 12, 6),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Child = expander,
        };
    }

    private UIElement BuildBubble(JsonElement[] blocks, ChatRow row, bool isUser, bool isError)
    {
        var body = new StackPanel();
        if (isError)
        {
            body.Children.Add(new TextBlock
            {
                Text = Strings.RoleError,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = Ui.Error,
                Margin = new Thickness(0, 0, 0, 4),
            });
        }

        bool trackStreamingBlocks = !isUser && !isError;
        IReadOnlyList<string>? initialVisibleSlices = null;
        if (trackStreamingBlocks)
        {
            var fullBlocks = row.ExtractTopLevelTextBlocks();
            initialVisibleSlices = row.IsActivelyStreaming
                ? row.Pacer.GetVisibleBlocks()
                : fullBlocks;
        }

        int textBlockIndex = 0;
        RenderBlocks(body, blocks, row, depth: 0, isUserBubble: isUser, trackStreamingBlocks, initialVisibleSlices, ref textBlockIndex);

        // §5.7 Zero bubble overflow: true 19 DIP rounded rectangle geometry clip + ClipToBounds.
        var bubble = new Border
        {
            Background = isUser ? Ui.UserBubble : isError ? Ui.ToolSurface : Ui.AssistantBubble,
            BorderBrush = isError ? Ui.Error : Brushes.Transparent,
            BorderThickness = new Thickness(isError ? 1 : 0),
            CornerRadius = new CornerRadius(19),
            Padding = isUser ? new Thickness(12, 10, 12, 10) : new Thickness(15, 11, 15, 11),
            HorizontalAlignment = isUser ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            ClipToBounds = true,
            Child = body,
        };
        bubble.SizeChanged += (_, _) =>
        {
            if (bubble.ActualWidth > 0 && bubble.ActualHeight > 0)
            {
                bubble.Clip = new RectangleGeometry(new Rect(0, 0, bubble.ActualWidth, bubble.ActualHeight), 19, 19);
            }
        };

        if (row.Metrics is { } metrics)
        {
            string prop = isUser
                ? nameof(ChatTimelineMetrics.UserBubbleMaxWidth)
                : nameof(ChatTimelineMetrics.AssistantBubbleMaxWidth);
            bubble.SetBinding(MaxWidthProperty, new Binding(prop) { Source = metrics });
        }
        else
        {
            bubble.MaxWidth = isUser
                ? TurnRailGeometry.MaxUserBubbleWidth
                : TurnRailGeometry.MaxAssistantBubbleWidth;
        }

        activeBubbleBorder = bubble;
        return bubble;
    }

    private UIElement BuildToolGroup(ChatRow row)
    {
        var group = ToolActivityPresenter.BuildGroup(row.GroupItems, row.TurnIntent);
        bool anyRunning = group.Phase == ToolGroupPhase.Running;
        bool anyFailed = group.Phase == ToolGroupPhase.Failed;

        var card = new Border
        {
            Background = anyRunning ? Ui.RunningSurface : Ui.ToolSurface,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(12, 8, 12, 8),
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };

        var stack = new StackPanel();
        if (group.VisibleCalls.Count > 0)
        {
            string iconGlyph = group.Phase switch
            {
                ToolGroupPhase.Running => "◌",
                ToolGroupPhase.Failed => "!",
                ToolGroupPhase.Interrupted => "—",
                _ => "✓",
            };
            Brush statusBrush = group.Phase switch
            {
                ToolGroupPhase.Running => Ui.Running,
                ToolGroupPhase.Failed => Ui.Error,
                ToolGroupPhase.Interrupted => Ui.Muted,
                _ => Ui.Success,
            };

            var headerGrid = new DockPanel();
            var statusIcon = new TextBlock
            {
                Text = iconGlyph,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = statusBrush,
                Margin = new Thickness(0, 0, 8, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            DockPanel.SetDock(statusIcon, Dock.Left);
            headerGrid.Children.Add(statusIcon);

            var countText = new TextBlock
            {
                Text = Strings.ToolGroupCountLabel(group.CallCount),
                FontSize = 11,
                Foreground = Ui.Muted,
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            Typography.SetNumeralAlignment(countText, FontNumeralAlignment.Tabular);
            DockPanel.SetDock(countText, Dock.Right);
            headerGrid.Children.Add(countText);

            if (group.StatusText.Length > 0)
            {
                var statusLabel = new TextBlock
                {
                    Text = group.StatusText,
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = statusBrush,
                    Margin = new Thickness(8, 0, 0, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                DockPanel.SetDock(statusLabel, Dock.Right);
                headerGrid.Children.Add(statusLabel);
            }

            var headlineBlock = new TextBlock
            {
                FontSize = 13,
                TextWrapping = TextWrapping.NoWrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            };
            headlineBlock.Inlines.Add(new Run(group.Headline) { Foreground = Ui.Text });
            if (group.MutedSuffix is { Length: > 0 } mutedSuffix)
            {
                headlineBlock.Inlines.Add(new Run(" · " + mutedSuffix) { Foreground = Ui.Muted });
            }
            headerGrid.Children.Add(headlineBlock);

            // §5.2: Outer tool group may expand while running/failed to list calls ONLY; per-call details stay lazy/collapsed.
            var groupExpander = new Expander
            {
                Header = headerGrid,
                Foreground = Ui.Text,
                IsExpanded = ToolCallDetailLoader.ShouldToolGroupExpandByDefault(anyRunning, anyFailed),
            };
            var callsPanel = new StackPanel { Margin = new Thickness(8, 4, 0, 0) };
            foreach (var call in group.VisibleCalls)
            {
                callsPanel.Children.Add(BuildToolExpander(call, row));
            }
            groupExpander.Content = callsPanel;
            stack.Children.Add(groupExpander);
        }

        // W-C3 / M6: Render non-Tool blocks (screenshots, attachments, text, embeds) attached to Role::Tool items!
        if (group.NonToolBlocks.Count > 0)
        {
            var nonToolPanel = new StackPanel
            {
                Margin = new Thickness(0, group.VisibleCalls.Count > 0 ? 6 : 0, 0, 0),
            };
            int unusedTextIndex = 0;
            RenderBlocks(
                nonToolPanel,
                group.NonToolBlocks,
                row,
                depth: 0,
                isUserBubble: false,
                trackStreamingBlocks: false,
                visibleSlices: null,
                ref unusedTextIndex);
            stack.Children.Add(nonToolPanel);
        }

        card.Child = stack;
        return card;
    }

    private static Expander BuildToolExpander(ToolCallPresentation call, ChatRow row)
    {
        var tool = call.RawTool;
        string statusText = call.EffectivePhase switch
        {
            "Running" => Strings.ToolStatusRunning,
            "Failed" => Strings.ToolStatusFailed,
            "Interrupted" => Strings.ToolStatusInterrupted,
            _ => "✓",
        };
        Brush statusBrush = call.EffectivePhase switch
        {
            "Running" => Ui.Running,
            "Failed" => Ui.Error,
            "Interrupted" => Ui.Muted,
            _ => Ui.Success,
        };

        var header = new DockPanel();
        var trailingStatus = new TextBlock
        {
            Text = statusText,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = statusBrush,
            Margin = new Thickness(8, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
        };
        DockPanel.SetDock(trailingStatus, Dock.Right);
        header.Children.Add(trailingStatus);

        var linesStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        linesStack.Children.Add(new TextBlock
        {
            Text = call.Title,
            Foreground = Ui.Text,
            FontSize = 13,
            TextWrapping = TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        if (call.Subtitle is { Length: > 0 } subtitle)
        {
            linesStack.Children.Add(new TextBlock
            {
                Text = subtitle,
                Foreground = Ui.Muted,
                FontSize = 12,
                TextWrapping = TextWrapping.NoWrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 1, 0, 0),
            });
        }
        header.Children.Add(linesStack);

        var expander = new Expander
        {
            Header = header,
            Foreground = Ui.Muted,
            Margin = new Thickness(0, 2, 0, 2),
            IsExpanded = ToolCallDetailLoader.ShouldToolCallExpandByDefault,
        };

        var loader = new ToolCallDetailLoader();
        expander.Expanded += async (_, _) =>
        {
            if (loader.IsLoaded || loader.IsLoading) return;
            string inputId = tool.Text("arguments_file_id");
            string outputId = tool.Text("output_file_id");
            if (inputId.Length > 0 || outputId.Length > 0)
            {
                expander.Content = Ui.Label(Strings.ToolDetailsLoading, 12, Ui.Muted);
            }
            var result = await loader.ExpandAndLoadAsync(tool, row.LoadToolText);
            if (result.Succeeded)
            {
                expander.Content = new TextBox
                {
                    Text = tool.Text("name") is { Length: > 0 } name ? name + "\n" + result.Text : result.Text,
                    IsReadOnly = true,
                    TextWrapping = TextWrapping.Wrap,
                    MaxHeight = 320,
                    VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                    Background = Ui.Background,
                    Foreground = Ui.Text,
                    BorderBrush = Ui.Line,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 12,
                    Margin = new Thickness(0, 6, 0, 2),
                };
            }
            else
            {
                expander.Content = Ui.Label(result.Text, 12, Ui.Error);
            }
        };
        return expander;
    }

    private void RenderBlocks(
        Panel panel,
        IEnumerable<JsonElement> blocks,
        ChatRow row,
        int depth,
        bool isUserBubble,
        bool trackStreamingBlocks,
        IReadOnlyList<string>? visibleSlices,
        ref int textBlockIndex)
    {
        Brush primaryText = isUserBubble ? Ui.OnUserBubble : Ui.Text;
        Brush secondaryText = isUserBubble ? Ui.OnUserBubble : Ui.Muted;

        if (depth > 4)
        {
            panel.Children.Add(Ui.Label(Strings.NestedContentTooDeep, 12, secondaryText));
            return;
        }

        foreach (var block in blocks)
        {
            bool handled = false;
            var text = block.Field("Text");
            if (text.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                string raw = text.Text("text");
                bool isTracked = trackStreamingBlocks && depth == 0 && visibleSlices is not null && textBlockIndex < visibleSlices.Count;
                string shown = isTracked ? visibleSlices![textBlockIndex] : raw;
                if (trackStreamingBlocks && depth == 0) textBlockIndex++;

                var host = CreateMarkdownEditor(
                    shown,
                    raw,
                    primaryText,
                    isUserBubble ? "user" : "assistant",
                    isStreaming: isTracked && row.IsActivelyStreaming,
                    row);
                if (isTracked)
                {
                    streamingTextHosts.Add(host);
                }
                panel.Children.Add(host.Editor);
            }

            var skills = block.Field("SkillSelection");
            if (skills.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                string skillNames = string.Join(" · ", skills.Array("names").Select(name => name.Text()));
                if (!string.IsNullOrWhiteSpace(skillNames))
                {
                    panel.Children.Add(new TextBlock
                    {
                        Text = skillNames,
                        FontSize = 12,
                        Foreground = isUserBubble ? Ui.OnUserBubble : Ui.Link,
                        Margin = new Thickness(0, 2, 0, 4),
                        TextWrapping = TextWrapping.Wrap,
                    });
                }
            }

            // W-C6 / M6: Render SkillContext blocks inside mixed UserBubble (and any other) items!
            var skillContext = block.Field("SkillContext");
            if (skillContext.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                string name = skillContext.Text("name").Trim();
                string headerLabel = name.Length > 0 ? $"{Strings.SkillContextTitle} · {name}" : Strings.SkillContextTitle;
                var detailPanel = new StackPanel { Margin = new Thickness(0, 6, 0, 0) };
                string path = skillContext.Text("path");
                if (path.Length > 0) detailPanel.Children.Add(Ui.Label(path, 11, Ui.Muted));
                string content = skillContext.Text("content");
                if (content.Length > 0) detailPanel.Children.Add(CreateMarkdownEditor(content, content, Ui.Text, "skill", isStreaming: false, row).Editor);
                var inlineSkillCard = new Border
                {
                    Background = Ui.ToolSurface,
                    BorderBrush = Ui.Line,
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(10, 5, 10, 5),
                    Margin = new Thickness(0, 4, 0, 4),
                    Child = new Expander
                    {
                        Header = new TextBlock
                        {
                            Text = headerLabel,
                            FontSize = 12,
                            Foreground = Ui.Muted,
                            TextWrapping = TextWrapping.NoWrap,
                            TextTrimming = TextTrimming.CharacterEllipsis,
                        },
                        Foreground = Ui.Muted,
                        IsExpanded = false,
                        Content = detailPanel,
                    },
                };
                panel.Children.Add(inlineSkillCard);
            }

            var tool = block.Field("Tool").Field("tool");
            if (tool.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                var act = ToolActivityInfoModel.FromJson(tool);
                if (!act.Hidden)
                {
                    bool running = act.Phase == "Running";
                    var callPres = new ToolCallPresentation(
                        ItemId: row.Id,
                        RawTool: tool,
                        Activity: act,
                        EffectivePhase: act.Phase,
                        Title: ToolActivityPresenter.FormatCallTitle(act),
                        Subtitle: ToolActivityPresenter.FormatCallSubtitle(act),
                        LiveTitle: ToolActivityPresenter.FormatLiveTitle(act));
                    var inlineCard = new Border
                    {
                        Background = running ? Ui.RunningSurface : Ui.ToolSurface,
                        BorderBrush = Ui.Line,
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(14),
                        Padding = new Thickness(10, 6, 10, 6),
                        Margin = new Thickness(0, 4, 0, 4),
                        Child = BuildToolExpander(callPres, row),
                    };
                    panel.Children.Add(inlineCard);
                }
            }

            var file = block.Field("Attachment").Field("file");
            if (file.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                var attachment = new ChatAttachmentFile(file.Text("id"), file.Text("name"), file.Text("mime"));
                if (row.OpenAttachment is { } open)
                {
                    var btn = Ui.Button((attachment.Kind == AttachmentPreviewKind.Other ? "↓ " : "") + attachment.Name, () => open(attachment));
                    btn.Margin = new Thickness(0, 4, 0, 2);
                    panel.Children.Add(btn);
                }
                else
                {
                    panel.Children.Add(Ui.Label(attachment.Name, 12, secondaryText));
                }
            }

            var reply = block.Field("QuestionReply").Field("reply");
            if (reply.ValueKind == JsonValueKind.Object)
            {
                handled = true;
                string replyText = reply.Text("question") + "\n\n" + reply.Text("answer");
                panel.Children.Add(CreateMarkdownEditor(replyText, replyText, primaryText, "reply", isStreaming: false, row).Editor);
            }

            var reference = block.Field("Embed").Field("reference");
            if (reference.Field("Snapshot").ValueKind == JsonValueKind.Object)
            {
                handled = true;
                int unused = 0;
                RenderBlocks(panel, reference.Field("Snapshot").Array("blocks"), row, depth + 1, isUserBubble, false, null, ref unused);
            }
            if (reference.Field("Live").ValueKind == JsonValueKind.Object)
            {
                handled = true;
                panel.Children.Add(Ui.Label(Strings.LiveReferencePrefix + reference.Field("Live").Text("conversation"), 12, secondaryText));
            }

            // M6: Never silently drop unknown block types.
            if (!handled && block.ValueKind == JsonValueKind.Object)
            {
                panel.Children.Add(Ui.Label(Strings.UnknownBlockPlaceholder, 12, secondaryText));
            }
        }
    }

    private IncrementalRichTextHost CreateMarkdownEditor(
        string text,
        string fullAuthoritativeText,
        Brush foreground,
        string configKey,
        bool isStreaming,
        ChatRow row)
    {
        var doc = new FlowDocument
        {
            PagePadding = new Thickness(0),
            FontSize = 14,
            Foreground = foreground,
            TextAlignment = TextAlignment.Left,
        };
        var rtb = new RichTextBox
        {
            Document = doc,
            IsReadOnly = true,
            IsDocumentEnabled = true,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            ClipToBounds = true,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        };
        rtb.SelectionChanged += (_, _) =>
        {
            if (suppressSelectionChanged || !ReferenceEquals(subscribedRow, row)) return;
            bool hasSelection = !rtb.Selection.IsEmpty;
            if (hasSelection)
            {
                StopStreamingLoop();
                watchdogTimer.Stop();
                if (row.Pacer.OnSelectionStarted())
                {
                    suppressSelectionChanged = true;
                    try
                    {
                        ApplyIncrementalStreamingText(row);
                    }
                    finally { suppressSelectionChanged = false; }
                    row.OnRevealedLayoutChanged?.Invoke(row);
                }
            }
            else if (row.Pacer.SelectionActive)
            {
                // §5.7: Ending selection resumes pacing for subsequent appends while preserving already-flushed text.
                row.Pacer.OnSelectionEnded();
                TryResumeStreamingIfVisible(row);
            }
            row.OnSelectionChanged?.Invoke(hasSelection);
        };

        var host = new IncrementalRichTextHost(rtb, foreground, configKey);
        UpdateIncrementalMarkdownHost(host, text, isStreaming, fullAuthoritativeText);
        return host;
    }

    private static void UpdateIncrementalMarkdownHost(
        IncrementalRichTextHost host,
        string text,
        bool isStreaming,
        string? fullAuthoritativeSource = null)
    {
        if (host.LastRenderedStreaming == isStreaming
            && string.Equals(host.LastRenderedSource, text, StringComparison.Ordinal)
            && host.Editor.Document.Blocks.Count > 0)
        {
            return;
        }

        bool wasStreaming = host.LastRenderedStreaming;
        host.LastRenderedSource = text;
        host.LastRenderedStreaming = isStreaming;

        var parsed = MarkdownEngine.Parse(text, isStreaming, host.ConfigKey, fullAuthoritativeSource, host.LastParsedResult);
        host.LastParsedResult = parsed;
        var doc = host.Editor.Document;

        if (parsed.UsedReferenceFallback || (wasStreaming && !isStreaming && parsed.HasNonHttpLink))
        {
            doc.Blocks.Clear();
            host.MountedStableKeys.Clear();
            host.MountedTailBlockCount = 0;
            int total = parsed.StableBlocks.Count + parsed.TailBlocks.Count;
            int idx = 0;
            foreach (var b in parsed.StableBlocks)
            {
                doc.Blocks.Add(BuildWpfParagraph(b, host.Foreground, isLast: idx == total - 1, isStreaming));
                idx++;
            }
            foreach (var b in parsed.TailBlocks)
            {
                doc.Blocks.Add(BuildWpfParagraph(b, host.Foreground, isLast: idx == total - 1, isStreaming));
                idx++;
            }
            if (doc.Blocks.Count == 0)
            {
                doc.Blocks.Add(BuildEmptyPlaceholderParagraph(host.Foreground));
            }
            return;
        }

        // Reuse frozen prefix WPF Paragraph blocks verbatim; only update newly frozen or trailing open-tail blocks!
        int commonStable = 0;
        while (commonStable < host.MountedStableKeys.Count
               && commonStable < parsed.StableBlocks.Count
               && string.Equals(host.MountedStableKeys[commonStable], parsed.StableBlocks[commonStable].RawText, StringComparison.Ordinal))
        {
            commonStable++;
        }

        int removeFromCount = doc.Blocks.Count - commonStable;
        for (int r = 0; r < removeFromCount; r++)
        {
            if (doc.Blocks.LastBlock is { } last) doc.Blocks.Remove(last);
        }
        if (commonStable < host.MountedStableKeys.Count)
        {
            host.MountedStableKeys.RemoveRange(commonStable, host.MountedStableKeys.Count - commonStable);
        }

        int totalBlocks = parsed.StableBlocks.Count + parsed.TailBlocks.Count;
        if (commonStable > 0 && commonStable < totalBlocks && doc.Blocks.ElementAtOrDefault(commonStable - 1) is Paragraph prevLastStable && prevLastStable.Margin.Bottom == 0)
        {
            prevLastStable.Margin = new Thickness(prevLastStable.Margin.Left, prevLastStable.Margin.Top, prevLastStable.Margin.Right, 6);
        }

        for (int i = commonStable; i < parsed.StableBlocks.Count; i++)
        {
            var b = parsed.StableBlocks[i];
            bool isLast = i == totalBlocks - 1;
            doc.Blocks.Add(BuildWpfParagraph(b, host.Foreground, isLast, isStreaming));
            host.MountedStableKeys.Add(b.RawText);
        }

        for (int i = 0; i < parsed.TailBlocks.Count; i++)
        {
            var b = parsed.TailBlocks[i];
            bool isLast = (parsed.StableBlocks.Count + i) == totalBlocks - 1;
            doc.Blocks.Add(BuildWpfParagraph(b, host.Foreground, isLast, isStreaming));
        }
        if (doc.Blocks.Count == 0)
        {
            doc.Blocks.Add(BuildEmptyPlaceholderParagraph(host.Foreground));
        }
        host.MountedTailBlockCount = parsed.TailBlocks.Count;
    }

    private static Paragraph BuildEmptyPlaceholderParagraph(Brush foreground)
    {
        // Keep a zero-margin 1-line placeholder so WPF RichTextBox never auto-inserts a default
        // Margin=Auto paragraph that collapses by ~12 DIP when the first streaming character reveals.
        var paragraph = new Paragraph
        {
            Margin = new Thickness(0),
            Foreground = foreground,
        };
        paragraph.Inlines.Add(new Run(""));
        return paragraph;
    }

    private static Paragraph BuildWpfParagraph(ParsedMarkdownBlock block, Brush foreground, bool isLast, bool isStreaming)
    {
        var paragraph = new Paragraph
        {
            Margin = new Thickness(0, 0, 0, isLast ? 0 : 6),
            Foreground = foreground,
        };

        if (block.Kind == MarkdownBlockKind.CodeFence)
        {
            paragraph.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            paragraph.FontSize = 13;
            paragraph.Foreground = Ui.Text;
            paragraph.Background = Ui.ToolSurface;
            paragraph.Padding = new Thickness(8, 6, 8, 6);
            paragraph.Inlines.Add(new Run(block.CodeBody));
            return paragraph;
        }

        if (block.Kind == MarkdownBlockKind.ThematicBreak)
        {
            paragraph.BorderBrush = Ui.Line;
            paragraph.BorderThickness = new Thickness(0, 0, 0, 1);
            paragraph.Margin = new Thickness(0, 6, 0, isLast ? 0 : 8);
            return paragraph;
        }

        if (block.Kind == MarkdownBlockKind.Heading)
        {
            paragraph.FontSize = Math.Max(15, 22 - block.HeadingLevel * 2);
            paragraph.FontWeight = FontWeights.SemiBold;
        }
        else if (block.Kind == MarkdownBlockKind.BlockQuote)
        {
            paragraph.BorderBrush = Ui.Outline;
            paragraph.BorderThickness = new Thickness(2, 0, 0, 0);
            paragraph.Padding = new Thickness(8, 0, 0, 0);
            paragraph.Foreground = Ui.Muted;
        }
        else if (block.Kind == MarkdownBlockKind.TableRow)
        {
            paragraph.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            paragraph.FontSize = 12.5;
        }

        foreach (var span in block.Inlines)
        {
            switch (span.Kind)
            {
                case MarkdownInlineKind.Bold:
                    paragraph.Inlines.Add(new Bold(new Run(span.Text)));
                    break;
                case MarkdownInlineKind.Italic:
                    paragraph.Inlines.Add(new Italic(new Run(span.Text)));
                    break;
                case MarkdownInlineKind.Code:
                    paragraph.Inlines.Add(new Run(span.Text)
                    {
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = 13,
                        Foreground = Ui.Code,
                        Background = Ui.CodeSurface,
                    });
                    break;
                case MarkdownInlineKind.Link:
                {
                    var link = MarkdownLinkPolicy.Classify(span.Text, span.Target, isStreaming);
                    if (link.SafeHttpUri is { } safeUrl)
                    {
                        var hyperlink = new Hyperlink(new Run(link.DisplayText))
                        {
                            NavigateUri = new Uri(safeUrl),
                            Foreground = Ui.Link,
                            TextDecorations = TextDecorations.Underline,
                            ToolTip = safeUrl,
                            Cursor = System.Windows.Input.Cursors.Hand,
                        };
                        hyperlink.RequestNavigate += (_, e) =>
                        {
                            OpenExternalHttpUrl(safeUrl);
                            e.Handled = true;
                        };
                        var linkMenu = new ContextMenu();
                        var openItem = new MenuItem { Header = Strings.OpenLinkAction };
                        openItem.Click += (_, _) => OpenExternalHttpUrl(safeUrl);
                        var copyItem = new MenuItem { Header = Strings.CopyLinkUrlAction };
                        copyItem.Click += (_, _) =>
                        {
                            try { Clipboard.SetText(safeUrl); }
                            catch { }
                        };
                        linkMenu.Items.Add(openItem);
                        linkMenu.Items.Add(copyItem);
                        hyperlink.ContextMenu = linkMenu;
                        paragraph.Inlines.Add(hyperlink);
                    }
                    else
                    {
                        paragraph.Inlines.Add(new Run(link.DisplayText)
                        {
                            Foreground = Ui.Muted,
                        });
                    }
                    break;
                }
                default:
                    paragraph.Inlines.Add(new Run(span.Text));
                    break;
            }
        }
        return paragraph;
    }

    private static void OpenExternalHttpUrl(string url)
    {
        var classified = MarkdownLinkPolicy.Classify(url, url);
        if (classified.SafeHttpUri is not { } safeUrl) return;
        try
        {
            Process.Start(new ProcessStartInfo(safeUrl) { UseShellExecute = true });
        }
        catch { }
    }

    internal Border? ActiveBubbleForAcceptance => activeBubbleBorder;
    internal IReadOnlyList<RichTextBox> StreamingEditorsForAcceptance => streamingTextHosts.Select(h => h.Editor).ToArray();
}
