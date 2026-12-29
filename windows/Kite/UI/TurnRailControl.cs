using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Threading;

namespace Kite;

/// <summary>
/// §4 desktop right-side turn locator rail inside the reserved trailing gutter,
/// with zero hover plate and an independent overlay hover preview card.
/// </summary>
internal sealed class TurnRailControl : Grid
{
    private readonly Canvas railCanvas = new()
    {
        Width = TurnRailGeometry.RailWidth,
        Background = Brushes.Transparent,
        HorizontalAlignment = HorizontalAlignment.Right,
        VerticalAlignment = VerticalAlignment.Stretch,
        Margin = new Thickness(0, TurnRailGeometry.RailTopInset, TurnRailGeometry.ScrollbarSafeZone, TurnRailGeometry.RailBottomInset),
        ClipToBounds = false,
    };

    private readonly Canvas overlayCanvas = new()
    {
        Background = null,
        ClipToBounds = false,
    };

    private readonly Border previewCard;
    private readonly TranslateTransform previewSlide = new(0, 0);
    private readonly TextBlock previewOrdinal = new() { FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = Ui.Link, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock previewTotal = new() { FontSize = 11, Foreground = Ui.Muted, Margin = new Thickness(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly Button previewBookmarkButton;
    private readonly TextBlock previewQuestion = new() { FontSize = 13, FontWeight = FontWeights.Medium, Foreground = Ui.Text, TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis, MaxHeight = 38, Margin = new Thickness(0, 6, 0, 4) };
    private readonly TextBlock previewAnswer = new() { FontSize = 12, Foreground = Ui.Muted, TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis, MaxHeight = 52 };

    private readonly DispatcherTimer openTimer;
    private readonly DispatcherTimer closeTimer;

    private TurnRailGeometry geometry;
    private IReadOnlyList<ChatTurnStop> allStops = Array.Empty<ChatTurnStop>();
    private IReadOnlyList<ChatTurnStop> visibleStops = Array.Empty<ChatTurnStop>();
    private IReadOnlySet<string> bookmarkedIds = new HashSet<string>(StringComparer.Ordinal);
    private string? activeStopId;
    private readonly TurnPreviewStateMachine previewState = new();
    private int fadeGeneration;
    private readonly Dictionary<string, (Border Bar, double CenterY)> tickVisuals = new(StringComparer.Ordinal);

    public event Action<string>? SelectTurnRequested;
    public event Action<string>? ToggleBookmarkRequested;

    public bool IsPreviewOpen => previewState.IsOpen;
    internal TurnRailGeometry CurrentGeometry => geometry;

    public void DisposeTimers() => DismissPreviewImmediate();

    /// <summary>Deterministic acceptance helper: opens hover preview anchored to <paramref name="stopId"/> via the live state machine.</summary>
    internal void ShowAcceptanceHoverPreview(string stopId)
    {
        ApplyPreviewTransition(previewState.OnTickEnter(stopId, reducedMotion: true));
        ApplyPreviewTransition(previewState.OnOpenTimerElapsed(reducedMotion: true));
        RefreshTickVisuals(animate: false);
        previewCard.BeginAnimation(OpacityProperty, null);
        previewSlide.BeginAnimation(TranslateTransform.XProperty, null);
        previewCard.BeginAnimation(Canvas.TopProperty, null);
        previewCard.Opacity = 1.0;
        previewSlide.X = 0;
        previewCard.Visibility = Visibility.Visible;
        UpdateLayout();
    }

    public TurnRailControl()
    {
        Background = null;
        AutomationProperties.SetName(railCanvas, Strings.TurnRailAutomationName);
        Typography.SetNumeralAlignment(previewOrdinal, FontNumeralAlignment.Tabular);

        openTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(TurnRailGeometry.PreviewOpenDelayMs) };
        closeTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(TurnRailGeometry.PreviewCloseDelayMs) };

        previewBookmarkButton = new Button
        {
            Width = 22,
            Height = 22,
            MinWidth = 22,
            MinHeight = 22,
            Padding = new Thickness(0),
            Margin = new Thickness(0),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Cursor = Cursors.Hand,
            ToolTip = Strings.TurnToggleBookmarkTooltip,
            Focusable = false,
        };
        AutomationProperties.SetName(previewBookmarkButton, Strings.TurnToggleBookmarkTooltip);
        previewBookmarkButton.PreviewMouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true;
            if (previewState.PreviewStopId is { Length: > 0 } stopId)
            {
                ToggleBookmarkRequested?.Invoke(stopId);
            }
        };

        var cardHeader = new DockPanel();
        DockPanel.SetDock(previewBookmarkButton, Dock.Right);
        cardHeader.Children.Add(previewBookmarkButton);
        var ordinalGroup = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        ordinalGroup.Children.Add(previewOrdinal);
        ordinalGroup.Children.Add(previewTotal);
        cardHeader.Children.Add(ordinalGroup);

        var cardBody = new StackPanel();
        cardBody.Children.Add(cardHeader);
        cardBody.Children.Add(previewQuestion);
        cardBody.Children.Add(previewAnswer);

        previewCard = new Border
        {
            Background = Ui.Surface,
            BorderBrush = Ui.Line,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(TurnRailGeometry.PreviewCardCornerRadius),
            Padding = new Thickness(TurnRailGeometry.PreviewCardPadding),
            RenderTransform = previewSlide,
            Visibility = Visibility.Collapsed,
            Cursor = Cursors.Hand,
            Effect = new DropShadowEffect
            {
                Color = Colors.Black,
                Opacity = 0.30,
                BlurRadius = 16,
                ShadowDepth = 6,
                Direction = 270,
            },
            Child = cardBody,
        };

        previewCard.MouseEnter += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnCardEnter());
        };
        previewCard.MouseLeave += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnCardLeave());
        };
        previewCard.MouseLeftButtonUp += (_, e) =>
        {
            if (e.Handled || previewState.PreviewStopId is not { Length: > 0 } targetId) return;
            DismissPreviewImmediate();
            SelectTurnRequested?.Invoke(targetId);
        };

        railCanvas.MouseEnter += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnRailEnter());
            RefreshTickVisuals(animate: true);
        };
        railCanvas.MouseLeave += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnRailLeave());
            RefreshTickVisuals(animate: true);
        };

        Unloaded += (_, _) => DisposeTimers();

        overlayCanvas.Children.Add(previewCard);
        Children.Add(railCanvas);
        Children.Add(overlayCanvas);

        openTimer.Tick += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnOpenTimerElapsed(Ui.PreferReducedMotion));
        };

        closeTimer.Tick += (_, _) =>
        {
            ApplyPreviewTransition(previewState.OnCloseTimerElapsed());
        };
    }

    public void UpdateState(
        TurnRailGeometry nextGeometry,
        IReadOnlyList<ChatTurnStop> stops,
        string? nextActiveStopId,
        IReadOnlySet<string> nextBookmarks)
    {
        geometry = nextGeometry;
        allStops = stops;
        activeStopId = nextActiveStopId;
        bookmarkedIds = nextBookmarks;

        if (!geometry.RailVisible || stops.Count < TurnRailGeometry.MinTurns)
        {
            DismissPreviewImmediate();
            Visibility = Visibility.Collapsed;
            railCanvas.Children.Clear();
            tickVisuals.Clear();
            visibleStops = Array.Empty<ChatTurnStop>();
            return;
        }

        Visibility = Visibility.Visible;

        var pinned = new HashSet<string>(bookmarkedIds, StringComparer.Ordinal);
        if (!string.IsNullOrEmpty(activeStopId)) pinned.Add(activeStopId);
        if (previewState.HoveredStopId is { Length: > 0 } hovered) pinned.Add(hovered);

        visibleStops = ChatTurnIndex.SampleStops(stops, geometry.MaxVisibleTicks, pinned);
        RebuildTicks();

        if (previewState.IsOpen && previewState.PreviewStopId is { Length: > 0 } currentPreview)
        {
            if (visibleStops.Any(s => s.Id == currentPreview))
            {
                PopulatePreviewContent(visibleStops.First(s => s.Id == currentPreview));
                PositionPreviewCard(currentPreview, animateSlide: false);
            }
            else
            {
                DismissPreviewImmediate();
            }
        }
    }

    public void DismissPreviewImmediate()
    {
        ApplyPreviewTransition(previewState.DismissImmediate());
    }

    private void ApplyPreviewTransition(TurnPreviewTransition transition)
    {
        if (transition.OpenTimer == PreviewTimerDirective.Stop) openTimer.Stop();
        else if (transition.OpenTimer == PreviewTimerDirective.Start)
        {
            openTimer.Stop();
            openTimer.Start();
        }

        if (transition.CloseTimer == PreviewTimerDirective.Stop) closeTimer.Stop();
        else if (transition.CloseTimer == PreviewTimerDirective.Start)
        {
            closeTimer.Stop();
            closeTimer.Start();
        }

        switch (transition.Visual)
        {
            case PreviewVisualAction.ShowInitial when transition.TargetStopId is { Length: > 0 } targetId:
                ShowOrUpdatePreview(targetId, isInitialOpen: true, transition.UseEntryHorizontalSlide, transition.UseVerticalYSlide);
                break;
            case PreviewVisualAction.SwitchTick when transition.TargetStopId is { Length: > 0 } targetId:
                ShowOrUpdatePreview(targetId, isInitialOpen: false, transition.UseEntryHorizontalSlide, transition.UseVerticalYSlide);
                break;
            case PreviewVisualAction.CancelFade:
                fadeGeneration++;
                previewCard.BeginAnimation(OpacityProperty, null);
                previewCard.Opacity = 1.0;
                previewCard.Visibility = Visibility.Visible;
                break;
            case PreviewVisualAction.StartFadeOut:
                HidePreviewAnimated();
                break;
            case PreviewVisualAction.HideImmediate:
                fadeGeneration++;
                previewCard.BeginAnimation(OpacityProperty, null);
                previewSlide.BeginAnimation(TranslateTransform.XProperty, null);
                previewCard.BeginAnimation(Canvas.TopProperty, null);
                previewCard.Opacity = 0;
                previewSlide.X = 0;
                previewCard.Visibility = Visibility.Collapsed;
                break;
        }
    }

    private void RebuildTicks()
    {
        railCanvas.Children.Clear();
        tickVisuals.Clear();

        double pitch = geometry.TickPitch;
        int count = visibleStops.Count;
        for (int i = 0; i < count; i++)
        {
            var stop = visibleStops[i];
            double centerY = TurnRailGeometry.ComputeTickCenterY(i, count, geometry.RailTop, geometry.RailBottom, pitch);
            double hitTop = centerY - pitch / 2.0;

            bool isBookmarked = bookmarkedIds.Contains(stop.Id);
            bool isCurrent = stop.Id == activeStopId;
            bool isHovered = stop.Id == previewState.HoveredStopId;
            var spec = TurnRailGeometry.ResolveTickVisual(isCurrent, isBookmarked, isHovered, previewState.IsRailHovered);

            var tickBar = new Border
            {
                Width = spec.Width,
                Height = spec.Height,
                CornerRadius = new CornerRadius(spec.CornerRadius),
                Background = ResolveTickBrush(spec.ColorRole),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
                IsHitTestVisible = false,
            };

            var hitSlot = new Border
            {
                Width = TurnRailGeometry.RailWidth,
                Height = pitch,
                Background = Brushes.Transparent,
                Cursor = Cursors.Hand,
                Child = tickBar,
            };

            string a11yName = isBookmarked
                ? Strings.TurnBookmarkedPrefix(stop.Ordinal)
                : Strings.TurnOrdinalLabel(stop.Ordinal);
            AutomationProperties.SetName(hitSlot, a11yName);
            AutomationProperties.SetHelpText(hitSlot, stop.QuestionPreview);

            string stopId = stop.Id;
            hitSlot.MouseEnter += (_, _) => OnTickMouseEnter(stopId);
            hitSlot.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                DismissPreviewImmediate();
                SelectTurnRequested?.Invoke(stopId);
            };
            hitSlot.ContextMenu = BuildTickContextMenu(stopId, isBookmarked);

            Canvas.SetLeft(hitSlot, 0);
            Canvas.SetTop(hitSlot, hitTop - geometry.RailTop);
            railCanvas.Children.Add(hitSlot);
            tickVisuals[stopId] = (tickBar, centerY);
        }
    }

    private ContextMenu BuildTickContextMenu(string stopId, bool isBookmarked)
    {
        var menu = new ContextMenu();
        var jump = new MenuItem { Header = Strings.TurnJumpAction };
        jump.Click += (_, _) =>
        {
            DismissPreviewImmediate();
            SelectTurnRequested?.Invoke(stopId);
        };
        var bookmark = new MenuItem { Header = isBookmarked ? Strings.TurnRemoveBookmark : Strings.TurnAddBookmark };
        bookmark.Click += (_, _) => ToggleBookmarkRequested?.Invoke(stopId);
        menu.Items.Add(jump);
        menu.Items.Add(bookmark);
        return menu;
    }

    private void OnTickMouseEnter(string stopId)
    {
        ApplyPreviewTransition(previewState.OnTickEnter(stopId, Ui.PreferReducedMotion));
        RefreshTickVisuals(animate: true);
    }

    private void RefreshTickVisuals(bool animate)
    {
        var duration = TimeSpan.FromMilliseconds(150);
        var easing = new KeySpline(0.2, 0.8, 0.2, 1.0);

        foreach (var stop in visibleStops)
        {
            if (!tickVisuals.TryGetValue(stop.Id, out var entry)) continue;
            bool isBookmarked = bookmarkedIds.Contains(stop.Id);
            bool isCurrent = stop.Id == activeStopId;
            bool isHovered = stop.Id == previewState.HoveredStopId;
            var spec = TurnRailGeometry.ResolveTickVisual(isCurrent, isBookmarked, isHovered, previewState.IsRailHovered);
            entry.Bar.Background = ResolveTickBrush(spec.ColorRole);

            if (!animate || Ui.PreferReducedMotion)
            {
                entry.Bar.BeginAnimation(WidthProperty, null);
                entry.Bar.Width = spec.Width;
            }
            else
            {
                var anim = new DoubleAnimationUsingKeyFrames { Duration = duration };
                anim.KeyFrames.Add(new SplineDoubleKeyFrame(spec.Width, KeyTime.FromPercent(1.0), easing));
                entry.Bar.BeginAnimation(WidthProperty, anim);
            }
        }
    }

    private void ShowOrUpdatePreview(string stopId, bool isInitialOpen, bool useEntryHorizontalSlide, bool useVerticalYSlide)
    {
        var stop = visibleStops.FirstOrDefault(s => s.Id == stopId);
        if (stop is null)
        {
            DismissPreviewImmediate();
            return;
        }

        fadeGeneration++;
        PopulatePreviewContent(stop);

        // Measure card at target width so vertical centering on hovered tick uses exact height.
        double cardWidth = Math.Min(
            TurnRailGeometry.PreviewCardMaxWidth,
            Math.Max(TurnRailGeometry.PreviewCardMinWidth, geometry.ViewportWidth - 80.0));
        previewCard.Width = Math.Min(cardWidth, Math.Max(0.0, geometry.ViewportWidth - TurnRailGeometry.PreviewCardViewportMargin * 2.0));
        previewCard.Visibility = Visibility.Visible;
        previewCard.Measure(new Size(previewCard.Width, Math.Max(40.0, geometry.ViewportHeight - 16.0)));

        PositionPreviewCard(stopId, animateSlide: useVerticalYSlide);

        if (isInitialOpen)
        {
            if (!useEntryHorizontalSlide)
            {
                previewSlide.BeginAnimation(TranslateTransform.XProperty, null);
                previewSlide.X = 0;
                var fade = new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(120))
                {
                    EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut },
                };
                previewCard.BeginAnimation(OpacityProperty, fade);
            }
            else
            {
                var spline = new KeySpline(0.2, 0.8, 0.2, 1.0);
                var dur = TimeSpan.FromMilliseconds(150);
                var opacityAnim = new DoubleAnimation(0, 1, dur);
                var slideAnim = new DoubleAnimationUsingKeyFrames { Duration = dur };
                slideAnim.KeyFrames.Add(new DiscreteDoubleKeyFrame(4.0, KeyTime.FromPercent(0.0)));
                slideAnim.KeyFrames.Add(new SplineDoubleKeyFrame(0.0, KeyTime.FromPercent(1.0), spline));
                previewCard.BeginAnimation(OpacityProperty, opacityAnim);
                previewSlide.BeginAnimation(TranslateTransform.XProperty, slideAnim);
            }
        }
        else
        {
            // Tick-to-tick switch: keep card opaque and X=0 (X slide is entry-only; Y slides via Canvas.Top).
            previewSlide.BeginAnimation(TranslateTransform.XProperty, null);
            previewSlide.X = 0;
            previewCard.BeginAnimation(OpacityProperty, null);
            previewCard.Opacity = 1.0;
        }
    }

    private void PopulatePreviewContent(ChatTurnStop stop)
    {
        previewOrdinal.Text = Strings.TurnOrdinalLabel(stop.Ordinal);
        previewTotal.Text = Strings.TurnTotalLabel(allStops.Count);
        previewQuestion.Text = stop.QuestionPreview;
        previewQuestion.Visibility = string.IsNullOrWhiteSpace(stop.QuestionPreview)
            ? Visibility.Collapsed
            : Visibility.Visible;
        previewAnswer.Text = string.IsNullOrWhiteSpace(stop.AnswerPreview)
            ? Strings.TurnNoReply
            : stop.AnswerPreview;

        bool isBookmarked = bookmarkedIds.Contains(stop.Id);
        previewBookmarkButton.Content = isBookmarked
            ? ThemeIcons.Glyph(ThemeIcons.IconBookmark, 12, Ui.Link)
            : ThemeIcons.StrokeGlyph(ThemeIcons.IconBookmark, 12, 1.4, Ui.Link);
    }

    private void PositionPreviewCard(string stopId, bool animateSlide)
    {
        if (!tickVisuals.TryGetValue(stopId, out var tick)) return;
        double measuredHeight = previewCard.DesiredSize.Height > 0 ? previewCard.DesiredSize.Height : 112.0;
        var rect = TurnRailGeometry.ComputePreviewCardRect(
            geometry.ViewportWidth,
            geometry.ViewportHeight,
            geometry.RailMinX,
            tick.CenterY,
            measuredHeight);

        previewCard.Width = rect.Width;
        Canvas.SetLeft(previewCard, rect.Left);

        double currentTop = Canvas.GetTop(previewCard);
        if (!animateSlide || double.IsNaN(currentTop) || Ui.PreferReducedMotion)
        {
            previewCard.BeginAnimation(Canvas.TopProperty, null);
            Canvas.SetTop(previewCard, rect.Top);
        }
        else
        {
            var anim = new DoubleAnimationUsingKeyFrames { Duration = TimeSpan.FromMilliseconds(150) };
            anim.KeyFrames.Add(new LinearDoubleKeyFrame(currentTop, KeyTime.FromPercent(0.0)));
            anim.KeyFrames.Add(new SplineDoubleKeyFrame(rect.Top, KeyTime.FromPercent(1.0), new KeySpline(0.2, 0.8, 0.2, 1.0)));
            previewCard.BeginAnimation(Canvas.TopProperty, anim);
        }
    }

    private void HidePreviewAnimated()
    {
        int gen = ++fadeGeneration;
        var fade = new DoubleAnimation(previewCard.Opacity, 0.0, TimeSpan.FromMilliseconds(120))
        {
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut },
        };
        fade.Completed += (_, _) =>
        {
            if (gen == fadeGeneration && previewState.OnFadeOutCompleted())
            {
                previewCard.Visibility = Visibility.Collapsed;
            }
        };
        previewCard.BeginAnimation(OpacityProperty, fade);
    }

    private static Brush ResolveTickBrush(TurnTickColorRole role) => role switch
    {
        TurnTickColorRole.Link => Ui.Link,
        TurnTickColorRole.Text => Ui.Text,
        TurnTickColorRole.Muted => Ui.Muted,
        _ => Ui.Outline,
    };

    /// <summary>§4.2 &amp; §4.5 Turns &amp; Bookmarks dialog shown from More menu when the rail is hidden.</summary>
    public static void ShowTurnsDialog(
        Window owner,
        IReadOnlyList<ChatTurnStop> stops,
        string? activeStopId,
        Func<string, bool> isBookmarked,
        Action<string> onToggleBookmark,
        Action<string> onSelectTurn)
    {
        bool bookmarkedOnly = false;
        var body = new DockPanel { Margin = new Thickness(16) };
        var filterRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 10) };
        var list = new ListBox
        {
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
        };
        list.ItemContainerStyle = new Style(typeof(ListBoxItem))
        {
            Setters =
            {
                new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch),
                new Setter(Control.PaddingProperty, new Thickness(0)),
                new Setter(FrameworkElement.MarginProperty, new Thickness(0, 2, 0, 2)),
            },
        };

        var dialog = new Window
        {
            Owner = owner,
            Title = Strings.TurnsSheetTitle,
            Width = 440,
            Height = 520,
            Background = Ui.Surface,
            Foreground = Ui.Text,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Content = body,
        };

        var headerBar = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var closeBtn = Ui.IconButton(ThemeIcons.StrokeGlyph(ThemeIcons.IconClose, 12), Strings.AttachmentClose, () =>
        {
            dialog.Close();
            return Task.CompletedTask;
        });
        closeBtn.IsCancel = true;
        DockPanel.SetDock(closeBtn, Dock.Right);
        headerBar.Children.Add(closeBtn);
        headerBar.Children.Add(new TextBlock
        {
            Text = Strings.TurnsSheetTitle,
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Text,
            VerticalAlignment = VerticalAlignment.Center,
        });

        dialog.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                dialog.Close();
            }
            else if (e.Key == Key.Enter && list.SelectedItem is ListBoxItem selected && selected.Tag is string targetId)
            {
                e.Handled = true;
                dialog.Close();
                onSelectTurn(targetId);
            }
        };

        void Rebuild()
        {
            int bookmarkCount = stops.Count(s => isBookmarked(s.Id));
            filterRow.Children.Clear();
            var allBtn = new Button
            {
                Content = $"{Strings.TurnsFilterAll} · {stops.Count}",
                Background = !bookmarkedOnly ? Ui.Selected : Ui.Field,
                Foreground = !bookmarkedOnly ? Ui.Link : Ui.Muted,
                BorderBrush = Ui.Line,
            };
            allBtn.Click += (_, _) => { bookmarkedOnly = false; Rebuild(); };

            var bmBtn = new Button
            {
                Content = $"{Strings.TurnsFilterBookmarked} · {bookmarkCount}",
                Background = bookmarkedOnly ? Ui.Selected : Ui.Field,
                Foreground = bookmarkedOnly ? Ui.Link : Ui.Muted,
                BorderBrush = Ui.Line,
            };
            bmBtn.Click += (_, _) => { bookmarkedOnly = true; Rebuild(); };

            filterRow.Children.Add(allBtn);
            filterRow.Children.Add(bmBtn);

            list.Items.Clear();
            var shown = bookmarkedOnly ? stops.Where(s => isBookmarked(s.Id)).ToArray() : stops.ToArray();
            if (shown.Length == 0)
            {
                list.Items.Add(new ListBoxItem
                {
                    Content = Ui.Label(bookmarkedOnly ? Strings.TurnsEmptyBookmarked : Strings.TurnsEmptyAll, 13, Ui.Muted),
                    IsEnabled = false,
                    Focusable = false,
                });
                return;
            }

            ListBoxItem? activeContainer = null;
            foreach (var stop in shown)
            {
                bool isCurrent = stop.Id == activeStopId;
                bool bm = isBookmarked(stop.Id);

                var rowGrid = new DockPanel();
                var bmToggle = new Button
                {
                    Width = 32,
                    Height = 32,
                    Padding = new Thickness(0),
                    Margin = new Thickness(8, 0, 0, 0),
                    Background = Brushes.Transparent,
                    BorderThickness = new Thickness(0),
                    VerticalAlignment = VerticalAlignment.Center,
                    ToolTip = Strings.TurnToggleBookmarkTooltip,
                    Content = bm
                        ? ThemeIcons.Glyph(ThemeIcons.IconBookmark, 14, Ui.Link)
                        : ThemeIcons.StrokeGlyph(ThemeIcons.IconBookmark, 14, 1.5, Ui.Link),
                };
                string id = stop.Id;
                bmToggle.Click += (_, e) =>
                {
                    e.Handled = true;
                    onToggleBookmark(id);
                    Rebuild();
                };
                DockPanel.SetDock(bmToggle, Dock.Right);
                rowGrid.Children.Add(bmToggle);

                var textCol = new StackPanel();
                var ordinalText = new TextBlock
                {
                    Text = Strings.TurnOrdinalLabel(stop.Ordinal),
                    FontSize = 11,
                    Foreground = Ui.Muted,
                };
                Typography.SetNumeralAlignment(ordinalText, FontNumeralAlignment.Tabular);
                textCol.Children.Add(ordinalText);
                if (!string.IsNullOrWhiteSpace(stop.QuestionPreview))
                {
                    textCol.Children.Add(new TextBlock
                    {
                        Text = stop.QuestionPreview,
                        FontSize = 14,
                        Foreground = Ui.Text,
                        TextWrapping = TextWrapping.Wrap,
                        TextTrimming = TextTrimming.CharacterEllipsis,
                        MaxHeight = 40,
                        Margin = new Thickness(0, 2, 0, 2),
                    });
                }
                textCol.Children.Add(new TextBlock
                {
                    Text = string.IsNullOrWhiteSpace(stop.AnswerPreview) ? Strings.TurnNoReply : stop.AnswerPreview,
                    FontSize = 12,
                    Foreground = Ui.Muted,
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    MaxHeight = 34,
                });
                rowGrid.Children.Add(textCol);

                // §4.5: ONLY the current turn uses Selected background; bookmarks use ONLY the Link icon.
                var rowBorder = new Border
                {
                    CornerRadius = new CornerRadius(9),
                    Padding = new Thickness(12, 8, 12, 8),
                    Background = isCurrent ? Ui.Selected : Brushes.Transparent,
                    Cursor = Cursors.Hand,
                    Child = rowGrid,
                };
                var item = new ListBoxItem { Content = rowBorder, Tag = id };
                string a11yBase = isCurrent
                    ? $"{Strings.TurnOrdinalLabel(stop.Ordinal)} ({Strings.TurnsCurrentA11yTag})"
                    : Strings.TurnOrdinalLabel(stop.Ordinal);
                string a11y = string.IsNullOrWhiteSpace(stop.QuestionPreview)
                    ? a11yBase
                    : $"{a11yBase} · {stop.QuestionPreview}";
                AutomationProperties.SetName(item, a11y);
                rowBorder.MouseLeftButtonUp += (_, _) =>
                {
                    dialog.Close();
                    onSelectTurn(id);
                };
                list.Items.Add(item);
                if (isCurrent) activeContainer = item;
            }

            if (activeContainer is not null)
            {
                list.SelectedItem = activeContainer;
                list.ScrollIntoView(activeContainer);
            }
        }

        DockPanel.SetDock(headerBar, Dock.Top);
        body.Children.Add(headerBar);
        DockPanel.SetDock(filterRow, Dock.Top);
        body.Children.Add(filterRow);
        body.Children.Add(list);
        dialog.Loaded += (_, _) => { Rebuild(); list.Focus(); };
        dialog.ShowDialog();
    }
}
