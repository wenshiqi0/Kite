using System.Windows;
using System.Windows.Controls;

namespace Kite;

internal sealed class HostEditor : Window
{
    public HostEditor(Window owner, NativeClient client, Host? host)
    {
        Owner = owner;
        Title = host is null ? Strings.HostAddTitle : Strings.HostEditTitle;
        Width = 460;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;

        var panel = new StackPanel { Margin = new Thickness(24) };
        Content = panel;
        panel.Children.Add(Ui.Label(Title, 20));
        panel.Children.Add(Ui.Label(Strings.HostEditorHelp, 13, Ui.Muted));
        var address = Ui.FieldInput(panel, Strings.HostFieldAddress, host?.host ?? "");
        var username = Ui.FieldInput(panel, Strings.HostFieldUsername, host?.username ?? "");
        var port = Ui.FieldInput(panel, Strings.HostFieldPort, (host?.port ?? 22).ToString());
        var terminalPath = Ui.FieldInput(panel, Strings.HostFieldTerminalPath, host?.terminal_path ?? "");
        panel.Children.Add(Ui.Label(Strings.HerdrOptionalHint, 11, Ui.Muted));
        var stream = Ui.FieldInput(panel, Strings.HostFieldStreamHost, host?.stream_host ?? "");
        var sunshine = Ui.FieldInput(panel, Strings.HostFieldSunshinePort, (host?.sunshine_port ?? 47990).ToString());
        panel.Children.Add(Ui.Row(Ui.Button(Strings.SaveButton, async () =>
        {
            if (string.IsNullOrWhiteSpace(address.Text) || string.IsNullOrWhiteSpace(username.Text) || !ushort.TryParse(port.Text, out var sshPort) || sshPort == 0 || !ushort.TryParse(sunshine.Text, out var sunPort) || sunPort == 0)
                throw new InvalidOperationException(Strings.HostValidationError);
            await client.Call(new { op = "save_host", host = new Host(host?.id ?? "", address.Text.Trim(), sshPort, username.Text.Trim(), Empty(terminalPath.Text), Empty(stream.Text), sunPort) });
            DialogResult = true;
        }), Ui.Button(Strings.CancelButton, () => { Close(); return Task.CompletedTask; })));
    }

    private static string? Empty(string value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}
