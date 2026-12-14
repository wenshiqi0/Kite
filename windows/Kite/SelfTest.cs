using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Kite;

internal static class SelfTest
{
    public static int RunUi(string output)
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-ui-test-" + Guid.NewGuid().ToString("N"));
        var app = new System.Windows.Application();
        Ui.Configure(app);
        System.Windows.Media.RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        app.DispatcherUnhandledException += (_, e) => { Console.Error.WriteLine(e.Exception); e.Handled = true; app.Shutdown(1); };
        var window = new MainWindow(directory, restoreConnections: false);
        window.ContentRendered += async (_, _) =>
        {
            try
            {
                for (int n = 0; n < 100 && !window.IsCoreInitialized; ++n) await Task.Delay(100);
                Check(window.IsCoreInitialized, "WPF window initialization failed");
                await Task.Delay(200);
                window.UpdateLayout();
                var bitmap = new System.Windows.Media.Imaging.RenderTargetBitmap((int)window.ActualWidth, (int)window.ActualHeight, 96, 96, System.Windows.Media.PixelFormats.Pbgra32);
                bitmap.Render(window);
                var png = new System.Windows.Media.Imaging.PngBitmapEncoder();
                png.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bitmap));
                using (var file = File.Create(output)) png.Save(file);
                app.Shutdown(0);
            }
            catch (Exception error) { Console.Error.WriteLine(error); app.Shutdown(1); }
        };
        try { return app.Run(window); }
        finally { try { if (Directory.Exists(directory)) Directory.Delete(directory, true); } catch (IOException) { } }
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
            Check(inbox.PendingActionCount == 0 && inbox.UnreadCount == 0 && inbox.PendingActions.Count == 0, "initial inbox empty");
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
