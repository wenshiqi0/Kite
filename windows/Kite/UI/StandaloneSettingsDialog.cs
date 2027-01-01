using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;

namespace Kite;

internal sealed class StandaloneSettingsDialog : Window
{
    private sealed record Choice(string Id, string Label);
    private readonly NativeClient client;
    private readonly ComboBox provider = Selector();
    private readonly ComboBox policy = Selector();
    private readonly ComboBox model = new() { IsEditable = true, IsTextSearchEnabled = false };
    private readonly ComboBox effort = new() { IsEditable = true, IsTextSearchEnabled = false };
    private readonly StackPanel fields = new();
    private readonly StackPanel modelFields = new();
    private readonly TextBlock hint = Ui.Label("", 12, Ui.Muted);
    private readonly TextBlock policyHint = Ui.Label("", 12, Ui.Muted);
    private readonly TextBlock status = Ui.Label("", 13);
    private readonly Button retry;
    private JsonElement settings;
    private bool saving;
    private int loadGeneration;

    public StandaloneSettingsDialog(Window owner, NativeClient client)
    {
        this.client = client;
        Owner = owner;
        Title = Strings.StandaloneSettingsButton;
        Width = 490;
        MaxHeight = Math.Max(360, SystemParameters.WorkArea.Height - 70);
        SizeToContent = SizeToContent.Height;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var panel = new StackPanel { Margin = new Thickness(20) };
        Content = new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        panel.Children.Add(Ui.Label(Strings.StandaloneScope, 13, Ui.Muted));
        panel.Children.Add(status);
        retry = Ui.Button(Strings.StandaloneRetry, LoadAsync);
        retry.Visibility = Visibility.Collapsed;
        panel.Children.Add(retry);
        fields.Visibility = Visibility.Collapsed;
        panel.Children.Add(fields);
        fields.Children.Add(Ui.Label(Strings.StandaloneProvider));
        fields.Children.Add(provider);
        fields.Children.Add(modelFields);
        modelFields.Children.Add(Ui.Label(Strings.StandaloneModel));
        modelFields.Children.Add(model);
        modelFields.Children.Add(Ui.Label(Strings.StandaloneEffort));
        modelFields.Children.Add(effort);
        modelFields.Children.Add(hint);
        fields.Children.Add(Ui.Label(Strings.StandalonePolicy));
        fields.Children.Add(policy);
        fields.Children.Add(policyHint);
        fields.Children.Add(Ui.Row(Ui.Button(Strings.StandaloneReset, () => { Populate(default); return Task.CompletedTask; }),
            Ui.Button(Strings.SaveButton, SaveAsync), Ui.Button(Strings.CancelButton, () => { Close(); return Task.CompletedTask; })));

        policy.ItemsSource = new Choice[] {
            new("", Strings.StandaloneFollow), new("human_in_the_loop", Strings.StandaloneManual),
            new("strict", Strings.StandaloneStrict), new("auto", Strings.StandaloneAuto)
        };
        policy.SelectionChanged += (_, _) => policyHint.Text = policy.SelectedValue switch {
            "auto" => Strings.StandaloneAutoHint, "strict" => Strings.StandaloneStrictHint, _ => ""
        };
        provider.SelectionChanged += (_, _) => UpdateProvider();
        model.AddHandler(TextBoxBase.TextChangedEvent, new TextChangedEventHandler((_, _) => UpdateEfforts()));
        Loaded += async (_, _) => await LoadAsync();
        Closing += (_, e) => e.Cancel = saving;
        Closed += (_, _) => loadGeneration++;
    }

    private static ComboBox Selector() => new() { DisplayMemberPath = nameof(Choice.Label), SelectedValuePath = nameof(Choice.Id) };

    private async Task LoadAsync()
    {
        int generation = ++loadGeneration;
        fields.Visibility = retry.Visibility = Visibility.Collapsed;
        status.Text = Strings.StandaloneLoading;
        try
        {
            var result = await client.Call(new { op = "get_standalone_settings" });
            if (generation != loadGeneration) return;
            settings = result;
            var defaultName = Strings.ProviderUsageName(result.Text("default_provider"));
            provider.ItemsSource = result.Array("providers").Select(p => p.Text("provider"))
                .Select(id => new Choice(id, Strings.ProviderUsageName(id)))
                .Prepend(new Choice("", Strings.StandaloneDefault(defaultName))).ToArray();
            Populate(result.Field("defaults"));
            status.Text = "";
            fields.Visibility = Visibility.Visible;
        }
        catch (Exception)
        {
            if (generation != loadGeneration) return;
            status.Text = Strings.StandaloneLoadFailed;
            retry.Visibility = Visibility.Visible;
        }
    }

    private void Populate(JsonElement defaults)
    {
        provider.SelectedValue = defaults.Text("provider");
        model.Text = defaults.Text("model");
        effort.Text = defaults.Text("effort");
        policy.SelectedValue = defaults.Text("policy");
    }

    private JsonElement SelectedProvider => settings.Array("providers")
        .FirstOrDefault(p => p.Text("provider") == provider.SelectedValue as string);

    private void UpdateProvider()
    {
        var option = SelectedProvider;
        modelFields.Visibility = option.ValueKind == JsonValueKind.Object ? Visibility.Visible : Visibility.Collapsed;
        model.ItemsSource = option.Array("models").Select(m => m.Text("model")).ToArray();
        model.Text = "";
        hint.Text = Strings.StandaloneSuggest(string.Join(" · ", new[] { option.Text("model"), option.Text("effort") }.Where(s => s.Length > 0)));
        UpdateEfforts();
    }

    private void UpdateEfforts()
    {
        var option = SelectedProvider;
        var current = Empty(model.Text) ?? option.Text("model");
        var spec = option.Array("models").FirstOrDefault(m => m.Text("model") == current);
        effort.ItemsSource = spec.ValueKind == JsonValueKind.Object
            ? spec.Array("efforts").Select(e => e.Text()).ToArray()
            : new[] { "low", "medium", "high", "xhigh", "max" };
        effort.Text = "";
    }

    private static string? Empty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();

    private async Task SaveAsync()
    {
        if (saving) return;
        var defaults = new {
            provider = Empty(provider.SelectedValue as string), model = Empty(model.Text),
            effort = Empty(effort.Text), policy = Empty(policy.SelectedValue as string)
        };
        bool saved = false;
        saving = true;
        IsEnabled = false;
        status.Text = "";
        try
        {
            await client.Call(new { op = "set_standalone_defaults", defaults });
            saved = true;
        }
        catch (Exception)
        {
            status.Text = Strings.StandaloneSaveFailed;
        }
        finally { IsEnabled = true; saving = false; }
        if (saved) DialogResult = true;
    }
}
