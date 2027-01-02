using System.Text.Json;

namespace Kite;

internal sealed record StandaloneDefaultsData(
    string? Provider,
    string? Model,
    string? Effort,
    string? Policy)
{
    public static readonly StandaloneDefaultsData Empty = new(null, null, null, null);

    public static StandaloneDefaultsData FromJson(JsonElement element) => new(
        NormalizeOptional(element.Text("provider")),
        NormalizeOptional(element.Text("model")),
        NormalizeOptional(element.Text("effort")),
        NormalizeOptional(element.Text("policy")));

    public object ToWireObject() => new
    {
        provider = Provider,
        model = Model,
        effort = Effort,
        policy = Policy,
    };

    private static string? NormalizeOptional(string value) => value.Length == 0 ? null : value;

    public StandaloneDefaultsData WithProvider(string? id) =>
        id == Provider ? this : new(id, null, null, Policy);

    public StandaloneDefaultsData WithModel(string? id, string defaultProvider, string? defaultModel = null) =>
        new(Provider ?? (id == null ? null : defaultProvider), id,
            (id ?? defaultModel) == (Model ?? defaultModel) ? Effort : null, Policy);

    public StandaloneDefaultsData WithEffort(string? id, string defaultProvider) =>
        this with { Provider = Provider ?? (id == null ? null : defaultProvider), Effort = id };
}
