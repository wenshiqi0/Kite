using System.ComponentModel;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Media;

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

internal sealed record ChatRow(
    JsonElement Item,
    Func<ChatAttachmentFile, Task>? OpenAttachment,
    string Context,
    Func<string, Task<string>>? LoadToolText = null,
    ChatTimelineMetrics? Metrics = null);

public sealed class ChatItemControl : ContentControl
{
    private ChatTimelineMetrics? subscribedMetrics;
    private Border? highlightBorder;
    private string currentItemId = "";

    public ChatItemControl()
    {
        DataContextChanged += (_, _) => Render();
        Unloaded += (_, _) => DetachMetrics();
    }

    private void DetachMetrics()
    {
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

    private void UpdateFindHighlight(string activeHighlightId)
    {
        if (highlightBorder is null) return;
        bool isMatch = !string.IsNullOrEmpty(currentItemId) && currentItemId == activeHighlightId;
        highlightBorder.BorderBrush = isMatch ? Ui.Focus : Brushes.Transparent;
        highlightBorder.BorderThickness = new Thickness(isMatch ? 2 : 0);
    }

    private void Render()
    {
        DetachMetrics();
        highlightBorder = null;
        currentItemId = "";

        if (DataContext is not ChatRow row)
        {
            Content = null;
            return;
        }

        var classification = ChatItemPresentation.Classify(row.Item);
        currentItemId = row.Item.Text("id");
        var blocks = row.Item.Array("blocks").ToArray();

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
            ChatItemRenderKind.SkillContextCard => BuildSkillContextCard(blocks),
            ChatItemRenderKind.ToolGroup => BuildToolGroup(blocks, row),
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
    }

    private static UIElement BuildSkillContextCard(JsonElement[] blocks)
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
            if (content.Length > 0) detailPanel.Children.Add(Markdown(content, Ui.Text));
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

    private static UIElement BuildBubble(JsonElement[] blocks, ChatRow row, bool isUser, bool isError)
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

        RenderBlocks(body, blocks, row, depth: 0, isUserBubble: isUser);

        var bubble = new Border
        {
            Background = isUser ? Ui.UserBubble : isError ? Ui.ToolSurface : Ui.AssistantBubble,
            BorderBrush = isError ? Ui.Error : Brushes.Transparent,
            BorderThickness = new Thickness(isError ? 1 : 0),
            CornerRadius = new CornerRadius(19),
            Padding = isUser ? new Thickness(12, 10, 12, 10) : new Thickness(15, 11, 15, 11),
            HorizontalAlignment = isUser ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Child = body,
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

        return bubble;
    }

    private static UIElement BuildToolGroup(JsonElement[] blocks, ChatRow row)
    {
        var tools = blocks
            .Select(b => b.Field("Tool").Field("tool"))
            .Where(t => t.ValueKind == JsonValueKind.Object)
            .ToArray();
        bool anyRunning = tools.Any(t => !t.Flag("complete") && !t.Flag("failed"));
        bool anyFailed = tools.Any(t => t.Flag("failed"));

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
        if (tools.Length == 1)
        {
            // §6.1 / §5.2: Individual tool call starts collapsed; details/attachments load ONLY on explicit user expand.
            stack.Children.Add(BuildToolExpander(tools[0], row));
        }
        else
        {
            string statusPrefix = anyFailed
                ? Strings.ToolStatusFailed
                : anyRunning ? Strings.ToolStatusRunning : Strings.ToolStatusCompleted;
            Brush statusBrush = anyFailed ? Ui.Error : anyRunning ? Ui.Running : Ui.Success;
            string firstTitle = tools.Length > 0 ? tools[0].Text("label") : Strings.RoleTool;

            var headerGrid = new DockPanel();
            var statusText = new TextBlock
            {
                Text = statusPrefix,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = statusBrush,
                Margin = new Thickness(0, 0, 8, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            DockPanel.SetDock(statusText, Dock.Left);
            headerGrid.Children.Add(statusText);

            var countText = new TextBlock
            {
                Text = Strings.ToolGroupCountLabel(tools.Length),
                FontSize = 11,
                Foreground = Ui.Muted,
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            DockPanel.SetDock(countText, Dock.Right);
            headerGrid.Children.Add(countText);

            headerGrid.Children.Add(new TextBlock
            {
                Text = firstTitle,
                FontSize = 13,
                Foreground = Ui.Text,
                TextWrapping = TextWrapping.NoWrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            });

            // §5.2: Outer tool group may expand while running/failed to list calls ONLY; per-call details stay lazy/collapsed.
            var groupExpander = new Expander
            {
                Header = headerGrid,
                Foreground = Ui.Text,
                IsExpanded = ToolCallDetailLoader.ShouldToolGroupExpandByDefault(anyRunning, anyFailed),
            };
            var callsPanel = new StackPanel { Margin = new Thickness(8, 4, 0, 0) };
            foreach (var tool in tools)
            {
                callsPanel.Children.Add(BuildToolExpander(tool, row));
            }
            groupExpander.Content = callsPanel;
            stack.Children.Add(groupExpander);
        }

        card.Child = stack;
        return card;
    }

    private static Expander BuildToolExpander(JsonElement tool, ChatRow row)
    {
        bool failed = tool.Flag("failed");
        bool complete = tool.Flag("complete");
        string statusText = failed ? Strings.ToolStatusFailed : complete ? "✓" : Strings.ToolStatusRunning;
        Brush statusBrush = failed ? Ui.Error : complete ? Ui.Success : Ui.Running;

        var header = new DockPanel();
        var badge = new TextBlock
        {
            Text = statusText,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Foreground = statusBrush,
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center,
        };
        DockPanel.SetDock(badge, Dock.Left);
        header.Children.Add(badge);

        string label = tool.Text("label");
        string summary = tool.Text("summary");
        var titleBlock = new TextBlock
        {
            FontSize = 13,
            TextWrapping = TextWrapping.NoWrap,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        titleBlock.Inlines.Add(new Run(label) { Foreground = Ui.Text });
        if (!string.IsNullOrWhiteSpace(summary))
        {
            titleBlock.Inlines.Add(new Run("  " + summary) { Foreground = Ui.Muted, FontSize = 12 });
        }
        header.Children.Add(titleBlock);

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
                    Text = result.Text,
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

    private static void RenderBlocks(Panel panel, IEnumerable<JsonElement> blocks, ChatRow row, int depth, bool isUserBubble)
    {
        // §4 contrast rule: secondary text inside UserBubble MUST use OnUserBubble (never Muted).
        Brush primaryText = isUserBubble ? Ui.OnUserBubble : Ui.Text;
        Brush secondaryText = isUserBubble ? Ui.OnUserBubble : Ui.Muted;

        if (depth > 4)
        {
            panel.Children.Add(Ui.Label(Strings.NestedContentTooDeep, 12, secondaryText));
            return;
        }

        foreach (var block in blocks)
        {
            var text = block.Field("Text");
            if (text.ValueKind == JsonValueKind.Object)
            {
                panel.Children.Add(Markdown(text.Text("text"), primaryText));
            }

            var skills = block.Field("SkillSelection");
            if (skills.ValueKind == JsonValueKind.Object)
            {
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

            var tool = block.Field("Tool").Field("tool");
            if (tool.ValueKind == JsonValueKind.Object)
            {
                bool running = !tool.Flag("complete") && !tool.Flag("failed");
                var inlineCard = new Border
                {
                    Background = running ? Ui.RunningSurface : Ui.ToolSurface,
                    BorderBrush = Ui.Line,
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(14),
                    Padding = new Thickness(10, 6, 10, 6),
                    Margin = new Thickness(0, 4, 0, 4),
                    Child = BuildToolExpander(tool, row),
                };
                panel.Children.Add(inlineCard);
            }

            var file = block.Field("Attachment").Field("file");
            if (file.ValueKind == JsonValueKind.Object)
            {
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
                panel.Children.Add(Markdown(reply.Text("question") + "\n\n" + reply.Text("answer"), primaryText));
            }

            var reference = block.Field("Embed").Field("reference");
            if (reference.Field("Snapshot").ValueKind == JsonValueKind.Object)
            {
                RenderBlocks(panel, reference.Field("Snapshot").Array("blocks"), row, depth + 1, isUserBubble);
            }
            if (reference.Field("Live").ValueKind == JsonValueKind.Object)
            {
                panel.Children.Add(Ui.Label(Strings.LiveReferencePrefix + reference.Field("Live").Text("conversation"), 12, secondaryText));
            }
        }
    }

    private static RichTextBox Markdown(string text, Brush foreground)
    {
        var doc = new FlowDocument
        {
            PagePadding = new Thickness(0),
            FontSize = 14,
            Foreground = foreground,
        };
        bool code = false;
        var lines = text.Replace("\r\n", "\n").Split('\n');
        for (int i = 0; i < lines.Length; i++)
        {
            string line = lines[i];
            if (line.StartsWith("```", StringComparison.Ordinal))
            {
                code = !code;
                continue;
            }
            bool isLast = i == lines.Length - 1;
            var paragraph = new Paragraph { Margin = new Thickness(0, 0, 0, code || isLast ? 0 : 6) };
            if (code)
            {
                paragraph.FontFamily = new FontFamily("Cascadia Mono, Consolas");
                paragraph.FontSize = 13;
                paragraph.Foreground = Ui.Text;
                paragraph.Background = Ui.ToolSurface;
                paragraph.Inlines.Add(new Run(line));
            }
            else
            {
                var heading = Regex.Match(line, "^(#{1,6})\\s+(.*)$");
                string content = heading.Success ? heading.Groups[2].Value : line;
                if (heading.Success)
                {
                    paragraph.FontSize = Math.Max(15, 22 - heading.Groups[1].Length * 2);
                    paragraph.FontWeight = FontWeights.SemiBold;
                }
                var parts = Regex.Split(content, "(\\*\\*[^*]+\\*\\*|`[^`]+`)");
                foreach (var part in parts)
                {
                    if (part.StartsWith("**", StringComparison.Ordinal) && part.EndsWith("**", StringComparison.Ordinal) && part.Length > 4)
                    {
                        paragraph.Inlines.Add(new Bold(new Run(part[2..^2])));
                    }
                    else if (part.StartsWith('`') && part.EndsWith('`') && part.Length > 2)
                    {
                        paragraph.Inlines.Add(new Run(part[1..^1])
                        {
                            FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                            FontSize = 13,
                            Foreground = Ui.Code,
                            Background = Ui.CodeSurface,
                        });
                    }
                    else
                    {
                        paragraph.Inlines.Add(new Run(part));
                    }
                }
            }
            doc.Blocks.Add(paragraph);
        }
        return new RichTextBox
        {
            Document = doc,
            IsReadOnly = true,
            IsDocumentEnabled = true,
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        };
    }
}
