using System.Windows;
using System.Windows.Controls;

namespace Kite;

internal sealed class HostEditor : Window
{
    public HostEditor(Window owner, NativeClient client, Host? host)
    {
        Owner = owner; Title = host is null ? "添加远程主机" : "主机设置";
        Width = 460; SizeToContent = SizeToContent.Height; ResizeMode = ResizeMode.NoResize; WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var panel = new StackPanel { Margin = new Thickness(24) }; Content = panel;
        panel.Children.Add(Ui.Label(Title, 23));
        panel.Children.Add(Ui.Label("Tailscale SSH 主机可免密钥直连；局域网/IP 或标准 sshd 主机请将设备 SSH 公钥加入远程主机的 ~/.ssh/authorized_keys，首次连接时核对主机指纹。", 13, Ui.Muted));
        var address = Ui.Field(panel, "主机地址 / Tailscale 地址", host?.host ?? "");
        var username = Ui.Field(panel, "SSH 用户名", host?.username ?? "");
        var port = Ui.Field(panel, "SSH 端口", (host?.port ?? 22).ToString());
        var terminalPath = Ui.Field(panel, "Herdr Core 路径（可留空）", host?.terminal_path ?? "");
        panel.Children.Add(Ui.Label(Strings.HerdrOptionalHint, 11, Ui.Muted));
        var stream = Ui.Field(panel, "桌面串流地址（可留空）", host?.stream_host ?? "");
        var sunshine = Ui.Field(panel, "Sunshine HTTPS 端口", (host?.sunshine_port ?? 47990).ToString());
        panel.Children.Add(Ui.Row(Ui.Button("保存", async () =>
        {
            if (string.IsNullOrWhiteSpace(address.Text) || string.IsNullOrWhiteSpace(username.Text) || !ushort.TryParse(port.Text, out var sshPort) || sshPort == 0 || !ushort.TryParse(sunshine.Text, out var sunPort) || sunPort == 0)
                throw new InvalidOperationException("请填写主机地址、用户名和有效端口（1–65535）。");
            await client.Call(new { op = "save_host", host = new Host(host?.id ?? "", address.Text.Trim(), sshPort, username.Text.Trim(), Empty(terminalPath.Text), Empty(stream.Text), sunPort) });
            DialogResult = true;
        }), Ui.Button("取消", () => { Close(); return Task.CompletedTask; })));
    }
    private static string? Empty(string value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}
