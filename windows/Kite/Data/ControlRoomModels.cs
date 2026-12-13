using System.Globalization;
using System.Text.Json;

namespace Kite;

internal sealed record GitWorkspaceSummary(
    string RepoName,
    string RepoRoot,
    string Branch,
    bool Linked,
    bool WriteLocked)
{
    public string BadgeText
    {
        get
        {
            string head = $"{RepoName}@{Branch}";
            var tags = new List<string>();
            if (Linked) tags.Add(Strings.WorktreeLinkedBadge);
            if (WriteLocked) tags.Add(Strings.WorktreeWriteLockedBadge);
            return tags.Count == 0 ? head : $"{head} · {string.Join(" · ", tags)}";
        }
    }

    public static GitWorkspaceSummary? From(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        string repoName = e.Text("repo_name");
        string repoRoot = e.Text("repo_root");
        string branch = e.Text("branch");
        if (repoName.Length == 0 && repoRoot.Length == 0) return null;
        return new(repoName.Length > 0 ? repoName : repoRoot, repoRoot, branch, e.Flag("linked"), e.Flag("write_locked"));
    }
}

internal enum WorktreeRemovalAction
{
    BlockedMain,
    BlockedActiveSessions,
    ConfirmDirty,
    AllowDirect,
}

internal sealed record WorktreeItem(
    string Path,
    string Branch,
    string HeadSha,
    bool Linked,
    bool Dirty,
    IReadOnlyList<string> ActiveSessionIds,
    string WriteLockedBy)
{
    public WorktreeRemovalAction RemovalAction
    {
        get
        {
            if (!Linked) return WorktreeRemovalAction.BlockedMain;
            if (ActiveSessionIds.Count > 0) return WorktreeRemovalAction.BlockedActiveSessions;
            if (Dirty) return WorktreeRemovalAction.ConfirmDirty;
            return WorktreeRemovalAction.AllowDirect;
        }
    }

    public bool CanAttemptRemoval => RemovalAction is WorktreeRemovalAction.AllowDirect or WorktreeRemovalAction.ConfirmDirty;

    public string DisplayLabel(string repoName)
    {
        string branchText = Branch.Length > 0 ? Branch : HeadSha;
        var tags = new List<string> { Linked ? Strings.WorktreeLinkedBadge : Strings.WorktreeMainBadge };
        if (Dirty) tags.Add(Strings.WorktreeDirtyBadge);
        if (WriteLockedBy.Length > 0) tags.Add(Strings.WorktreeWriteLockedBadge);
        if (ActiveSessionIds.Count > 0) tags.Add(Strings.WorktreeActiveSessionsLabel(ActiveSessionIds.Count));
        return $"{repoName}@{branchText} ({string.Join(" · ", tags)})";
    }

    public static WorktreeItem From(JsonElement e) => new(
        e.Text("path"),
        e.Text("branch"),
        e.Text("head_sha"),
        e.Flag("linked"),
        e.Flag("dirty"),
        e.Array("active_session_ids").Select(x => x.Text()).Where(x => x.Length > 0).ToArray(),
        e.Text("write_locked_by"));
}

internal sealed record WorktreeRepo(string RepoRoot, string RepoName, IReadOnlyList<WorktreeItem> Worktrees)
{
    public static WorktreeRepo From(JsonElement e) => new(
        e.Text("repo_root"),
        e.Text("repo_name"),
        e.Array("worktrees").Select(WorktreeItem.From).ToArray());
}

internal sealed record WorktreeInventory(string HostId, IReadOnlyList<string> Roots, IReadOnlyList<WorktreeRepo> Repos)
{
    public static WorktreeInventory Empty(string hostId) => new(hostId, Array.Empty<string>(), Array.Empty<WorktreeRepo>());

    public static WorktreeInventory From(JsonElement e) => new(
        e.Text("host_id"),
        e.Array("roots").Select(x => x.Text()).Where(x => x.Length > 0).ToArray(),
        e.Array("repos").Select(WorktreeRepo.From).ToArray());
}

internal sealed record SessionProjectGroup<T>(string Key, string Title, bool IsGitRepo, IReadOnlyList<T> Items);

internal static class ProjectGrouping
{
    public static IReadOnlyList<SessionProjectGroup<T>> Group<T>(
        IEnumerable<T> items,
        string otherTitle,
        Func<T, GitWorkspaceSummary?> workspaceOf)
    {
        var order = new List<string>();
        var titles = new Dictionary<string, string>(StringComparer.Ordinal);
        var buckets = new Dictionary<string, List<T>>(StringComparer.Ordinal);
        var ungrouped = new List<T>();

        foreach (var item in items)
        {
            var ws = workspaceOf(item);
            if (ws is not null)
            {
                string key = ws.RepoRoot.Length > 0 ? ws.RepoRoot : ws.RepoName;
                if (!buckets.TryGetValue(key, out var list))
                {
                    order.Add(key);
                    titles[key] = ws.RepoName.Length > 0 ? ws.RepoName : key;
                    list = [];
                    buckets[key] = list;
                }
                list.Add(item);
            }
            else
            {
                ungrouped.Add(item);
            }
        }

        var result = new List<SessionProjectGroup<T>>(order.Count + (ungrouped.Count > 0 ? 1 : 0));
        foreach (string key in order)
            result.Add(new("repo:" + key, titles[key], true, buckets[key]));
        if (ungrouped.Count > 0)
            result.Add(new("other", otherTitle, false, ungrouped));
        return result;
    }
}

internal sealed record ControlRoomTelemetry(
    bool Available,
    long SampledAtMs,
    double? CpuPercent,
    long MemoryUsedBytes,
    long MemoryTotalBytes,
    long AgentMemoryUsedBytes,
    long AgentMemoryLimitBytes,
    string MemoryPressure,
    bool CanStartAgents,
    double? CpuTempC,
    double? GpuPercent,
    double? GpuTempC,
    double? PackagePowerWatts,
    string ProfileLabel)
{
    private const double BytesPerGiB = 1073741824d;

    public string FormatSummaryLine()
    {
        var parts = new List<string> { Strings.MemoryPressureLabel(MemoryPressure) };
        if (CpuPercent is { } cpu)
            parts.Add($"CPU {cpu.ToString("F0", CultureInfo.InvariantCulture)}%");
        if (MemoryTotalBytes > 0)
            parts.Add(Strings.MemoryRatioLabel(MemoryUsedBytes / BytesPerGiB, MemoryTotalBytes / BytesPerGiB));
        if (AgentMemoryLimitBytes > 0)
            parts.Add(Strings.AgentMemoryRatioLabel(AgentMemoryUsedBytes / BytesPerGiB, AgentMemoryLimitBytes / BytesPerGiB));
        if (GpuPercent is { } gpu)
            parts.Add($"GPU {gpu.ToString("F0", CultureInfo.InvariantCulture)}%");
        if (CpuTempC is { } cpuTemp)
            parts.Add($"CPU {cpuTemp.ToString("F0", CultureInfo.InvariantCulture)}°C");
        if (GpuTempC is { } gpuTemp)
            parts.Add($"GPU {gpuTemp.ToString("F0", CultureInfo.InvariantCulture)}°C");
        if (PackagePowerWatts is { } watts)
            parts.Add($"{watts.ToString("F1", CultureInfo.InvariantCulture)} W");
        if (ProfileLabel.Length > 0)
            parts.Add(ProfileLabel);
        return string.Join(" · ", parts);
    }

    public static ControlRoomTelemetry? From(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        static double? OptDouble(JsonElement el) => el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out double v) ? v : null;
        return new(
            e.Flag("available"),
            e.Number("sampled_at_ms"),
            OptDouble(e.Field("cpu_percent")),
            e.Number("memory_used_bytes"),
            e.Number("memory_total_bytes"),
            e.Number("agent_memory_used_bytes"),
            e.Number("agent_memory_limit_bytes"),
            e.Text("memory_pressure"),
            e.Flag("can_start_agents"),
            OptDouble(e.Field("cpu_temp_c")),
            OptDouble(e.Field("gpu_percent")),
            OptDouble(e.Field("gpu_temp_c")),
            OptDouble(e.Field("package_power_watts")),
            e.Text("profile_label"));
    }
}

internal sealed record ControlRoomProviderUsage(string Provider, string AccountLabel, JsonElement Usage)
{
    public static ControlRoomProviderUsage From(JsonElement e) => new(
        e.Text("provider"),
        e.Text("account_label"),
        e.Field("usage").Clone());
}

internal sealed record ControlRoomHostSummary(
    string HostId,
    string HostLabel,
    string Address,
    string Connection,
    string TerminalBackend,
    int ActiveSessions,
    int WorkingSessions,
    int BlockedSessions,
    int PendingActionCount,
    int UnreadCount,
    int? PlacementScore,
    ControlRoomTelemetry? Telemetry,
    string AccountUsageStatus,
    IReadOnlyList<ControlRoomProviderUsage> ProvidersUsage,
    long? UsageUpdatedMs)
{
    public static ControlRoomHostSummary From(JsonElement e)
    {
        var scoreEl = e.Field("placement_score");
        int? score = scoreEl.ValueKind == JsonValueKind.Number && scoreEl.TryGetInt32(out int s) ? s : null;
        var updatedEl = e.Field("usage_updated_ms");
        long? updated = updatedEl.ValueKind == JsonValueKind.Number && updatedEl.TryGetInt64(out long u) ? u : null;
        return new(
            e.Text("host_id"),
            e.Text("host_label"),
            e.Text("address"),
            e.Text("connection"),
            e.Text("terminal_backend"),
            (int)Math.Clamp(e.Number("active_sessions"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("working_sessions"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("blocked_sessions"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("pending_action_count"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("unread_count"), 0, int.MaxValue),
            score,
            ControlRoomTelemetry.From(e.Field("telemetry")),
            e.Text("account_usage_status"),
            e.Array("providers_usage").Select(ControlRoomProviderUsage.From).ToArray(),
            updated);
    }
}

internal sealed record ControlRoomSummary(
    int ConnectedHosts,
    int TotalHosts,
    int WorkingSessions,
    int BlockedSessions,
    int PendingActionCount,
    int UnreadCount,
    string RecommendedHostId,
    IReadOnlyList<ControlRoomHostSummary> Hosts)
{
    public static ControlRoomSummary Empty { get; } = new(0, 0, 0, 0, 0, 0, "", Array.Empty<ControlRoomHostSummary>());

    public static ControlRoomSummary From(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return Empty;
        return new(
            (int)Math.Clamp(e.Number("connected_hosts"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("total_hosts"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("working_sessions"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("blocked_sessions"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("pending_action_count"), 0, int.MaxValue),
            (int)Math.Clamp(e.Number("unread_count"), 0, int.MaxValue),
            e.Text("recommended_host_id"),
            e.Array("hosts").Select(ControlRoomHostSummary.From).ToArray());
    }
}
