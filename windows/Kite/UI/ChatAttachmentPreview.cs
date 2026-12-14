using Microsoft.Win32;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Kite;

internal enum AttachmentPreviewKind { Svg, Image, Audio, Video, Other }

internal sealed record ChatAttachmentFile(string Id, string Name, string Mime)
{
    private string MediaType => Mime.Split(';', 2)[0].Trim().ToLowerInvariant();
    private string Extension => Path.GetExtension(Name).ToLowerInvariant();

    public AttachmentPreviewKind Kind
    {
        get
        {
            string type = MediaType, ext = Extension;
            bool generic = type is "" or "application/octet-stream";
            if (type == "image/svg+xml" || ext == ".svg" && (generic || type is "text/plain" or "text/xml" or "application/xml" or "image/*"))
                return AttachmentPreviewKind.Svg;
            if (type.StartsWith("image/") || generic && ext is ".png" or ".jpg" or ".jpeg" or ".jfif" or ".webp" or ".gif" or ".bmp" or ".heif" or ".heic" or ".avif" or ".ico" or ".tif" or ".tiff")
                return AttachmentPreviewKind.Image;
            if (type.StartsWith("video/") || (generic || type == "application/ogg") && ext is ".mp4" or ".mov" or ".webm" or ".mkv" or ".m4v" or ".avi" or ".mpg" or ".mpeg" or ".3gp" or ".3g2" or ".ogv")
                return AttachmentPreviewKind.Video;
            if (type.StartsWith("audio/") || type == "application/ogg" || generic && ext is ".mp3" or ".wav" or ".m4a" or ".aac" or ".flac" or ".ogg" or ".oga" or ".opus" or ".weba" or ".aif" or ".aiff")
                return AttachmentPreviewKind.Audio;
            return AttachmentPreviewKind.Other;
        }
    }

    // Use the container bytes to choose a local file type and keep playlists out of the player.
    public string? PlaybackExtension(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length < 12) return null;
        var tag = bytes.Slice(8, 4);
        if (bytes.StartsWith("RIFF"u8))
        {
            if (tag.SequenceEqual("WAVE"u8)) return ".wav";
            if (tag.SequenceEqual("AVI "u8)) return ".avi";
        }
        var atom = bytes.Slice(4, 4);
        if (atom.SequenceEqual("ftyp"u8) || atom.SequenceEqual("moov"u8) || atom.SequenceEqual("mdat"u8) || atom.SequenceEqual("wide"u8))
            return Extension switch { ".mov" => ".mov", ".3gp" => ".3gp", ".3g2" => ".3g2", _ => Kind == AttachmentPreviewKind.Audio ? ".m4a" : ".mp4" };
        if (bytes.StartsWith((ReadOnlySpan<byte>)[0x1a, 0x45, 0xdf, 0xa3]))
            return Extension == ".mkv" || MediaType == "video/x-matroska" ? ".mkv" : ".webm";
        if (bytes.StartsWith("OggS"u8)) return Kind == AttachmentPreviewKind.Video ? ".ogv" : ".ogg";
        if (bytes.StartsWith("fLaC"u8)) return ".flac";
        if (bytes.StartsWith("FORM"u8) && (tag.SequenceEqual("AIFF"u8) || tag.SequenceEqual("AIFC"u8))) return ".aiff";
        if (bytes.StartsWith("ID3"u8)) return Extension == ".aac" || MediaType == "audio/aac" ? ".aac" : ".mp3";
        if (bytes[0] == 0xff && (bytes[1] & 0xf6) == 0xf0) return ".aac";
        if (bytes[0] == 0xff && (bytes[1] & 0xe0) == 0xe0) return ".mp3";
        if (bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1 && bytes[3] is 0xba or 0xb3) return ".mpeg";
        return null;
    }
}

internal sealed class ChatAttachmentPreview : Window
{
    private readonly ContentControl preview = new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch,
    };
    private MediaElement? media;
    private DispatcherTimer? timer;
    private DirectoryInfo? temporary;
    private bool closed;

    public ChatAttachmentPreview(ChatAttachmentFile file, Func<Task<byte[]>> load)
    {
        Title = file.Name;
        Width = 720;
        Height = file.Kind == AttachmentPreviewKind.Audio ? 240 : 510;
        MinWidth = 350;
        MinHeight = 195;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var body = new DockPanel { Margin = new Thickness(12) };
        byte[]? original = null;
        var save = Ui.Button(Strings.AttachmentSave, () => Save(this, file.Name, () => Task.FromResult(original!)));
        save.IsEnabled = false;
        var close = new Button { Content = Strings.AttachmentClose, IsCancel = true };
        var actions = Ui.Row(save, close);
        actions.HorizontalAlignment = HorizontalAlignment.Right;
        DockPanel.SetDock(actions, Dock.Bottom);
        body.Children.Add(actions);
        body.Children.Add(preview);
        Content = body;
        SetStatus(Strings.AttachmentLoading);

        async void OnLoaded(object sender, RoutedEventArgs args)
        {
            Loaded -= OnLoaded;
            try { original = await load(); }
            catch { if (!closed) SetStatus(Strings.AttachmentLoadFailed); return; }
            if (closed) return;
            save.IsEnabled = true;
            try
            {
                if (file.Kind is AttachmentPreviewKind.Image or AttachmentPreviewKind.Svg)
                {
                    var bitmap = await Task.Run(() => DecodeImage(original, file.Kind));
                    if (!closed)
                    {
                        var image = new Image { Source = bitmap, Stretch = Stretch.Uniform };
                        System.Windows.Automation.AutomationProperties.SetName(image, file.Name);
                        preview.Content = file.Kind == AttachmentPreviewKind.Svg
                            ? new Viewbox { Child = new Border { Child = image, Background = Brushes.White } }
                            : image;
                    }
                }
                else
                {
                    await OpenMedia(file, original);
                }
            }
            catch { if (!closed) SetStatus(Strings.AttachmentPreviewUnavailable); }
            finally { if (closed) DeleteTemporary(); }
        }
        Loaded += OnLoaded;
        Closed += (_, _) =>
        {
            closed = true;
            timer?.Stop();
            media?.Close();
            DeleteTemporary();
        };
    }

    private void SetStatus(string text) => preview.Content = new TextBlock
    {
        Text = text, Foreground = Ui.Muted, TextWrapping = TextWrapping.Wrap,
        HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
    };

    internal static BitmapImage DecodeImage(byte[] source, AttachmentPreviewKind kind)
    {
        var bytes = kind == AttachmentPreviewKind.Svg
            ? NativeClient.RenderAttachmentSvg(source) ?? throw new InvalidDataException()
            : source;
        using var stream = new MemoryStream(bytes, writable: false);
        var bitmap = new BitmapImage();
        bitmap.BeginInit();
        bitmap.CacheOption = BitmapCacheOption.OnLoad;
        if (kind != AttachmentPreviewKind.Svg)
        {
            var decoder = BitmapDecoder.Create(stream, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
            var frame = decoder.Frames[0];
            if (frame.PixelWidth >= frame.PixelHeight && frame.PixelWidth > 2048) bitmap.DecodePixelWidth = 2048;
            if (frame.PixelHeight > frame.PixelWidth && frame.PixelHeight > 2048) bitmap.DecodePixelHeight = 2048;
            stream.Position = 0;
        }
        bitmap.StreamSource = stream;
        bitmap.EndInit();
        bitmap.Freeze();
        return bitmap;
    }

    private async Task OpenMedia(ChatAttachmentFile file, byte[] bytes)
    {
        var ext = file.PlaybackExtension(bytes);
        if (ext is null)
        {
            SetStatus(Strings.AttachmentPreviewUnavailable);
            return;
        }
        temporary = Directory.CreateTempSubdirectory("kite-preview-");
        var path = Path.Combine(temporary.FullName, "media" + ext);
        await File.WriteAllBytesAsync(path, bytes);
        if (closed) return;

        var player = new MediaElement { LoadedBehavior = MediaState.Manual, ScrubbingEnabled = true };
        media = player;
        if (file.Kind == AttachmentPreviewKind.Audio) player.Height = 0;
        var layout = new DockPanel();
        var seek = new Slider { Minimum = 0, IsEnabled = false, Margin = new Thickness(8) };
        var controls = new DockPanel();
        bool playing = false, updating = false;
        var play = new Button { Content = Strings.AttachmentPlay, IsEnabled = false };
        play.Click += (_, _) =>
        {
            if (playing) player.Pause();
            else player.Play();
            playing = !playing;
            play.Content = playing ? Strings.AttachmentPause : Strings.AttachmentPlay;
        };
        seek.ValueChanged += (_, _) =>
        {
            if (!updating && seek.IsEnabled) player.Position = TimeSpan.FromSeconds(seek.Value);
        };
        var playbackTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        timer = playbackTimer;
        playbackTimer.Tick += (_, _) =>
        {
            if (!seek.IsEnabled || seek.IsMouseCaptureWithin) return;
            updating = true;
            seek.Value = player.Position.TotalSeconds;
            updating = false;
        };
        player.MediaOpened += (_, _) =>
        {
            if (closed) return;
            play.IsEnabled = true;
            if (player.NaturalDuration.HasTimeSpan && player.NaturalDuration.TimeSpan > TimeSpan.Zero)
            {
                seek.Maximum = player.NaturalDuration.TimeSpan.TotalSeconds;
                seek.IsEnabled = true;
                playbackTimer.Start();
            }
        };
        player.MediaEnded += (_, _) =>
        {
            if (closed) return;
            player.Pause();
            player.Position = TimeSpan.Zero;
            playing = false;
            play.Content = Strings.AttachmentPlay;
        };
        player.MediaFailed += (_, _) =>
        {
            playbackTimer.Stop();
            if (!closed) SetStatus(Strings.AttachmentPreviewUnavailable);
        };
        controls.Children.Add(play);
        controls.Children.Add(seek);
        DockPanel.SetDock(controls, Dock.Bottom);
        layout.Children.Add(controls);
        layout.Children.Add(player);
        preview.Content = layout;
        player.Source = new Uri(path);
        player.Pause();
    }

    private void DeleteTemporary()
    {
        try { temporary?.Delete(recursive: true); temporary = null; }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    internal static async Task Save(Window owner, string name, Func<Task<byte[]>> load)
    {
        var invalidCharacters = Path.GetInvalidFileNameChars();
        string filename = string.Concat(Path.GetFileName(name).Where(c => !invalidCharacters.Contains(c))).Trim(' ', '.');
        var dialog = new SaveFileDialog { FileName = filename, Title = Strings.AttachmentSave };
        if (dialog.ShowDialog(owner) == true) await File.WriteAllBytesAsync(dialog.FileName, await load());
    }
}
