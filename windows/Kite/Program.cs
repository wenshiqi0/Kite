using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]

namespace Kite;

internal static class Program
{
    [STAThread]
    public static void Main(string[] args)
    {
        if (args.Contains("--self-test")) { Environment.Exit(SelfTest.Run()); return; }
        if (args.Length == 2 && args[0] == "--ui-smoke") { Environment.Exit(SelfTest.RunUi(args[1])); return; }
        if (args.Length == 2 && args[0] == "--ui-acceptance") { Environment.Exit(SelfTest.RunUiAcceptance(args[1])); return; }
        using var singleton = new Mutex(true, @"Local\Kite.Windows.Client", out bool owns);
        if (!owns) { MessageBox.Show(Strings.AlreadyRunningMessage, Strings.AppTitle); return; }
        var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
        Ui.Configure(app);
        app.DispatcherUnhandledException += (_, e) => { MessageBox.Show(e.Exception.Message, Strings.AppTitle, MessageBoxButton.OK, MessageBoxImage.Error); e.Handled = true; };
        app.Run(new MainWindow());
    }
}

internal static class Ui
{
    // Exact 24-role Kite palette from kite.colors.json (docs/spec/client-design.md §1).
    public static readonly SolidColorBrush Background = Brush("#0C1420");
    public static readonly SolidColorBrush Surface = Brush("#141F2F");
    public static readonly SolidColorBrush AssistantBubble = Brush("#1C2A3D");
    public static readonly SolidColorBrush UserBubble = Brush("#254E7D");
    public static readonly SolidColorBrush ToolSurface = Brush("#152132");
    public static readonly SolidColorBrush RunningSurface = Brush("#102B34");
    public static readonly SolidColorBrush Field = Brush("#1D2D43");
    public static readonly SolidColorBrush Selected = Brush("#203B5B");
    public static readonly SolidColorBrush Text = Brush("#E9EFF8");
    public static readonly SolidColorBrush OnUserBubble = Brush("#F2F7FF");
    public static readonly SolidColorBrush Muted = Brush("#A5B6CB");
    public static readonly SolidColorBrush Link = Brush("#92C6FF");
    public static readonly SolidColorBrush Code = Brush("#D4C1FF");
    public static readonly SolidColorBrush CodeSurface = Brush("#302E4B");
    public static readonly SolidColorBrush Line = Brush("#2B3B50");
    public static readonly SolidColorBrush Outline = Brush("#41526B");
    public static readonly SolidColorBrush Action = Brush("#FFA35C");
    public static readonly SolidColorBrush OnAction = Brush("#361B05");
    public static readonly SolidColorBrush Focus = Brush("#7FB6ED");
    public static readonly SolidColorBrush OnWarning = Brush("#261F10");
    public static readonly SolidColorBrush Running = Brush("#55DFD0");
    public static readonly SolidColorBrush Success = Brush("#96D9A3");
    public static readonly SolidColorBrush Warning = Brush("#FFDA74");
    public static readonly SolidColorBrush Error = Brush("#FF908E");

    // §1.2 interaction state layers derived by compositing Link over Surface (~5% hover, ~10% pressed) and 40% Muted disabled.
    public static readonly SolidColorBrush HoverLayer = Brush("#1A2739");
    public static readonly SolidColorBrush PressedLayer = Brush("#213044");
    public static readonly SolidColorBrush DisabledForeground = Brush("#4E5B6D");
    public static readonly SolidColorBrush PendingCardBg = Brush("#2B2416");
    public static readonly SolidColorBrush UnreadCardBg = Brush("#1A2E47");

    // Backwards-compatible aliases used by existing controls.
    public static SolidColorBrush Panel => Surface;
    public static SolidColorBrush Foreground => Text;
    public static SolidColorBrush Accent => Running;

    public static SolidColorBrush Brush(string hex)
    {
        var color = (Color)ColorConverter.ConvertFromString(hex)!;
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    internal static bool? PreferReducedMotionOverrideForTests { get; set; }
    public static bool PreferReducedMotion => PreferReducedMotionOverrideForTests ?? !SystemParameters.ClientAreaAnimation;

    public static void Configure(Application app)
    {
        app.Resources[SystemColors.WindowBrushKey] = Background;
        app.Resources[SystemColors.WindowTextBrushKey] = Text;
        app.Resources[SystemColors.ControlBrushKey] = Surface;
        app.Resources[SystemColors.ControlTextBrushKey] = Text;
        app.Resources[SystemColors.HighlightBrushKey] = Selected;
        app.Resources[SystemColors.HighlightTextBrushKey] = Text;
        app.Resources[SystemColors.MenuBrushKey] = Surface;
        app.Resources[SystemColors.MenuBarBrushKey] = Surface;
        app.Resources[SystemColors.MenuTextBrushKey] = Text;
        app.Resources[SystemColors.MenuHighlightBrushKey] = Selected;

        app.Resources[typeof(Window)] = new Style(typeof(Window))
        {
            Setters =
            {
                new Setter(Control.BackgroundProperty, Background),
                new Setter(Control.ForegroundProperty, Text),
                new Setter(Control.FontFamilyProperty, new FontFamily("Segoe UI")),
                new Setter(Control.FontSizeProperty, 14d),
            },
        };

        var textBoxStyle = new Style(typeof(TextBox))
        {
            Setters =
            {
                new Setter(Control.BackgroundProperty, Field),
                new Setter(Control.ForegroundProperty, Text),
                new Setter(Control.BorderBrushProperty, Outline),
                new Setter(Control.BorderThicknessProperty, new Thickness(1)),
                new Setter(Control.PaddingProperty, new Thickness(8, 6, 8, 6)),
                new Setter(TextBoxBase.CaretBrushProperty, Focus),
                new Setter(TextBoxBase.SelectionBrushProperty, Selected),
            },
        };
        var textFocusTrigger = new Trigger { Property = UIElement.IsKeyboardFocusedProperty, Value = true };
        textFocusTrigger.Setters.Add(new Setter(Control.BorderBrushProperty, Focus));
        textBoxStyle.Triggers.Add(textFocusTrigger);
        app.Resources[typeof(TextBox)] = textBoxStyle;

        app.Resources[typeof(ListBox)] = new Style(typeof(ListBox))
        {
            Setters =
            {
                new Setter(Control.BackgroundProperty, Brushes.Transparent),
                new Setter(Control.ForegroundProperty, Text),
                new Setter(Control.BorderThicknessProperty, new Thickness(0)),
                new Setter(ScrollViewer.HorizontalScrollBarVisibilityProperty, ScrollBarVisibility.Disabled),
            },
        };

        app.Resources[typeof(ComboBox)] = new Style(typeof(ComboBox))
        {
            Setters =
            {
                new Setter(Control.ForegroundProperty, Brushes.Black),
                new Setter(Control.BackgroundProperty, Brushes.White),
            },
        };
        app.Resources[typeof(ComboBoxItem)] = new Style(typeof(ComboBoxItem))
        {
            Setters =
            {
                new Setter(Control.ForegroundProperty, Brushes.Black),
                new Setter(Control.BackgroundProperty, Brushes.White),
            },
        };

        // Native dark-themed ContextMenu without icon gutter (§3.3: Windows follows system menu without icons).
        app.Resources[typeof(ContextMenu)] = BuildContextMenuStyle();
        app.Resources[typeof(MenuItem)] = BuildMenuItemStyle();
        app.Resources[typeof(Separator)] = new Style(typeof(Separator))
        {
            Setters =
            {
                new Setter(Control.BackgroundProperty, Line),
                new Setter(FrameworkElement.HeightProperty, 1d),
                new Setter(FrameworkElement.MarginProperty, new Thickness(8, 4, 8, 4)),
            },
        };

        // Standard button style (6px corner radius per §1.1, Focus outline, hover/pressed state layers per §1.2).
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "Chrome";
        border.SetBinding(Border.BackgroundProperty, new Binding("Background") { RelativeSource = RelativeSource.TemplatedParent });
        border.SetBinding(Border.BorderBrushProperty, new Binding("BorderBrush") { RelativeSource = RelativeSource.TemplatedParent });
        border.SetBinding(Border.BorderThicknessProperty, new Binding("BorderThickness") { RelativeSource = RelativeSource.TemplatedParent });
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetBinding(FrameworkElement.MarginProperty, new Binding("Padding") { RelativeSource = RelativeSource.TemplatedParent });
        presenter.SetBinding(FrameworkElement.HorizontalAlignmentProperty, new Binding("HorizontalContentAlignment") { RelativeSource = RelativeSource.TemplatedParent });
        presenter.SetBinding(FrameworkElement.VerticalAlignmentProperty, new Binding("VerticalContentAlignment") { RelativeSource = RelativeSource.TemplatedParent });
        border.AppendChild(presenter);
        var template = new ControlTemplate(typeof(Button)) { VisualTree = border };
        var disabled = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabled.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45));
        template.Triggers.Add(disabled);
        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(UIElement.OpacityProperty, 0.90));
        template.Triggers.Add(hover);
        var pressed = new Trigger { Property = ButtonBase.IsPressedProperty, Value = true };
        pressed.Setters.Add(new Setter(UIElement.OpacityProperty, 0.80));
        template.Triggers.Add(pressed);

        app.Resources[typeof(Button)] = new Style(typeof(Button))
        {
            Setters =
            {
                new Setter(Control.TemplateProperty, template),
                new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Center),
                new Setter(Control.VerticalContentAlignmentProperty, VerticalAlignment.Center),
                new Setter(Control.BackgroundProperty, Field),
                new Setter(Control.ForegroundProperty, Text),
                new Setter(Control.BorderBrushProperty, Line),
                new Setter(Control.BorderThicknessProperty, new Thickness(1)),
                new Setter(Control.PaddingProperty, new Thickness(10, 6, 10, 6)),
                new Setter(FrameworkElement.MarginProperty, new Thickness(0, 0, 6, 0)),
                new Setter(Control.CursorProperty, Cursors.Hand),
            },
        };
    }

    private static Style BuildContextMenuStyle()
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.BackgroundProperty, Surface);
        border.SetValue(Border.BorderBrushProperty, Line);
        border.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(10));
        border.SetValue(Border.PaddingProperty, new Thickness(4));
        var items = new FrameworkElementFactory(typeof(StackPanel));
        items.SetValue(System.Windows.Controls.Panel.IsItemsHostProperty, true);
        border.AppendChild(items);
        var template = new ControlTemplate(typeof(ContextMenu)) { VisualTree = border };
        return new Style(typeof(ContextMenu))
        {
            Setters =
            {
                new Setter(Control.TemplateProperty, template),
                new Setter(Control.BackgroundProperty, Surface),
                new Setter(Control.ForegroundProperty, Text),
                new Setter(ContextMenu.HasDropShadowProperty, true),
            },
        };
    }

    private static Style BuildMenuItemStyle()
    {
        // Full dark-theme MenuItem templates for both leaf items and nested submenus (no icon gutter per §3.3).
        const string xaml = """
            <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                   xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                   TargetType="{x:Type MenuItem}">
              <Setter Property="Background" Value="Transparent"/>
              <Setter Property="Foreground" Value="#E9EFF8"/>
              <Setter Property="Padding" Value="10,6,10,6"/>
              <Setter Property="FontSize" Value="13"/>
              <Setter Property="OverridesDefaultStyle" Value="True"/>
              <Setter Property="Template">
                <Setter.Value>
                  <ControlTemplate TargetType="{x:Type MenuItem}">
                    <Border x:Name="ItemBorder"
                            Background="{TemplateBinding Background}"
                            CornerRadius="6"
                            Padding="{TemplateBinding Padding}">
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="Auto"/>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="CheckMark"
                                   Grid.Column="0"
                                   Text="✓"
                                   Foreground="#92C6FF"
                                   FontWeight="SemiBold"
                                   Margin="0,0,8,0"
                                   VerticalAlignment="Center"
                                   Visibility="Collapsed"/>
                        <ContentPresenter Grid.Column="1"
                                          ContentSource="Header"
                                          RecognizesAccessKey="True"
                                          VerticalAlignment="Center"/>
                        <TextBlock x:Name="GestureText"
                                   Grid.Column="2"
                                   Text="{TemplateBinding InputGestureText}"
                                   Foreground="#A5B6CB"
                                   FontSize="11"
                                   Margin="16,0,0,0"
                                   VerticalAlignment="Center"/>
                      </Grid>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsChecked" Value="True">
                        <Setter TargetName="CheckMark" Property="Visibility" Value="Visible"/>
                      </Trigger>
                      <Trigger Property="IsHighlighted" Value="True">
                        <Setter TargetName="ItemBorder" Property="Background" Value="#203B5B"/>
                      </Trigger>
                      <Trigger Property="IsEnabled" Value="False">
                        <Setter Property="Foreground" Value="#4E5B6D"/>
                        <Setter TargetName="GestureText" Property="Foreground" Value="#4E5B6D"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </Setter.Value>
              </Setter>
              <Style.Triggers>
                <Trigger Property="Role" Value="SubmenuHeader">
                  <Setter Property="Template">
                    <Setter.Value>
                      <ControlTemplate TargetType="{x:Type MenuItem}">
                        <Grid>
                          <Border x:Name="HeaderBorder"
                                  Background="{TemplateBinding Background}"
                                  CornerRadius="6"
                                  Padding="{TemplateBinding Padding}">
                            <Grid>
                              <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                              </Grid.ColumnDefinitions>
                              <ContentPresenter Grid.Column="0"
                                                ContentSource="Header"
                                                RecognizesAccessKey="True"
                                                VerticalAlignment="Center"/>
                              <TextBlock Grid.Column="1"
                                         Text="▸"
                                         Foreground="#A5B6CB"
                                         FontSize="11"
                                         Margin="16,0,0,0"
                                         VerticalAlignment="Center"/>
                            </Grid>
                          </Border>
                          <Popup x:Name="PART_Popup"
                                 Placement="Right"
                                 HorizontalOffset="-2"
                                 IsOpen="{TemplateBinding IsSubmenuOpen}"
                                 AllowsTransparency="True"
                                 Focusable="False"
                                 PopupAnimation="Fade">
                            <Border Background="#141F2F"
                                    BorderBrush="#2B3B50"
                                    BorderThickness="1"
                                    CornerRadius="10"
                                    Padding="4">
                              <StackPanel IsItemsHost="True" KeyboardNavigation.DirectionalNavigation="Cycle"/>
                            </Border>
                          </Popup>
                        </Grid>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsHighlighted" Value="True">
                            <Setter TargetName="HeaderBorder" Property="Background" Value="#203B5B"/>
                          </Trigger>
                          <Trigger Property="IsSubmenuOpen" Value="True">
                            <Setter TargetName="HeaderBorder" Property="Background" Value="#203B5B"/>
                          </Trigger>
                          <Trigger Property="IsEnabled" Value="False">
                            <Setter Property="Foreground" Value="#4E5B6D"/>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Setter.Value>
                  </Setter>
                </Trigger>
              </Style.Triggers>
            </Style>
            """;
        return (Style)System.Windows.Markup.XamlReader.Parse(xaml);
    }

    /// <summary>Creates a slim dark scrollbar style that fits strictly inside the 14 DIP scrollbar safe zone (§4.1).</summary>
    public static Style CreateSlimScrollBarStyle()
    {
        const string xaml = """
            <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                   xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                   TargetType="{x:Type ScrollBar}">
              <Setter Property="Width" Value="14"/>
              <Setter Property="MinWidth" Value="14"/>
              <Setter Property="Background" Value="Transparent"/>
              <Setter Property="Template">
                <Setter.Value>
                  <ControlTemplate TargetType="{x:Type ScrollBar}">
                    <Grid Background="Transparent">
                      <Track x:Name="PART_Track" IsDirectionReversed="True">
                        <Track.DecreaseRepeatButton>
                          <RepeatButton Command="ScrollBar.PageUpCommand" Opacity="0" Focusable="False"/>
                        </Track.DecreaseRepeatButton>
                        <Track.Thumb>
                          <Thumb>
                            <Thumb.Template>
                              <ControlTemplate TargetType="{x:Type Thumb}">
                                <Border x:Name="ThumbBar" Background="#41526B" CornerRadius="3" Margin="3,2,3,2"/>
                                <ControlTemplate.Triggers>
                                  <Trigger Property="IsMouseOver" Value="True">
                                    <Setter TargetName="ThumbBar" Property="Background" Value="#A5B6CB"/>
                                  </Trigger>
                                </ControlTemplate.Triggers>
                              </ControlTemplate>
                            </Thumb.Template>
                          </Thumb>
                        </Track.Thumb>
                        <Track.IncreaseRepeatButton>
                          <RepeatButton Command="ScrollBar.PageDownCommand" Opacity="0" Focusable="False"/>
                        </Track.IncreaseRepeatButton>
                      </Track>
                    </Grid>
                  </ControlTemplate>
                </Setter.Value>
              </Setter>
            </Style>
            """;
        return (Style)System.Windows.Markup.XamlReader.Parse(xaml);
    }

    public static TextBlock Label(string text, double size = 14, Brush? color = null) => new()
    {
        Text = text,
        FontSize = size,
        Foreground = color ?? Text,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(0, 4, 0, 6),
    };

    public static Button Button(string text, Func<Task> action)
    {
        var button = new Button { Content = text };
        bool running = false;
        button.Click += async (_, _) =>
        {
            if (running) return;
            running = true;
            button.IsEnabled = false;
            try { await action(); }
            catch (Exception error) { MessageBox.Show(error.Message, Strings.AppTitle, MessageBoxButton.OK, MessageBoxImage.Error); }
            finally { running = false; button.IsEnabled = true; }
        };
        return button;
    }

    /// <summary>Creates a 28×28 desktop icon-only button per §1.1 &amp; §1.2 with hover layer, tooltip, and a11y name.</summary>
    public static Button IconButton(UIElement glyph, string tooltip, Func<Task> action, double size = 28)
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "Plate";
        border.SetBinding(Border.BackgroundProperty, new Binding("Background") { RelativeSource = RelativeSource.TemplatedParent });
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        border.AppendChild(presenter);

        var template = new ControlTemplate(typeof(Button)) { VisualTree = border };
        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(Border.BackgroundProperty, HoverLayer, "Plate"));
        hover.Setters.Add(new Setter(Control.ForegroundProperty, Text));
        template.Triggers.Add(hover);
        var pressed = new Trigger { Property = ButtonBase.IsPressedProperty, Value = true };
        pressed.Setters.Add(new Setter(Border.BackgroundProperty, PressedLayer, "Plate"));
        template.Triggers.Add(pressed);
        var disabled = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabled.Setters.Add(new Setter(Control.ForegroundProperty, DisabledForeground));
        disabled.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45));
        template.Triggers.Add(disabled);

        var button = new Button
        {
            Content = glyph,
            Width = size,
            Height = size,
            MinWidth = size,
            MinHeight = size,
            Padding = new Thickness(0),
            Margin = new Thickness(0),
            Background = Brushes.Transparent,
            Foreground = Muted,
            BorderThickness = new Thickness(0),
            ToolTip = tooltip,
            Template = template,
            Cursor = Cursors.Hand,
        };
        System.Windows.Automation.AutomationProperties.SetName(button, tooltip);
        bool running = false;
        button.Click += async (_, _) =>
        {
            if (running) return;
            running = true;
            try { await action(); }
            catch (Exception error) { MessageBox.Show(error.Message, Strings.AppTitle, MessageBoxButton.OK, MessageBoxImage.Error); }
            finally { running = false; }
        };
        return button;
    }

    /// <summary>§6 destructive confirmation dialog whose confirm button names the explicit action (e.g. "删除").</summary>
    public static bool ConfirmDestructive(Window owner, string title, string message, string confirmLabel)
    {
        bool confirmed = false;
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(Label(title, 16, Text));
        panel.Children.Add(Label(message, 13, Muted));

        var dialog = new Window
        {
            Owner = owner,
            Title = title,
            Width = 400,
            SizeToContent = SizeToContent.Height,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Background = Surface,
            Foreground = Text,
            Content = panel,
        };

        var cancelBtn = new Button
        {
            Content = Strings.CancelButton,
            IsCancel = true,
            Background = Field,
            Foreground = Text,
        };
        cancelBtn.Click += (_, _) => dialog.Close();

        var confirmBtn = new Button
        {
            Content = confirmLabel,
            Background = Error,
            Foreground = Background,
            FontWeight = FontWeights.SemiBold,
            BorderThickness = new Thickness(0),
        };
        confirmBtn.Click += (_, _) =>
        {
            confirmed = true;
            dialog.Close();
        };

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 12, 0, 0),
        };
        actions.Children.Add(cancelBtn);
        actions.Children.Add(confirmBtn);
        panel.Children.Add(actions);

        dialog.ShowDialog();
        return confirmed;
    }

    public static StackPanel Row(params UIElement[] children)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 6) };
        foreach (var child in children) row.Children.Add(child);
        return row;
    }

    public static TextBox FieldInput(Panel panel, string title, string value = "")
    {
        panel.Children.Add(Label(title, 12, Muted));
        var box = new TextBox { Text = value, MinWidth = 120, Margin = new Thickness(0, 0, 0, 8) };
        panel.Children.Add(box);
        return box;
    }
}
