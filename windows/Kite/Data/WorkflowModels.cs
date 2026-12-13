using System.Text.Json;

namespace Kite;

internal sealed record WorkflowStageSummary(
    int Total,
    int Running,
    int WaitingApproval,
    int WaitingQuestion,
    int Completed,
    int Failed)
{
    public string FormatCompactSummary()
    {
        var parts = new List<string>(5);
        if (Running > 0) parts.Add(Strings.WorkflowStageRunning(Running));
        if (WaitingApproval > 0) parts.Add(Strings.WorkflowStageWaitingApproval(WaitingApproval));
        if (WaitingQuestion > 0) parts.Add(Strings.WorkflowStageWaitingQuestion(WaitingQuestion));
        if (Completed > 0) parts.Add(Strings.WorkflowStageCompleted(Completed));
        if (Failed > 0) parts.Add(Strings.WorkflowStageFailed(Failed));
        return string.Join(" · ", parts);
    }

    public static WorkflowStageSummary? From(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        int total = (int)Math.Clamp(e.Number("total"), 0, int.MaxValue);
        int running = (int)Math.Clamp(e.Number("running"), 0, int.MaxValue);
        int waitingApproval = (int)Math.Clamp(e.Number("waiting_approval"), 0, int.MaxValue);
        int waitingQuestion = (int)Math.Clamp(e.Number("waiting_question"), 0, int.MaxValue);
        int completed = (int)Math.Clamp(e.Number("completed"), 0, int.MaxValue);
        int failed = (int)Math.Clamp(e.Number("failed"), 0, int.MaxValue);
        if (total == 0 && running == 0 && waitingApproval == 0 && waitingQuestion == 0 && completed == 0 && failed == 0)
            return null;
        return new(total, running, waitingApproval, waitingQuestion, completed, failed);
    }
}

internal sealed record SessionHandoffOrigin(
    string FromHostId,
    string FromMachine,
    string FromSessionId,
    string FromProvider,
    string FromTitle,
    long HandedOffAtMs)
{
    public string FormatBadgeText(Func<string, string?>? hostLabelResolver = null)
    {
        string? resolved = FromHostId.Length > 0 ? hostLabelResolver?.Invoke(FromHostId) : null;
        string machine = !string.IsNullOrWhiteSpace(resolved) ? resolved! : FromMachine;
        return Strings.FormatHandoffOriginBadge(machine, FromProvider);
    }

    public static SessionHandoffOrigin? From(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        string fromSessionId = e.Text("from_session_id");
        string fromProvider = e.Text("from_provider");
        if (fromSessionId.Length == 0 && fromProvider.Length == 0) return null;
        return new(
            e.Text("from_host_id"),
            e.Text("from_machine"),
            fromSessionId,
            fromProvider,
            e.Text("from_title"),
            e.Number("handed_off_at_ms"));
    }
}

internal sealed record SessionHandoffBrief(
    string SourceHostId,
    string SourceHostLabel,
    string SourceSessionId,
    string SourceProvider,
    string Title,
    string Cwd,
    GitWorkspaceSummary? GitWorkspace,
    string GitStatusSummary,
    string GitDiffStat,
    string RecentSummary,
    string SuggestedPrompt,
    long CapturedMs)
{
    public static SessionHandoffBrief From(JsonElement e) => new(
        e.Text("source_host_id"),
        e.Text("source_host_label"),
        e.Text("source_session_id"),
        e.Text("source_provider"),
        e.Text("title"),
        e.Text("cwd"),
        GitWorkspaceSummary.From(e.Field("git_workspace")),
        e.Text("git_status_summary"),
        e.Text("git_diff_stat"),
        e.Text("recent_summary"),
        e.Text("suggested_prompt"),
        e.Number("captured_ms"));
}

internal sealed record SessionHandoffResult(
    string HostId,
    string SessionId,
    string InitialDraft,
    bool Sent)
{
    public static SessionHandoffResult From(JsonElement e) => new(
        e.Text("host_id"),
        e.Text("session_id"),
        e.Text("initial_draft"),
        e.Flag("sent"));
}

internal static class SubagentDisplayInfo
{
    public static string? PermissionBadge(JsonElement task) =>
        Strings.DelegationPolicyLabel(task.Text("delegation_policy"), task.Flag("inherited_from_parent"));

    public static string FormatRoleAndLabel(JsonElement task)
    {
        string name = task.Text("name").Trim();
        string taskText = task.Text("task").Trim();
        var parts = new List<string>(2);
        foreach (string candidate in new[] { task.Text("role").Trim(), task.Text("label").Trim() })
        {
            if (candidate.Length == 0) continue;
            if (string.Equals(candidate, name, StringComparison.OrdinalIgnoreCase)) continue;
            if (string.Equals(candidate, taskText, StringComparison.OrdinalIgnoreCase)) continue;
            if (!parts.Contains(candidate, StringComparer.OrdinalIgnoreCase)) parts.Add(candidate);
        }
        return string.Join(" · ", parts);
    }

    public static string FormatCaption(JsonElement task, Func<string, string> providerLabel, Func<string, string> statusLabel)
    {
        var fields = new List<string>();
        string name = task.Text("name");
        if (name.Length > 0) fields.Add(name);
        string machine = task.Text("machine");
        if (machine.Length > 0) fields.Add(machine);
        string provider = task.Text("provider");
        if (provider.Length > 0) fields.Add(providerLabel(provider));
        string roleTag = FormatRoleAndLabel(task);
        if (roleTag.Length > 0) fields.Add(roleTag);
        string? policy = PermissionBadge(task);
        if (!string.IsNullOrEmpty(policy)) fields.Add($"[{policy}]");
        string status = statusLabel(task.Text("status"));
        if (status.Length > 0) fields.Add(status);
        return string.Join(" · ", fields);
    }
}
