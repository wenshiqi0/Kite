using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Kite;

internal static partial class SelfTest
{
    public static int RunUi(string output)
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-ui-test-" + Guid.NewGuid().ToString("N"));
        var app = new Application();
        Ui.Configure(app);
        RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        app.DispatcherUnhandledException += (_, e) => { Console.Error.WriteLine(e.Exception); e.Handled = true; app.Shutdown(1); };
        var window = new MainWindow(directory, restoreConnections: false);
        window.ContentRendered += async (_, _) =>
        {
            try
            {
                for (int n = 0; n < 100 && !window.IsCoreInitialized; ++n) await Task.Delay(100);
                Check(window.IsCoreInitialized, "WPF window initialization failed");
                await Task.Delay(200);
                CaptureWindowWithOverlay(window, output);
                app.Shutdown(0);
            }
            catch (Exception error) { Console.Error.WriteLine(error); app.Shutdown(1); }
        };
        try { return app.Run(window); }
        finally { try { if (Directory.Exists(directory)) Directory.Delete(directory, true); } catch (IOException) { } }
    }

    /// <summary>
    /// Renders deterministic, isolated synthetic populated WPF workspace acceptance screenshots into
    /// <paramref name="outputDir"/> (chat+rail, turn hover preview, More menu, and Session Info popover).
    /// </summary>
    public static int RunUiAcceptance(string outputDir)
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-ui-acceptance-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(outputDir);
        var app = new Application();
        Ui.Configure(app);
        RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        app.DispatcherUnhandledException += (_, e) => { Console.Error.WriteLine(e.Exception); e.Handled = true; app.Shutdown(1); };
        var window = new MainWindow(directory, restoreConnections: false, syntheticAcceptanceMode: true);
        window.ContentRendered += async (_, _) =>
        {
            try
            {
                await Task.Delay(120);
                long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                using var snapshotDoc = JsonDocument.Parse(BuildAcceptanceSnapshotJson(nowMs));
                using var deltaDoc = JsonDocument.Parse(BuildAcceptanceConversationDeltaJson());
                var notices = BuildAcceptanceNotices(nowMs);

                window.ApplySyntheticAcceptanceFixture(
                    snapshotDoc.RootElement,
                    deltaDoc.RootElement,
                    notices,
                    bookmarkedTurnIds: ["t3", "t6"],
                    draftText: "继续核对 400px 窄窗下轮次轨道的隐藏滞回与预览卡片动效");

                await Task.Delay(250);
                window.UpdateLayout();

                var railGeom = window.TurnRail.CurrentGeometry;
                Check(window.ActualWidth >= 680 && window.ActualHeight >= 520, $"Unexpected window bounds: {window.ActualWidth}x{window.ActualHeight}");
                Check(window.TurnRail.Visibility == Visibility.Visible && railGeom.RailVisible, "Turn rail must be visible in populated acceptance view");
                Check(railGeom.RailClearance >= TurnRailGeometry.RailGap - 0.1, $"Turn rail clearance violated: {railGeom.RailClearance}");

                // §2.1 & §2.2 live WPF geometry check: multi-host cue right-edge alignment, width cap,
                // inner blue pill anchored at top = avatar.Top - 4 / right = avatar.Right + 4,
                // strict leftward growth across 1 -> 12 -> 99+, >= 6 DIP gap to title, no row-padding clipping,
                // Link/Background colors, selected session never badged, and failed row red dot + blue 99+ badge.
                var rowMetrics = window.MeasureSessionRowGeometryForAcceptance();
                Check(rowMetrics.Count == 6, $"Expected 6 populated session rows in acceptance view, got {rowMetrics.Count}");
                Check(snapshotDoc.RootElement.Number("unread_total") == notices.Count(n => !n.Read),
                    "Multi-host acceptance snapshot unread_total must match actual unread notices");
                var pillBySession = new Dictionary<string, MainWindow.SessionRowLayoutMetrics>(StringComparer.Ordinal);
                foreach (var m in rowMetrics)
                {
                    Check(m.HostRight is not null && !string.IsNullOrWhiteSpace(m.HostText), "Multi-host acceptance row missing L2 host cue");
                    Check(Math.Abs(m.TimeRight - m.HostRight!.Value) <= 0.5, $"Time right ({m.TimeRight:F2}) and host right ({m.HostRight.Value:F2}) drifted by > 0.5 DIP");
                    double expectedCap = SessionRowPresentation.ComputeHostCueMaxWidth(m.TextColumnWidth);
                    Check(m.HostWidth <= expectedCap + 0.5 && m.HostMaxWidth <= SessionRowPresentation.MaxHostCueWidth + 0.01,
                        $"Host cue width ({m.HostWidth:F2}) exceeded cap ({expectedCap:F2})");

                    if (m.SessionId is "s-question" or "s-running")
                    {
                        Check(m.HostText!.Contains('…')
                            && m.HostText.StartsWith("we", StringComparison.Ordinal)
                            && m.HostText.EndsWith("ni", StringComparison.Ordinal)
                            && !m.HostText.Contains(".local", StringComparison.Ordinal),
                            $"Long .local host cue must strip domain and middle-truncate preserving suffix on {m.SessionId}: '{m.HostText}'");
                    }

                    if (m.SessionId == "s-active")
                    {
                        Check(m.UnreadCount == 0 && m.PillRight is null, "Selected session must never render an unread badge");
                    }
                    else if (m.SessionId is "s-approval" or "s-question" or "s-failed" or "s-done")
                    {
                        Check(m.PillLeft is not null && m.PillTop is not null && m.PillRight is not null
                            && m.RingLeft is not null && m.RingTop is not null, $"Unread badge pill/ring missing on {m.SessionId}");
                        Check(m.PillColorsValid, $"Unread badge pill must use Ui.Link fill and Ui.Background foreground on {m.SessionId}");
                        Check(m.RingLeft!.Value >= 0 && m.RingTop!.Value >= 0,
                            $"Unread badge ring clipped by row padding on {m.SessionId}: ({m.RingLeft:F2}, {m.RingTop:F2})");
                        Check(Math.Abs(m.PillTop!.Value - (m.AvatarTop - SessionRowPresentation.UnreadBadgeTopOverflow)) <= 0.6,
                            $"Inner blue pill top ({m.PillTop:F2}) not anchored at avatar.Top-4 ({m.AvatarTop - 4:F2}) on {m.SessionId}");
                        Check(Math.Abs(m.PillRight!.Value - (m.AvatarRight + SessionRowPresentation.UnreadBadgeRightOverflow)) <= 0.6,
                            $"Inner blue pill right ({m.PillRight:F2}) not anchored at avatar.Right+4 ({m.AvatarRight + 4:F2}) on {m.SessionId}");
                        Check(m.TitleLeft - m.PillRight.Value >= SessionRowPresentation.UnreadBadgeMinTitleGap - 0.5,
                            $"Inner blue pill crowded title on {m.SessionId}: gap={m.TitleLeft - m.PillRight.Value:F2}");
                        pillBySession[m.SessionId] = m;

                        if (m.SessionId == "s-failed")
                        {
                            Check(m.HasStatusDot && m.UnreadCount == 105, "Failed row must render BOTH red status dot and 99+ blue unread badge");
                        }
                        if (m.SessionId == "s-done")
                        {
                            Check(m.UnreadCount == 3 && m.HostText == "gpu-box" && m.IconPlateOpacity <= 0.45 && m.BadgeOpacity >= 0.99,
                                $"Offline row must dim icon ({m.IconPlateOpacity:F2}), keep badge opaque ({m.BadgeOpacity:F2}), and show 'gpu-box' (got '{m.HostText}')");
                        }
                    }
                    else
                    {
                        Check(m.UnreadCount == 0 && m.PillRight is null, $"Zero-unread row {m.SessionId} must not show badge");
                    }
                }

                // Verify strict leftward growth: 1 ("s-approval") -> 12 ("s-question") -> 99+ ("s-failed")
                var pill1 = pillBySession["s-approval"];
                var pill12 = pillBySession["s-question"];
                var pill99 = pillBySession["s-failed"];
                Check(Math.Abs(pill1.PillRight!.Value - pill12.PillRight!.Value) <= 0.6
                    && Math.Abs(pill12.PillRight!.Value - pill99.PillRight!.Value) <= 0.6,
                    $"Inner blue pill right edge drifted across 1/12/99+: {pill1.PillRight:F2}, {pill12.PillRight:F2}, {pill99.PillRight:F2}");
                Check(pill12.PillLeft!.Value < pill1.PillLeft!.Value && pill99.PillLeft!.Value < pill12.PillLeft!.Value,
                    $"Inner blue pill must grow strictly leftward across 1/12/99+ (lefts: {pill1.PillLeft:F2} -> {pill12.PillLeft:F2} -> {pill99.PillLeft:F2})");

                // 1. Populated multi-host workspace: 1 / 12 / 99+ badges + host cues + chat + right-side turn rail
                string chatRailPath = Path.Combine(outputDir, "windows-ui-chat-rail.png");
                CaptureWindowWithOverlay(window, chatRailPath);

                // 2. Turn rail hover preview card anchored to bookmarked tick #6
                window.TurnRail.ShowAcceptanceHoverPreview("t6");
                await Task.Delay(150);
                Check(window.TurnRail.IsPreviewOpen, "Turn hover preview failed to open in acceptance capture");
                string turnHoverPath = Path.Combine(outputDir, "windows-ui-turn-hover.png");
                CaptureWindowWithOverlay(window, turnHoverPath);
                window.TurnRail.DismissPreviewImmediate();
                await Task.Delay(80);

                // 3. Populated chat with 3-group More menu open
                var moreMenu = window.OpenMainChatMoreMenuForAcceptance(out var moreAnchor);
                await Task.Delay(180);
                Check(moreMenu.IsOpen && moreMenu.Items.Count >= 6, $"More menu failed to open (open={moreMenu.IsOpen}, items={moreMenu.Items.Count})");
                string moreMenuPath = Path.Combine(outputDir, "windows-ui-more-menu.png");
                CaptureWindowWithOverlay(window, moreMenuPath, overlayVisual: moreMenu, anchor: moreAnchor, alignRight: true, verticalOffset: 4);
                moreMenu.IsOpen = false;
                await Task.Delay(80);

                // 4. Title-click Session Info popover
                window.OpenSessionInfoPopoverForAcceptance(out var titleAnchor, out var infoBorder);
                await Task.Delay(180);
                Check(infoBorder.ActualWidth >= 280 && infoBorder.ActualHeight >= 100, $"Session Info popover failed to measure ({infoBorder.ActualWidth}x{infoBorder.ActualHeight})");
                string sessionInfoPath = Path.Combine(outputDir, "windows-ui-session-info.png");
                CaptureWindowWithOverlay(window, sessionInfoPath, overlayVisual: infoBorder, anchor: titleAnchor, alignRight: false, verticalOffset: 6);
                window.CloseSessionInfoPopoverForAcceptance();
                await Task.Delay(80);

                // 5. Redesigned Inbox window (Pending + Notice History with 6 DIP Link leading dot for unread records)
                string inboxPath = Path.Combine(outputDir, "windows-ui-inbox.png");
                var inboxWin = window.CreateInboxWindowForAcceptance();
                inboxWin.Show();
                await Task.Delay(180);
                inboxWin.UpdateLayout();
                var inboxCards = FindVisualDescendants<Button>(inboxWin)
                    .Where(b => b.HorizontalContentAlignment == HorizontalAlignment.Left
                        && (b.Content is TextBlock || b.Content is DockPanel))
                    .ToList();
                Check(inboxCards.Count >= 4, $"Expected >= 4 left-aligned Inbox cards, got {inboxCards.Count}");
                int unreadDotCards = 0;
                foreach (var card in inboxCards)
                {
                    TextBlock? cardText = card.Content as TextBlock;
                    if (cardText is null && card.Content is DockPanel dock)
                    {
                        cardText = dock.Children.OfType<TextBlock>().FirstOrDefault();
                        if (dock.Children.OfType<System.Windows.Shapes.Ellipse>()
                            .Any(el => Math.Abs(el.Width - 6) < 0.1 && Math.Abs(el.Height - 6) < 0.1 && ReferenceEquals(el.Fill, Ui.Link)))
                        {
                            unreadDotCards++;
                        }
                    }
                    Check(cardText is not null, "Inbox card missing TextBlock content");
                    var offset = cardText!.TranslatePoint(new Point(0, 0), card);
                    Check(offset.X <= 36.0, $"Inbox card text must be left-aligned (got x={offset.X:F1} inside width={card.ActualWidth:F1})");
                }
                Check(unreadDotCards > 0, "Expected unread Inbox history cards to render 6 DIP Ui.Link leading dot");
                CaptureWindowWithOverlay(inboxWin, inboxPath);
                inboxWin.Close();
                await Task.Delay(80);

                // 6. Single-host workspace variant (2nd host has only archived session -> zero L2 host cues)
                using var singleHostDoc = JsonDocument.Parse(BuildSingleHostAcceptanceSnapshotJson(nowMs));
                var singleNotices = BuildSingleHostAcceptanceNotices(nowMs);
                Check(singleHostDoc.RootElement.Number("unread_total") == singleNotices.Count(n => !n.Read),
                    "Single-host acceptance snapshot unread_total must match actual unread notices");
                window.ApplySyntheticAcceptanceFixture(
                    singleHostDoc.RootElement,
                    deltaDoc.RootElement,
                    singleNotices,
                    bookmarkedTurnIds: ["t3", "t6"],
                    draftText: "继续核对单主机场景下会话行不显示机器提示");
                await Task.Delay(200);
                window.UpdateLayout();
                var singleMetrics = window.MeasureSessionRowGeometryForAcceptance();
                Check(singleMetrics.Count == 3 && singleMetrics.All(m => m.HostRight is null),
                    $"Single-host view must hide L2 host cues on all 3 rows (got count={singleMetrics.Count}, hostCues={singleMetrics.Count(m => m.HostRight is not null)})");
                string singleHostPath = Path.Combine(outputDir, "windows-ui-single-host.png");
                CaptureWindowWithOverlay(window, singleHostPath);

                // 7. Live §5.7 & §5.8 WPF verification (pixel scrolling, active Responding single-grapheme frames,
                //    recycled containers, detached 0-physical-px drift across streaming + head-prepend, row retention,
                //    and 19-DIP rounded bubble clip with full rendered-character containment).
                window.ApplySyntheticAcceptanceFixture(
                    snapshotDoc.RootElement,
                    deltaDoc.RootElement,
                    notices,
                    bookmarkedTurnIds: ["t3", "t6"]);
                await Task.Delay(120);
                await window.VerifyLiveStreamingAndViewportInvariantsForAcceptanceAsync();

                foreach (string file in new[] { chatRailPath, turnHoverPath, moreMenuPath, sessionInfoPath, inboxPath, singleHostPath })
                {
                    var fi = new FileInfo(file);
                    Check(fi.Exists && fi.Length > 1024, $"Acceptance capture missing or too small: {file}");
                }
                Console.WriteLine($"PASS: Windows UI acceptance captures written to {outputDir}");
                app.Shutdown(0);
            }
            catch (Exception error)
            {
                Console.Error.WriteLine(error);
                app.Shutdown(1);
            }
        };
        try { return app.Run(window); }
        finally { try { if (Directory.Exists(directory)) Directory.Delete(directory, true); } catch (IOException) { } }
    }

    private static void CaptureWindowWithOverlay(
        Window window,
        string outputPath,
        FrameworkElement? overlayVisual = null,
        FrameworkElement? anchor = null,
        bool alignRight = false,
        double verticalOffset = 6)
    {
        window.UpdateLayout();
        int width = Math.Max(1, (int)Math.Ceiling(window.ActualWidth));
        int height = Math.Max(1, (int)Math.Ceiling(window.ActualHeight));

        var rootBitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        rootBitmap.Render(window);

        if (overlayVisual is not null)
        {
            overlayVisual.UpdateLayout();
            double ow = overlayVisual.ActualWidth > 0 ? overlayVisual.ActualWidth : overlayVisual.DesiredSize.Width;
            double oh = overlayVisual.ActualHeight > 0 ? overlayVisual.ActualHeight : overlayVisual.DesiredSize.Height;
            if (ow > 0 && oh > 0)
            {
                Point pos;
                bool usedAnchorFallback = true;
                if (PresentationSource.FromVisual(overlayVisual) is not null
                    && PresentationSource.FromVisual(window) is { CompositionTarget: not null } winSource)
                {
                    var screenDelta = overlayVisual.PointToScreen(new Point(0, 0)) - window.PointToScreen(new Point(0, 0));
                    var mapped = winSource.CompositionTarget.TransformFromDevice.Transform(new Point(screenDelta.X, screenDelta.Y));
                    if (mapped.X >= 0 && mapped.Y >= 0 && mapped.X + ow <= width + 4 && mapped.Y + oh <= height + 4)
                    {
                        pos = new Point(Math.Clamp(mapped.X, 8, Math.Max(8, width - ow - 8)), Math.Clamp(mapped.Y, 8, Math.Max(8, height - oh - 8)));
                        usedAnchorFallback = false;
                    }
                    else
                    {
                        pos = default;
                    }
                }
                else
                {
                    pos = default;
                }

                if (usedAnchorFallback)
                {
                    if (anchor is not null)
                    {
                        var anchorTopLeft = anchor.TranslatePoint(new Point(0, 0), window);
                        double x = alignRight ? (anchorTopLeft.X + anchor.ActualWidth - ow) : anchorTopLeft.X;
                        double y = anchorTopLeft.Y + anchor.ActualHeight + verticalOffset;
                        pos = new Point(Math.Clamp(x, 8, Math.Max(8, width - ow - 8)), Math.Clamp(y, 8, Math.Max(8, height - oh - 8)));
                    }
                    else
                    {
                        pos = new Point(16, 60);
                    }
                }

                var savedEffect = overlayVisual.Effect;
                overlayVisual.Effect = null;
                var overlayBitmap = new RenderTargetBitmap(
                    Math.Max(1, (int)Math.Ceiling(ow)),
                    Math.Max(1, (int)Math.Ceiling(oh)),
                    96,
                    96,
                    PixelFormats.Pbgra32);
                try
                {
                    var overlayDrawing = new DrawingVisual();
                    using (var dc = overlayDrawing.RenderOpen())
                    {
                        dc.DrawRectangle(
                            new VisualBrush(overlayVisual) { Stretch = Stretch.None, AlignmentX = AlignmentX.Left, AlignmentY = AlignmentY.Top },
                            null,
                            new Rect(0, 0, ow, oh));
                    }
                    overlayBitmap.Render(overlayDrawing);
                }
                finally
                {
                    overlayVisual.Effect = savedEffect;
                }

                var composed = new DrawingVisual();
                using (var dc = composed.RenderOpen())
                {
                    dc.DrawImage(rootBitmap, new Rect(0, 0, width, height));
                    var shadowBrush = new SolidColorBrush(Color.FromArgb(90, 0, 0, 0));
                    shadowBrush.Freeze();
                    dc.DrawRoundedRectangle(shadowBrush, null, new Rect(pos.X + 2, pos.Y + 6, ow, oh), 10, 10);
                    dc.DrawImage(overlayBitmap, new Rect(pos.X, pos.Y, ow, oh));
                }
                var finalBitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
                finalBitmap.Render(composed);
                SavePng(finalBitmap, outputPath);
                return;
            }
        }

        SavePng(rootBitmap, outputPath);
    }

    private static IEnumerable<T> FindVisualDescendants<T>(DependencyObject root) where T : DependencyObject
    {
        int count = VisualTreeHelper.GetChildrenCount(root);
        for (int i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T match) yield return match;
            foreach (var nested in FindVisualDescendants<T>(child)) yield return nested;
        }
    }

    private static void SavePng(BitmapSource bitmap, string outputPath)
    {
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bitmap));
        using var file = File.Create(outputPath);
        png.Save(file);
    }

    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    public static int Run()
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-windows-test-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(directory);
            TestMirror(); TestViewport(); TestAttachmentPreview();
            var vault = new SecretVault(Path.Combine(directory, "secrets"));
            foreach (string secretName in new[] { "ssh-ed25519", "sunshine-identity" })
            {
                Check(vault.Read(secretName) is null, $"missing secret {secretName}");
                byte[] secret = Encoding.UTF8.GetBytes("owned test identity 中文"); vault.Write(secretName, secret);
                Check(vault.Read(secretName)!.SequenceEqual(secret), $"DPAPI round trip {secretName}");
                var secretPath = Path.Combine(directory, "secrets", secretName + ".dpapi");
                Check(!Encoding.UTF8.GetString(File.ReadAllBytes(secretPath)).Contains("owned test identity", StringComparison.Ordinal), "plaintext secret on disk");
                File.WriteAllBytes(secretPath, [1, 2, 3]);
                try { vault.Read(secretName); throw new InvalidOperationException("corruption silently accepted"); } catch (CryptographicException) { }
                Check(File.ReadAllBytes(secretPath).SequenceEqual(new byte[] { 1, 2, 3 }), "corrupt secret overwritten");
            }
            Directory.Delete(Path.Combine(directory, "secrets"), true);
            TestCore(directory).GetAwaiter().GetResult();
            var sshPath = Path.Combine(directory, "secrets", "ssh-ed25519.dpapi");
            File.WriteAllBytes(sshPath, [1, 2, 3]);
            using (var broken = new NativeClient(directory))
            {
                try { broken.Call(new { op = "initialize", data_directory = directory, device_name = "fixture" }).GetAwaiter().GetResult(); throw new InvalidOperationException("corrupt device identity regenerated"); }
                catch (InvalidOperationException e) when (e.Message.Contains("secret read failed", StringComparison.Ordinal)) { }
                Check(File.ReadAllBytes(sshPath).SequenceEqual(new byte[] { 1, 2, 3 }), "corrupt identity overwritten");
            }
            File.WriteAllText(Path.Combine(directory, "passed.txt"), "DPAPI, identity persistence, host management, snapshots, deltas, viewport, attachment preview passed");
            Console.WriteLine("PASS: Windows native client self-test"); return 0;
        }
        catch (Exception error) { Console.Error.WriteLine(error); return 1; }
        finally { try { Directory.Delete(directory, true); } catch (IOException) { } }
    }

    private static void TestAttachmentPreview()
    {
        var file = new ChatAttachmentFile("fixture", "chart.SVG", "application/octet-stream");
        Check(file.Kind == AttachmentPreviewKind.Svg, "generic SVG classification");
        var source = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 80 40'><rect width='80' height='40'/></svg>"u8.ToArray();
        var image = ChatAttachmentPreview.DecodeImage(source, file.Kind);
        Check(image.PixelWidth == 2048 && image.PixelHeight == 1024, "SVG renders at the original aspect ratio");
        Check(NativeClient.RenderAttachmentSvg("broken"u8.ToArray()) is null, "malformed SVG yields no preview");

        var video = new ChatAttachmentFile("fixture", "clip.WEBM", "application/octet-stream");
        Check(video.Kind == AttachmentPreviewKind.Video, "generic WebM classification");
        Check(video.PlaybackExtension([0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0, 0, 0, 0, 0]) == ".webm", "WebM player extension");
        Check(video.PlaybackExtension("#EXTM3U\nexternal-file"u8) is null, "playlist never enters media playback");
    }
    private static async Task TestCore(string directory)
    {
        string key, deviceId;
        using (var core = new NativeClient(directory))
        {
            await core.Call(new { op = "initialize", data_directory = directory, device_name = "isolated Windows fixture" });
            var snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null });
            key = snapshot.Field("device_key").Text("fingerprint"); Check(key.Length > 0, "identity missing");
            Check(snapshot.Field("device_key").Text("public_key_openssh").StartsWith("ssh-ed25519 ", StringComparison.Ordinal), "public key missing");
            deviceId = snapshot.Text("device_id"); Check(deviceId.Length > 0, "device_id missing");
            var unchanged = await core.Call(new { op = "snapshot", after_revision = snapshot.Number("revision") }); Check(unchanged.ValueKind == JsonValueKind.Null, "unchanged snapshot transmitted");
            var inbox = InboxSnapshotSummary.FromSnapshot(snapshot);
            Check(inbox.PendingActionCount == 0 && inbox.UnreadTotal == 0 && inbox.PendingActions.Count == 0, "initial inbox empty");
            Check((await core.GetNotificationsAsync()).Count == 0, "initial notifications empty");
            await core.MarkAllNotificationsReadAsync();
            var controlRoom = await core.GetControlRoomAsync();
            Check(controlRoom.TotalHosts == 0 && controlRoom.ConnectedHosts == 0, "initial control room empty");
            var id = await core.Call(new { op = "save_host", host = new Host("", "fixture.invalid", 22, "fixture", null, null, 47990) });
            await core.Call(new { op = "save_host", host = new Host(id.Text(), "edited.invalid", 2222, "fixture", null, null, 47990) });
            var second = await core.Call(new { op = "save_host", host = new Host("", "other.invalid", 22, "fixture", null, null, 47990) });
            await core.Call(new { op = "select_host", host_id = second.Text() });
            snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null }); Check(snapshot.Array("hosts").Count() == 2, "hosts not persisted"); Check(snapshot.Text("selected_host") == second.Text(), "host selection");
            Check(snapshot.Array("hosts").Any(h => h.Text("host") == "edited.invalid" && h.Number("port") == 2222), "host edit");
        }
        using (var core = new NativeClient(directory))
        {
            await core.Call(new { op = "initialize", data_directory = directory, device_name = "fixture" });
            var snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null });
            Check(snapshot.Field("device_key").Text("fingerprint") == key, "device identity changed");
            Check(snapshot.Text("device_id") == deviceId, "device_id changed");
            Check(snapshot.Array("hosts").Count() == 2, "host persistence after restart");
            await core.Call(new { op = "remove_host", host_id = snapshot.Array("hosts").First().Text("id") });
            snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null }); Check(snapshot.Array("hosts").Count() == 1, "remove host");
        }
    }
    internal static void TestMirror()
    {
        var mirror = new ConversationMirror();
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":3,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"one"},{"id":"two"}]}]}""")) mirror.Apply(doc.RootElement);
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":4,"reset":false,"edits":[{"at":1,"remove":1,"items":[{"id":"edited"}]}]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Items.Count == 2 && mirror.Items[1].Text("id") == "edited", "conversation replacement");
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":2,"reset":true,"edits":[]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Items.Count == 2, "stale delta accepted");
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":5,"reset":false,"edits":[{"at":9,"remove":1,"items":[]}]}"""))
        {
            try { mirror.Apply(doc.RootElement); throw new InvalidOperationException("invalid edit accepted"); } catch (InvalidDataException) { }
        }
        Check(mirror.Revision == 4 && mirror.Items.Count == 2, "partial delta mutation");
        using (var doc = JsonDocument.Parse("""{"context":"b","revision":1,"reset":true,"edits":[]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Context == "b" && mirror.Items.Count == 0, "cross-host transcript leak");
    }
    internal static void TestViewport()
    {
        var viewport = Viewport.Fit(1000, 1000, 1920, 1080);
        Check(viewport.Point(500, 100, 1920, 1080) is null, "letterbox sends remote input");
        Check(viewport.Point(500, 500, 1920, 1080) == (960, 540), "desktop coordinate scale");
        Check(Viewport.Fit(0, 0, 0, 0).Point(0, 0, 0, 0) is null, "zero-size input");
    }
}
