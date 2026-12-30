using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using WpfEllipse = System.Windows.Shapes.Ellipse;
using WpfPath = System.Windows.Shapes.Path;
using WpfShape = System.Windows.Shapes.Shape;

namespace Kite;

/// <summary>Vector icon builders, harness badges with overlaid §1.4 status dots, and §1.1 count badges.</summary>
internal static class ThemeIcons
{
    public static UIElement Glyph(string pathData, double size = 13, Brush? brush = null)
    {
        var path = new WpfPath
        {
            Data = Geometry.Parse(pathData),
            Fill = brush,
            Stroke = null,
            Stretch = Stretch.Uniform,
            Width = size,
            Height = size,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            IsHitTestVisible = false,
        };
        if (brush is null)
        {
            path.SetBinding(WpfShape.FillProperty, new System.Windows.Data.Binding("Foreground")
            {
                RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.FindAncestor, typeof(Control), 1),
            });
        }
        return path;
    }

    public static UIElement StrokeGlyph(string pathData, double size = 13, double thickness = 1.5, Brush? brush = null)
    {
        var path = new WpfPath
        {
            Data = Geometry.Parse(pathData),
            Stroke = brush,
            StrokeThickness = thickness,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
            Fill = Brushes.Transparent,
            Stretch = Stretch.Uniform,
            Width = size,
            Height = size,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            IsHitTestVisible = false,
        };
        if (brush is null)
        {
            path.SetBinding(WpfShape.StrokeProperty, new System.Windows.Data.Binding("Foreground")
            {
                RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.FindAncestor, typeof(Control), 1),
            });
        }
        return path;
    }

    // Crisp minimalist vector paths on a 16x16 viewbox.
    public const string IconPlus = "M8,2 L8,14 M2,8 L14,8";
    public const string IconSendArrow = "M8,13 L8,3 M4,7 L8,3 L12,7";
    public const string IconMoreDots = "M3,8 A1.2,1.2 0 1,1 5.4,8 A1.2,1.2 0 1,1 3,8 M6.8,8 A1.2,1.2 0 1,1 9.2,8 A1.2,1.2 0 1,1 6.8,8 M10.6,8 A1.2,1.2 0 1,1 13,8 A1.2,1.2 0 1,1 10.6,8";
    public const string IconDesktop = "M2,3 L14,3 L14,11 L2,11 Z M6,14 L10,14 M8,11 L8,14";
    public const string IconInbox = "M2,4 L14,4 L14,13 L2,13 Z M2,9 L5.5,9 L6.7,11 L9.3,11 L10.5,9 L14,9";
    public const string IconTasks = "M3,4 L5,6 L7.5,3 M9,5 L14,5 M3,10 L5,12 L7.5,9 M9,11 L14,11";
    public const string IconSwarm = "M8,2.5 A1.8,1.8 0 1,1 8,6.1 A1.8,1.8 0 1,1 8,2.5 M3.5,10 A1.8,1.8 0 1,1 3.5,13.6 A1.8,1.8 0 1,1 3.5,10 M12.5,10 A1.8,1.8 0 1,1 12.5,13.6 A1.8,1.8 0 1,1 12.5,10 M7,6 L4.5,10 M9,6 L11.5,10";
    public const string IconSliders = "M2,4 L14,4 M2,8 L14,8 M2,12 L14,12 M5,2.5 L5,5.5 M11,6.5 L11,9.5 M7,10.5 L7,13.5";
    public const string IconSettings = "M8,5.2 A2.8,2.8 0 1,1 8,10.8 A2.8,2.8 0 1,1 8,5.2 M8,1.5 L8,3.3 M8,12.7 L8,14.5 M1.5,8 L3.3,8 M12.7,8 L14.5,8 M3.4,3.4 L4.7,4.7 M11.3,11.3 L12.6,12.6 M12.6,3.4 L11.3,4.7 M4.7,11.3 L3.4,12.6";
    public const string IconChevronUp = "M3.5,10 L8,5.5 L12.5,10";
    public const string IconChevronDown = "M3.5,6 L8,10.5 L12.5,6";
    public const string IconClose = "M4,4 L12,12 M12,4 L4,12";
    public const string IconBookmark = "M4,2.5 L12,2.5 L12,13.5 L8,10.5 L4,13.5 Z";
    public const string IconSearch = "M7,2.5 A4.5,4.5 0 1,1 7,11.5 A4.5,4.5 0 1,1 7,2.5 M10.5,10.5 L14,14";

    public static Brush ToneBrush(SessionStatusTone tone) => tone switch
    {
        SessionStatusTone.Running => Ui.Running,
        SessionStatusTone.Warning => Ui.Warning,
        SessionStatusTone.Error => Ui.Error,
        SessionStatusTone.Muted => Ui.Muted,
        _ => Ui.Muted,
    };

    internal sealed record HarnessBadgeParts(WpfEllipse? StatusDot, Border? UnreadBadgeRing, Border? UnreadBadgePill, TextBlock? UnreadBadgeText);

    /// <summary>Renders the provider harness icon (28 in rows, 16 in header) with optional §1.4 bottom-right status dot and §2.1 top-right unread count badge.</summary>
    public static Grid BuildHarnessBadge(
        string providerId,
        SessionStatusPresentation status,
        double iconSize,
        Brush ringStrokeBrush,
        int unreadCount = 0)
    {
        var container = new Grid
        {
            Width = iconSize,
            Height = iconSize,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center,
            ClipToBounds = false,
        };

        string monogram = ProviderMonogram(providerId);
        Brush badgeBg = ProviderTint(providerId);
        bool hasUnreadBadge = iconSize >= 24 && unreadCount > 0;
        var monogramText = new TextBlock
        {
            Text = monogram,
            FontSize = hasUnreadBadge ? 10.0 : (iconSize >= 24 ? 11.5 : 9),
            FontWeight = FontWeights.SemiBold,
            Foreground = Ui.Text,
            // §2.1: When top-right unread badge is shown (outer ring reaches y=14 on 28 DIP plate),
            // anchor monogram in the lower clear area (and left of any bottom-right status dot) so 99+ never clips it.
            HorizontalAlignment = hasUnreadBadge && status.ShowDot ? HorizontalAlignment.Left : HorizontalAlignment.Center,
            VerticalAlignment = hasUnreadBadge ? VerticalAlignment.Bottom : VerticalAlignment.Center,
            Margin = hasUnreadBadge
                ? (status.ShowDot ? new Thickness(4, 0, 0, 2.5) : new Thickness(0, 0, 0, 2.5))
                : new Thickness(0),
        };
        if (hasUnreadBadge)
        {
            monogramText.LineHeight = 11.0;
            monogramText.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
        }
        var iconPlate = new Border
        {
            Width = iconSize,
            Height = iconSize,
            CornerRadius = new CornerRadius(iconSize >= 24 ? 7 : 4),
            Background = badgeBg,
            Opacity = status.DimIcon ? 0.4 : 1.0,
            Child = monogramText,
        };
        container.Children.Add(iconPlate);

        WpfEllipse? statusDot = null;
        if (status.ShowDot)
        {
            // §1.1: 8px diameter dot with 2px row-background stroke when overlaid on bottom-right of icon.
            double outerSize = SessionRowPresentation.StatusDotDiameter + 4.0;
            statusDot = new WpfEllipse
            {
                Width = outerSize,
                Height = outerSize,
                Fill = ToneBrush(status.Tone),
                Stroke = ringStrokeBrush,
                StrokeThickness = 2.0,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, -2, -2),
                IsHitTestVisible = false,
            };
            if (!string.IsNullOrEmpty(status.AccessibilityName))
            {
                AutomationProperties.SetName(statusDot, status.AccessibilityName);
            }
            container.Children.Add(statusDot);
        }

        Border? unreadBadgeRing = null;
        Border? unreadBadgePill = null;
        TextBlock? unreadBadgeText = null;
        if (unreadCount > 0)
        {
            // §1.5 & §2.1: WeChat-style Link/Background count badge on top-right of avatar:
            // inner blue pill h16, min-w16, pad 5, 10.5pt SemiBold, 1..99 / 99+, anchored at
            // top = avatar.Top - 4, right = avatar.Right + 4, growing strictly LEFTWARD.
            // Outer 2 DIP row-background ring therefore offsets by -(4 + ring) = -6 on top & right.
            // Offline dims only iconPlate above; badge stays at full opacity.
            unreadBadgeText = new TextBlock
            {
                Text = Strings.FormatCountBadge(unreadCount),
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = Ui.Background,
                TextWrapping = TextWrapping.NoWrap,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            System.Windows.Documents.Typography.SetNumeralAlignment(unreadBadgeText, FontNumeralAlignment.Tabular);

            unreadBadgePill = new Border
            {
                Height = SessionRowPresentation.UnreadBadgeHeight,
                MinWidth = SessionRowPresentation.UnreadBadgeMinWidth,
                Padding = new Thickness(SessionRowPresentation.UnreadBadgeHorizontalPadding, 0, SessionRowPresentation.UnreadBadgeHorizontalPadding, 0),
                CornerRadius = new CornerRadius(SessionRowPresentation.UnreadBadgeHeight / 2.0),
                Background = Ui.Link,
                Child = unreadBadgeText,
            };

            double ring = SessionRowPresentation.UnreadBadgeRingThickness;
            double topOffset = SessionRowPresentation.UnreadBadgeTopOverflow + ring;
            double rightOffset = SessionRowPresentation.UnreadBadgeRightOverflow + ring;
            unreadBadgeRing = new Border
            {
                Background = ringStrokeBrush,
                Padding = new Thickness(ring),
                CornerRadius = new CornerRadius(SessionRowPresentation.UnreadBadgeHeight / 2.0 + ring),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                // Negative left margin expands measure budget leftward while pinning inner pill right edge at avatar.Right + 4.
                Margin = new Thickness(-38, -topOffset, -rightOffset, 0),
                IsHitTestVisible = false,
                Child = unreadBadgePill,
            };
            AutomationProperties.SetName(unreadBadgeRing, Strings.UnreadCountA11y(unreadCount));
            container.Children.Add(unreadBadgeRing);
        }

        container.Tag = new HarnessBadgeParts(statusDot, unreadBadgeRing, unreadBadgePill, unreadBadgeText);
        return container;
    }

    public static void UpdateHarnessRing(Grid harnessBadge, Brush ringStrokeBrush)
    {
        if (harnessBadge.Tag is not HarnessBadgeParts parts) return;
        if (parts.StatusDot is not null) parts.StatusDot.Stroke = ringStrokeBrush;
        if (parts.UnreadBadgeRing is not null) parts.UnreadBadgeRing.Background = ringStrokeBrush;
    }

    public static Border? GetAvatarUnreadBadgeRing(Grid harnessBadge) =>
        harnessBadge.Tag is HarnessBadgeParts parts ? parts.UnreadBadgeRing : null;

    public static Border? GetAvatarUnreadBadgePill(Grid harnessBadge) =>
        harnessBadge.Tag is HarnessBadgeParts parts ? parts.UnreadBadgePill : null;

    public static TextBlock? GetAvatarUnreadBadgeText(Grid harnessBadge) =>
        harnessBadge.Tag is HarnessBadgeParts parts ? parts.UnreadBadgeText : null;

    public static WpfEllipse? GetAvatarStatusDot(Grid harnessBadge) =>
        harnessBadge.Tag is HarnessBadgeParts parts ? parts.StatusDot : null;

    /// <summary>§1.1 &amp; §1.5 count badge: Warning/OnWarning (pending), Running/Background (active tasks/swarm), Link/Background (unread).</summary>
    public static Border BuildCountBadge(int count, CountBadgeTone tone)
    {
        Brush background = tone switch
        {
            CountBadgeTone.Warning => Ui.Warning,
            CountBadgeTone.Running => Ui.Running,
            _ => Ui.Link,
        };
        Brush foreground = tone == CountBadgeTone.Warning ? Ui.OnWarning : Ui.Background;
        return new Border
        {
            Height = 16,
            MinWidth = 16,
            Padding = new Thickness(5, 0, 5, 0),
            CornerRadius = new CornerRadius(8),
            Background = background,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, -3, -3, 0),
            IsHitTestVisible = false,
            Child = new TextBlock
            {
                Text = Strings.FormatCountBadge(count),
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = foreground,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
    }

    private static string ProviderMonogram(string providerId) => providerId.Trim().ToLowerInvariant() switch
    {
        "codex" => "CX",
        "claude" => "CL",
        "antigravity" => "AG",
        "pi" => "PI",
        "ply" => "PL",
        "dsh" => "DS",
        { Length: >= 2 } other => other[..2].ToUpperInvariant(),
        { Length: 1 } single => single.ToUpperInvariant(),
        _ => "K",
    };

    private static Brush ProviderTint(string providerId) => providerId.Trim().ToLowerInvariant() switch
    {
        "codex" => Ui.Brush("#1F3752"),
        "claude" => Ui.Brush("#3A2A24"),
        "antigravity" => Ui.Brush("#1C3840"),
        "pi" => Ui.Brush("#2B2645"),
        _ => Ui.Field,
    };
}
