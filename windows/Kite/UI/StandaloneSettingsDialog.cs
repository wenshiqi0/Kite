using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;

namespace Kite;

internal sealed class StandaloneSettingsDialog : Window
{
    private sealed record Choice(string Id, string Label);
    private readonly NativeClient client;
    private readonly ComboBox provider = Selector(Strings.StandaloneProvider);
    private readonly ComboBox model = Selector(Strings.StandaloneModel);
    private readonly ComboBox effort = Selector(Strings.StandaloneEffort);
    private readonly TextBox customEffort = new() { MaxLength = 64 };
    private readonly ComboBox policy = Selector(Strings.StandalonePolicy);
    private readonly StackPanel fields = new();
    private readonly TextBlock effortLabel = Ui.Label(Strings.StandaloneEffort);
    private readonly TextBlock hint = Ui.Label("", 12, Ui.Muted);
    private readonly TextBlock policyHint = Ui.Label("", 12, Ui.Muted);
    private readonly TextBlock preview = Ui.Label("");
    private readonly TextBlock status = Ui.Label("", 13);
    private readonly Button retry;
    private JsonElement settings;
    private StandaloneDefaultsData draft = StandaloneDefaultsData.Empty;
    private bool saving;
    private bool updating;
    private int loadGeneration;
    private string DefaultProvider => settings.Text("default_provider");
    private JsonElement SelectedProvider => settings.Array("providers")
        .First(p => p.Text("provider") == (draft.Provider ?? DefaultProvider));

    public StandaloneSettingsDialog(Window owner, NativeClient client)
    {
        this.client = client;
        Owner = owner;
        Title = Strings.StandaloneSettingsButton;
        Width = Math.Min(500, SystemParameters.WorkArea.Width - 30);
        MaxHeight = Math.Max(320, SystemParameters.WorkArea.Height - 70);
        SizeToContent = SizeToContent.Height;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var panel = new StackPanel { Margin = new Thickness(20) };
        Content = new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        panel.Children.Add(Ui.Label(Strings.StandaloneScope, 13));
        panel.Children.Add(Ui.Label(Strings.StandaloneLocal, 12, Ui.Muted));
        panel.Children.Add(status);
        retry = Ui.Button(Strings.StandaloneRetry, LoadAsync);
        retry.Visibility = fields.Visibility = Visibility.Collapsed;
        panel.Children.Add(retry);
        panel.Children.Add(fields);
        fields.Children.Add(Ui.Label(Strings.StandaloneProvider));
        fields.Children.Add(provider);
        fields.Children.Add(Ui.Label(Strings.StandaloneModel));
        fields.Children.Add(model);
        fields.Children.Add(Ui.Row(Ui.Button(Strings.StandaloneManualId, EnterModelId)));
        fields.Children.Add(effortLabel);
        fields.Children.Add(effort);
        fields.Children.Add(customEffort);
        AutomationProperties.SetName(customEffort, Strings.StandaloneEffortId);
        customEffort.TextChanged += (_, _) =>
        {
            if (updating) return;
            var id = customEffort.Text.Trim();
            Populate(draft.WithEffort(id.Length == 0 ? null : id, DefaultProvider));
        };
        fields.Children.Add(hint);
        fields.Children.Add(new Separator());
        fields.Children.Add(Ui.Label(Strings.StandalonePolicy));
        fields.Children.Add(policy);
        fields.Children.Add(policyHint);
        fields.Children.Add(Ui.Label(Strings.StandalonePreview, 12, Ui.Muted));
        fields.Children.Add(preview);
        fields.Children.Add(Ui.Row(Ui.Button(Strings.StandaloneReset, () => { Populate(StandaloneDefaultsData.Empty); return Task.CompletedTask; }),
            Ui.Button(Strings.SaveButton, SaveAsync), Ui.Button(Strings.CancelButton, () => { Close(); return Task.CompletedTask; })));

        policy.ItemsSource = new Choice[] {
            new("", Strings.StandaloneFollow), new("human_in_the_loop", Strings.StandaloneManual),
            new("strict", Strings.StandaloneStrict), new("auto", Strings.StandaloneAuto)
        };
        Bind(provider, id => draft.WithProvider(id));
        Bind(model, id => draft.WithModel(id, DefaultProvider, SelectedProvider.Text("model")));
        Bind(effort, id => draft.WithEffort(id, DefaultProvider));
        Bind(policy, id => draft with { Policy = id });
        Loaded += async (_, _) => await LoadAsync();
        Closing += (_, e) => e.Cancel = saving;
        Closed += (_, _) => loadGeneration++;
    }

    private static ComboBox Selector(string title)
    {
        var box = new ComboBox { DisplayMemberPath = nameof(Choice.Label), SelectedValuePath = nameof(Choice.Id),
            MaxDropDownHeight = 300, IsEditable = false, IsTextSearchEnabled = true };
        AutomationProperties.SetName(box, title);
        return box;
    }

    private void Bind(ComboBox box, Func<string?, StandaloneDefaultsData> select)
    {
        box.SelectionChanged += (_, _) =>
        {
            if (!updating && box.SelectedItem is Choice choice)
                Populate(select(choice.Id.Length == 0 ? null : choice.Id));
        };
    }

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
            provider.ItemsSource = result.Array("providers").Select(p => p.Text("provider"))
                .Select(id => new Choice(id, Strings.ProviderUsageName(id)))
                .Prepend(new Choice("", Strings.StandaloneDefault(Strings.ProviderUsageName(DefaultProvider)))).ToArray();
            Populate(StandaloneDefaultsData.FromJson(result.Field("defaults")));
            fields.Visibility = Visibility.Visible;
        }
        catch (Exception)
        {
            if (generation != loadGeneration) return;
            status.Text = Strings.StandaloneLoadFailed;
            retry.Visibility = Visibility.Visible;
        }
    }

    private static void Options(ComboBox box, IEnumerable<Choice> items, string? selected, string fallback,
        Func<string, string> unlisted)
    {
        var choices = items.Prepend(new Choice("", fallback)).ToList();
        if (selected != null && !choices.Any(i => i.Id == selected))
            choices.Add(new Choice(selected, unlisted(selected)));
        if (box.ItemsSource is not List<Choice> existing || !existing.SequenceEqual(choices)) box.ItemsSource = choices;
        box.SelectedValue = selected ?? "";
        box.ToolTip = (box.SelectedItem as Choice)?.Label;
    }

    private void Populate(StandaloneDefaultsData value)
    {
        updating = true;
        try
        {
            draft = value;
            status.Text = "";
            provider.SelectedValue = draft.Provider ?? "";
            policy.SelectedValue = draft.Policy ?? "";
            var harness = draft.Provider ?? DefaultProvider;
            var option = SelectedProvider;
            var models = option.Array("models").ToDictionary(m => m.Text("model"));
            var defaultId = option.Text("model");
            var currentId = draft.Model ?? defaultId;
            var current = models.GetValueOrDefault(currentId);
            string Name(string id) => models.GetValueOrDefault(id).Text("name") is { Length: > 0 } name ? name : id;
            Options(model, models.Keys.Select(id => new Choice(id, Name(id))), draft.Model,
                Strings.StandaloneDefaultValue(Name(defaultId)), Strings.StandaloneCustom);
            var efforts = current.Array("efforts").Select(e => e.Text()).Distinct().ToArray();
            var fallback = currentId == defaultId ? option.Text("effort") : "";
            Options(effort, efforts.Select(id => new Choice(id, Strings.EffortLabel(id))), draft.Effort,
                fallback.Length == 0 ? Strings.StandaloneHostDefault : Strings.StandaloneDefaultValue(Strings.EffortLabel(fallback)),
                Strings.StandaloneUnlisted);
            bool custom = draft.Model != null && !models.ContainsKey(currentId);
            bool unlisted = !custom && draft.Effort != null && !efforts.Contains(draft.Effort);
            effortLabel.Text = custom ? Strings.StandaloneEffortId : Strings.StandaloneEffort;
            effortLabel.Visibility = custom || efforts.Length > 0 || draft.Effort != null ? Visibility.Visible : Visibility.Collapsed;
            effort.Visibility = custom ? Visibility.Collapsed : effortLabel.Visibility;
            customEffort.Visibility = custom ? Visibility.Visible : Visibility.Collapsed;
            if (custom && customEffort.Text != (draft.Effort ?? "")) customEffort.Text = draft.Effort ?? "";
            hint.Text = custom ? Strings.StandaloneCustomHint : unlisted ? Strings.StandaloneUnlistedHint
                : models.Count == 0 ? Strings.StandaloneEmpty : Strings.StandaloneModelHint;
            policyHint.Text = draft.Policy switch
            {
                "auto" when harness is "codex" or "dsh" => Strings.StandaloneAutoParentHint,
                "auto" => Strings.StandaloneAutoHint, "strict" => Strings.StandaloneStrictHint,
                "human_in_the_loop" => Strings.StandaloneManualHint, _ => Strings.StandaloneFollowHint
            };
            var strength = draft.Effort ?? fallback;
            preview.Text = string.Join(" · ", new[] { Strings.ProviderUsageName(harness),
                currentId.Length == 0 ? Strings.StandaloneDefaultValue("") : Name(currentId),
                strength.Length > 0 ? Strings.EffortLabel(strength) : efforts.Length > 0 || custom ? Strings.StandaloneHostEffort : null,
                (policy.SelectedItem as Choice)?.Label }
                .Where(s => !string.IsNullOrEmpty(s)));
        }
        finally { updating = false; }
    }

    private Task EnterModelId()
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = new Window { Owner = this, Title = Strings.StandaloneManualId, Width = Math.Min(410, ActualWidth),
            WindowStartupLocation = WindowStartupLocation.CenterOwner, SizeToContent = SizeToContent.Height, Content = panel };
        var input = Ui.FieldInput(panel, Strings.StandaloneModelId, draft.Model ?? "");
        AutomationProperties.SetName(input, Strings.StandaloneModelId);
        var apply = new Button { Content = Strings.StandaloneUseId, IsDefault = true };
        void Validate() => apply.IsEnabled = input.Text.Trim().Length is > 0 and <= 256 && !input.Text.Trim().Any(char.IsControl);
        input.TextChanged += (_, _) => Validate();
        Validate();
        apply.Click += (_, _) => dialog.DialogResult = true;
        panel.Children.Add(Ui.Row(apply, new Button { Content = Strings.CancelButton, IsCancel = true }));
        dialog.Loaded += (_, _) => { input.Focus(); input.SelectAll(); };
        if (dialog.ShowDialog() == true)
            Populate(draft.WithModel(input.Text.Trim(), DefaultProvider, SelectedProvider.Text("model")));
        return Task.CompletedTask;
    }

    private async Task SaveAsync()
    {
        if (saving) return;
        bool saved = false;
        saving = true;
        IsEnabled = false;
        try
        {
            await client.Call(new { op = "set_standalone_defaults", defaults = draft.ToWireObject() });
            saved = true;
        }
        catch (Exception) { status.Text = Strings.StandaloneSaveFailed; }
        finally { IsEnabled = true; saving = false; }
        if (saved) DialogResult = true;
    }
}
